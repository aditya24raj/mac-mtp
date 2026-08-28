import Foundation

/// Decides when the transfers window opens and closes by itself.
///
/// The rules exist to stay out of the way. A window that reopens every time
/// someone dismisses it is worse than no window, and one that stays behind after
/// the copy is done is clutter — Finder's own sheet disappears, and this is
/// standing in for it.
struct TransferWindowAutomation: Equatable {
    enum Command: Equatable {
        case none
        /// Bring the window up now, without waiting out `openDelay`. Only for
        /// something the panel has to say rather than progress it is showing.
        case show
        /// A transfer started. Bring the window up if it is still running once
        /// `openDelay` has passed.
        case scheduleShow
        /// Everything finished. Close after a pause long enough to read the
        /// result.
        case scheduleClose
        /// A new transfer started while a close was pending.
        case cancelClose
    }

    /// Effectively "as soon as the copy is done". Not zero, because a copy of
    /// several files is a run of separate fetches with gaps between them: the
    /// panel would close and reopen once per file. This is long enough to ride
    /// over that gap and short enough to read as immediate.
    static let closeDelay: TimeInterval = 0.75

    /// How long a transfer has to keep running before the panel opens for it.
    ///
    /// `fetchContents` is not only called for copies someone asked for. macOS
    /// materializes a file whenever anything reads it, and a sandboxed app
    /// re-resolving a security-scoped bookmark to a file on the phone does
    /// exactly that on every reconnect — measured as `ScopedBookmarkAgent`
    /// reading a 6.5 KB file that was served in 33 ms, with the panel appearing
    /// over whatever was in front and nobody having asked for anything. Those
    /// fetches are over before this elapses. A copy someone started is not:
    /// even a small file on a busy phone spends longer than this waiting for
    /// the first byte, which is the case the panel exists for.
    ///
    /// Deliberately not a size threshold. Size is known before the transfer
    /// starts and would be the cheaper test, but it answers the wrong
    /// question — a small file can take seconds, and this panel is about the
    /// wait, not the bytes.
    static let openDelay: TimeInterval = 1.0

    private(set) var isAutoOpened = false
    /// Set when the window is closed with a transfer still running, and cleared
    /// once everything is idle: dismissing it means "not for this copy", not
    /// "never again".
    private(set) var isDismissedForThisRun = false

    mutating func activityChanged(
        isTransferring: Bool,
        hasUnseenFailure: Bool = false,
        isWindowVisible: Bool
    ) -> Command {
        guard isTransferring else {
            isDismissedForThisRun = false

            // A failure stays on screen until it is closed by hand. Closing
            // over the top of it would be the one case where this panel had
            // something to say and took it away unread — and it comes up for a
            // failure even if the panel was dismissed earlier in the copy,
            // which is the only thing allowed to override that dismissal.
            if hasUnseenFailure {
                return isWindowVisible ? .cancelClose : .show
            }

            guard isAutoOpened, isWindowVisible else { return .none }
            return .scheduleClose
        }

        if isWindowVisible {
            return .cancelClose
        }

        guard !isDismissedForThisRun else { return .none }
        isAutoOpened = true
        return .scheduleShow
    }

    /// Whether closing the window now should hand the front app back to
    /// whatever was there before.
    ///
    /// Only for a window this automation opened: it came up over Finder during
    /// a copy, and this app is in front solely because the panel was clicked.
    /// A window opened from the main window means someone was already here, and
    /// throwing them out of the app on close would lose them their place.
    func shouldRestorePreviousApp(isWindowFocused: Bool) -> Bool {
        isWindowFocused && isAutoOpened
    }

    mutating func windowClosed(whileTransferring: Bool) {
        isAutoOpened = false
        isDismissedForThisRun = whileTransferring
    }

    /// A scheduled open that never happened, because everything finished
    /// inside `openDelay`. The window was never the automation’s, so it must
    /// not be counted as one it opened.
    mutating func showCancelled() {
        isAutoOpened = false
    }

    /// Opening the window by hand takes it out of the automation's hands: it
    /// then stays until it is closed by hand too.
    mutating func windowOpenedByPerson() {
        isAutoOpened = false
        isDismissedForThisRun = false
    }
}
