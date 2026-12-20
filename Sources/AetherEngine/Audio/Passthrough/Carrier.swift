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

    /// Two channels: every format the renderer carries bit for bit.
    static let twoChannel = Carrier(channels: 2)

    let channels: Int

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
