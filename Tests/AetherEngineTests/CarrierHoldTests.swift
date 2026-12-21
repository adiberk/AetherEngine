import XCTest
@testable import AetherEngine

/// The carrier in the session (`CarrierHold`): asked, read back, remembered and put back; a refusal
/// left for its caller to give back once nothing plays on it.
final class CarrierHoldTests: XCTestCase {
    static let defaultMode = "AVAudioSessionModeDefault"
    static let movieMode = "AVAudioSessionModeMoviePlayback"

    func testTheCarrierIsRefusedWhenEverythingGoesOutAsDolbyMAT() {
        XCTAssertEqual(CarrierHold.verdict(grantedRate: 192_000, outputChannels: 2, ioBufferDuration: 0.0053, carrier: .twoChannel), .held)
        XCTAssertEqual(CarrierHold.verdict(grantedRate: 48_000, outputChannels: 32, ioBufferDuration: 0.0200, carrier: .twoChannel), .refused(.outputWrapsInDolbyMAT))
        XCTAssertEqual(CarrierHold.verdict(grantedRate: 96_000, outputChannels: 2, ioBufferDuration: 0.0107, carrier: .twoChannel),
                       .refused(.outputRefused(sampleRate: 96_000, channels: 2)))
    }

    func testTheCarrierIsHeldUntilItIsGivenBackAndAskingAgainChangesNothing() {
        let session = FakeCarrierSession()
        let carrier = CarrierHold(session: session)
        XCTAssertEqual(carrier.hold(.twoChannel), .held)
        XCTAssertTrue(carrier.isHeld)
        XCTAssertEqual(session.sampleRate, 192_000)
        XCTAssertEqual(session.outputNumberOfChannels, 2)
        XCTAssertFalse(session.supportsMultichannelContent)
        // A second title, a seek or a restart asks again: the same rate, still held.
        XCTAssertEqual(carrier.hold(.twoChannel), .held)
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
        XCTAssertEqual(carrier.hold(.twoChannel), .held)
        XCTAssertEqual(session.preferredOutputNumberOfChannels, 2)
        carrier.giveBack()
        XCTAssertEqual(session.preferredOutputNumberOfChannels, 0, "our two channels left as the session's preference")
    }

    /// The host's own channel count, refused as it is put back (eight on a route of six, or on the empty
    /// route of an HDMI link gone: -50 at every give-back on 2026-12-21), is cleared to no preference
    /// rather than leave the carrier's two as the session's.
    func testAChannelCountTheRouteRefusesIsClearedToNoPreference() {
        let session = FakeCarrierSession()
        session.preferredOutputNumberOfChannels = 8
        let carrier = CarrierHold(session: session)
        XCTAssertEqual(carrier.hold(.twoChannel), .held)
        XCTAssertEqual(session.preferredOutputNumberOfChannels, 2)
        session.throwsAbove = 2             // the route gone: two at most
        carrier.giveBack()
        XCTAssertFalse(carrier.isHeld)
        XCTAssertEqual(session.preferredOutputNumberOfChannels, 0, "the carrier's two left as the session's preference")
        XCTAssertEqual(session.log.steps.suffix(2), ["put back true 48000 8", "channels 0"])
    }

    /// Refused, nothing is put back by the hold itself: whatever plays on the carrier is stopped by its
    /// caller first; giving it back then leaves nothing changed.
    func testARefusedCarrierIsGivenBackByItsCallerAndLeavesNothingChanged() {
        let session = FakeCarrierSession()
        session.wrapsInMAT = true
        let carrier = CarrierHold(session: session)
        XCTAssertEqual(carrier.hold(.twoChannel), .refused(.outputWrapsInDolbyMAT))
        XCTAssertTrue(carrier.isHeld, "still the caller's to give back")
        carrier.giveBack()
        XCTAssertFalse(carrier.isHeld)
        XCTAssertEqual(session.preferredSampleRate, 48_000)
        XCTAssertTrue(session.supportsMultichannelContent)
        XCTAssertEqual(CarrierHold(session: nil).hold(.twoChannel), .refused(.noAudioSession))
    }

    /// Off HDMI the stream's carrier is refused before the session is touched.
    func testOffHDMITheStreamsCarrierIsNeverAsked() {
        let session = FakeCarrierSession()
        session.leavesByHDMI = false
        let carrier = CarrierHold(session: session)
        XCTAssertEqual(carrier.hold(.twoChannel), .refused(.notHDMI))
        XCTAssertEqual(session.asks, 0)
        XCTAssertFalse(carrier.isHeld)
    }

