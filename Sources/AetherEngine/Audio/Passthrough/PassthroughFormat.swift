import Foundation
import AetherLibavcodec

/// A compressed audio format the engine can send to an HDMI receiver untouched (`AudioPassthrough`).
///
/// tvOS passes no bitstream through itself, so the track is packed as IEC 61937 data bursts and
/// played as plain two-channel 16-bit PCM at 192 kHz; a receiver that recognises the bursts decodes
/// them itself. 192 kHz is the one carrier for every format here: the output keeps the first rate it
/// was given for as long as it runs (a change of rate leaves the bursts as static on the receivers
/// measured), so a host that plays one of these after another never moves it. Dolby Digital (AC-3)
/// is not one of them: its bursts exist only at 48 kHz, and the system's own decode of it gives the
/// receiver the same 5.1.
public enum PassthroughFormat: String, Sendable, Hashable, CaseIterable, Codable {
    /// Dolby Digital Plus (E-AC-3), Atmos (JOC) included: the standard burst at 4x the stream's rate.
    case dolbyDigitalPlus
    /// DTS, DTS-HD Master Audio and DTS:X: the type IV burst at 192 kHz (IEC 61937-5).
    case dts
    /// Dolby TrueHD, Atmos included, in MAT frames packed four times tighter than the standard
    /// eight-channel carrier allows for; whether a receiver takes that pace is the receiver's.
    case trueHD

    /// The format a track of `codecID` is sent as, or nil for a codec that is never passed through.
    static func of(codecID: AVCodecID) -> PassthroughFormat? {
        switch codecID {
        case AV_CODEC_ID_EAC3: return .dolbyDigitalPlus
        case AV_CODEC_ID_DTS: return .dts
        case AV_CODEC_ID_TRUEHD: return .trueHD
        default: return nil
        }
    }
}

/// Why a track `LoadOptions.audioPassthrough` asked about was decoded instead (`audioPassthroughRefusal`).
public enum AudioPassthroughRefusal: Sendable, Equatable {
    /// The track's format is passed through, but not one the host confirmed.
    case notConfirmed(PassthroughFormat)
    /// The output sends everything as Dolby MAT (the Apple TV's Continuous Audio Connection): 48 kHz
    /// whatever is asked, 32 channels, an IO buffer of one MAT frame.
    case outputWrapsInDolbyMAT
    /// The output gave another rate or more channels than the carrier needs.
    case outputRefused(sampleRate: Int, channels: Int)
    /// No audio session on this platform (macOS).
    case noAudioSession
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

    /// The format a track of `codecID` goes out as under this choice, or nil to decode it as usual.
    func sends(codecID: AVCodecID) -> PassthroughFormat? {
        PassthroughFormat.of(codecID: codecID).flatMap { formats.contains($0) ? $0 : nil }
    }
}
