import Foundation
import CoreMedia

/// A passed-through track's packets, kept beside the picture's segments for as long as the segment
/// cache keeps each segment: the receiver's stream reads them here (`TrackSource`). The segment pump
/// files each packet under the segment the producer gives a track's audio (the one its time falls in,
/// or, with the audio following the picture's cut, the one being cut as the packet is read, exactly as
/// a segment's own sound would be cut) and packs no sound into the segment itself. Within one producer
/// the packets of a later segment always come later on the film's clock (a track is read in its own
/// order and the cut only moves on), so reading on across a segment's end goes forward in time. The
/// cache tells this store when it adopts, forgets or abandons a segment, so a seek back into cached
/// segments (which does not run the producer again) finds the sound still here, and nothing outlives
/// its segment.
///
/// A segment written again by a newer producer (a restart that re-reads a stretch) is kept beside the
/// one the cache serves until the cache adopts the new one; a packet from an older producer than the
/// one a segment holds is let go, so a late packet for an old place never stands in front of a new one.
/// Its own lock: written on the producer's queue, read on the stream's, told by the cache under its lock
/// (this store never calls out, so that order never turns round).
final class TrackPacketStore: TrackSource, @unchecked Sendable {
    /// How far past where it was asked a packet may lie and still be the next one, when the segment it
    /// would come from is not the very next one kept: further, and what lies between has not been read.
    static let reach = CMTime(value: 1, timescale: 1)

    /// One producer's packets for one segment, in the track's order.
    private struct Run {
        let epoch: UInt64
        var packets: [TrackPacket] = []
    }

    /// A segment's packets: the run the cache serves (or, before the cache holds the segment, the one
    /// being written), and a newer producer's run waiting for the cache to adopt it.
    private struct Segment {
        var shown: Run?
        var staged: Run?
    }

    private let lock = NSLock()
    private var segments: [Int: Segment] = [:]
    /// The segment each shown packet is in, by its order.
    private var segmentOf: [Int: Int] = [:]
    private var nextOrder = 0

    // MARK: - The producer

    /// `data` plays at `film` and falls in `segment`; `epoch` is the producer's generation.
    func add(_ data: Data, film: CMTime, segment: Int, epoch: UInt64) {
        lock.withLock {
            var kept = segments[segment] ?? Segment()
            let packet = TrackPacket(film: film, order: nextOrder, data: data)
            if kept.shown == nil || kept.shown?.epoch == epoch {
                if kept.shown == nil { kept.shown = Run(epoch: epoch) }
                kept.shown?.packets.append(packet)
                segmentOf[packet.order] = segment
            } else if let shown = kept.shown, epoch > shown.epoch {
                if kept.staged == nil || kept.staged!.epoch < epoch {
                    kept.staged = Run(epoch: epoch)
                } else if kept.staged!.epoch > epoch {
                    return
                }
                kept.staged?.packets.append(packet)
            } else {
                return
            }
            nextOrder += 1
            segments[segment] = kept
        }
    }

    // MARK: - The cache

    /// The cache serves a newly written `segment`: a newer producer's run waiting beside it is shown.
    func adopted(_ segment: Int) {
        lock.withLock { promoteStaged(segment) }
    }

    /// The cache let `segment` go: its run goes with it. A newer producer still writing it keeps its run,
    /// shown now, since the cache serves that write as it grows.
    func forget(_ segment: Int) {
        lock.withLock {
            guard segments[segment]?.staged != nil else {
                dropShown(segment)
                segments[segment] = nil
                return
            }
            promoteStaged(segment)
        }
    }

    /// The producer of `epoch` gave up writing `segment` before the cache took it: its own run goes (a
    /// newer producer's run of the segment stays), and its shown run too unless the cache holds the
    /// segment (`held`).
    func abandoned(_ segment: Int, epoch: UInt64, held: Bool) {
        lock.withLock {
            if segments[segment]?.staged?.epoch == epoch { segments[segment]?.staged = nil }
            guard !held, segments[segment]?.shown?.epoch == epoch else { return }
            dropShown(segment)
            if segments[segment]?.staged == nil { segments[segment] = nil }
        }
    }

    /// The cache closed: nothing is kept.
    func forgetAll() {
        lock.withLock {
            segments.removeAll()
            segmentOf.removeAll()
        }
    }

    private func promoteStaged(_ segment: Int) {
        guard let staged = segments[segment]?.staged else { return }
        dropShown(segment)
        segments[segment] = Segment(shown: staged, staged: nil)
        for packet in staged.packets { segmentOf[packet.order] = segment }
    }

    private func dropShown(_ segment: Int) {
        for packet in segments[segment]?.shown?.packets ?? [] { segmentOf[packet.order] = nil }
        segments[segment]?.shown = nil
    }

    // MARK: - The stream

    func packet(from film: CMTime) -> TrackPacket? {
        lock.withLock {
            let shown = segments.compactMap { key, kept in kept.shown.map { (key, $0.packets) } }
                .filter { !$0.1.isEmpty }
                .sorted { $0.0 < $1.0 }
            guard let place = shown.firstIndex(where: { CMTimeCompare($0.1.last!.film, film) >= 0 }),
                  let packet = shown[place].1.first(where: { CMTimeCompare($0.film, film) >= 0 }) else { return nil }
            let joinsTheOneBefore = place > 0 && shown[place - 1].0 == shown[place].0 - 1
            return joinsTheOneBefore || CMTimeCompare(packet.film, CMTimeAdd(film, Self.reach)) <= 0 ? packet : nil
        }
    }

    func packet(after packet: TrackPacket) -> TrackPacket? {
        lock.withLock {
            guard let segment = segmentOf[packet.order], let run = segments[segment]?.shown?.packets,
                  let at = Self.place(of: packet.order, in: run) else { return successorInARunWrittenSince(packet) }
            if at + 1 < run.count { return run[at + 1] }
            if let next = segments[segment + 1]?.shown?.packets.first { return next }
            let later = segments.filter { $0.key > segment }.compactMap { $0.value.shown?.packets.first }
                .min { CMTimeCompare($0.film, $1.film) < 0 }
            guard let later, CMTimeCompare(later.film, CMTimeAdd(packet.film, Self.reach)) <= 0 else { return nil }
            return later
        }
    }

    /// The packet after `packet` when the run it was read from has gone, written again by a newer
    /// producer the cache adopted meanwhile: the same packet in the new run (its time and its bytes), and
    /// the one after it; else the first packet later in time, within `reach`. Called under the lock.
    private func successorInARunWrittenSince(_ packet: TrackPacket) -> TrackPacket? {
        let kept = segments.sorted { $0.key < $1.key }.flatMap { $0.value.shown?.packets ?? [] }
        if let same = kept.firstIndex(where: { $0.film == packet.film && $0.data == packet.data }) {
            return same + 1 < kept.count ? kept[same + 1] : nil
        }
        guard let later = kept.first(where: { CMTimeCompare($0.film, packet.film) > 0 }),
              CMTimeCompare(later.film, CMTimeAdd(packet.film, Self.reach)) <= 0 else { return nil }
        return later
    }

    /// Where the packet of `order` is in `run`, whose orders rise.
    private static func place(of order: Int, in run: [TrackPacket]) -> Int? {
        var low = 0, high = run.count - 1
        while low <= high {
            let middle = (low + high) / 2
            if run[middle].order == order { return middle }
            if run[middle].order < order { low = middle + 1 } else { high = middle - 1 }
        }
        return nil
    }
}
