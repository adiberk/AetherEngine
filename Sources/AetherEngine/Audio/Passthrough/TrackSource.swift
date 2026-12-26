import Foundation
import CoreMedia

/// A packet of a passed-through track, at its place on the film's clock. `order` is the source's own
/// count of it: a file's stamps can be coarser than its packets (TrueHD's 1/1200 s units stamped to the
/// millisecond in Matroska), so two may share a time, and the next one is asked for by this packet.
struct TrackPacket: Equatable, Sendable {
    let film: CMTime
    let order: Int
    let data: Data
}

/// Where the receiver's stream reads a passed-through track: the packets from a moment of the film on,
/// asked a lead ahead of where they play. The stream asks by time, so a seek is only a new anchor and
/// nothing read for an old place can stand in front of the new one, and what waits is the source's
/// compressed packets, never packed bursts. Called on the stream's own queue; a conformer filled from
/// another thread keeps its own lock.
protocol TrackSource: AnyObject, Sendable {
    /// The first packet starting at or after `film`; nil while the source has none there (not read
    /// yet, a stall, the track's end: `end` tells the last from the others).
    func packet(from film: CMTime) -> TrackPacket?
    /// The packet after `packet` in the track's order; nil while the source has none yet.
    func packet(after packet: TrackPacket) -> TrackPacket?
    /// Where the track's last packet starts, once the file has been read to where it says it ends
    /// (`Demuxer.isReadToItsEnd`); nil before, so a source with nothing to give and no `end` reached is
    /// only waited for, and nil again if a packet past it comes after all.
    var end: CMTime? { get }
    /// What the source holds now, said on the film's ten-second line.
    var held: TrackPacketsHeld { get }
}

/// How many packets a source holds and their bytes.
struct TrackPacketsHeld: Equatable, Sendable {
    let packets: Int
    let bytes: Int

    var summary: String {
        "the source holds \(packets) packets, \(String(format: "%.1f", Double(bytes) / 1_048_576)) MB"
    }
}

/// How a laying reads its track from the source, a packet at a time from where the line may next lay
/// it under the anchor. A new anchor (a run, a seek, a resume, a new source) starts a new read: from
/// where the track stopped at the last hold when the run comes back to within `resumeReach` before it
/// (a resume, the picture a moment behind the sound that ran on a lead past it: nothing is heard twice),
/// else from the anchor's place (a seek). A source with nothing to give leaves the read, so the next
/// look starts again from where the line has got to.
struct TrackReader {
    /// How far before where the track stopped a run may come back and still be a resume: past the
    /// stream's lead, the output's latency and a start scheduled a quarter second ahead.
    static let resumeReach = Carrier.frames(0.5)

    private var source: any TrackSource
    /// The anchor the read follows; nil when no read is under way.
    private var following: BurstLine.Anchor?
    /// Where a new read asks from, in film frames.
    private var start: Int64 = 0
    /// The last packet read: the next is the one after it.
    private var last: TrackPacket?
    /// Where the track stopped at the last hold: the first of its packets not laid.
    private var stoppedAt: Int64?
    /// Whether the last packet asked for was past the track's end (`TrackSource.end`): none will come.
    private(set) var trackEnded = false

    init(_ source: any TrackSource) {
        self.source = source
    }

    /// Another source: the next anchor reads from it, from its place.
    mutating func read(from source: any TrackSource) {
        self.source = source
        following = nil
        stoppedAt = nil
    }

    /// Whether a new read starts under `anchor`, from `film` (where the line may next lay the track) or
    /// where the track stopped; the laying lets go of what it read before when it does.
    mutating func follow(_ anchor: BurstLine.Anchor, from film: Int64) -> Bool {
        guard anchor != following else { return false }
        following = anchor
        if let stopped = stoppedAt, anchor.film <= stopped, stopped - anchor.film <= Self.resumeReach {
            start = max(film, stopped)
        } else {
            start = film
        }
        last = nil
        stoppedAt = nil
        return true
    }

    /// The track stopped with `unplayed` the first of its packets not laid (nil: whatever follows the
    /// last read). Held, a run may resume from there; muted, the film's time goes on and it may not.
    mutating func stop(unplayed: Int64?, resumable: Bool) {
        guard following != nil else { return }
        stoppedAt = resumable ? unplayed ?? last.map { Carrier.frames($0.film) + 1 } ?? start : nil
        following = nil
    }

    /// The next packet of the read, in carrier frames on the film's clock; nil when the source has none
    /// yet (or answers a new read with one before the time asked), which leaves the read.
    mutating func next() -> (film: Int64, data: Data)? {
        let packet = last.map(source.packet(after:)) ?? source.packet(from: Carrier.time(start))
        trackEnded = false
        guard let packet, last != nil || Carrier.frames(packet.film) >= start else {
            let asked = last.map { Carrier.frames($0.film) } ?? start
            trackEnded = packet == nil && source.end.map { asked >= Carrier.frames($0) } ?? false
            following = nil
            return nil
        }
        last = packet
        return (Carrier.frames(packet.film), packet.data)
    }
}
