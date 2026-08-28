import Foundation
import XCTest

final class TransferWindowAutomationTests: XCTestCase {
    func testWindowOpensWhenADownloadStartsAndClosesWhenEverythingFinishes() {
        var automation = TransferWindowAutomation()

        // Scheduled rather than immediate: a fetch macOS started by itself is
        // over before the delay elapses, and never puts the panel on screen.
        XCTAssertEqual(
            automation.activityChanged(isTransferring: true, isWindowVisible: false),
            .scheduleShow
        )
        XCTAssertEqual(
            automation.activityChanged(isTransferring: false, isWindowVisible: true),
            .scheduleClose
        )
    }

    func testANewDownloadCancelsAPendingClose() {
        var automation = TransferWindowAutomation()

        _ = automation.activityChanged(isTransferring: true, isWindowVisible: false)
        _ = automation.activityChanged(isTransferring: false, isWindowVisible: true)

        // Copying a folder is a run of separate fetches. Closing between two of
        // them, then reopening, would flash the window on every file.
        XCTAssertEqual(
            automation.activityChanged(isTransferring: true, isWindowVisible: true),
            .cancelClose
        )
    }

    func testDismissingTheWindowKeepsItShutForTheRestOfTheCopy() {
        var automation = TransferWindowAutomation()
        _ = automation.activityChanged(isTransferring: true, isWindowVisible: false)

        automation.windowClosed(whileTransferring: true)

        // The next file in the same copy must not bring it back: a window that
        // reopens after being dismissed is worse than no window.
        XCTAssertEqual(
            automation.activityChanged(isTransferring: true, isWindowVisible: false),
            .none
        )
    }

    func testDismissalIsForgottenOnceTheCopyIsOver() {
        var automation = TransferWindowAutomation()
        _ = automation.activityChanged(isTransferring: true, isWindowVisible: false)
        automation.windowClosed(whileTransferring: true)

        _ = automation.activityChanged(isTransferring: false, isWindowVisible: false)

        XCTAssertEqual(
            automation.activityChanged(isTransferring: true, isWindowVisible: false),
            .scheduleShow
        )
    }

    func testAWindowOpenedByHandIsNotClosedByTheAutomation() {
        var automation = TransferWindowAutomation()
        automation.windowOpenedByPerson()

        _ = automation.activityChanged(isTransferring: true, isWindowVisible: true)

        XCTAssertEqual(
            automation.activityChanged(isTransferring: false, isWindowVisible: true),
            .none
        )
    }

    func testAFailureHoldsTheWindowOpenInsteadOfClosingIt() {
        var automation = TransferWindowAutomation()
        _ = automation.activityChanged(isTransferring: true, isWindowVisible: false)

        // The download failed, so nothing is transferring any more — but the
        // panel is the only place that says so.
        XCTAssertEqual(
            automation.activityChanged(
                isTransferring: false,
                hasUnseenFailure: true,
                isWindowVisible: true
            ),
            .cancelClose
        )
    }

    func testAFailureBringsTheWindowBackEvenAfterItWasDismissed() {
        var automation = TransferWindowAutomation()
        _ = automation.activityChanged(isTransferring: true, isWindowVisible: false)
        automation.windowClosed(whileTransferring: true)

        // Dismissing the panel says "not interested in the progress". It does
        // not say "do not tell me it failed".
        XCTAssertEqual(
            automation.activityChanged(
                isTransferring: false,
                hasUnseenFailure: true,
                isWindowVisible: false
            ),
            .show
        )
    }

    func testTheWindowIsNotStuckOpenOnceTheFailureIsGone() {
        var automation = TransferWindowAutomation()
        _ = automation.activityChanged(isTransferring: true, isWindowVisible: false)
        _ = automation.activityChanged(
            isTransferring: false,
            hasUnseenFailure: true,
            isWindowVisible: true
        )

        // A failure is held on screen by being in the reports, and the reports
        // drop it after five minutes. Once it is gone the panel goes back to
        // closing itself, rather than sitting there for the rest of the session.
        // (Closing it by hand is the ordinary way out, and marks it seen.)
        XCTAssertEqual(
            automation.activityChanged(
                isTransferring: false,
                hasUnseenFailure: false,
                isWindowVisible: true
            ),
            .scheduleClose
        )
    }

    func testClosingAnIdleWindowIsNotTreatedAsDismissingACopy() {
        var automation = TransferWindowAutomation()
        _ = automation.activityChanged(isTransferring: true, isWindowVisible: false)
        _ = automation.activityChanged(isTransferring: false, isWindowVisible: true)

        automation.windowClosed(whileTransferring: false)

        XCTAssertEqual(
            automation.activityChanged(isTransferring: true, isWindowVisible: false),
            .scheduleShow
        )
    }

    func testAnOpenThatNeverHappenedLeavesNoPanelToClose() {
        var automation = TransferWindowAutomation()
        _ = automation.activityChanged(isTransferring: true, isWindowVisible: false)

        // The transfer finished inside the open delay, so the panel never
        // appeared. Nothing to close, and nothing to hand the front app back
        // from — this app was never brought forward.
        automation.showCancelled()

        XCTAssertEqual(
            automation.activityChanged(isTransferring: false, isWindowVisible: false),
            .none
        )
        XCTAssertFalse(automation.shouldRestorePreviousApp(isWindowFocused: true))
    }

    func testAFailureInsideTheOpenDelayStillBringsThePanelUp() {
        var automation = TransferWindowAutomation()
        _ = automation.activityChanged(isTransferring: true, isWindowVisible: false)
        automation.showCancelled()

        // A transfer short enough to be silent is not short enough to swallow
        // its failure: the panel is the only place that reports one.
        XCTAssertEqual(
            automation.activityChanged(
                isTransferring: false,
                hasUnseenFailure: true,
                isWindowVisible: false
            ),
            .show
        )
    }

    func testClosingAPanelThatOpenedItselfHandsTheFrontAppBack() {
        var automation = TransferWindowAutomation()
        _ = automation.activityChanged(isTransferring: true, isWindowVisible: false)

        // The panel came up over Finder and this app is only in front because
        // the panel was clicked. Closing it by hand must leave the Finder
        // window the copy was started from in front, not the main window.
        XCTAssertTrue(automation.shouldRestorePreviousApp(isWindowFocused: true))
    }

    func testClosingAPanelOpenedFromTheMainWindowStaysInTheApp() {
        var automation = TransferWindowAutomation()
        automation.windowOpenedByPerson()

        XCTAssertFalse(automation.shouldRestorePreviousApp(isWindowFocused: true))
    }

    func testAPanelOpenedFromTheMainWindowStaysInTheAppEvenAfterACopy() {
        var automation = TransferWindowAutomation()
        automation.windowOpenedByPerson()
        _ = automation.activityChanged(isTransferring: true, isWindowVisible: true)
        _ = automation.activityChanged(isTransferring: false, isWindowVisible: true)

        // A copy running through a hand-opened panel does not make it the
        // automation's: someone is in this app and should stay there.
        XCTAssertFalse(automation.shouldRestorePreviousApp(isWindowFocused: true))
    }

    func testAnUnfocusedPanelLeavesTheFrontAppAlone() {
        var automation = TransferWindowAutomation()
        _ = automation.activityChanged(isTransferring: true, isWindowVisible: false)

        // Never clicked, so this app was never brought forward by it — and
        // deactivating would throw someone out of whatever they had moved on to.
        XCTAssertFalse(automation.shouldRestorePreviousApp(isWindowFocused: false))
    }
}
