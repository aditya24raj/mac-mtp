import XCTest

/// The command the app hands a bug reporter names a subsystem prefix as a
/// literal string. Nothing at build time ties that literal to the subsystems
/// the two processes actually log under, so a rename can leave the command
/// syntactically fine and matching nothing — which is how the README came to
/// document a `FileProviderDomain` category that no logger ever used.
final class DiagnosticsCommandTests: XCTestCase {
    func testTheCopiedPredicateMatchesBothProcesses() {
        XCTAssertTrue(
            AppLog.subsystem.hasPrefix(DiagnosticsCommand.subsystemPrefix),
            "The app logs under \(AppLog.subsystem), which the diagnostics command would not collect."
        )
        XCTAssertTrue(
            ProviderLog.subsystem.hasPrefix(DiagnosticsCommand.subsystemPrefix),
            "The extension logs under \(ProviderLog.subsystem), which the diagnostics command would not collect."
        )
    }

    /// The prefix has to stay a prefix of two *different* subsystems. If the
    /// two processes ever collapse onto one name, the separation `AppLog`
    /// documents is gone and streaming one pulls in the other.
    func testTheTwoProcessesStayOnSeparateSubsystems() {
        XCTAssertNotEqual(AppLog.subsystem, ProviderLog.subsystem)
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
