import Foundation
import CoreMedia

/// A shape of the carrier the bursts ride on: 16-bit PCM of `channels` channels at 192 kHz, the shape
/// the output is held at while the receiver's stream is open (`CarrierHold`). A track rides the shape
/// its format takes (`PassthroughFormat.shapes`, picked in `AudioPassthrough.carrier(for:)`); a stream
/// keeps its shape for its whole life.
///
/// Every shape runs at the one rate (`rate`): a change of rate under a receiver locked on to bursts was
/// heard to leave it in static for good (HomeTV's `docs/notes/sound-passthrough-2026-12.md`, "The
/// recipe"), so time on any carrier is counted in the same frames (one sample of each channel), and
/// only the bytes a frame holds differ.
struct Carrier: Equatable, Sendable {
    static let rate = 192_000
    static let bits = 16

    /// What plays the shape's words untouched.
    enum Output: Equatable, Sendable {
        /// `AVSampleBufferAudioRenderer` on a synchronizer of its own (`RendererOutput`): two channels go
        /// through its audio queue bit for bit.
        case renderer
        /// The system's output unit (`UnitOutput`): the renderer's queue runs a time-stretcher that
        /// eight channels don't survive (upstream issue 1302).
        case outputUnit
    }

    /// Two channels: every format but TrueHD, DTS-HD unless the host asks eight, as heard decoding on the
    /// owner's soundbar. Its asks are the ones heard there, unchanged.
    static let twoChannel = Carrier(channels: 2, multichannelContent: false, readsMaximumFirst: false, clearsChannelPreference: false,
                                    asksAgainWhileHeld: true, atmosBeforeRate: true,
                                    grantedChannels: 0...2, barredAfterAudioServerReset: false, runsInDefaultMode: false,
                                    endsWithItsTrack: false,
                                    output: .renderer)
    /// Eight channels: TrueHD's standard carrier (one MAT frame every 20 ms), and DTS-HD's where the host
    /// asks it (each frame whole at FFmpeg's `dtshd_rate` 768000). Upstream's way, never heard here
    /// (HomeTV's `docs/plans/truehd-eight-channel.md`).
    static let eightChannel = Carrier(channels: 8, multichannelContent: true, readsMaximumFirst: true, clearsChannelPreference: true,
                                      asksAgainWhileHeld: false, atmosBeforeRate: false,
                                      grantedChannels: 8...8, barredAfterAudioServerReset: true, runsInDefaultMode: true,
                                      endsWithItsTrack: true,
                                      output: .outputUnit)

    let channels: Int
    /// Whether the session says it supplies multichannel content while the shape is held: off for two,
    /// so nothing upmixes or wraps the words; on for eight, which upstream asks with and without which
    /// the route's maximum may stay at two (asking past it is the session's documented error, and the
    /// -50 an ask of eight got here with it off on 2026-12-18 is read that way, not proven).
    let multichannelContent: Bool
    /// Whether the route's maximum is read, from a session made active with the shape's multichannel
    /// setting, before anything else is asked, and the shape refused with nothing asked past it (the
    /// hold and the reset alike): eight, whose count is a separate ask a route may not allow. Two read
    /// no maximum: their asks were heard working as they are, and an idle session may read none. On
    /// Queens behind the owner's 5.1 bar (2026-12-20, 22:43) the maximum read 32 with multichannel on
    /// while every ask above six threw (-50), so a maximum of eight or more proves nothing: the ask's
    /// own refusal is what refuses there (`notEnoughChannels` with the six the output stayed at).
    let readsMaximumFirst: Bool
    /// Whether the hold asks the channels on their own, reads them back and clears the preference before
    /// the rate (upstream's eight, which the one receiver that decoded it, a Samsung HW-Q990F, took only
    /// with no preference left; the output keeps the count once cleared), rather than asking them with
    /// the rate and leaving them (two, as every clean count on the owner's soundbar was heard).
    let clearsChannelPreference: Bool
    /// Whether a hold of the shape already held asks the session again: two asks the same values, which
    /// changes nothing the output plays at; eight only reads the session back, since its ask moves the
    /// channel preference under live bursts and may itself post the route change that asked again.
    let asksAgainWhileHeld: Bool
    /// Whether the receiver's reset plays its silent Dolby Atmos before the rate (`ReceiverReset`): heard
    /// clearing a stuck output in front of two channels (2026-12-19); upstream sends eight with no such
    /// detour, as the Samsung needed.
    let atmosBeforeRate: Bool
    /// The output channel counts a session holding the shape may read (two: none to two, as `<= 2` was
    /// heard accepting).
    let grantedChannels: ClosedRange<Int>
    /// Whether a reset of the system's audio service while the shape is held, or just after it was asked,
    /// refuses it until the app starts again: the service crashed under eight channels at 192 kHz on the
    /// tvOS 27.4 beta (upstream issue 1302), and a crash at every title must never follow.
    let barredAfterAudioServerReset: Bool
    /// Whether the session is put in its default mode while the shape is held, before anything else is
    /// asked, and the mode from before put back as it is given back: eight, since in movie playback the
    /// system adds its dialogue processor to the mix as the output unit connects and the bursts come out
    /// as static, then silence (upstream issue 1302, a Samsung HW-Q990F, 2026-12-19). Two leave the mode
    /// as it is: their asks were heard working in movie playback.
    let runsInDefaultMode: Bool
    /// Whether the stream ends with its track, on the last whole burst, and the output plays zeros from
    /// there: eight, where the silence laid after a TrueHD title played to its end was heard as static
    /// until the player left (2026-12-25), and zeros are silence to a receiver that decodes and to one that
    /// doesn't. The next title then opens from rest. Two go on in the track's silence, which receivers were
    /// heard decoding for minutes and into the next title.
    let endsWithItsTrack: Bool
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
