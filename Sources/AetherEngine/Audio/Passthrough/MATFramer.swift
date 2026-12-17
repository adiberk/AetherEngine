import Foundation

/// TrueHD access units laid into MAT frames (IEC 61937-9), each unit at the place its own timing
/// field says it plays, for a carrier slower than the standard one.
///
/// The standard carrier is eight channels at 192 kHz, where an access unit (1/1200 s) has 2,560
/// bytes of room. tvOS gives two channels, so the same 61,424-byte frame holds four times the units
/// (640 bytes of room each) and lasts 80 ms. At the standard room this lays out what FFmpeg's `spdif`
/// muxer does, byte for byte; unlike it, a unit that overruns its room is caught up by the units
/// after it rather than forgotten, since at a quarter of the room an overrun is ordinary.
struct MATFramer {
    static let frameBytes = 61_424
    /// The frame and its burst preamble, padded to the burst's period.
    static let burstBytes = 61_440
    static let standardRoom = 2560
    /// The room on the two-channel 192 kHz carrier.
    static let roomOnTheCarrier = standardRoom / 4

    private static let start: [UInt8] = [0x07, 0x9E, 0x00, 0x03, 0x84, 0x01, 0x01, 0x01, 0x80, 0x00, 0x56, 0xA5,
                                         0x3B, 0xF4, 0x81, 0x83, 0x49, 0x80, 0x77, 0xE0]
    private static let middle: [UInt8] = [0xC3, 0xC1, 0x42, 0x49, 0x3B, 0xFA, 0x82, 0x83, 0x49, 0x80, 0x77, 0xE0]
    private static let end: [UInt8] = [0xC3, 0xC2, 0xC0, 0xC4, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
                                       0x00, 0x00, 0x97, 0x11]
    /// The three codes and the places they stand in every frame.
    private static let codes: [(at: Int, bytes: [UInt8])] = [(0, start), (30_708, middle), (frameBytes - end.count, end)]

    let room: Int

    private var frame = [UInt8](repeating: 0, count: frameBytes)
    private var filled = 0
    private var code = 0
    private var samplesPerUnit: Int?
    private var previousTiming: Int?
    private var previousSize = 0
    private var debt = 0
    /// Bytes of a unit split across two packets.
    private var partial: [UInt8] = []

    init(room: Int) {
        self.room = room
    }

    mutating func reset() {
        frame = [UInt8](repeating: 0, count: Self.frameBytes)
        filled = 0
        code = 0
        samplesPerUnit = nil
        previousTiming = nil
        previousSize = 0
        debt = 0
        partial.removeAll()
    }

    /// The frames `packet` completes. A packet holds one or more whole access units; after a reset
    /// nothing is laid until a unit with a major sync, which says how long a unit is.
    mutating func frames(from packet: UnsafeRawBufferPointer) -> [Data] {
        partial.append(contentsOf: packet)
        var done: [Data] = []
        var at = 0
        while partial.count - at >= 4 {
            let size = ((Int(partial[at]) << 8 | Int(partial[at + 1])) & 0x0FFF) * 2
            guard size >= 4 else { partial.removeAll(); return done }
            guard partial.count - at >= size else { break }
            lay(partial[at..<(at + size)], into: &done)
            at += size
        }
        partial.removeFirst(at)
        return done
    }

    private static func samples(majorSync unit: ArraySlice<UInt8>) -> Int? {
        let u = Array(unit)
        guard u.count > 9, u[4] == 0xF8, u[5] == 0x72, u[6] == 0x6F else { return nil }
        let bits = u[7] == 0xBA ? u[8] >> 4 : u[9] >> 4
        return 40 << Int(bits & 3)
    }

    private mutating func lay(_ unit: ArraySlice<UInt8>, into done: inout [Data]) {
        if let spu = Self.samples(majorSync: unit) { samplesPerUnit = spu }
        guard let spu = samplesPerUnit else { return }
        let timing = Int(unit[unit.startIndex + 2]) << 8 | Int(unit[unit.startIndex + 3])
        var padding = 0
        if let previous = previousTiming {
            let due = ((timing - previous) & 0xFFFF) * room / spu
            padding = due - previousSize - debt
            debt = padding < 0 ? -padding : 0
            padding = max(padding, 0)
        }
        var total = unit.count
        var from = unit.startIndex
        var left = unit.count
        while padding > 0 || left > 0 || Self.codes[code].at == filled {
            if Self.codes[code].at == filled {
                let bytes = Self.codes[code].bytes
                frame.replaceSubrange(filled..<(filled + bytes.count), with: bytes)
                filled += bytes.count
                var counted = bytes.count
                code += 1
                if code == Self.codes.count {
                    code = 0
                    done.append(Data(frame))
                    frame = [UInt8](repeating: 0, count: Self.frameBytes)
                    filled = 0
                    counted += Self.burstBytes - Self.frameBytes
                }
                if padding > 0 {
                    let asPadding = min(padding, counted)
                    padding -= asPadding
                    counted -= asPadding
                }
                total += counted
            }
            if padding > 0 {
                let step = min(Self.codes[code].at - filled, padding)
                filled += step
                padding -= step
                if padding > 0 { continue }
            }
            if left > 0 {
                let step = min(Self.codes[code].at - filled, left)
                frame.replaceSubrange(filled..<(filled + step), with: unit[from..<(from + step)])
                filled += step
                from += step
                left -= step
            }
        }
        previousSize = total
        previousTiming = timing
    }
}
