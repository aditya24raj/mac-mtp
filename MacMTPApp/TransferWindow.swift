import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

/// A floating panel showing the downloads currently in flight.
///
/// It stands in for the sheet Finder cannot fill in, so it behaves like one: it
/// appears when a download starts, floats over whatever is frontmost without
/// taking the keyboard, and takes itself away when everything has finished. It
/// is AppKit rather than a SwiftUI `Window` scene because that automation has to
/// work with every other window closed, which a scene's content — instantiated
/// only once it is open — cannot drive.
@MainActor
final class TransferWindowController: NSObject, ObservableObject, NSWindowDelegate {
    /// How long a smaller layout has to hold before the window follows it
    /// down. The same interval the panel waits before closing, and for the
    /// same reason: it is long enough to ride over the gaps in a run of small
    /// files, short enough to read as immediate.
    private static let shrinkDelay: TimeInterval = TransferWindowAutomation.closeDelay

    private var monitor: TransferActivityMonitor?
    private var window: NSWindow?
    private var automation = TransferWindowAutomation()
    private var cancellables: Set<AnyCancellable> = []
    private var pendingClose: DispatchWorkItem?
    private var pendingShrink: DispatchWorkItem?
    private var isTransferring = false
    private var hosting: NSHostingController<TransferWindowContent>?
    /// Tracked rather than read off the window at the moment it closes: by
    /// `windowWillClose` the panel may already have resigned key, and the
    /// answer to "was this app active because of the panel" is needed after
    /// that point.
    private var isPanelKey = false

    func attach(to monitor: TransferActivityMonitor) {
        guard self.monitor == nil else { return }
        self.monitor = monitor

        // Keyed on the names, not just how many there are: one file finishing
        // as another starts keeps the count at one while the height changes,
        // because the new name may wrap where the old one did not. Paired with
        // the run's plurality, which decides whether the name block is held
        // open at two lines and so changes the height on its own.
        monitor.$rows
            .map { $0.map(\.snapshot.itemName).joined(separator: "\u{0}") }
            .combineLatest(monitor.$isMultiFileRun)
            .map { "\($1)\u{0}\($0)" }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.applyContentHeight()
            }
            .store(in: &cancellables)

