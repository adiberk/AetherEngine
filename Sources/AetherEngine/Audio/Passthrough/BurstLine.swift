import Foundation

/// The receiver's stream as bytes: one unbroken run of carrier words for as long as a passed-through
/// title is open, the track's silence (`SilentFrames`) wherever the track isn't playing and the track's
/// own bursts where it is, joined with no burst missing. A receiver measured on 2026-12-17 went silent
/// for about three seconds at any burst missing and lost nothing to a burst half a period late or one
/// after a period cut short with its payload whole; so a join here may do either, and never more.
///
/// No pause bursts anywhere in it: they were heard to cost seconds of the track behind them
/// (2026-12-17), and a cold receiver is brought round by the reset before the stream opens
/// (`ReceiverReset`), not by anything in it.
///
/// The track is pulled from its source (`TrackSource`) by time, a piece ahead of where it plays, never
/// pushed: what the host says is where the film is (run), that it stopped (hold), mute, and another
/// track or silence; bytes come out, one piece at a time, each starting where the last ended. Time is
/// the stream's own, carrier frames since it opened; the track's is the film's, carrier frames on the
/// film's clock. No clock, no output, no rate: the carrier's rate is held elsewhere
/// (`CarrierHold`), since a rate asked away and back left a receiver in static for good.
struct BurstLine {
    /// The host's "I run": the film is at `film` when the stream is at `stream`. The track goes on from
    /// there, each burst at the stream time that matches its own.
    struct Anchor: Equatable, Sendable {
        let film: Int64
        let stream: Int64
    }

    /// Carrier words from `start` on the stream; `dry` when they are silence because the track should
    /// have played there and its source had nothing.
    struct Piece: Sendable {
        let start: Int64
        let bytes: Data
        /// The carrier frames `bytes` last on the line's carrier.
        let frames: Int64
        var dry = false
    }

    /// The carrier the line's words are laid for: its silence's (`SilentFrames.Silence.carrier`), the same
    /// for every track it goes on into.
    let carrier: Carrier

    /// Where the next piece starts.
    private(set) var position: Int64 = 0
    /// The first stream frame a track's burst may start at: the opening silence's end.
    private(set) var trackMayStart: Int64
    private(set) var anchor: Anchor?
    private var muted = false
    private var laying: any BurstLaying
    private var reader: TrackReader
    /// The last bursts to lay once the line has ended; nil while it goes on.
    private var ending: [Data]?

    /// A stream of `source`'s track that opens with `silence` for at least `opening` seconds
    /// (`OpeningSilence`).
    init(silence: SilentFrames.Silence, source: any TrackSource, opening: TimeInterval) {
        carrier = silence.carrier
        trackMayStart = Carrier.frames(opening)
        laying = Self.laying(silence, at: 0)
        reader = TrackReader(source)
    }

    /// The track plays, placed by `anchor`, from the next piece on: a run, a resume, or a seek's landing.
    /// Answers how many frames of the track it places where they can no longer be laid (inside the
    /// opening, or before the next piece): those play as silence, the track joining where it can.
    @discardableResult
    mutating func run(from anchor: Anchor) -> Int64 {
        self.anchor = anchor
        return max(0, max(trackMayStart, position) - anchor.stream)
    }

    /// Another track in the same silence (another sound track of the same format and layout, the next
    /// title): held, its packets read from `source` from the next run on.
    mutating func read(from source: any TrackSource) {
        anchor = nil
        reader.read(from: source)
    }

    /// Silence from the next burst that can still change; the next `run` goes on from where the track
    /// stopped if it comes back there (a resume), else from its own place (a seek).
    mutating func hold() {
        anchor = nil
    }

    /// Muted, the track's silence takes the track's place while the film's time goes on.
    mutating func mute(_ on: Bool) {
        muted = on
    }

    /// Another track, whose silence differs (another format or layout): its silence from the next
    /// piece, held, its track read from `source` and playing no sooner than `opening` seconds from there.
    mutating func change(to silence: SilentFrames.Silence, source: any TrackSource, opening: TimeInterval) {
        precondition(silence.carrier == carrier, "a line never changes its carrier: a stream of another shape opens from rest")
        laying = Self.laying(silence, at: position)
        anchor = nil
        reader.read(from: source)
        trackMayStart = position + Carrier.frames(opening)
    }

    /// The next piece: a whole burst, a silent burst cut short after its payload so the track's lands
    /// on its place, or the zeros of less than that; nil once the line has ended and its last burst is laid.
    mutating func next() -> Piece? {
        if ending == nil {
            if let laid = laying.next(at: position, anchor: anchor, muted: muted, trackMayStart: trackMayStart, reader: &reader) {
                return piece(laid)
            }
            end()
        }
        guard let last = ending?.first else { return nil }
        ending?.removeFirst()
        return piece(Laid(bytes: last))
    }

    /// The line ends where it is, for good: the burst gathering is made whole and nothing is laid after it.
    /// A line whose carrier ends with its track (`Carrier.endsWithItsTrack`) ends by itself behind the
    /// track's last unit.
    mutating func end() {
        if ending == nil { ending = laying.lastBursts() }
    }

    var hasEnded: Bool { ending != nil }

    private mutating func piece(_ laid: Laid) -> Piece {
        let piece = Piece(start: position, bytes: laid.bytes, frames: carrier.frames(bytes: laid.bytes.count), dry: laid.dry)
        position += piece.frames
        return piece
    }

    private static func laying(_ silence: SilentFrames.Silence, at position: Int64) -> any BurstLaying {
        silence.format == .trueHD ? TrueHDUnitLaying(silence, at: position) : WholeBurstLaying(silence)
    }
}

/// How one format's silence and track are laid on the line.
protocol BurstLaying {
    /// The piece starting at `position`: the track, read through `reader`, where `anchor` places it
    /// (never before `trackMayStart`), else silence; muted or held, silence, and the reader told the
    /// track stopped. `dry` when the track should have played and the source had nothing yet. Nil when the
    /// track has ended and the line ends with it.
    mutating func next(at position: Int64, anchor: BurstLine.Anchor?, muted: Bool, trackMayStart: Int64,
                       reader: inout TrackReader) -> Laid?
    /// What must still be laid for the last burst to be whole; nothing is asked after it.
    mutating func lastBursts() -> [Data]
}

/// What a laying lays: the bytes, and whether they are silence for want of the track.
struct Laid {
    let bytes: Data
    var dry = false
}

extension BurstLine.Anchor {
    /// Where on the stream a moment of the film plays.
    func place(_ film: Int64) -> Int64 {
        stream + film - self.film
    }
}
