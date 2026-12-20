import Foundation
import CoreMedia

/// The carrier every burst rides on: two-channel 16-bit PCM at 192 kHz, the one shape the output is
/// held at while the receiver's stream is open (`CarrierHold`). Time on the carrier is counted in its frames
/// (one sample of each channel).
enum Carrier {
    static let rate = 192_000
    static let channels = 2
    static let bits = 16
    static let bytesPerFrame = channels * bits / 8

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
