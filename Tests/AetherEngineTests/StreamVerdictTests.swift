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

    /// A committed clip's own parameters: sent, with its layout's silence. The DTS-HD clip's extension
    /// substream is a header and zeros with no asset in it, so FFmpeg reads the core's profile: a core
    /// track, sent as `.dts` (its core alone).
    func testAConfirmedTrackThatPacksAndHasSilenceIsSentWithItsSilence() throws {
        for (clip, format) in [("passthrough-ac3", PassthroughFormat.dolbyDigital), ("passthrough-eac3", .dolbyDigitalPlus),
                               ("passthrough-dts", .dts), ("passthrough-dtshd", .dts), ("passthrough-truehd", .trueHD)] {
            let track = try PassthroughClip.track(PassthroughClip.url("\(clip).mka"))
            XCTAssertEqual(all.trackVerdict(for: track), .sends(format, try PassthroughClip.silence("\(clip).mka", as: format)), clip)
        }
    }

    /// A track that packs on the carrier but has no silence for the stream decodes (TrueHD at 96 kHz); a
    /// codec passthrough never sends is no format; a format the host didn't confirm decodes, and why.
    func testATrackDecodesForItsOwnReasons() {
        XCTAssertEqual(all.trackVerdict(for: track(AV_CODEC_ID_TRUEHD, 96_000)), .decodes(.notThisStream(.trueHD)))
        XCTAssertEqual(all.trackVerdict(for: track(AV_CODEC_ID_AAC)), .notAFormat)
        XCTAssertEqual(AudioPassthrough(formats: [.dts]).trackVerdict(for: track(AV_CODEC_ID_AC3)), .decodes(.notConfirmed(.dolbyDigital)))
    }

    /// DTS-HD is its own format, told by FFmpeg's profile (its reading of the first frames' extension
    /// substream): a high resolution, lossless or DTS:X track is sent whole only where `.dtsHD` is
    /// confirmed and decodes otherwise, never sent as its core in its place; a core track only where
    /// `.dts` is; a track whose profile wasn't read decodes, never guessed one way.
    func testDTSAndDTSHDAreConfirmedApart() {
        let core = AudioPassthrough(formats: [.dts]), hd = AudioPassthrough(formats: [.dtsHD])
        func sent(_ verdict: StreamVerdict) -> PassthroughFormat? {
            if case .sends(let format, _) = verdict { return format }
            return nil
        }
        for profile in [AV_PROFILE_DTS_HD_MA, AV_PROFILE_DTS_HD_MA_X, AV_PROFILE_DTS_HD_MA_X_IMAX, AV_PROFILE_DTS_HD_HRA] {
            XCTAssertEqual(core.trackVerdict(for: track(AV_CODEC_ID_DTS, profile: profile)), .decodes(.notConfirmed(.dtsHD)), "\(profile)")
            XCTAssertEqual(sent(hd.trackVerdict(for: track(AV_CODEC_ID_DTS, profile: profile))), .dtsHD, "\(profile)")
        }
        for profile in [AV_PROFILE_DTS, AV_PROFILE_DTS_ES, AV_PROFILE_DTS_96_24] {
            XCTAssertEqual(sent(core.trackVerdict(for: track(AV_CODEC_ID_DTS, profile: profile))), .dts, "\(profile)")
            XCTAssertEqual(hd.trackVerdict(for: track(AV_CODEC_ID_DTS, profile: profile)), .decodes(.notConfirmed(.dts)), "\(profile)")
        }
        XCTAssertEqual(all.trackVerdict(for: track(AV_CODEC_ID_DTS, profile: AV_PROFILE_UNKNOWN)), .decodes(.notThisStream(.dts)))
        XCTAssertEqual(all.trackVerdict(for: track(AV_CODEC_ID_DTS, profile: AV_PROFILE_DTS_EXPRESS)), .decodes(.notThisStream(.dtsHD)))
    }

    /// The shape a format's bursts ride is the host's where the format has two (DTS-HD): eight where it
    /// asks, two where it doesn't; TrueHD rides eight whatever it asks; every other format two, an ask of
    /// eight for it ignored. The verdict's silence carries the shape, so the stream opens on it; an ask of
    /// eight for a format not confirmed sends nothing.
    func testTheShapeIsTheHostsWhereTheFormatHasTwo() {
        let two = AudioPassthrough(formats: Set(PassthroughFormat.allCases))
        let eight = AudioPassthrough(formats: Set(PassthroughFormat.allCases), onEightChannels: Set(PassthroughFormat.allCases))
        XCTAssertEqual(two.carrier(for: .dtsHD), .twoChannel)
        XCTAssertEqual(eight.carrier(for: .dtsHD), .eightChannel)
        for asked in [two, eight] {
            XCTAssertEqual(asked.carrier(for: .trueHD), .eightChannel)
            for format in [PassthroughFormat.dolbyDigital, .dolbyDigitalPlus, .dts] {
                XCTAssertEqual(asked.carrier(for: format), .twoChannel, format.rawValue)
            }
        }
        XCTAssertEqual(Carrier.eightChannel.output, .outputUnit)
        XCTAssertEqual(Carrier.twoChannel.output, .renderer)
        guard case .sends(.dtsHD, let onEight) = eight.trackVerdict(for: track(AV_CODEC_ID_DTS, profile: AV_PROFILE_DTS_HD_MA_X)),
              case .sends(.dtsHD, let onTwo) = two.trackVerdict(for: track(AV_CODEC_ID_DTS, profile: AV_PROFILE_DTS_HD_MA_X)) else {
            return XCTFail("not sent")
        }
        XCTAssertEqual(onEight.carrier, .eightChannel)
        XCTAssertEqual(onTwo.carrier, .twoChannel)
        XCTAssertEqual(AudioPassthrough(formats: [.dts], onEightChannels: [.dtsHD]).trackVerdict(for: track(AV_CODEC_ID_DTS, profile: AV_PROFILE_DTS_HD_MA)),
                       .decodes(.notConfirmed(.dtsHD)))
    }
}
