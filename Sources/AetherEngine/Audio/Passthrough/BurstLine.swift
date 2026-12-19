import Foundation

/// The receiver's stream as bytes: one unbroken run of carrier words for as long as a passed-through
/// title is open, the track's silence (`SilentFrames`) wherever the track isn't playing and the track's
/// own bursts where it is, joined with no burst missing. A receiver measured on 2026-12-17 went silent
/// for about three seconds at any burst missing and lost nothing to a burst half a period late or one
/// after a period cut short with its payload whole; so a join here may do either, and never more.
///
/// From cold a stream opens with pause bursts before its silence (`OpeningSilence.coldPauses`); there
/// are none anywhere else in it.
///
/// The track is pulled from its source (`TrackSource`) by time, a piece ahead of where it plays, never
/// pushed: what the host says is where the film is (run), that it stopped (hold), mute, and another
/// track or silence; bytes come out, one piece at a time, each starting where the last ended. Time is
/// the stream's own, carrier frames since it opened; the track's is the film's, carrier frames on the
/// film's clock. No clock, no output, no rate: the carrier's rate is held elsewhere
/// (`PassthroughCarrier`), since a rate asked away and back left a receiver in static for good.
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
        var dry = false

        var frames: Int64 { Int64(bytes.count / Carrier.bytesPerFrame) }
    }

    /// A pause burst every this many carrier frames, as heard (the probe's `p4`).
    static let pauseBurstFrames = 4
    /// Pause bursts handed out a piece: a Dolby period's worth of frames, as one silent burst would be.
    private static let pausesAPiece = 1536

    /// Where the next piece starts.
    private(set) var position: Int64 = 0
    /// Where the opening's pause bursts end and the track's silence starts.
    private let pausesEnd: Int64
    /// The first stream frame a track's burst may start at: the opening silence's end.
    private(set) var trackMayStart: Int64
    private var anchor: Anchor?
    private var muted = false
    private var laying: any BurstLaying
    private var reader: TrackReader

    /// A stream of `source`'s track that opens with `pauses` seconds of pause bursts
    /// (`OpeningSilence.coldPauses` from cold, else none), then `silence` for at least `opening` seconds
    /// (`OpeningSilence`).
    init(silence: SilentFrames.Silence, source: any TrackSource, pauses: TimeInterval, opening: TimeInterval) {
        let spacing = Int64(Self.pauseBurstFrames)
        pausesEnd = Carrier.frames(pauses) / spacing * spacing
        trackMayStart = pausesEnd + Carrier.frames(opening)
        laying = Self.laying(silence, at: pausesEnd)
        reader = TrackReader(source)
    }

    /// The track plays, placed by `anchor`, from the next piece on: a run, a resume, or a seek's landing.
    /// Answers how many frames of the track it places inside the opening, still to be laid: those play
    /// as silence, the track joining where the opening ends.
    @discardableResult
    mutating func run(from anchor: Anchor) -> Int64 {
        self.anchor = anchor
        return max(0, trackMayStart - max(anchor.stream, position))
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
        let from = max(position, pausesEnd)
        laying = Self.laying(silence, at: from)
        anchor = nil
        reader.read(from: source)
        trackMayStart = from + Carrier.frames(opening)
    }

    /// The next piece: a whole burst, a silent burst cut short after its payload so the track's lands
    /// on its place, or the zeros of less than that.
    mutating func next() -> Piece {
        let piece: Piece
        if position < pausesEnd {
            piece = Piece(start: position, bytes: nextPauses())
        } else {
            let laid = laying.next(at: position, anchor: anchor, muted: muted, trackMayStart: trackMayStart, reader: &reader)
            piece = Piece(start: position, bytes: laid.bytes, dry: laid.dry)
        }
        position += piece.frames
        return piece
    }

    private func nextPauses() -> Data {
        let count = min(Int(pausesEnd - position) / Self.pauseBurstFrames, Self.pausesAPiece)
        let burst = IEC61937Packer.pauseBurst(periodFrames: Self.pauseBurstFrames)
        return Data((0..<count).flatMap { _ in burst })
    }

    private static func laying(_ silence: SilentFrames.Silence, at position: Int64) -> any BurstLaying {
        silence.format == .trueHD ? TrueHDUnitLaying(silence, at: position) : WholeBurstLaying(silence)
    }
}

/// How one format's silence and track are laid on the line.
protocol BurstLaying {
    /// The piece starting at `position`: the track, read through `reader`, where `anchor` places it
    /// (never before `trackMayStart`), else silence; muted or held, silence, and the reader told the
    /// track stopped. `dry` when the track should have played and the source had nothing.
    mutating func next(at position: Int64, anchor: BurstLine.Anchor?, muted: Bool, trackMayStart: Int64,
                       reader: inout TrackReader) -> Laid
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