    // MARK: - Eight channels

    func testEightChannelsAreHeldOnlyAt192kHzWithEightChannels() {
        XCTAssertEqual(CarrierHold.verdict(grantedRate: 192_000, outputChannels: 8, ioBufferDuration: 0.0053, carrier: .eightChannel), .held)
        XCTAssertEqual(CarrierHold.verdict(grantedRate: 192_000, outputChannels: 2, ioBufferDuration: 0.0053, carrier: .eightChannel),
                       .refused(.outputRefused(sampleRate: 192_000, channels: 2)))
        XCTAssertEqual(CarrierHold.verdict(grantedRate: 192_000, outputChannels: 8, ioBufferDuration: 0.0053, carrier: .twoChannel),
                       .refused(.outputRefused(sampleRate: 192_000, channels: 8)))
        XCTAssertEqual(CarrierHold.verdict(grantedRate: 48_000, outputChannels: 32, ioBufferDuration: 0.0200, carrier: .eightChannel),
                       .refused(.outputWrapsInDolbyMAT))
    }

    /// Upstream's order: multichannel on and active, eight asked, read, cleared to no preference, and
    /// only then the rate; the preference is never left at eight (the 27.4 beta's crash had it left).
    func testEightChannelsAreAskedReadAndClearedBeforeTheRate() {
        let session = FakeCarrierSession()
        session.supportsMultichannelContent = false
        let carrier = CarrierHold(session: session)
        XCTAssertEqual(carrier.hold(.eightChannel), .held)
        XCTAssertEqual(session.log.steps, ["mode \(Self.defaultMode)", "active multichannel true", "channels 8", "channels 0",
                                           "carrier 192000 - true"])
        XCTAssertEqual(session.preferredOutputNumberOfChannels, 0)
        XCTAssertEqual(session.outputNumberOfChannels, 8)
        carrier.giveBack()
        XCTAssertEqual(session.preferredSampleRate, 48_000)
        XCTAssertEqual(session.preferredOutputNumberOfChannels, 6)
        XCTAssertFalse(session.supportsMultichannelContent)
        XCTAssertEqual(session.log.steps.last, "mode \(Self.movieMode)", "the mode from before, put back last")
    }

    /// Eight channels run in the default mode, set before anything else is asked (in movie playback the
    /// system adds a dialogue processor to the mix as the output unit connects, upstream issue 1302), and
    /// the mode from before is put back as the carrier is given back, only if it is still the one we set.
    func testEightChannelsRunInTheDefaultModeAndTheOldModeComesBack() {
        let session = FakeCarrierSession()
        let carrier = CarrierHold(session: session)
        XCTAssertEqual(carrier.hold(.eightChannel), .held)
        XCTAssertEqual(session.log.steps.first, "mode \(Self.defaultMode)")
        XCTAssertEqual(session.modeName, Self.defaultMode)
        carrier.giveBack()
        XCTAssertEqual(session.modeName, Self.movieMode)

        // A mode something else set while it was held is that one's: left as it is.
        XCTAssertEqual(carrier.hold(.eightChannel), .held)
        session.modeName = "AVAudioSessionModeSpokenAudio"
        let written = session.log.steps.count
        carrier.giveBack()
        XCTAssertFalse(session.log.steps.dropFirst(written).contains { $0.hasPrefix("mode") })

        // A session already in the default mode is not asked it, and nothing is put back.
        let idle = FakeCarrierSession()
        idle.modeName = Self.defaultMode
        let other = CarrierHold(session: idle)
        XCTAssertEqual(other.hold(.eightChannel), .held)
        other.giveBack()
        XCTAssertFalse(idle.log.steps.contains { $0.hasPrefix("mode") })
    }

    /// Two channels never touch the mode: their asks are the ones heard.
    func testTwoChannelsLeaveTheModeAlone() {
        let session = FakeCarrierSession()
        let carrier = CarrierHold(session: session)
        XCTAssertEqual(carrier.hold(.twoChannel), .held)
        carrier.giveBack()
        XCTAssertFalse(session.log.steps.contains { $0.hasPrefix("mode") })
        XCTAssertEqual(session.modeName, Self.movieMode)
    }