        monitor.$unseenFailures
            .map { $0.map(\.id) }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, let monitor = self.monitor else { return }
                applyContentHeight()
                activityChanged(isTransferring: monitor.activity.isTransferring)
            }
            .store(in: &cancellables)

        monitor.$activity
            .map(\.isTransferring)
            .removeDuplicates()
            // Delivered on the next turn, not inside `@Published`'s `willSet`.
            // Acting immediately builds the panel's SwiftUI content while
            // `monitor.activity` still holds the previous value, so the panel
            // opens reading "No transfers in progress" and sizes itself to that
            // one line before correcting on the following update.
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isTransferring in
                self?.activityChanged(isTransferring: isTransferring)
            }
            .store(in: &cancellables)

    }

    /// Opens the window on request, which also stops the automation from
    /// closing it behind someone's back.
    func showOnRequest() {
        automation.windowOpenedByPerson()
        cancelPendingClose()
        present()
    }

    private func activityChanged(isTransferring: Bool) {
        self.isTransferring = isTransferring
        switch automation.activityChanged(
            isTransferring: isTransferring,
            hasUnseenFailure: !(monitor?.unseenFailures.isEmpty ?? true),
            isWindowVisible: window?.isVisible ?? false
        ) {
        case .show:
            cancelPendingClose()
            present()
        case .scheduleClose:
            scheduleClose()
        case .cancelClose:
            cancelPendingClose()
        case .none:
            break
        }
    }

    private func present() {
        guard let monitor else { return }
        let window = window ?? makeWindow(for: monitor)
        self.window = window
        applyContentHeight(allowingShrink: true)
        // Ordered in on the next turn of the run loop. Building a hosting view
        // and activating the app from inside the publisher that reported the
        // transfer makes SwiftUI log an AttributeGraph cycle.
        DispatchQueue.main.async {
            // Ordered front, deliberately not made key. A plain
            // `makeKeyAndOrderFront` from a background app puts the panel
            // behind whatever is frontmost, which is the same as not showing
            // it; taking key would paint its controls in their active colours
            // but pulls the keyboard away from the Finder window the copy was
            // started in. Clicking the panel does that, on request.
            window.orderFrontRegardless()
        }
    }

    /// A panel rather than a plain window: it has to stay visible while Finder
    /// is the active app, which `hidesOnDeactivate = false` on a panel gives,
    /// and it must not activate this app when it is clicked.
    private func makeWindow(for monitor: TransferActivityMonitor) -> NSPanel {
        let hosting = NSHostingController(rootView: TransferWindowContent(monitor: monitor))
        // Deliberately empty. `.preferredContentSize` has the hosting
        // controller resize the window from inside its own layout pass, and any
        // `Text` in here that can wrap to a second line then aborts
        // AttributeGraph outright — bisected to exactly that, and unaffected by
        // pinning the text's height. The panel is sized from `contentHeight`
        // instead, which is arithmetic over constants the rows are pinned to.
        hosting.sizingOptions = []
        self.hosting = hosting

        let panel = NSPanel(contentViewController: hosting)
        // Not `.utilityWindow`: that is the thin-titlebar panel with a lone
        // close button, where Finder's copy window is an ordinary titled window
        // with a plain empty title bar above its content. Not resizable either:
        // the width is fixed and the long name wraps within it, and letting the
        // window own its width while SwiftUI owns the content's put the two in
        // a resize loop that AttributeGraph aborts the process over.
        panel.styleMask = [.titled, .closable, .miniaturizable, .nonactivatingPanel]
        panel.title = "Transfers"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        // Ordinary window level, not floating. Floating kept it pinned above
        // everything for the whole copy, so it sat on top of whatever was being
        // read underneath it. It comes to the front once, when the copy starts —
        // that is `orderFrontRegardless` in `present()` — and after that it is
        // an ordinary window that clicking another one covers up.
        panel.isFloatingPanel = false
        panel.level = .normal
        // Panels hide themselves when their app goes inactive, which for this
        // one would mean disappearing the moment Finder comes forward.
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.setContentSize(
            NSSize(
                width: TransferWindowContent.defaultWidth,
                height: TransferWindowContent.contentHeight(for: [], failures: [])
            )
        )
        panel.center()
        // Remembers where it was put, so a panel
        // that opens on its own does not land somewhere new every time.
        panel.setFrameAutosaveName("MacMTPTransfersPanel")
        return panel
    }

    /// Sizes the panel to the rows it is showing.
    ///
    /// Arithmetic rather than a question put to SwiftUI: `sizeThatFits` on the
    /// hosting controller is the same re-entrant query that `.preferredContentSize`
    /// performs internally, and it aborts the process the same way. The numbers
    /// are safe to hardcode only because the rows are pinned to them.
    private func applyContentHeight(allowingShrink: Bool = false) {
        guard let window, let monitor else { return }

        let height = TransferWindowContent.contentHeight(
            for: monitor.rows,
            failures: monitor.unseenFailures,
            minimumNameLines: monitor.isMultiFileRun ? 2 : 1
        )
        let size = window.frameRect(
            forContentRect: NSRect(
                origin: .zero,
                size: NSSize(width: TransferWindowContent.defaultWidth, height: height)
            )
        ).size
        guard abs(size.height - window.frame.height) > 0.5 else {
            cancelPendingShrink()
            return
        }

        // Growing happens at once — a row with nowhere to be drawn is worse
        // than a window a little too tall — but shrinking waits. Copying
        // several files at a time takes rows away and gives them back faster
        // than anyone can read them, and a window that followed each one
        // jumped on the screen the whole time. The delayed pass recomputes,
        // so a shrink only lands once the smaller size has held.
        guard allowingShrink || size.height > window.frame.height else {
            scheduleShrink()
            return
        }
        cancelPendingShrink()

        // Anchored by its top edge: a window's origin is its bottom-left, so
        // growing one without this walks the title bar up the screen.
        var frame = window.frame
        frame.origin.y = frame.maxY - size.height
        frame.size = size
        window.setFrame(frame, display: true)
    }

    private func scheduleShrink() {
        guard pendingShrink == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            pendingShrink = nil
            applyContentHeight(allowingShrink: true)
        }
        pendingShrink = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.shrinkDelay, execute: work)
    }

    private func cancelPendingShrink() {
        pendingShrink?.cancel()
        pendingShrink = nil
    }

    private func scheduleClose() {
        cancelPendingClose()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !isTransferring else { return }
            // Clicking the panel activates this app — `.nonactivatingPanel`
            // does not prevent that, measured. So a copy that someone watched
            // ends with this app active and its main window sitting above the
            // Finder window the copy was started from, revealed the moment the
            // panel closes. Handing activation back puts them where they were.
            //
            // Conditional on the panel being the key window: if they clicked
            // through to the main window meanwhile, they asked to be in this
            // app and deactivating would throw them out of it.
            let shouldRestorePreviousApp = automation.shouldRestorePreviousApp(isWindowFocused: isPanelFocused)
            window?.close()
            automation.windowClosed(whileTransferring: false)
            if shouldRestorePreviousApp {
                NSApp.deactivate()
            }
        }
        pendingClose = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + TransferWindowAutomation.closeDelay,
            execute: work
        )
    }

    private func cancelPendingClose() {
        pendingClose?.cancel()
        pendingClose = nil
    }

    /// Whether this app is only frontmost because the panel was clicked.
    private var isPanelFocused: Bool {
        window?.isKeyWindow == true || isPanelKey
    }

    nonisolated func windowDidBecomeKey(_ notification: Notification) {
        MainActor.assumeIsolated { isPanelKey = true }
    }

    nonisolated func windowDidResignKey(_ notification: Notification) {
        MainActor.assumeIsolated { isPanelKey = false }
    }

    nonisolated func windowWillClose(_ notification: Notification) {
        MainActor.assumeIsolated {
            cancelPendingClose()
            // The same hand-back the timed close performs, for the panel that
            // is closed by hand instead: a panel that auto-opened for a copy
            // put this app in front only because it was clicked, and closing
            // it would otherwise reveal the main window over the Finder window
            // the copy was started from. A panel opened from the main window
            // is the opposite case — someone was already in this app — so
            // `shouldRestorePreviousApp` says no for it.
            let shouldRestorePreviousApp = automation.shouldRestorePreviousApp(isWindowFocused: isPanelFocused)
            automation.windowClosed(whileTransferring: isTransferring)
            isPanelKey = false
            // Closing the panel is how a failure gets acknowledged; without
            // this it would reopen the moment anything else changed.
            monitor?.markFailuresSeen()
            if shouldRestorePreviousApp {
                NSApp.deactivate()
            }
        }
    }
}

