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
        /// Bring the window up; the transfer that follows did not ask for it
        /// to stay.
        case show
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
        return .show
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

    /// Opening the window by hand takes it out of the automation's hands: it
    /// then stays until it is closed by hand too.
    mutating func windowOpenedByPerson() {
        isAutoOpened = false
        isDismissedForThisRun = false
    }
}
