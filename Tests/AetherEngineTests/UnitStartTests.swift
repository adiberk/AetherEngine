import XCTest
import AudioToolbox
@testable import AetherEngine

/// How the output unit starts (`UnitOutput.start(_:timedBy:wait:clockStarts:)`): started, stopped about
/// 60 ms in, timed by the route's output device, its clock started, started again; a clock device the
/// unit refuses changes nothing else. Upstream issue 1302's order, heard locking a Samsung HW-Q990F.
final class UnitStartTests: XCTestCase {
    private final class Unit: StartingUnit {
        let log = StepLog()
        var startAnswer: OSStatus = noErr
        var clockAnswer: OSStatus = noErr
        func start() -> OSStatus { log.add("start"); return startAnswer }
        func stop() -> OSStatus { log.add("stop"); return noErr }
        func timeBy(device uid: CFString) -> OSStatus { log.add("clock device \(uid)"); return clockAnswer }
    }

    private func start(_ unit: Unit, device: String?) -> OSStatus {
        UnitOutput.start(unit, timedBy: device.map { $0 as CFString }, wait: { unit.log.add("wait \($0)") },
                         clockStarts: { unit.log.add("clock starts") })
    }

    func testTheUnitStartsStopsAbout60msInIsTimedByTheRoutesOutputAndStartsAgain() {
        let unit = Unit()
        XCTAssertEqual(start(unit, device: "HDMI-1"), noErr)
        XCTAssertEqual(unit.log.steps, ["start", "wait 0.06", "stop", "clock device HDMI-1", "clock starts", "start"])
        XCTAssertEqual(UnitOutput.clockDeviceProperty, 2024)
    }

    /// The property is undocumented: a unit that refuses it (a later tvOS may) still plays.
    func testARefusedClockDeviceChangesNothingElse() {
        let unit = Unit()
        unit.clockAnswer = -1
        XCTAssertEqual(start(unit, device: "HDMI-1"), noErr)
        XCTAssertEqual(unit.log.steps, ["start", "wait 0.06", "stop", "clock device HDMI-1", "clock starts", "start"])
    }

    func testWithNoOutputInTheRouteNoClockDeviceIsSet() {
        let unit = Unit()
        XCTAssertEqual(start(unit, device: nil), noErr)
        XCTAssertEqual(unit.log.steps, ["start", "wait 0.06", "stop", "clock starts", "start"])
    }

    func testAUnitThatWillNotStartIsNeitherStoppedNorStartedAgain() {
        let unit = Unit()
        unit.startAnswer = -50
        XCTAssertEqual(start(unit, device: "HDMI-1"), -50)
        XCTAssertEqual(unit.log.steps, ["start"])
    }
}