/// Only what is transferring right now, laid out like the copy window Finder
/// puts up for the same operation: a document icon on the left, the name in bold,
/// a progress bar under it, and a grey line of detail below that.
///
/// It differs from Finder's in two ways on purpose. The detail line carries the
/// byte counts, rate, and time remaining that Finder's cannot — that is the
/// entire reason this panel exists — and there is no ✕ beside the bar, because
/// cancelling means reaching back into the extension and nothing here can do
/// that yet. Finder's own window is still on screen, and its ✕ still works.
struct TransferWindowContent: View {
    /// Finder's copy window, measured off a screenshot of one: a shade over 400
    /// points wide, with the content inset 16 from each edge.
    static let defaultWidth: CGFloat = 400
    static let horizontalInset: CGFloat = 16
    static let rowSpacing: CGFloat = 16
    static let topInset: CGFloat = 6
    static let bottomInset: CGFloat = 12

    /// The width a file name has to wrap within: the panel less its insets, the
    /// icon, and the gap after it.
    static let nameWidth = defaultWidth - horizontalInset * 2 - PanelTransferRow.iconSize - 12

    /// What the panel is sized to, to the point: every row reports the height it
    /// will actually occupy, which depends on whether its name took one line or
    /// two. Sizing to the tallest case instead is what left an empty band under
    /// the last row whenever a name fitted on one line.
    ///
    /// `minimumNameLines` is what keeps a copy of several files from moving the
    /// window at all: the row is one file at a time, and the next file's name
    /// may wrap where this one's did not, which is a 14-point jump per file.
    /// Reserving both lines for the length of the run costs a band of empty
    /// space under a short name and buys a window that does not move.
    @MainActor
    static func contentHeight(
        for entries: [MTPTransferActivity.Entry],
        failures: [MTPTransferActivity.Entry],
        minimumNameLines: Int = 1
    ) -> CGFloat {
        guard !entries.isEmpty || !failures.isEmpty else {
            return topInset + PanelTransferRow.height(nameLines: 1) + bottomInset
        }
        let rows = entries.reduce(CGFloat.zero) { total, entry in
            total + PanelTransferRow.height(
                nameLines: max(minimumNameLines, nameLineCount(for: entry))
            )
        }
        let failed = failures.reduce(CGFloat.zero) { total, entry in
            total + PanelFailureRow.height(nameLines: nameLineCount(for: entry))
        }
        return topInset
            + rows
            + failed
            + CGFloat(entries.count + failures.count - 1) * rowSpacing
            + bottomInset
    }

