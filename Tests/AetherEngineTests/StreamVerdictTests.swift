import XCTest
import AetherLibavcodec
@testable import AetherEngine

/// What a track itself decides on the receiver's stream (`AudioPassthrough.trackVerdict(for:)`),
/// touching nothing. The carrier's part is `CarrierHoldTests`'; the two in their order, the reset
/// between, are `ReceiverSoundTests`'.
final class StreamVerdictTests: XCTestCase {
    private let all = AudioPassthrough(formats: Set(PassthroughFormat.allCases))

    private func track(_ codec: AVCodecID, _ rate: Int32 = 48_000, channels: Int32 = 6, profile: Int32 = 0) -> PassthroughTrack {
        PassthroughTrack(codecID: codec, sampleRate: rate, profile: profile, channels: channels)
    }

    /// A committed clip's own parameters: sent, with its layout's silence.
    func testAConfirmedTrackThatPacksAndHasSilenceIsSentWithItsSilence() throws {
        for (clip, format) in [("passthrough-ac3", PassthroughFormat.dolbyDigital), ("passthrough-eac3", .dolbyDigitalPlus),
                               ("passthrough-dtshd", .dts), ("passthrough-truehd", .trueHD)] {
            let track = try PassthroughClip.track(PassthroughClip.url("\(clip).mka"))
            XCTAssertEqual(all.trackVerdict(for: track), .sends(format, try PassthroughClip.silence("\(clip).mka", as: format)), clip)
        }
    }

    /// A track that packs on the lead-in's path and has no silence for the stream decodes; a codec
    /// passthrough never sends is no format; a format the host didn't confirm decodes, and why.
    func testATrackDecodesForItsOwnReasons() {
        XCTAssertEqual(all.choice(codecID: AV_CODEC_ID_TRUEHD, sampleRate: 96_000, profile: 0), .sends(.trueHD), "the lead-in's path sends it")
        XCTAssertEqual(all.trackVerdict(for: track(AV_CODEC_ID_TRUEHD, 96_000)), .decodes(.notThisStream(.trueHD)))
        XCTAssertEqual(all.trackVerdict(for: track(AV_CODEC_ID_AAC)), .notAFormat)
        XCTAssertEqual(AudioPassthrough(formats: [.dts]).trackVerdict(for: track(AV_CODEC_ID_AC3)), .decodes(.notConfirmed(.dolbyDigital)))
    }
}
