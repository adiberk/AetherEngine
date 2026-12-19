import Foundation
import AetherLibavcodec

/// Why a track `LoadOptions.audioPassthrough` asked about was decoded instead (`audioPassthroughRefusal`).
public enum AudioPassthroughRefusal: Sendable, Equatable {
    /// The track's format is passed through, but not one the host confirmed.
    case notConfirmed(PassthroughFormat)
    /// This track of a confirmed format can't be packed on the carrier (Dolby Digital or Plus at 44.1
    /// or 32 kHz, DTS Express, DTS at another rate), or has no silence for the receiver's stream
    /// (TrueHD at any rate but 48 kHz).
    case notThisStream(PassthroughFormat)
    /// The carrier is held, and the packer or its muxer couldn't be built for this track.
    case couldNotStart(PassthroughFormat)
    /// The output sends everything as Dolby MAT (the Apple TV's Continuous Audio Connection): 48 kHz
    /// whatever is asked, 32 channels, an IO buffer of one MAT frame.
    case outputWrapsInDolbyMAT
    /// The output gave another rate or more channels than the carrier needs.
    case outputRefused(sampleRate: Int, channels: Int)
    /// No audio session on this platform (macOS).
    case noAudioSession
    /// The sound doesn't leave by HDMI (AirPlay, AirPods, the TV's speakers by another way, or no
    /// output at all): bursts go nowhere else.
    case notHDMI
    /// The receiver's stream failed while the title played, and why (the output's own words).
    case streamFailed(String)
}

/// `LoadOptions.audioPassthrough`: the formats the host has confirmed its receiver decodes. A track
/// in one of them is sent as IEC 61937 bursts on a two-channel 192 kHz carrier, on the native and the
/// software path alike, and every other track plays as it would without this. Nothing an app can read
/// says whether the receiver decodes the bursts (the session looks the same when it plays static), so
/// the set is the host's: the person's own answer.
public struct AudioPassthrough: Sendable, Equatable {
    /// The formats that go out as bursts.
    public var formats: Set<PassthroughFormat>

    public init(formats: Set<PassthroughFormat>) {
        self.formats = formats
    }

    /// What becomes of a track under this choice.
    enum Choice: Equatable {
        /// Out as bursts of this format.
        case sends(PassthroughFormat)
        /// Decoded as usual, and why, for a format passthrough knows.
        case decodes(AudioPassthroughRefusal)
        /// A codec passthrough never sends: decoded with nothing to say.
        case notAFormat
    }

    func choice(codecID: AVCodecID, sampleRate: Int32, profile: Int32) -> Choice {
        guard let format = PassthroughFormat.of(codecID: codecID) else { return .notAFormat }
        guard formats.contains(format) else { return .decodes(.notConfirmed(format)) }
        guard format.packs(sampleRate: sampleRate, profile: profile) else { return .decodes(.notThisStream(format)) }
        return .sends(format)
    }

    func choice(for par: AVCodecParameters) -> Choice {
        choice(codecID: par.codec_id, sampleRate: par.sample_rate, profile: par.profile)
    }
}

/// What judging a track for the receiver's stream reads: its codec parameters.
struct PassthroughTrack: Equatable, Sendable {
    let codecID: AVCodecID
    let sampleRate: Int32
    let profile: Int32
    let channels: Int32

    init(codecID: AVCodecID, sampleRate: Int32, profile: Int32, channels: Int32) {
        self.codecID = codecID
        self.sampleRate = sampleRate
        self.profile = profile
        self.channels = channels
    }

    init(_ par: AVCodecParameters) {
        self.init(codecID: par.codec_id, sampleRate: par.sample_rate, profile: par.profile, channels: par.ch_layout.nb_channels)
    }
}

/// A track's whole verdict for the receiver's stream: sent as bursts of its format, with the silence
/// that stands in for it wherever it isn't playing, or decoded and why.
enum StreamVerdict: Equatable, Sendable {
    case sends(PassthroughFormat, SilentFrames.Silence)
    case decodes(AudioPassthroughRefusal)
    /// A codec passthrough never sends: decoded with nothing to say.
    case notAFormat
}

extension AudioPassthrough {
    /// The one verdict for a track on the receiver's stream, asked at every build of its title, the
    /// engine's own rebuilds included: what the track itself decides (`trackVerdict(for:)`), then, while
    /// the sound leaves by HDMI, the session taking the carrier (`PassthroughCarrier.holdForStream()`).
    /// The carrier is asked last, so a track that will decode anyway never writes the session.
    func verdict(for track: PassthroughTrack, carrier: PassthroughCarrier) -> StreamVerdict {
        let verdict = trackVerdict(for: track)
        guard case .sends = verdict else { return verdict }
        if case .refused(let why) = carrier.holdForStream() { return .decodes(why) }
        return verdict
    }

    /// The verdict's parts that touch nothing: a format the host confirmed, that packs on the carrier
    /// and has silence of its own. `.sends` here is "sent, if the carrier is held"; `ReceiverSound`
    /// asks it first, so a track that decodes anyway never runs the receiver's reset either.
    func trackVerdict(for track: PassthroughTrack) -> StreamVerdict {
        let format: PassthroughFormat
        switch choice(codecID: track.codecID, sampleRate: track.sampleRate, profile: track.profile) {
        case .notAFormat: return .notAFormat
        case .decodes(let why): return .decodes(why)
        case .sends(let sent): format = sent
        }
        guard let silence = SilentFrames.silence(for: format, sampleRate: Int(track.sampleRate), channels: Int(track.channels)) else {
            return .decodes(.notThisStream(format))
        }
        return .sends(format, silence)
    }
}

/// How FFmpeg's streams map onto the formats.
extension PassthroughFormat {
    /// The format a track of `codecID` is sent as, or nil for a codec that is never passed through.
    static func of(codecID: AVCodecID) -> PassthroughFormat? {
        switch codecID {
        case AV_CODEC_ID_AC3: return .dolbyDigital
        case AV_CODEC_ID_EAC3: return .dolbyDigitalPlus
        case AV_CODEC_ID_DTS: return .dts
        case AV_CODEC_ID_TRUEHD: return .trueHD
        default: return nil
        }
    }

    /// Whether a stream of this format at `sampleRate`, of FFmpeg's `profile`, packs whole bursts on
    /// the carrier. Dolby Digital and Plus last a whole number of carrier frames only at 48 kHz (44.1
    /// and 32 kHz frames don't), and DTS needs a core the packer reads (DTS Express has none) at a rate
    /// whose blocks fill a type IV period (48 or 96 kHz). TrueHD's MAT frames are its own time.
    func packs(sampleRate: Int32, profile: Int32) -> Bool {
        switch self {
        case .dolbyDigital, .dolbyDigitalPlus: return sampleRate == 48_000
        case .dts: return profile != AV_PROFILE_DTS_EXPRESS && (sampleRate == 48_000 || sampleRate == 96_000)
        case .trueHD: return true
        }
    }
}