    @MainActor
    static func nameLineCount(for entry: MTPTransferActivity.Entry) -> Int {
        TransferNameLines.lines(
            entry.snapshot.itemName,
            width: nameWidth,
            fontSize: PanelTransferRow.bodyFontSize,
            maximum: 2
        ).count
    }

    @ObservedObject var monitor: TransferActivityMonitor

    var body: some View {
        VStack(alignment: .leading, spacing: Self.rowSpacing) {
            // Keyed by position rather than by transfer. In a run of small
            // files the top row is replaced several times a second, and giving
            // each file its own identity has SwiftUI tear the row down and
            // build a new one every time instead of redrawing the one already
            // there — which is the flicker itself, not just its cause.
            ForEach(Array(monitor.rows.enumerated()), id: \.offset) { _, entry in
                PanelTransferRow(
                    entry: entry,
                    bytesPerSecond: monitor.bytesPerSecond(for: entry),
                    timeRemaining: monitor.timeRemaining(for: entry),
                    isMultiFile: monitor.isMultiFileRun,
                    minimumNameLines: monitor.isMultiFileRun ? 2 : 1
                )
            }

            ForEach(monitor.unseenFailures) { entry in
                PanelFailureRow(entry: entry)
            }

            if monitor.rows.isEmpty, monitor.unseenFailures.isEmpty {
                Text("No transfers in progress")
                    .font(.system(size: PanelTransferRow.bodyFontSize))
                    .foregroundStyle(.secondary)
                    .frame(height: PanelTransferRow.height(nameLines: 1), alignment: .top)
            }
        }
        .padding(.horizontal, Self.horizontalInset)
        .padding(.top, Self.topInset)
        .padding(.bottom, Self.bottomInset)
        // Fixed width, content height: the panel takes its size from this, so
        // it is exactly as tall as the rows and the wrapped name inside it.
        .frame(width: Self.defaultWidth, alignment: .leading)
    }
}

/// One file, shaped like a row of Finder's copy window.
struct PanelTransferRow: View {
    /// Finder's copy window, measured against a screenshot showing both windows
    /// at once: the same file name runs at the same width in both, which puts
    /// its body text at 11 points, and its bold line is the same size again
    /// rather than a larger one.
    static let bodyFontSize: CGFloat = 11
    static let titleFontSize: CGFloat = 11
    /// One line of the 11-point system font, rounded up.
    static let lineHeight: CGFloat = 14
    static let barHeight: CGFloat = 6
    static let spacing: CGFloat = 6
    /// Larger than Finder's 32, which looked undersized beside a text column
    /// this tall. Still short of the row's height, so nothing here resizes.
    static let iconSize: CGFloat = 40

