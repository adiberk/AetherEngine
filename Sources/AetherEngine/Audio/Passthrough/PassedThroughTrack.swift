import Foundation

/// A title's passed-through track, as a host found it: what the receiver's stream is opened for, and
/// where it reads the packets (`TrackPacketStore` beside the AVPlayer path's segments,
/// `TrackPacketQueue` on the software path's demux loop).
struct PassedThroughTrack: Sendable {
    let track: PassthroughTrack
    let format: PassthroughFormat
    let packets: any TrackSource
}
