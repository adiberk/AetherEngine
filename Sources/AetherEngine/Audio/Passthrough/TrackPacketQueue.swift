import Foundation
import CoreMedia

/// A passed-through track's packets on the software path, in the order its demuxer read them: the
/// receiver's stream reads them here (`TrackSource`). The host's demux loop adds each packet as it reads
/// it, a few seconds ahead of the picture (paced like any track's lead), and a seek empties the queue;
/// a packet stays until the stream has read `keptBehind` past it, long enough for a resume to read again
/// from where the picture stopped, and never longer than `keptSpan` behind the newest, so a track the
/// stream is not reading (muted while the film plays) never grows with the film. The software path reads its file once, in order, and keeps no
/// segments, so nothing here is keyed by segment (`TrackPacketStore` is the AVPlayer path's).
///
/// Its own lock: written on the demux thread, read on the stream's queue, emptied on the main actor.
/// A packet the demux thread read before a seek's `clear` is let go by its `epoch`, so nothing read for
/// an old place stands in front of the new one.
final class TrackPacketQueue: TrackSource, @unchecked Sendable {
    /// How far behind the last packet the stream read one is kept: past the stream's lead and the run's
    /// `TrackReader.resumeReach`, so a resume reads again from where the track stopped.
    static let keptBehind = CMTime(value: 2, timescale: 1)
    /// How far behind the newest packet any is kept, read or not: past the demux loop's lead
    /// (`AudioLookaheadPolicy.targetLeadSeconds`) and `keptBehind`, with room. A muted track's stream
    /// lays its silence without reading; unmuted, it reads again from the film's place, within this.
    static let keptSpan = CMTime(value: 12, timescale: 1)

    private let lock = NSLock()
    private var packets: [TrackPacket] = []
    private var nextOrder = 0
    private var _epoch: UInt64 = 0
    private var _end: CMTime?

    /// Moved by every `clear`: read before a packet is read, handed back with it.
    var epoch: UInt64 { lock.withLock { _epoch } }

    // MARK: - The demux loop

    /// `data` plays at `film`; dropped when a `clear` came since `epoch` was read.
    func add(_ data: Data, film: CMTime, epoch: UInt64) {
        lock.withLock {
            guard epoch == _epoch else { return }
            packets.append(TrackPacket(film: film, order: nextOrder, data: data))
            nextOrder += 1
            if let end = _end, CMTimeCompare(film, end) > 0 { _end = nil }
            let oldest = CMTimeSubtract(film, Self.keptSpan)
            packets.removeFirst(packets.prefix { CMTimeCompare($0.film, oldest) < 0 }.count)
        }
    }

    /// The demux loop read the file to its end, its read begun under `epoch`: the newest packet is the
    /// track's last. Said with none kept (a seek past the track's end), what was known stands.
    func fileEnded(epoch: UInt64) {
        lock.withLock {
            guard epoch == _epoch, let last = packets.last else { return }
            _end = last.film
        }
    }

    /// A seek: nothing read for the old place is kept (where the track ends is the file's, and stays).
    func clear() {
        lock.withLock {
            _epoch &+= 1
            packets.removeAll()
        }
    }

    var held: TrackPacketsHeld {
        lock.withLock { TrackPacketsHeld(packets: packets.count, bytes: packets.reduce(0) { $0 + $1.data.count }) }
    }

    // MARK: - The stream

    var end: CMTime? { lock.withLock { _end } }

    func packet(from film: CMTime) -> TrackPacket? {
        lock.withLock { packets.first { CMTimeCompare($0.film, film) >= 0 } }
    }

    func packet(after packet: TrackPacket) -> TrackPacket? {
        lock.withLock {
            guard let first = packets.first, packet.order >= first.order else { return nil }
            let at = packet.order - first.order
            guard at < packets.count, packets[at].order == packet.order else { return nil }
            let read = CMTimeSubtract(packet.film, Self.keptBehind)
            let gone = packets[..<at].prefix { CMTimeCompare($0.film, read) < 0 }.count
            packets.removeFirst(gone)
            return at + 1 - gone < packets.count ? packets[at + 1 - gone] : nil
        }
    }
}
