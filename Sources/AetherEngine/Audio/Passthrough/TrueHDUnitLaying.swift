import Foundation

/// TrueHD on the line: one run of access units laid into MAT frames (`MATFramer`), the track's own where
/// the anchor places them and silent ones (`SilentTrueHD`) everywhere else, so the MAT frames never
/// stop and a join is between two units, never two bursts. Silence after the track is stamped to follow
/// its last unit; the track after silence goes on from one of its own major syncs (a decoder starts
/// nowhere else) and is laid as the unit after the last (`MATFramer.follows()`). Never heard: no
/// receiver here decodes TrueHD on this carrier.
struct TrueHDUnitLaying: BurstLaying {
    /// Carrier frames an access unit lasts: 1/1200 s.
    static let unitFrames = Int64(IEC61937Packer.carrierRate / 1200)

    private var framer = MATFramer(room: MATFramer.roomOnTheCarrier)
    private var silence: SilentTrueHD
    /// The track's units not yet played, each at its place on the film's clock.
    private var queue: [(film: Int64, unit: Data)] = []
    /// Frames the framer has finished and not yet handed out.
    private var finished: [Data] = []
    /// The stream frame the next unit laid plays at.
    private var slot: Int64
    private var inTrack = false
    private var lastTrackTiming = 0

    init(_ silence: SilentFrames.Silence, at position: Int64) {
        self.silence = SilentTrueHD(loop: silence.frame, timing: 0)
        slot = position
    }

    mutating func add(_ packet: BurstLine.Packet) {
        var at = packet.data.startIndex
        var film = packet.film
        while at + 4 <= packet.data.endIndex {
            let size = ((Int(packet.data[at]) << 8 | Int(packet.data[at + 1])) & 0x0FFF) * 2
            guard size >= 4, at + size <= packet.data.endIndex else { return }
            queue.append((film, Data(packet.data[at..<(at + size)])))
            at += size
            film += Self.unitFrames
        }
    }

    mutating func dropTrack() {
        queue.removeAll()
    }

    mutating func next(at position: Int64, anchor: BurstLine.Anchor?, muted: Bool, trackMayStart: Int64) -> Data {
        while finished.isEmpty {
            let unit = nextUnit(anchor: anchor, muted: muted, trackMayStart: trackMayStart)
            finished += unit.withUnsafeBytes { framer.frames(from: $0) }
            slot += Self.unitFrames
        }
        return IEC61937Packer.matBurst(finished.removeFirst())
    }

    private mutating func nextUnit(anchor: BurstLine.Anchor?, muted: Bool, trackMayStart: Int64) -> Data {
        let half = Self.unitFrames / 2
        if let anchor {
            if muted || !inTrack {
                // A unit whose place has gone by is let go; out of the track, so is any unit before its
                // next major sync.
                let earliest = muted ? slot + half : max(slot, trackMayStart) - half
                while let head = queue.first, anchor.place(head.film) < earliest || !muted && !Self.isMajorSync(head.unit) {
                    queue.removeFirst()
                }
            }
            if !muted, let head = queue.first, abs(anchor.place(head.film) - slot) <= half {
                if !inTrack { framer.follows() }
                inTrack = true
                queue.removeFirst()
                lastTrackTiming = Self.timing(head.unit)
                return head.unit
            }
        }
        if inTrack {
            inTrack = false
            silence.restart(at: lastTrackTiming + SilentTrueHD.samplesPerUnit)
        }
        return silence.nextUnit()
    }

    private static func isMajorSync(_ unit: Data) -> Bool {
        unit.count > 8 && unit[unit.startIndex + 4] == 0xF8 && unit[unit.startIndex + 5] == 0x72
            && unit[unit.startIndex + 6] == 0x6F && unit[unit.startIndex + 7] == 0xBA
    }

    private static func timing(_ unit: Data) -> Int {
        Int(unit[unit.startIndex + 2]) << 8 | Int(unit[unit.startIndex + 3])
    }
}
