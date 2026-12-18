import Foundation

/// Dolby Digital, Dolby Digital Plus and DTS on the line: whole bursts end to end, the silent frame's
/// burst wherever the track's isn't. A track's burst starts on the very frame its anchor gives it: the
/// silent burst before it is cut short after its payload, or, where the room is less than that payload,
/// the burst before is followed by that many frames of zeros (less than half a period, which the
/// receiver was heard to take).
struct WholeBurstLaying: BurstLaying {
    private let silence: Data
    /// The silent burst's preamble and payload, in carrier frames: the shortest it may be cut to.
    private let silenceCore: Int64
    private var packer: IEC61937Packer
    private var clock = PassthroughClock()
    /// The track's bursts not yet played, each at its place on the film's clock.
    private var queue: [(film: Int64, burst: Data)] = []

    init(_ silence: SilentFrames.Silence) {
        var silencePacker = IEC61937Packer(format: silence.format)
        let burst = silence.frame.withUnsafeBytes { silencePacker.pack($0).bursts.first! }
        self.silence = burst
        let lengthCode = Int(burst[6]) | Int(burst[7]) << 8
        let payload = silence.format == .dolbyDigital ? lengthCode / 8 : lengthCode
        let core = IEC61937Packer.preambleBytes + (payload + 1) & ~1
        silenceCore = Int64((core + IEC61937Packer.bytesPerFrame - 1) / IEC61937Packer.bytesPerFrame)
        packer = IEC61937Packer(format: silence.format)
    }

    private var silenceFrames: Int64 { Int64(silence.count / IEC61937Packer.bytesPerFrame) }

    mutating func add(_ packet: BurstLine.Packet) {
        let packed = packet.data.withUnsafeBytes { packer.pack($0) }
        guard packed.took else { return }
        clock.fed(at: packet.film)
        for burst in packed.bursts {
            guard let placed = clock.place(frames: burst.count / IEC61937Packer.bytesPerFrame) else { continue }
            queue.append((placed.start, burst))
        }
    }

    mutating func dropTrack() {
        queue.removeAll()
        packer.reset()
        clock.reset()
    }

    mutating func next(at position: Int64, anchor: BurstLine.Anchor?, muted: Bool, trackMayStart: Int64) -> Data {
        guard let anchor else { return silence }
        // A burst whose place has gone by is let go: before the anchor's moment or the opening's end,
        // or passing while muted.
        let earliest = muted ? position + silenceFrames : max(position, trackMayStart)
        while let head = queue.first, anchor.place(head.film) < earliest {
            queue.removeFirst()
        }
        guard !muted, let head = queue.first else { return silence }
        let room = anchor.place(head.film) - position
        if room == 0 {
            queue.removeFirst()
            return head.burst
        }
        if room >= silenceFrames { return silence }
        let bytes = Int(room) * IEC61937Packer.bytesPerFrame
        return room >= silenceCore ? silence.prefix(bytes) : Data(count: bytes)
    }
}
