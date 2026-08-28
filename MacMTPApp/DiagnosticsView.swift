import SwiftUI

/// The panel a bug reporter is sent to.
///
/// A window rather than a section of the main window: this is used once, if
/// ever, and the main window's job is answering "is my phone mounted?". It is
/// still a surface rather than a bare menu action because the reporter has to
/// read what the file contains, and where to send it, *before* they mail it —
/// a menu item that silently copied the command would skip both.
struct DiagnosticsView: View {
    /// Cleared on a timer after a copy, so the button can confirm it did
    /// something. The clipboard gives no feedback of its own.
    @State private var didCopyCommand = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Diagnostics")
                .font(.title2.bold())

            Text("Unplug and reconnect the device, do the thing that went wrong, then paste this into Terminal. It writes the last \(DiagnosticsCommand.window) of logs to \(DiagnosticsCommand.outputPath) — email that file to \(DiagnosticsCommand.supportEmail).")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)

            Text(DiagnosticsCommand.shellCommand)
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))

            HStack {
                Button(didCopyCommand ? "Copied" : "Copy Terminal Command") {
                    copyCommand()
                }
                .disabled(didCopyCommand)

                Spacer()

                Text("The file lists file and folder names from the device.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(20)
        .frame(width: 520)
        .frame(minHeight: 220)
    }

    private func copyCommand() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(DiagnosticsCommand.shellCommand, forType: .string)

        didCopyCommand = true
        Task {
            try? await Task.sleep(for: .seconds(2))
            didCopyCommand = false
        }
    }
}
