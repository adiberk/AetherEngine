import Foundation
import AetherLibavcodec

/// Why a track `LoadOptions.audioPassthrough` asked about was decoded instead (`audioPassthroughRefusal`).
public enum AudioPassthroughRefusal: Sendable, Equatable {
    /// The track's format is passed through, but not one the host confirmed.
    case notConfirmed(PassthroughFormat)
    /// This track of a confirmed format can't be packed on the carrier (Dolby Digital or Plus at 44.1
    /// or 32 kHz, DTS Express, DTS or DTS-HD at another rate, a DTS track whose profile wasn't read so
    /// core and HD can't be told apart), or has no silence for the receiver's stream (TrueHD at any
    /// rate but 48 kHz).
    case notThisStream(PassthroughFormat)
    /// The carrier is held, and the packer or its muxer couldn't be built for this track.
    case couldNotStart(PassthroughFormat)
    /// The output sends everything as Dolby MAT (the Apple TV's Continuous Audio Connection): 48 kHz
    /// whatever is asked, 32 channels, an IO buffer of one MAT frame.
    case outputWrapsInDolbyMAT
    /// The output gave another rate or another channel count than the carrier needs.
    case outputRefused(sampleRate: Int, channels: Int)
    /// The route offers fewer channels than the carrier needs (eight: TrueHD's, or DTS-HD's where the
    /// host asked it), and the track decodes rather than move to two channels the host didn't ask for.
    /// `available` is the route's maximum where that reads fewer (nothing was asked past it), else the
    /// channels the output stayed at after the session refused the ask (tvOS's maximum may read 32
    /// where every ask above six is refused).
    case notEnoughChannels(available: Int)
    /// The system's audio service was reset while the eight-channel carrier was held or just after it
    /// was asked: that carrier is not asked again until the app starts again.
    case audioServerReset
    /// No audio session on this platform (macOS).
    case noAudioSession
    /// The sound doesn't leave by HDMI (AirPlay, AirPods, the TV's speakers by another way, or no
    /// output at all): bursts go nowhere else.
    case notHDMI
    /// The output came back and the display did not (the HDMI link's return not finished within
    /// `OutputReturnWatch.longestMs`, or it left again while the panel was set back to its default
    /// mode): the title decodes rather than open the receiver's stream on a link not set up again.
    case displayNotBack
    /// The receiver's stream failed while the title played, and why (the output's own words).
    case streamFailed(String)
    /// The title was asked to play at a speed other than 1: bursts can't be stretched.
    case notNormalSpeed
}

/// `LoadOptions.audioPassthrough`: the formats the host has confirmed its receiver decodes, and those it
/// wants on eight channels. A track in one of them is sent as IEC 61937 bursts on a 192 kHz carrier of
/// the shape its format takes (`carrier(for:)`: TrueHD eight channels, DTS-HD two or eight as the host
/// asks, every other format two), on the native and the software path alike, and every other track
/// plays as it would without this. Nothing an app can read
/// says whether the receiver decodes the bursts (the session looks the same when it plays static), so
/// the set is the host's: the person's own answer.
public struct AudioPassthrough: Sendable, Equatable {
    /// The formats that go out as bursts.
    public var formats: Set<PassthroughFormat>
    /// The formats the host wants on the eight-channel carrier, honoured only for a format that can take
    /// it beside two (`PassthroughFormat.shapes`: DTS-HD); TrueHD rides eight whatever this says, every
    /// other format two. A receiver may take DTS-HD on one shape and not the other (upstream reports
    /// eight-channel DTS-HD locking on a Samsung and two-channel on Denons, eight as noise on the
    /// Denons), so it is the host's, the person's own answer, as `formats` is.
    public var onEightChannels: Set<PassthroughFormat>

    public init(formats: Set<PassthroughFormat>, onEightChannels: Set<PassthroughFormat> = []) {
        self.formats = formats
        self.onEightChannels = onEightChannels
    }

