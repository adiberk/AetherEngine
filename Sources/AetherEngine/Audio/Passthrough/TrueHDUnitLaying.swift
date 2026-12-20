import Foundation

/// TrueHD on the line: one run of access units laid into MAT frames (`MATFramer`), the track's own where
/// the anchor places them and silent ones (`SilentTrueHD`) everywhere else, so the MAT frames never
/// stop and a join is between two units, never two bursts. Silence after the track is stamped to follow
/// its last unit; the track after silence goes on from one of its own major syncs (a decoder starts
/// nowhere else), placed by the anchor to the nearest unit and laid as the unit after the last
/// (`MATFramer.follows()`). Inside the track each unit follows the last, whatever its stamp (a file's
/// are to the millisecond, more than half a unit); the track is left only where its place and the
/// line's part by more than `PassthroughClock.tolerance`, and joined again as after silence. The track
/// is read a packet ahead of where it plays, and split into its units as it is read. Never
/// heard: no receiver here decodes TrueHD on this carrier.
///
/// The two-channel carrier holds 640 bytes a unit (`MATFramer.roomOnTheCarrier`), about 6.1 Mbit/s of
/// units once the frames' own codes are counted. A track richer than that for long enough (TrueHD peaks
/// far higher) would lay its units later and later behind their places, so the sound drifted off the
/// picture. It never does: where the frames run more than `overrunLimit` past the unit's slot, the
/// track is left, the slot moved to where the frames are, and the track joined again at its next major
/// sync on its own place; the units between are silence at their right time, and counted (`overran`).
struct TrueHDUnitLaying: BurstLaying {
    /// Carrier frames an access unit lasts: 1/1200 s.
    static let unitFrames = Int64(Carrier.rate / 1200)
    /// How far the frames may run past the unit's slot before the track is left: half a frame, where
    /// the framer itself stops counting what it owes.
    static let overrunLimit = PassthroughFormat.trueHD.carrier.frames(bytes: MATFramer.frameBytes / 2)

    private var framer = MATFramer(room: MATFramer.roomOnTheCarrier)
    private var silence: SilentTrueHD
    /// The track's units read and not yet laid, each at its place on the film's clock.
    private var read: [(film: Int64, unit: Data)] = []
    /// Frames the framer has finished and not yet handed out.
    private var finished: [Data] = []
    /// The stream frame the next unit laid plays at.
    private var slot: Int64
    private var inTrack = false
    private var lastTrackTiming = 0
    /// Whether the last unit wanted was the track's and its source had nothing.
    private var dry = false

    init(_ silence: SilentFrames.Silence, at position: Int64) {
        self.silence = SilentTrueHD(loop: silence.frame, timing: 0)
        slot = position
    }

    mutating func next(at position: Int64, anchor: BurstLine.Anchor?, muted: Bool, trackMayStart: Int64,
                       reader: inout TrackReader) -> Laid {
        var wasDry = false
        var overran = false
        while finished.isEmpty {
            // Where the next unit would really play: the burst handed next, and how far into it the
            // framer has laid.
            let head = position + PassthroughFormat.trueHD.carrier.frames(bytes: framer.bytesInFrame)
            if inTrack, head - slot > Self.overrunLimit {
                overran = true
                leaveTrack()
                framer.forgetDebt()
                slot = head
            }
            let unit = nextUnit(anchor: anchor, muted: muted, trackMayStart: trackMayStart, reader: &reader)
            wasDry = wasDry || dry
            finished += unit.withUnsafeBytes { framer.frames(from: $0) }
            slot += Self.unitFrames
        }
        return Laid(bytes: IEC61937Packer.matBurst(finished.removeFirst()), dry: wasDry, overran: overran)
    }

    private mutating func nextUnit(anchor: BurstLine.Anchor?, muted: Bool, trackMayStart: Int64, reader: inout TrackReader) -> Data {
        dry = false
        guard let anchor, !muted else {
            reader.stop(unplayed: read.first?.film, resumable: anchor == nil)
            read.removeAll()
            return silenceUnit()
        }
        let half = Self.unitFrames / 2
        let earliest = max(slot, trackMayStart) - half
        if reader.follow(anchor, from: anchor.film + earliest - anchor.stream) {
            read.removeAll()
            leaveTrack()
        }
        if inTrack, let head = head(&reader), abs(anchor.place(head.film) - slot) <= PassthroughClock.tolerance {
            return lay()
        }
        // A unit whose place has gone by is let go; to join, so is any unit before the next major
        // sync, which joins on the unit nearest its place.
        while let head = head(&reader), anchor.place(head.film) < earliest || !Self.isMajorSync(head.unit) {
            read.removeFirst()
        }
        if let head = read.first, abs(anchor.place(head.film) - slot) <= half {
            framer.follows()
            return lay()
        }
        dry = read.isEmpty && slot >= trackMayStart
        return silenceUnit()
    }

    /// The first unit read and not laid, reading a packet of the track if none is.
    private mutating func head(_ reader: inout TrackReader) -> (film: Int64, unit: Data)? {
        if read.isEmpty, let packet = reader.next() {
            var at = packet.data.startIndex
            var film = packet.film
            while at + 4 <= packet.data.endIndex {
                let size = ((Int(packet.data[at]) << 8 | Int(packet.data[at + 1])) & 0x0FFF) * 2
                guard size >= 4, at + size <= packet.data.endIndex else { break }
                read.append((film, Data(packet.data[at..<(at + size)])))
                at += size
                film += Self.unitFrames
            }
        }
        return read.first
    }

    private mutating func lay() -> Data {
        let unit = read.removeFirst().unit
        inTrack = true
        lastTrackTiming = Self.timing(unit)
        return unit
    }

    /// Silence, stamped to follow the track's last unit when it just left the track.
    private mutating func silenceUnit() -> Data {
        leaveTrack()
        return silence.nextUnit()
    }

    private mutating func leaveTrack() {
        guard inTrack else { return }
        inTrack = false
        silence.restart(at: lastTrackTiming + SilentTrueHD.samplesPerUnit)
    }

    private static func isMajorSync(_ unit: Data) -> Bool {
        unit.count > 8 && unit[unit.startIndex + 4] == 0xF8 && unit[unit.startIndex + 5] == 0x72
            && unit[unit.startIndex + 6] == 0x6F && unit[unit.startIndex + 7] == 0xBA
    }

    private static func timing(_ unit: Data) -> Int {
        Int(unit[unit.startIndex + 2]) << 8 | Int(unit[unit.startIndex + 3])
    }
}
