import XCTest
@testable import AetherEngine

/// The carrier in the session (`CarrierHold`): asked, read back, remembered and put back; a refusal
/// left for its caller to give back once nothing plays on it.
final class CarrierHoldTests: XCTestCase {
    func testTheCarrierIsRefusedWhenEverythingGoesOutAsDolbyMAT() {
        XCTAssertEqual(CarrierHold.verdict(grantedRate: 192_000, outputChannels: 2, ioBufferDuration: 0.0053), .held)
        XCTAssertEqual(CarrierHold.verdict(grantedRate: 48_000, outputChannels: 32, ioBufferDuration: 0.0200), .refused(.outputWrapsInDolbyMAT))
        XCTAssertEqual(CarrierHold.verdict(grantedRate: 96_000, outputChannels: 2, ioBufferDuration: 0.0107),
                       .refused(.outputRefused(sampleRate: 96_000, channels: 2)))
    }

    func testTheCarrierIsHeldUntilItIsGivenBackAndAskingAgainChangesNothing() {
        let session = FakeCarrierSession()
        let carrier = CarrierHold(session: session)
        XCTAssertEqual(carrier.hold(), .held)
        XCTAssertTrue(carrier.isHeld)
        XCTAssertEqual(session.sampleRate, 192_000)
        XCTAssertEqual(session.outputNumberOfChannels, 2)
        XCTAssertFalse(session.supportsMultichannelContent)
        // A second title, a seek or a restart asks again: the same rate, still held.
        XCTAssertEqual(carrier.hold(), .held)
        XCTAssertEqual(session.sampleRate, 192_000)
        XCTAssertTrue(carrier.isHeld)
        carrier.giveBack()
        XCTAssertFalse(carrier.isHeld)
        XCTAssertEqual(session.preferredSampleRate, 48_000, "the rate from before the first hold")
        XCTAssertEqual(session.preferredOutputNumberOfChannels, 6)
        XCTAssertTrue(session.supportsMultichannelContent)
        let steps = session.log.steps.count
        carrier.giveBack()
        XCTAssertEqual(session.log.steps.count, steps, "nothing to give back twice")
    }

    /// A session found with no channel preference is left with none: our two channels never outlive the
    /// stream (left as a preference of two, the app read it as a stereo ask and asked for the output's all).
    func testGivingBackLeavesNoChannelPreferenceWhereThereWasNone() {
        let session = FakeCarrierSession()
        session.preferredOutputNumberOfChannels = 0
        let carrier = CarrierHold(session: session)
        XCTAssertEqual(carrier.hold(), .held)
        XCTAssertEqual(session.preferredOutputNumberOfChannels, 2)
        carrier.giveBack()
        XCTAssertEqual(session.preferredOutputNumberOfChannels, 0, "our two channels left as the session's preference")
    }

    /// Refused, nothing is put back by the hold itself: whatever plays on the carrier is stopped by its
    /// caller first; giving it back then leaves nothing changed.
    func testARefusedCarrierIsGivenBackByItsCallerAndLeavesNothingChanged() {
        let session = FakeCarrierSession()
        session.wrapsInMAT = true
        let carrier = CarrierHold(session: session)
        XCTAssertEqual(carrier.hold(), .refused(.outputWrapsInDolbyMAT))
        XCTAssertTrue(carrier.isHeld, "still the caller's to give back")
        carrier.giveBack()
        XCTAssertFalse(carrier.isHeld)
        XCTAssertEqual(session.preferredSampleRate, 48_000)
        XCTAssertTrue(session.supportsMultichannelContent)
        XCTAssertEqual(CarrierHold(session: nil).hold(), .refused(.noAudioSession))
    }

    /// Off HDMI the stream's carrier is refused before the session is touched.
    func testOffHDMITheStreamsCarrierIsNeverAsked() {
        let session = FakeCarrierSession()
        session.leavesByHDMI = false
        let carrier = CarrierHold(session: session)
        XCTAssertEqual(carrier.hold(), .refused(.notHDMI))
        XCTAssertEqual(session.asks, 0)
        XCTAssertFalse(carrier.isHeld)
    }
}
