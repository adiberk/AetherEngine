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

    /// The verdict's format picks its carrier: TrueHD its standard eight channels, played through the
    /// output unit; every other format two, through the renderer.
    func testTrueHDRidesEightChannelsAndEveryOtherFormatTwo() {
        XCTAssertEqual(PassthroughFormat.trueHD.carrier, .eightChannel)
        XCTAssertEqual(PassthroughFormat.trueHD.carrier.output, .outputUnit)
        for format in [PassthroughFormat.dolbyDigital, .dolbyDigitalPlus, .dts, .dtsHD] {
            XCTAssertEqual(format.carrier, .twoChannel, format.rawValue)
            XCTAssertEqual(format.carrier.output, .renderer, format.rawValue)
        }
    }
}