    /// The carrier `format`'s bursts ride: eight channels where the host asks them and the format can
    /// take them, else the format's own shape. The one place a format's shape is picked.
    func carrier(for format: PassthroughFormat) -> Carrier {
        let shapes = format.shapes
        return onEightChannels.contains(format) && shapes.contains(.eightChannel) ? .eightChannel : shapes[0]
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
    /// What a track itself decides on the receiver's stream, touching nothing: a format the host
    /// confirmed, that packs on the carrier and has silence of its own. `.sends` here is "sent, if the
    /// carrier is held": `ReceiverSound` asks this first, then (from cold) the reset, then the carrier
    /// (`CarrierHold.hold()`), so a track that decodes anyway never runs the reset nor writes
    /// the session.
    func trackVerdict(for track: PassthroughTrack) -> StreamVerdict {
        guard let format = PassthroughFormat.of(codecID: track.codecID, profile: track.profile) else { return .notAFormat }
        guard formats.contains(format) else { return .decodes(.notConfirmed(format)) }
        guard format.packs(sampleRate: track.sampleRate, profile: track.profile) else { return .decodes(.notThisStream(format)) }
        guard let silence = SilentFrames.silence(for: format, sampleRate: Int(track.sampleRate), channels: Int(track.channels),
                                                 on: carrier(for: format)) else {
            return .decodes(.notThisStream(format))
        }
        return .sends(format, silence)
    }
}

extension PassthroughFormat {
    /// The carrier shapes this format's bursts can ride, its own first: TrueHD eight channels alone, its
    /// standard carrier, since on two it reached no receiver (the owner's soundbar never decoded it in
    /// seven layouts, 2026-12-16, and upstream's author calls silence there expected); DTS-HD two, as it
    /// goes today, or eight, high-bitrate audio as on real HDMI, where every frame goes whole (FFmpeg's
    /// `spdif` muxer at `-dtshd_rate 768000`); every other format two channels, as heard.
    var shapes: [Carrier] {
        switch self {
        case .trueHD: return [.eightChannel]
        case .dtsHD: return [.twoChannel, .eightChannel]
        case .dolbyDigital, .dolbyDigitalPlus, .dts: return [.twoChannel]
        }
    }
}

/// How FFmpeg's streams map onto the formats.
extension PassthroughFormat {
    /// The format a track of `codecID` and FFmpeg's `profile` is sent as, or nil for a codec that is
    /// never passed through. A DTS track is `.dtsHD` when its profile is one whose frames carry an HD
    /// asset in the extension substream, `.dts` otherwise: the profile is FFmpeg's own reading of the
    /// first frames' extension substream (its parser's, run whenever stream info is read, which every
    /// playback open does), so a frame whose extension FFmpeg can't read is a core track here, as it is
    /// to FFmpeg's decoder. A profile not read (no stream info) is `.dts` and never packs.
    static func of(codecID: AVCodecID, profile: Int32) -> PassthroughFormat? {
        switch codecID {
        case AV_CODEC_ID_AC3: return .dolbyDigital
        case AV_CODEC_ID_EAC3: return .dolbyDigitalPlus
        case AV_CODEC_ID_DTS: return dtsHDProfiles.contains(profile) ? .dtsHD : .dts
        case AV_CODEC_ID_TRUEHD: return .trueHD
        default: return nil
        }
    }

    /// DTS's core or DTS-HD: both are timed by the core, and its one silence stands in for both.
    var isDTS: Bool { self == .dts || self == .dtsHD }

    /// FFmpeg's DTS profiles with an HD asset (DTS Express has no core, and never packs).
    static let dtsHDProfiles: Set<Int32> = [AV_PROFILE_DTS_HD_HRA, AV_PROFILE_DTS_HD_MA, AV_PROFILE_DTS_HD_MA_X,
                                            AV_PROFILE_DTS_HD_MA_X_IMAX, AV_PROFILE_DTS_EXPRESS]
    /// FFmpeg's DTS core profiles: the core, with the core's own extensions (ES, 96/24) inside it.
    static let dtsCoreProfiles: Set<Int32> = [AV_PROFILE_DTS, AV_PROFILE_DTS_ES, AV_PROFILE_DTS_96_24]

    /// Whether a stream of this format at `sampleRate`, of FFmpeg's `profile`, packs whole bursts on
    /// the carrier. Dolby Digital and Plus last a whole number of carrier frames only at 48 kHz (44.1
    /// and 32 kHz frames don't), and DTS and DTS-HD need a core the packer reads (DTS Express has none)
    /// at a rate whose blocks fill a type IV period (48 or 96 kHz), and a profile read as one of their
    /// own (a DTS track whose profile wasn't read is never told core from HD, so it decodes). TrueHD's
    /// MAT frames are its own time.
    func packs(sampleRate: Int32, profile: Int32) -> Bool {
        switch self {
        case .dolbyDigital, .dolbyDigitalPlus: return sampleRate == 48_000
        case .dts: return Self.dtsCoreProfiles.contains(profile) && (sampleRate == 48_000 || sampleRate == 96_000)
        case .dtsHD: return profile != AV_PROFILE_DTS_EXPRESS && (sampleRate == 48_000 || sampleRate == 96_000)
        case .trueHD: return true
        }
    }
}
