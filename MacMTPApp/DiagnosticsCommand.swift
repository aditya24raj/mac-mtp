import Foundation

/// The Terminal command handed to someone who is reporting a bug.
///
/// There is no in-app export, and under the App Sandbox there cannot easily be
/// one: `OSLogStore.local()` is privilege-gated, and a `log show` spawned from
/// the app inherits the sandbox and is denied `/var/db/diagnostics`. None of
/// that binds the *user*, who can run `log` in their own Terminal with no
/// privileges at all — so the app's job is to hand over the right predicate
/// rather than to read the log store itself.
///
/// Output is redirected to a file instead of printed, because the alternative
/// is asking someone to select and copy a screenful of Terminal text, and what
/// comes back is the last twenty lines of it.
enum DiagnosticsCommand {
    /// Both processes log under this prefix — `AppLog.subsystem` and
    /// `ProviderLog.subsystem`. One predicate reaches both; see the note in
    /// `AppLog` for why they are nonetheless separate subsystems.
    ///
    /// `DiagnosticsCommandTests` holds this against both, so that renaming a
    /// subsystem cannot quietly leave this command matching nothing.
    static let subsystemPrefix = "dev.mac-mtp."

    /// Where the log is written. The Desktop, so that it is somewhere the
    /// reporter can find and drag into a mail message.
    static let outputPath = "~/Desktop/mac-mtp-diagnostics.txt"

    /// How far back to look. The system log store is a size-capped ring shared
    /// with every other process on the Mac, so a longer window does not
    /// guarantee more history — it only avoids clipping a reproduction that
    /// took a few tries.
    static let window = "2h"

    /// Where a report goes. Same address as the EULA's contact clause, so a
    /// reporter who reads either one lands in the same inbox.
    static let supportEmail = "adityaraj.macmtp@gmail.com"

    static var shellCommand: String {
        """
        /usr/bin/log show --style compact --info --last \(window) \
        --predicate 'subsystem BEGINSWITH "\(subsystemPrefix)"' > \(outputPath)
        """
    }
}
