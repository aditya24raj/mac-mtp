import XCTest

/// The command the app hands a bug reporter names a subsystem prefix as a
/// literal string. Nothing at build time ties that literal to the subsystem
/// the app actually logs under, so a rename can leave the command
/// syntactically fine and matching nothing — which is how the README came to
/// document a subsystem or category that no logger ever used.
final class DiagnosticsCommandTests: XCTestCase {
    func testTheCopiedPredicateMatchesTheApp() {
        XCTAssertTrue(
            AppLog.subsystem.hasPrefix(DiagnosticsCommand.subsystemPrefix),
            "The app logs under \(AppLog.subsystem), which the diagnostics command would not collect."
        )
    }

    func testTheCommandWritesToAFileRatherThanTheTerminal() {
        XCTAssertTrue(DiagnosticsCommand.shellCommand.contains("> \(DiagnosticsCommand.outputPath)"))
    }

    /// A newline would break the command into two when pasted, and the second
    /// half would run as its own shell line.
    func testTheCommandIsASingleLine() {
        XCTAssertFalse(DiagnosticsCommand.shellCommand.contains("\n"))
    }
}
