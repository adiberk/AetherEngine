import XCTest
import AetherLibavcodec
@testable import AetherEngine

/// The one verdict for a track on the receiver's stream (`AudioPassthrough.verdict(for:carrier:)`):
/// everything that decides whether its bursts may go, asked in one place, the carrier last.
final class StreamVerdictTests: XCTestCase {
    private let all = AudioPassthrough(formats: Set(PassthroughFormat.allCases))

    private func track(_ codec: AVCodecID, _ rate: Int32 = 48_000, channels: Int32 = 6, profile: Int32 = 0) -> PassthroughTrack {
        PassthroughTrack(codecID: codec, sampleRate: rate, profile: profile, channels: channels)
    }

    /// A committed clip's own parameters: sent, with its layout's silence, the carrier held.
    func testAConfirmedTrackThatPacksAndHasSilenceIsSentWithItsSilence() throws {
        let session = FakeCarrierSession()
        let carrier = PassthroughCarrier(session: session)
        for (clip, format) in [("passthrough-ac3", PassthroughFormat.dolbyDigital), ("passthrough-eac3", .dolbyDigitalPlus),
                               ("passthrough-dtshd", .dts), ("passthrough-truehd", .trueHD)] {
            let track = try PassthroughClip.track(PassthroughClip.url("\(clip).mka"))
            XCTAssertEqual(all.verdict(for: track, carrier: carrier), .sends(format, try PassthroughClip.silence("\(clip).mka", as: format)), clip)
        }
        XCTAssertTrue(carrier.isHeld)
        XCTAssertEqual(session.sampleRate, 192_000)
    }

    /// A track that packs today and has no silence for the stream decodes, and the session is never
    /// written for it.
    func testATrackWithNoSilenceDecodesWithoutAskingTheCarrier() {
        let session = FakeCarrierSession()
        let carrier = PassthroughCarrier(session: session)
        XCTAssertEqual(all.choice(codecID: AV_CODEC_ID_TRUEHD, sampleRate: 96_000, profile: 0), .sends(.trueHD), "the lead-in's path sends it")
        XCTAssertEqual(all.verdict(for: track(AV_CODEC_ID_TRUEHD, 96_000), carrier: carrier), .decodes(.notThisStream(.trueHD)))
        XCTAssertEqual(session.asks, 0)
        XCTAssertEqual(all.verdict(for: track(AV_CODEC_ID_AAC), carrier: carrier), .notAFormat)
        XCTAssertEqual(AudioPassthrough(formats: [.dts]).verdict(for: track(AV_CODEC_ID_AC3), carrier: carrier),
                       .decodes(.notConfirmed(.dolbyDigital)))
        XCTAssertEqual(session.asks, 0)
    }

    /// The sound away from HDMI (the 21:03 rebuild found a route with no ports): refused before the
    /// session is touched.
    func testOffHDMITheCarrierIsNeverAsked() {
        let session = FakeCarrierSession()
        session.leavesByHDMI = false
        let carrier = PassthroughCarrier(session: session)
        XCTAssertEqual(all.verdict(for: track(AV_CODEC_ID_EAC3), carrier: carrier), .decodes(.notHDMI))
        XCTAssertEqual(session.asks, 0)
        XCTAssertFalse(carrier.isHeld)
    }

    /// Rule 3: the HDMI port reading six channels, as it did after another app's sound, though the
    /// session itself reads the carrier's rate and two channels: refused, and the carrier given back.
    func testAPortReadingMoreThanTwoChannelsRefusesAndGivesTheCarrierBack() {
        let session = FakeCarrierSession()
        session.hdmiPortChannels = 6
        let carrier = PassthroughCarrier(session: session)
        XCTAssertEqual(carrier.hold(), .held, "the session alone can't tell the two states apart")
        XCTAssertEqual(all.verdict(for: track(AV_CODEC_ID_EAC3), carrier: carrier), .decodes(.linkHeardOtherSound(portChannels: 6)))
        XCTAssertFalse(carrier.isHeld)
        XCTAssertEqual(session.preferredSampleRate, 48_000, "the rate from before")
    }

    /// The carrier's own refusal (everything wrapped in Dolby MAT) is the track's.
    func testTheCarriersRefusalIsTheTracks() {
        let session = FakeCarrierSession()
        session.wrapsInMAT = true
        XCTAssertEqual(all.verdict(for: track(AV_CODEC_ID_AC3), carrier: PassthroughCarrier(session: session)), .decodes(.outputWrapsInDolbyMAT))
    }
}