    /// The row's height for a name that occupies `nameLines` lines. Exact
    /// rather than an estimate, because every part of the row below is pinned
    /// to these same numbers — which is what lets the panel be sized without
    /// asking SwiftUI anything.
    static func height(nameLines: Int) -> CGFloat {
        let text = lineHeight                                   // the bold line
            + spacing + barHeight
            + spacing + CGFloat(max(1, nameLines)) * lineHeight // the file name
            + spacing + lineHeight                              // size, rate, ETA
        return max(iconSize, text)
    }

    let entry: MTPTransferActivity.Entry
    let bytesPerSecond: Double?
    let timeRemaining: TimeInterval?
    /// Whether this row is standing in for a copy of several files.
    var isMultiFile: Bool = false
    /// The number of lines the name block occupies whatever this file's name
    /// needs, so the row's height does not change as the run moves on.
    var minimumNameLines: Int = 1

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            // Centred against the whole row rather than sitting at its top:
            // the text column is four lines tall — five when the name wraps —
            // and an icon pinned to the top edge reads as if it had slipped
            // upwards. The outer frame is the row's own height, so the icon
            // centres within it without anything having to measure.
            Image(nsImage: TransferFormat.icon(forFileNamed: entry.snapshot.itemName))
                .resizable()
                .frame(width: Self.iconSize, height: Self.iconSize)
                .frame(height: Self.height(nameLines: displayedNameLines))

            VStack(alignment: .leading, spacing: Self.spacing) {
                // "Downloading", not "Copying", and deliberately not Finder's
                // word. Finder's own window says "Preparing to copy" for this
                // whole period, and two windows describing one operation with
                // different progress and the same verb is what confused people.
                //
                // It is also the truer word. What this shows is the object
                // coming off the phone over USB; Finder's copy is the
                // sub-second step afterwards, once the file is local — which is
                // exactly why its sheet says it is still preparing. The same
                // pull happens when a file is opened rather than copied, where
                // "copying" would name something that never happens.
                //
                // Finder's bold line names the destination, which is genuinely
                // unknown here: the extension is asked for an object's contents
                // and Finder picks where the copy lands without telling it. So
                // this names the source, which is the half we do know.
                //
                // An upload has the mirror-image problem and gets the mirror
                // wording. Finder is blinder in that direction, not clearer: it
                // writes the file into the domain in a moment, calls the copy
                // done, and closes its sheet — while the object has not started
                // moving over USB. For a large file this row is the only thing
                // on screen saying the phone has not got it yet.
                Text(entry.progressTitle(multipleFiles: isMultiFile))
                    .font(.system(size: Self.titleFontSize, weight: .semibold))
                    .frame(height: Self.lineHeight, alignment: .leading)
                    .lineLimit(1)
                    .truncationMode(.tail)

                TransferProgressBar(fraction: entry.snapshot.fractionCompleted)

                // Wrapped rather than truncated: a release name is unreadable
                // with its middle replaced by an ellipsis, and it is the one
                // thing here worth reading in full.
                //
                // Broken into lines here rather than by SwiftUI. A `Text` in
                // this panel that is allowed to occupy a second line aborts
                // AttributeGraph as the panel lays out — bisected to exactly
                // that, and unchanged by pinning the text's height or by taking
                // window sizing away from the hosting controller. Two
                // single-line `Text`s do not.
                ForEach(Array(nameLines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.system(size: Self.bodyFontSize))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(height: Self.lineHeight, alignment: .leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Text(detail)
                    .font(.system(size: Self.bodyFontSize).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(height: Self.lineHeight, alignment: .leading)
            }
        }
        .frame(height: Self.height(nameLines: displayedNameLines), alignment: .top)
    }

    private var displayedNameLines: Int {
        max(minimumNameLines, nameLines.count)
    }

    /// At most two lines, so a long name reads in full without the row's height
    /// depending on it.
    var nameLines: [String] {
        TransferNameLines.lines(
            entry.snapshot.itemName,
            width: TransferWindowContent.nameWidth,
            fontSize: Self.bodyFontSize,
            maximum: 2
        )
    }

    private var detail: String {
        var parts: [String] = []
        if entry.snapshot.totalBytes > 0 {
            parts.append(
                "\(TransferFormat.bytes(entry.snapshot.transferredBytes)) of \(TransferFormat.bytes(entry.snapshot.totalBytes))"
            )
        } else {
            parts.append("Starting…")
        }
        if let bytesPerSecond {
            parts.append(TransferFormat.rate(bytesPerSecond))
        }
        if let timeRemaining, let text = TransferFormat.duration(timeRemaining) {
            parts.append("\(text) left")
        }
        return parts.joined(separator: " · ")
    }
}

/// A transfer that failed, kept on screen until the panel is closed.
///
/// Without this the panel is the only place a failure could be reported and it
/// says nothing: the transfer leaves the active list, the panel closes on its
/// usual timer, and the copy simply never produced a file. Finder shows its own
/// error for the copy it was waiting on, but not what the phone said.
struct PanelFailureRow: View {
    static func height(nameLines: Int) -> CGFloat {
        let text = PanelTransferRow.lineHeight
            + PanelTransferRow.spacing + CGFloat(max(1, nameLines)) * PanelTransferRow.lineHeight
            + PanelTransferRow.spacing + PanelTransferRow.lineHeight
        return max(PanelTransferRow.iconSize, text)
    }

