import Foundation

/// Dolby Digital, Dolby Digital Plus and DTS on the line: whole bursts end to end, the silent frame's
/// burst wherever the track's isn't. A track's burst starts on the very frame its anchor gives it: the
/// silent burst before it is cut short after its payload, or, where the room is less than that payload,
/// the burst before is followed by that many frames of zeros (less than half a period, which the
/// receiver was heard to take, as long as a silent burst fills no more than half its own period:
/// `BurstLineTests` holds every frame of `SilentFrames` to it). The track is read a burst ahead of
/// where it plays, and packed as it is read.
struct WholeBurstLaying: BurstLaying {
    private let silence: Data
    /// The silent burst's preamble and payload, in carrier frames: the shortest it may be cut to.
    private let silenceCore: Int64
    private var packer: IEC61937Packer
    private var clock = PassthroughClock()
    /// The track's bursts read and not yet laid, each at its place on the film's clock: one or two.
    private var read: [(film: Int64, burst: Data)] = []
    private let carrier: Carrier

    init(_ silence: SilentFrames.Silence) {
        carrier = silence.carrier
        var silencePacker = IEC61937Packer(format: silence.format, carrier: silence.carrier)
        let burst = silence.frame.withUnsafeBytes { silencePacker.pack($0).bursts.first! }
        self.silence = burst
        let filled = IEC61937Packer.filledBytes(burst)
        silenceCore = carrier.frames(bytes: filled + carrier.bytesPerFrame - 1)
        packer = IEC61937Packer(format: silence.format, carrier: silence.carrier)
    }

    private var silenceFrames: Int64 { carrier.frames(bytes: silence.count) }

    mutating func next(at position: Int64, anchor: BurstLine.Anchor?, muted: Bool, trackMayStart: Int64,
                       reader: inout TrackReader) -> Laid? {
        guard let anchor, !muted else {
            reader.stop(unplayed: read.first?.film, resumable: anchor == nil)
            forget()
            return Laid(bytes: silence)
        }
        let earliest = max(position, trackMayStart)
        if reader.follow(anchor, from: anchor.film + earliest - anchor.stream) { forget() }
        // A burst whose place has gone by is let go: before the anchor's moment or the opening's end.
        while true {
            while let head = read.first, anchor.place(head.film) < earliest {
                read.removeFirst()
            }
            if !read.isEmpty { break }
            guard let packet = reader.next() else {
                forget()
                if reader.trackEnded, carrier.endsWithItsTrack { return nil }
                return Laid(bytes: silence, dry: position >= trackMayStart)
            }
            pack(packet)
        }
        let head = read[0]
        let room = anchor.place(head.film) - position
        if room == 0 {
            read.removeFirst()
            return Laid(bytes: head.burst)
        }
        if room >= silenceFrames { return Laid(bytes: silence) }
        let bytes = Int(room) * carrier.bytesPerFrame
        return Laid(bytes: room >= silenceCore ? silence.prefix(bytes) : Data(count: bytes))
    }

    /// Every burst laid is whole already.
    func lastBursts() -> [Data] { [] }

    private mutating func pack(_ packet: (film: Int64, data: Data)) {
        let packed = packet.data.withUnsafeBytes { packer.pack($0) }
        guard packed.took else { return }
        clock.fed(at: packet.film)
        for burst in packed.bursts {
            guard let placed = clock.place(frames: Int(carrier.frames(bytes: burst.count))) else { continue }
            read.append((placed.start, burst))
        }
    }

    /// What was read goes, and the next read packs from a fresh start.
    private mutating func forget() {
        read.removeAll()
        packer.reset()
        clock.reset()
    }
}
