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
/// Pure: what the track sends and the host's two words go in, bytes come out, one piece at a time, each
/// starting where the last ended. Time is the stream's own, carrier frames since it opened; the track's
/// is the film's, carrier frames on the film's clock. No clock, no output, no rate: the carrier's rate
/// is held elsewhere (`PassthroughCarrier`), since a rate asked away and back left a receiver in
/// static for good.
struct BurstLine {
    /// A packet of the track, starting at `film` on the film's clock, in carrier frames.
    struct Packet: Sendable {
        let film: Int64
        let data: Data
    }

    /// The host's "I run": the film is at `film` when the stream is at `stream`. The track goes on from
    /// there, each burst at the stream time that matches its own.
    struct Anchor: Equatable, Sendable {
        let film: Int64
        let stream: Int64
    }

    /// Carrier words from `start` on the stream.
    struct Piece: Sendable {
        let start: Int64
        let bytes: Data

        var frames: Int64 { Int64(bytes.count / IEC61937Packer.bytesPerFrame) }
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

    /// A stream that opens with `pauses` seconds of pause bursts (`OpeningSilence.coldPauses` from cold,
    /// else none), then `silence` for at least `opening` seconds (`OpeningSilence`).
    init(silence: SilentFrames.Silence, pauses: TimeInterval, opening: TimeInterval) {
        let spacing = Int64(Self.pauseBurstFrames)
        pausesEnd = Self.frames(pauses) / spacing * spacing
        trackMayStart = pausesEnd + Self.frames(opening)
        laying = Self.laying(silence, at: pausesEnd)
    }

    static func frames(_ seconds: TimeInterval) -> Int64 {
        Int64((seconds * Double(IEC61937Packer.carrierRate)).rounded())
    }

    /// The track's packets, in order, as they are read: well ahead of where they play.
    mutating func add(_ packet: Packet) {
        laying.add(packet)
    }

    /// The packets not yet played go (a seek: the next ones added are from the new place).
    mutating func dropTrack() {
        laying.dropTrack()
    }

    /// The track plays, placed by `anchor`, from the next piece on.
    mutating func run(from anchor: Anchor) {
        self.anchor = anchor
    }

    /// Silence from the next burst that can still change; the track's unplayed packets are kept, and
    /// the next `run` places them.
    mutating func hold() {
        anchor = nil
    }

    /// Muted, the track's silence takes the track's place while the film's time goes on.
    mutating func mute(_ on: Bool) {
        muted = on
    }

    /// Another track, whose silence differs (another format or layout): its silence from the next
    /// piece, held, its track playing no sooner than `opening` seconds from there.
    mutating func change(to silence: SilentFrames.Silence, opening: TimeInterval) {
        let from = max(position, pausesEnd)
        laying = Self.laying(silence, at: from)
        anchor = nil
        trackMayStart = from + Self.frames(opening)
    }

    /// The next piece: a whole burst, a silent burst cut short after its payload so the track's lands
    /// on its place, or the zeros of less than that.
    mutating func next() -> Piece {
        let bytes = position < pausesEnd ? nextPauses() : laying.next(at: position, anchor: anchor, muted: muted, trackMayStart: trackMayStart)
        let piece = Piece(start: position, bytes: bytes)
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
    mutating func add(_ packet: BurstLine.Packet)
    mutating func dropTrack()
    /// The piece starting at `position`: the track where `anchor` places it (never before
    /// `trackMayStart`), else silence; muted, silence while the track's time passes.
    mutating func next(at position: Int64, anchor: BurstLine.Anchor?, muted: Bool, trackMayStart: Int64) -> Data
}

extension BurstLine.Anchor {
    /// Where on the stream a moment of the film plays.
    func place(_ film: Int64) -> Int64 {
        stream + film - self.film
    }
}
