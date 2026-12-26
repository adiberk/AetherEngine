import Foundation
import CoreMedia

/// A passed-through track's packets, kept beside the picture's segments near where the stream reads:
/// the receiver's stream reads them here (`TrackSource`). The segment pump files each packet under the
/// segment the producer gives a track's audio (the one its time falls in, or, with the audio following
/// the picture's cut, the one being cut as the packet is read, exactly as a segment's own sound would be
/// cut) and packs no sound into the segment itself. Within one producer the packets of a later segment
/// always come later on the film's clock (a track is read in its own order and the cut only moves on),
/// so reading on across a segment's end goes forward in time. The cache tells this store when it adopts,
/// forgets or abandons a segment, so a seek back into cached segments (which does not run the producer
/// again) finds the sound still here, and nothing outlives its segment.
///
/// Nor does a segment outlive its sound: at every prune the cache asks this store to let go of what lies
/// far from where the film is read (`letGoFar(keeping:)`: `keptBehind` behind where the stream last
/// read, `keptSpan` behind the newest packet, `keptAhead` past the later of the two), and lets those
/// segments' pictures go with it, so a seek there is a place never read and the producer reads its
/// picture and its sound again. What lies ahead of the reading is what the producer has read ahead,
/// which its park bounds (`bufferAheadSegments`, ten four-second segments past AVPlayer's fetch unless
/// the host asks for more), and what a seek back left behind it, which `keptAhead` lets go.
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
    /// How far behind where the stream last read a segment's packets are kept: a skip back inside it is
    /// read from here, as it always was; further back, the segment goes with its picture and a rewind
    /// there reads both again. A TrueHD track is about 1,200 packets a second; measured on a film whose
    /// store kept everything, its heap grew about 1.3 MB a second (the packets' bytes, and for each its
    /// `Data`, its place in a run and its entry in `segmentOf`), so this costs about 160 MB for TrueHD and
    /// about 10 MB for Dolby Digital at 640 kb/s.
    static let keptBehind = CMTime(value: 120, timescale: 1)
    /// How far behind the newest packet any is kept, read or not: past `keptBehind` and the producer's
    /// lead with room, so a track the stream is not reading (muted while the film plays) never grows
    /// with the film.
    static let keptSpan = CMTime(value: 240, timescale: 1)
    /// How far past the later of where the stream last read and the newest packet a segment may lie and
    /// still be kept: past the producer's lead (ten four-second segments past AVPlayer's fetch, which is
    /// a few seconds past the picture: about 40 to 50 s) and past the runs a restarted producer re-reads
    /// just ahead, with room. Further is what a seek left behind it (the stretch around the place a far
    /// rewind jumped from), let go with its pictures, so a few rewinds never stack one kept stretch each.
    static let keptAhead = CMTime(value: 90, timescale: 1)

    /// One producer's packets for one segment, in the track's order, and their bytes.
    private struct Run {
        let epoch: UInt64
        var packets: [TrackPacket] = []
        var bytes = 0

        mutating func append(_ packet: TrackPacket) {
            packets.append(packet)
            bytes += packet.data.count
        }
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
    /// The bytes of every packet held, shown and staged.
    private var heldBytes = 0
    /// Where the stream last read: the time a read asked from, or the packet it read on from.
    private var readAt: CMTime?
    /// The film's time of the last packet added, and the producer that added it.
    private var newest: CMTime?
    private var newestEpoch: UInt64?
    /// Where the track's last packet starts, once a producer has read the film to its end.
    private var _end: CMTime?

    /// What the store holds now, for the film's ten-second line.
    var held: TrackPacketsHeld {
        lock.withLock {
            TrackPacketsHeld(packets: segmentOf.count + segments.values.reduce(0) { $0 + ($1.staged?.packets.count ?? 0) },
                             bytes: heldBytes)
        }
    }

    // MARK: - The producer

    /// `data` plays at `film` and falls in `segment`; `epoch` is the producer's generation.
    func add(_ data: Data, film: CMTime, segment: Int, epoch: UInt64) {
        lock.withLock {
            var kept = segments[segment] ?? Segment()
            let packet = TrackPacket(film: film, order: nextOrder, data: data)
            if kept.shown == nil || kept.shown?.epoch == epoch {
                if kept.shown == nil { kept.shown = Run(epoch: epoch) }
                kept.shown?.append(packet)
                segmentOf[packet.order] = segment
            } else if let shown = kept.shown, epoch > shown.epoch {
                if kept.staged == nil || kept.staged!.epoch < epoch {
                    heldBytes -= kept.staged?.bytes ?? 0
                    kept.staged = Run(epoch: epoch)
                } else if kept.staged!.epoch > epoch {
                    return
                }
                kept.staged?.append(packet)
            } else {
                return
            }
            heldBytes += data.count
            nextOrder += 1
            newest = film
            newestEpoch = epoch
            if let end = _end, CMTimeCompare(film, end) > 0 { _end = nil }
            segments[segment] = kept
        }
    }

    /// The producer of `epoch` read the film to its end: the last packet it added is the track's last. One
    /// that added none (it began past the track's end) says nothing of where that is.
    func fileEnded(epoch: UInt64) {
        lock.withLock {
            guard epoch == newestEpoch else { return }
            _end = newest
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
            if segments[segment]?.staged?.epoch == epoch { dropStaged(segment) }
            guard !held, segments[segment]?.shown?.epoch == epoch else { return }
            dropShown(segment)
            if segments[segment]?.staged == nil { segments[segment] = nil }
        }
    }

    /// The cache closed: nothing is kept (where the track ends is the file's, and stays).
    func forgetAll() {
        lock.withLock {
            segments.removeAll()
            segmentOf.removeAll()
            heldBytes = 0
            readAt = nil
            newest = nil
            newestEpoch = nil
        }
    }

    /// Lets go of every segment far from where the film is read: wholly behind the later of `keptBehind`
    /// before where the stream last read and `keptSpan` before the newest packet, or wholly past
    /// `keptAhead` after the later of the two; but never one inside `window`, the segments the cache keeps
    /// whatever happens, from behind AVPlayer's fetch to as far as the producer may write past it (right
    /// after a seek back the stream has not read the new place yet while the producer is already writing
    /// it, and the stretch ahead of a restarted producer is still being served). Says the first and the
    /// last segment kept, so the cache lets the pictures outside them go too; nil on a side where
    /// nothing lies that far.
    func letGoFar(keeping window: ClosedRange<Int>) -> (from: Int?, through: Int?) {
        lock.withLock {
            let later = { (one: CMTime?, other: CMTime?) in
                [one, other].compactMap { $0 }.max { CMTimeCompare($0, $1) < 0 }
            }
            var from: Int?
            if let line = later(readAt.map { CMTimeSubtract($0, Self.keptBehind) }, newest.map { CMTimeSubtract($0, Self.keptSpan) }),
               let far = segments.filter({ $0.value.shown?.packets.last.map { CMTimeCompare($0.film, line) < 0 } ?? false })
                .keys.max() {
                from = min(far + 1, window.lowerBound)
            }
            var through: Int?
            if let line = later(readAt, newest).map({ CMTimeAdd($0, Self.keptAhead) }),
               let far = segments.filter({ $0.value.shown?.packets.first.map { CMTimeCompare($0.film, line) > 0 } ?? false })
                .keys.min() {
                through = max(far - 1, window.upperBound)
            }
            for segment in segments.keys where segment < from ?? .min || segment > through ?? .max {
                dropShown(segment)
                dropStaged(segment)
                segments[segment] = nil
            }
            return (from, through)
        }
    }

    private func promoteStaged(_ segment: Int) {
        guard let staged = segments[segment]?.staged else { return }
        dropShown(segment)
        segments[segment] = Segment(shown: staged, staged: nil)
        for packet in staged.packets { segmentOf[packet.order] = segment }
    }

    private func dropShown(_ segment: Int) {
        guard let shown = segments[segment]?.shown else { return }
        for packet in shown.packets { segmentOf[packet.order] = nil }
        heldBytes -= shown.bytes
        segments[segment]?.shown = nil
    }

    private func dropStaged(_ segment: Int) {
        heldBytes -= segments[segment]?.staged?.bytes ?? 0
        segments[segment]?.staged = nil
    }

    // MARK: - The stream

    var end: CMTime? { lock.withLock { _end } }

    func packet(from film: CMTime) -> TrackPacket? {
        lock.withLock {
            readAt = film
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
            readAt = packet.film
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
