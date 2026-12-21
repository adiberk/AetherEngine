import XCTest
@testable import AetherEngine

/// The receiver's reset (`ReceiverReset`) as it was heard to clear a stuck output, step for step:
/// multichannel off and the session active, two channels asked and then none whatever the session
/// reads, the silent Atmos for its time, then the carrier's rate, then the
/// settle; every write to the session through the carrier, so a release puts back what was there.
final class ReceiverResetTests: XCTestCase {
    /// The clip's start and stop, written beside the session's steps.
    private final class Clip: SilentAtmosPlaying {
        let log: StepLog
        init(_ log: StepLog) { self.log = log }
        func start() { log.add("atmos start") }
        func stop() { log.add("atmos stop") }
    }

    private func reset(_ session: FakeCarrierSession, carrier: CarrierHold? = nil) -> ReceiverReset {
        let log = session.log
        return ReceiverReset(carrier: carrier ?? CarrierHold(session: session), clip: Clip(log),
                             wait: { log.add("wait \($0)") })
    }

    /// After another app's six channels: the upstream order, with two asked and cleared again before
    /// the Atmos, and the rate asked only after it, alone, before the settle.
    func testTheResetRunsUpstreamsStepsInTheHeardOrder() async {
        let session = FakeCarrierSession()
        await reset(session).run(for: .twoChannel)
        XCTAssertEqual(session.log.steps, [
            "active multichannel false",
            "channels 2",
            "channels 0",
            "atmos start",
            "wait 4.0",
            "atmos stop",
            "carrier 192000 - false",
            "wait 2.0",
        ])
    }

    /// A session that reads two channels is asked for two and then none all the same: the count reads
    /// back late (two read 110 ms after the app had the output's all, 32, and the bar stayed in static).
    func testASessionReadingTwoIsStillAskedTwoThenNone() async {
        let session = FakeCarrierSession()
        session.outputNumberOfChannels = 2
        session.preferredOutputNumberOfChannels = 0
        await reset(session).run(for: .twoChannel)
        XCTAssertEqual(session.log.steps, ["active multichannel false", "channels 2", "channels 0", "atmos start", "wait 4.0",
                                           "atmos stop", "carrier 192000 - false", "wait 2.0"])
    }

    /// What the session had before the reset's first write is what a release puts back.
    func testAReleaseAfterTheResetPutsBackWhatWasThereBefore() async {
        let session = FakeCarrierSession()
        let carrier = CarrierHold(session: session)
        await reset(session, carrier: carrier).run(for: .twoChannel)
        XCTAssertEqual(carrier.hold(.twoChannel), .held)
        carrier.giveBack()
        XCTAssertEqual(session.preferredSampleRate, 48_000)
        XCTAssertEqual(session.preferredOutputNumberOfChannels, 6)
        XCTAssertTrue(session.supportsMultichannelContent)
    }

    /// Eight channels: upstream's eight-channel preparation, in the default mode, multichannel on, eight asked and cleared
    /// whatever the session reads, no silent Atmos, then the rate and the settle.
    func testTheEightChannelResetAsksEightAndClearsItWithNoAtmos() async {
        let session = FakeCarrierSession()
        await reset(session).run(for: .eightChannel)
        XCTAssertEqual(session.log.steps, [
            "mode AVAudioSessionModeDefault",
            "active multichannel true",
            "channels 0",
            "channels 8",
            "channels 0",
            "carrier 192000 - false",
            "wait 2.0",
        ])
    }

    /// A route that offers fewer than eight is never asked for eight, even by the reset.
    func testTheEightChannelResetNeverAsksPastWhatTheRouteOffers() async {
        let session = FakeCarrierSession()
        session.maximumOutputNumberOfChannels = 6
        await reset(session).run(for: .eightChannel)
        XCTAssertFalse(session.log.steps.contains("channels 8"))
    }

    /// The two-channel shape asks what `one-stream` asked, every step of the reset and the hold, on a
    /// session that is idle (no channels read, no maximum): the two channels asked and cleared since it
    /// reads another count, the silent Atmos, the rate, the settle, then the hold's one ask; and a
    /// read-back of no channels is held, as `<= 2` held it.
    func testTheTwoChannelShapeAsksExactlyWhatOneStreamAsked() async {
        let session = FakeCarrierSession()
        session.outputNumberOfChannels = 0
        session.maximumOutputNumberOfChannels = 0
        let carrier = CarrierHold(session: session)
        await reset(session, carrier: carrier).run(for: .twoChannel)
        XCTAssertEqual(carrier.hold(.twoChannel), .held)
        XCTAssertEqual(session.log.steps, [
            "active multichannel false",
            "channels 0",
            "channels 2",
            "channels 0",
            "atmos start",
            "wait 4.0",
            "atmos stop",
            "carrier 192000 - false",
            "wait 2.0",
            "carrier 192000 2 true",
        ])
    }

}
