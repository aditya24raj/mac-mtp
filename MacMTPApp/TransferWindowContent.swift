import AppKit
import SwiftUI

// What the transfers panel draws. Split from TransferWindow.swift, which
// owns when the panel appears and how big it is; this owns what is in it.
// The two meet at `contentHeight`, which is arithmetic over the constants
// the rows below are pinned to — see the note on sizing in TransferWindow.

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
        for entry: MTPTransferActivity.Entry?,
        failures: [MTPTransferActivity.Entry],
        minimumNameLines: Int = 1
    ) -> CGFloat {
        guard entry != nil || !failures.isEmpty else {
            return topInset + PanelTransferRow.height(nameLines: 1) + bottomInset
        }
        let row = entry.map { entry in
            PanelTransferRow.height(
                nameLines: max(minimumNameLines, nameLineCount(for: entry))
            )
        } ?? 0
        let failed = failures.reduce(CGFloat.zero) { total, entry in
            total + PanelFailureRow.height(nameLines: nameLineCount(for: entry))
        }
        let rowCount = (entry == nil ? 0 : 1) + failures.count
        return topInset
            + row
            + failed
            + CGFloat(rowCount - 1) * rowSpacing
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
            // An ordinary conditional keeps the row in place as a run advances
            // through small files instead of assigning each transfer a new
            // collection identity.
            if let entry = monitor.row {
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

            if monitor.row == nil, monitor.unseenFailures.isEmpty {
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
