import AppKit
import Combine
import SwiftUI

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
    private var pendingShow: DispatchWorkItem?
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

        // Keyed on the name: one file finishing as another starts leaves a row
        // present while its height changes, because the new name may wrap where
        // the old one did not. Paired with the run's plurality, which decides
        // whether the name block is held open at two lines.
        monitor.$row
            .map { $0?.snapshot.itemName ?? "" }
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
        cancelPendingShow()
        present()
    }

    private func activityChanged(isTransferring: Bool) {
        self.isTransferring = isTransferring
        // Everything finished before the panel was due to open, so it never
        // opens: this is the whole point of the delay, and the transfer it was
        // scheduled for is already over. Told to the automation as well, which
        // would otherwise go on believing it owns a window that never appeared.
        if !isTransferring, pendingShow != nil {
            cancelPendingShow()
            automation.showCancelled()
        }
        switch automation.activityChanged(
            isTransferring: isTransferring,
            hasUnseenFailure: !(monitor?.unseenFailures.isEmpty ?? true),
            isWindowVisible: window?.isVisible ?? false
        ) {
        case .show:
            cancelPendingClose()
            cancelPendingShow()
            present()
        case .scheduleShow:
            cancelPendingClose()
            scheduleShow()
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
                height: TransferWindowContent.contentHeight(for: nil, failures: [])
            )
        )
        panel.center()
        // Remembers where it was put, so a panel
        // that opens on its own does not land somewhere new every time.
        panel.setFrameAutosaveName("MacMTPTransfersPanel")
        return panel
    }

    /// Sizes the panel to the row and failures it is showing.
    ///
    /// Arithmetic rather than a question put to SwiftUI: `sizeThatFits` on the
    /// hosting controller is the same re-entrant query that `.preferredContentSize`
    /// performs internally, and it aborts the process the same way. The numbers
    /// are safe to hardcode only because the rows are pinned to them.
    private func applyContentHeight(allowingShrink: Bool = false) {
        guard let window, let monitor else { return }

        let height = TransferWindowContent.contentHeight(
            for: monitor.row,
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
        // several files at a time replaces the row faster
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

    /// Opens the panel only if the transfer that asked for it is still running
    /// when `openDelay` is up. See that constant for what is being kept off the
    /// screen.
    private func scheduleShow() {
        guard pendingShow == nil, window?.isVisible != true else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            pendingShow = nil
            guard isTransferring else { return }
            present()
        }
        pendingShow = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + TransferWindowAutomation.openDelay,
            execute: work
        )
    }

    private func cancelPendingShow() {
        pendingShow?.cancel()
        pendingShow = nil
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
            // A panel dismissed by hand must not be reopened a moment later by
            // an open that was already in flight when it was closed.
            cancelPendingShow()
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