    let entry: MTPTransferActivity.Entry

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            // Centred over the row, like the icon in the rows above.
            Image(systemName: "exclamationmark.triangle.fill")
                .resizable()
                .aspectRatio(contentMode: .fit)
                .foregroundStyle(.red)
                .frame(width: PanelTransferRow.iconSize, height: PanelTransferRow.iconSize)
                .frame(height: Self.height(nameLines: nameLines.count))

            VStack(alignment: .leading, spacing: PanelTransferRow.spacing) {
                Text(entry.failureTitle)
                    .font(.system(size: PanelTransferRow.titleFontSize, weight: .semibold))
                    .frame(height: PanelTransferRow.lineHeight, alignment: .leading)
                    .lineLimit(1)
                    .truncationMode(.tail)

                // Split by hand, like the rows above: SwiftUI wrapping aborts
                // AttributeGraph in this panel.
                ForEach(Array(nameLines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.system(size: PanelTransferRow.bodyFontSize))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(height: PanelTransferRow.lineHeight, alignment: .leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Text(entry.snapshot.failureDetail ?? entry.failureFallbackDetail)
                    .font(.system(size: PanelTransferRow.bodyFontSize))
                    .foregroundStyle(.red)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(height: PanelTransferRow.lineHeight, alignment: .leading)
                    .help(entry.snapshot.failureDetail ?? "")
            }
        }
        .frame(height: Self.height(nameLines: nameLines.count), alignment: .top)
    }

