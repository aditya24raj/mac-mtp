import XCTest

final class USBMountSessionsTests: XCTestCase {
    private let phone = "mtp-0123456789abcdef"
    private let otherPhone = "mtp-0123456789abcdee"
    private let suiteName = "USBMountSessionsTests-\(UUID().uuidString)"
    private lazy var defaults = UserDefaults(suiteName: suiteName)!

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    func testARelaunchedAppRecognizesAVolumeFromAnEarlierConnection() {
        var mounting = USBMountSessions(defaults: defaults)
        mounting.record(100, for: phone)

        let relaunched = USBMountSessions(defaults: defaults)
        XCTAssertFalse(relaunched.isLeftover(phone, currentSession: 100))
        XCTAssertTrue(relaunched.isLeftover(phone, currentSession: 200))
    }

    func testAnUnknownSessionNeverCondemnsAVolume() {
        var sessions = USBMountSessions(defaults: defaults)
        XCTAssertFalse(sessions.isLeftover(phone, currentSession: 200))

        sessions.record(100, for: phone)
        XCTAssertFalse(sessions.isLeftover(phone, currentSession: nil))
        XCTAssertFalse(sessions.isLeftover(otherPhone, currentSession: 200))
    }

    func testForgettingAVolumeIsPersistedAndLeavesOtherPhonesAlone() {
        var sessions = USBMountSessions(defaults: defaults)
        sessions.record(100, for: phone)
        sessions.record(101, for: otherPhone)
        sessions.record(nil, for: phone)

        let relaunched = USBMountSessions(defaults: defaults)
        XCTAssertFalse(relaunched.isLeftover(phone, currentSession: 200))
        XCTAssertTrue(relaunched.isLeftover(otherPhone, currentSession: 200))
    }
}