    /// A route that offers fewer than eight channels, read from the active session, is refused with
    /// nothing asked past it: no channels, no rate. Its caller gives back what the activation wrote.
    func testARouteOfferingFewerThanEightIsRefusedWithNothingAsked() {
        let session = FakeCarrierSession()
        session.maximumOutputNumberOfChannels = 6
        let carrier = CarrierHold(session: session)
        XCTAssertEqual(carrier.hold(.eightChannel), .refused(.notEnoughChannels(available: 6)))
        XCTAssertEqual(session.log.steps, ["mode \(Self.defaultMode)", "active multichannel true"])
        carrier.giveBack()
        XCTAssertEqual(session.modeName, Self.movieMode)
        XCTAssertEqual(carrier.hold(.twoChannel), .held, "two channels are not barred by it")
    }

    /// Two channels read no maximum, whatever an idle session says: their ask was heard working as is.
    func testTwoChannelsAreAskedWhateverTheMaximumReads() {
        let session = FakeCarrierSession()
        session.maximumOutputNumberOfChannels = 0
        let carrier = CarrierHold(session: session)
        _ = carrier.hold(.twoChannel)
        XCTAssertEqual(session.log.steps, ["carrier 192000 2 true"])
    }

    /// A session that throws on eight is a refusal, asked once: the preference cleared, no rate asked.
    func testASessionThatThrowsOnEightIsRefusedOnceWithNoRateAsked() {
        let session = FakeCarrierSession()
        session.throwsAbove = 6
        let carrier = CarrierHold(session: session)
        XCTAssertEqual(carrier.hold(.eightChannel), .refused(.notEnoughChannels(available: 6)), "what the output stayed at")
        XCTAssertEqual(session.log.steps, ["mode \(Self.defaultMode)", "active multichannel true", "channels 8", "channels 0"])
        carrier.giveBack()
        XCTAssertFalse(carrier.isHeld)
    }

    /// A route whose maximum reads 32 and whose ask of eight throws, the output staying at six (the
    /// owner's 5.1 bar on Queens, 2026-12-20, 22:43): refused with the six the output stayed at, never
    /// the maximum, which said nothing there.
    func testAThrowingAskOfEightIsRefusedWithWhatTheOutputStayedAt() {
        let session = FakeCarrierSession()
        session.maximumOutputNumberOfChannels = 32
        session.throwsAbove = 6
        let carrier = CarrierHold(session: session)
        XCTAssertEqual(carrier.hold(.eightChannel), .refused(.notEnoughChannels(available: 6)))
    }

    /// The system's audio service reset under eight channels, or within ten seconds of asking them, bars
    /// them until the app starts again; two channels go on; a reset long after an ask bars nothing.
    func testAnAudioServerResetUnderEightChannelsBarsThemUntilTheAppStartsAgain() {
        final class Clock: @unchecked Sendable { var now: TimeInterval = 100 }
        let clock = Clock()
        let session = FakeCarrierSession()
        let carrier = CarrierHold(session: session, now: { clock.now })
        XCTAssertEqual(carrier.hold(.eightChannel), .held)
        carrier.giveBack()
        clock.now += 30
        carrier.audioServerWasReset()
        XCTAssertEqual(carrier.hold(.eightChannel), .held, "a reset long after the ask, with nothing held, bars nothing")
        carrier.audioServerWasReset()
        carrier.giveBack()
        let asks = session.log.steps.count
        XCTAssertEqual(carrier.hold(.eightChannel), .refused(.audioServerReset))
        XCTAssertEqual(session.log.steps.count, asks, "nothing asked")
        XCTAssertEqual(carrier.hold(.twoChannel), .held)
    }

    /// Held already at eight, a route change or the next track only reads the session back: nothing is
    /// asked (an ask of eight moves the preference under live bursts and may post the route change that
    /// asked); a session no longer at the carrier's channels, or off HDMI, is refused.
    func testAHeldEightChannelCarrierIsReadBackNeverAskedAgain() {
        let session = FakeCarrierSession()
        let carrier = CarrierHold(session: session)
        XCTAssertEqual(carrier.hold(.eightChannel), .held)
        let asked = session.log.steps
        XCTAssertEqual(carrier.hold(.eightChannel), .held)
        XCTAssertEqual(session.log.steps, asked, "nothing asked again")
        session.outputNumberOfChannels = 2
        XCTAssertEqual(carrier.hold(.eightChannel), .refused(.outputRefused(sampleRate: 192_000, channels: 2)))
        session.outputNumberOfChannels = 8
        session.leavesByHDMI = false
        XCTAssertEqual(carrier.hold(.eightChannel), .refused(.notHDMI))
        XCTAssertEqual(session.log.steps, asked, "still nothing asked")
    }
}
