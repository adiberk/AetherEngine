import Foundation
import CoreMedia

/// A shape of the carrier the bursts ride on: 16-bit PCM of `channels` channels at 192 kHz, the shape
/// the output is held at while the receiver's stream is open (`CarrierHold`). Each format rides one
/// shape (`PassthroughFormat.carrier`); a stream keeps its shape for its whole life.
///
/// Every shape runs at the one rate (`rate`): a change of rate under a receiver locked on to bursts was
/// heard to leave it in static for good (HomeTV's `docs/notes/sound-passthrough-2026-12.md`, "The
/// recipe"), so time on any carrier is counted in the same frames (one sample of each channel), and
/// only the bytes a frame holds differ.
struct Carrier: Equatable, Sendable {
    static let rate = 192_000
    static let bits = 16

    /// What the session is asked for the shape's channel count (`CarrierHold`).
    enum ChannelPreference: Equatable, Sendable {
        /// Asked with the rate and left in place: every clean count on the owner's soundbar was heard
        /// that way, two asked and left (2026-12-17 to 19).
        case kept
        /// Asked, read back and cleared to no preference before the rate: upstream AetherEngine's eight
        /// (issue 1302), which the one receiver that decoded it (a Samsung HW-Q990F) took only with no
        /// preference left. The output keeps the count it was asked for once cleared.
        case cleared
    }

    /// What plays the shape's words untouched.
    enum Output: Equatable, Sendable {
        /// `AVSampleBufferAudioRenderer` on a synchronizer of its own (`RendererOutput`): two channels go
        /// through its audio queue bit for bit.
        case renderer
        /// The system's output unit (`UnitOutput`): the renderer's queue runs a time-stretcher that
        /// eight channels don't survive (upstream issue 1302).
        case outputUnit
    }

    /// Two channels: every format but TrueHD (`PassthroughFormat.carrier`), as heard decoding on the
    /// owner's soundbar.
    static let twoChannel = Carrier(channels: 2, multichannelContent: false, channelPreference: .kept, atmosBeforeRate: true,
                                    grantedChannels: 1...2, barredAfterAudioServerReset: false, output: .renderer)
    /// Eight channels: TrueHD's standard carrier, one MAT frame every 20 ms. Upstream's way, never heard
    /// here (HomeTV's `docs/plans/truehd-eight-channel.md`).
    static let eightChannel = Carrier(channels: 8, multichannelContent: true, channelPreference: .cleared, atmosBeforeRate: false,
                                      grantedChannels: 8...8, barredAfterAudioServerReset: true, output: .outputUnit)

    let channels: Int
    /// Whether the session says it supplies multichannel content while the shape is held: off for two,
    /// so nothing upmixes or wraps the words; on for eight, which upstream asks with and without which
    /// the route's maximum may stay at two (asking past it is the session's documented error, and the
    /// -50 an ask of eight got here with it off on 2026-12-18 is read that way, not proven).
    let multichannelContent: Bool
    let channelPreference: ChannelPreference
    /// Whether the receiver's reset plays its silent Dolby Atmos before the rate (`ReceiverReset`): heard
    /// clearing a stuck output in front of two channels (2026-12-19); upstream sends eight with no such
    /// detour, as the Samsung needed.
    let atmosBeforeRate: Bool
    /// The output channel counts a session holding the shape may read.
    let grantedChannels: ClosedRange<Int>
    /// Whether a reset of the system's audio service while the shape is held, or just after it was asked,
    /// refuses it until the app starts again: the service crashed under eight channels at 192 kHz on the
    /// tvOS 27.4 beta (upstream issue 1302), and a crash at every title must never follow.
    let barredAfterAudioServerReset: Bool
    let output: Output

    var bytesPerFrame: Int { channels * Self.bits / 8 }

    /// The frames `bytes` of this carrier's words last.
    func frames(bytes: Int) -> Int64 { Int64(bytes / bytesPerFrame) }

    /// The carrier frames `seconds` last, to the nearest.
    static func frames(_ seconds: TimeInterval) -> Int64 {
        Int64((seconds * Double(rate)).rounded())
    }

    /// The carrier frames `time` lasts, to the nearest; 0 for a time that isn't valid.
    static func frames(_ time: CMTime) -> Int64 {
        guard time.isValid else { return 0 }
        return time.convertScale(Int32(rate), method: .roundHalfAwayFromZero).value
    }

    /// `frames` of the carrier as a time.
    static func time(_ frames: Int64) -> CMTime {
        CMTime(value: frames, timescale: CMTimeScale(rate))
    }
}