    private var nameLines: [String] {
        TransferNameLines.lines(
            entry.snapshot.itemName,
            width: TransferWindowContent.nameWidth,
            fontSize: PanelTransferRow.bodyFontSize,
            maximum: 2
        )
    }
}

/// Breaks a file name into lines that fit a given width.
///
/// This exists because SwiftUI's own wrapping cannot be used in the transfers
/// panel: a `Text` there that may occupy more than one line aborts
/// AttributeGraph while the panel lays out. Measuring with the same font and
/// rendering each line as its own single-line `Text` produces the same result
/// without going near that path.
enum TransferNameLines {
    @MainActor
    static func lines(
        _ name: String,
        width: CGFloat,
        fontSize: CGFloat,
        maximum: Int
    ) -> [String] {
        let font = NSFont.systemFont(ofSize: fontSize)
        func fits(_ text: Substring) -> Bool {
            (String(text) as NSString).size(withAttributes: [.font: font]).width <= width
        }

        var lines: [String] = []
        var rest = Substring(name)
        while !rest.isEmpty, lines.count < maximum {
            if fits(rest) {
                lines.append(String(rest))
                rest = ""
                break
            }
            // The last line keeps the remainder and is truncated when drawn,
            // so the tail of a very long name is never silently dropped.
            guard lines.count < maximum - 1 else { break }

            // Largest prefix that still fits, by bisection.
            var low = rest.startIndex
            var high = rest.endIndex
            while rest.distance(from: low, to: high) > 1 {
                let middle = rest.index(low, offsetBy: rest.distance(from: low, to: high) / 2)
                if fits(rest[rest.startIndex..<middle]) {
                    low = middle
                } else {
                    high = middle
                }
            }
            guard low > rest.startIndex else { break }
            lines.append(String(rest[rest.startIndex..<low]))
            rest = rest[low...]
        }

        if !rest.isEmpty {
            lines.append(String(rest))
        }
        return lines.isEmpty ? [name] : lines
    }
}

enum TransferFormat {
    static func bytes(_ value: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: value), countStyle: .file)
    }

    static func rate(_ bytesPerSecond: Double) -> String {
        bytes(UInt64(max(0, bytesPerSecond))) + "/s"
    }

    /// `nil` past an hour, where an estimate from a phone's USB throughput is
    /// not worth showing as if it were one.
    static func duration(_ seconds: TimeInterval) -> String? {
        guard seconds.isFinite, seconds >= 0, seconds < 3600 else { return nil }
        if seconds < 60 {
            return "\(max(1, Int(seconds.rounded())))s"
        }
        let minutes = Int(seconds) / 60
        let remainder = Int(seconds) % 60
        return remainder == 0 ? "\(minutes)m" : "\(minutes)m \(remainder)s"
    }

    @MainActor
    static func icon(forFileNamed name: String) -> NSImage {
        let type = UTType(filenameExtension: (name as NSString).pathExtension) ?? .data
        return NSWorkspace.shared.icon(for: type)
    }
}

/// Drawn from shapes rather than a `ProgressView`.
///
/// The stock control is `NSProgressIndicator` behind a representable, and in the
/// live panel it intermittently painted nothing at all: with a copy running, the
/// row showed its name and its byte counts with an empty gap where the bar
/// belonged, then drew normally on the next file. That could not be reproduced
/// offscreen, which is the point — two capsules cannot fail to draw, they have
/// no view lifecycle to get wrong, and the geometry stops depending on how
/// AppKit feels about a window that is resizing and not key.
struct TransferProgressBar: View {
    /// `nil` before the size is known, which draws the empty track that goes
    /// with the row's "Starting…".
    let fraction: Double?

    /// Finder's copy window bar, near enough.
    private let height: CGFloat = 6

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.15))
                if let fraction {
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(width: proxy.size.width * min(1, max(0, fraction)))
                }
            }
        }
        .frame(height: height)
        .accessibilityElement()
        .accessibilityValue(
            fraction.map { "\(Int($0 * 100)) percent" } ?? "Starting"
        )
    }
}

extension MTPTransferActivity.Entry {
    /// The bold line naming what is happening, in whichever direction it is
    /// happening. The device is the end of the transfer that is known: which
    /// local file Finder is reading from, or writing to, is never passed to the
    /// extension.
    /// Named "several files" rather than counted. A count is the obvious thing
    /// to want here and cannot be had honestly: Finder never tells the
    /// extension how many files a copy contains, so a denominator could only be
    /// what has been seen so far — it would climb as the copy went on, and "1
    /// of 2" turning into "4 of 6" reads as a bug rather than as progress.
    func progressTitle(multipleFiles: Bool) -> String {
        switch (snapshot.direction, multipleFiles) {
        case (.download, false): "Downloading from “\(deviceName)”"
        case (.download, true): "Downloading several files from “\(deviceName)”"
        case (.upload, false): "Uploading to “\(deviceName)”"
        case (.upload, true): "Uploading several files to “\(deviceName)”"
        }
    }

    var failureTitle: String {
        switch snapshot.direction {
        case .download: "Couldn’t download from “\(deviceName)”"
        case .upload: "Couldn’t upload to “\(deviceName)”"
        }
    }

    /// Used only when the phone gave no reason of its own.
    var failureFallbackDetail: String {
        switch snapshot.direction {
        case .download: "The download did not finish."
        case .upload: "The upload did not finish."
        }
    }
}
