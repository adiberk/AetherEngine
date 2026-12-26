// The IEC 61937 packing here follows FFmpeg's libavformat/spdifenc.c (the burst's preamble and byte
// order, E-AC-3's six-block grouping, DTS type IV, TrueHD's MAT framing), so this file is under the
// GNU Lesser General Public License, version 2.1 or later, as that file is:
//
//   IEC 61937 muxer
//   Copyright (c) 2009 Bartlomiej Wolowiec
//   Copyright (c) 2010, 2020 Anssi Hannula
//   Copyright (c) 2010 Carl Eugen Hoyos
//
//   FFmpeg is free software; you can redistribute it and/or modify it under the terms of the GNU
//   Lesser General Public License as published by the Free Software Foundation; either version 2.1
//   of the License, or (at your option) any later version.
//
//   FFmpeg is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY; without even
//   the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the GNU Lesser
//   General Public License for more details.
//
//   You should have received a copy of the GNU Lesser General Public License along with FFmpeg; if
//   not, write to the Free Software Foundation, Inc., 51 Franklin Street, Fifth Floor, Boston, MA
//   02110-1301 USA

import Foundation

/// TrueHD access units laid into MAT frames (IEC 61937-9), each unit at the place its input timing
/// says it comes into the decoder, on TrueHD's standard carrier: eight channels at 192 kHz, where an
/// access unit (1/1200 s) has 2,560 bytes of room and a 61,424-byte frame holds 24 of them, 20 ms.
/// Where a restart header's output timing is not where the units before it lead (an encoder's segment
/// join, where the decoder's buffer starts again and the input timing jumps ahead by up to its whole
/// delay, about 36 ms on a film measured), the input timing is read on the clock the output timing
/// keeps, so the carrier keeps the sound's time and the decoder is never handed more than its buffer.
/// This lays out what FFmpeg's `spdif` muxer does since its July 2026 change (its output timing
/// discontinuity, padding up to two frames), byte for byte; unlike it, a unit past its room is caught
/// up by the units after it rather than forgotten.
struct MATFramer {
    static let frameBytes = 61_424
    /// The frame and its burst preamble, padded to the burst's period.
    static let burstBytes = 61_440
    /// The bytes of room an access unit has.
    static let room = 2560
    /// The most padding a unit's timing may ask for before it is read as a jump: two frames, FFmpeg's.
    static let mostPadding = 2 * frameBytes

    private static let start: [UInt8] = [0x07, 0x9E, 0x00, 0x03, 0x84, 0x01, 0x01, 0x01, 0x80, 0x00, 0x56, 0xA5,
                                         0x3B, 0xF4, 0x81, 0x83, 0x49, 0x80, 0x77, 0xE0]
    private static let middle: [UInt8] = [0xC3, 0xC1, 0x42, 0x49, 0x3B, 0xFA, 0x82, 0x83, 0x49, 0x80, 0x77, 0xE0]
    private static let end: [UInt8] = [0xC3, 0xC2, 0xC0, 0xC4, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
                                       0x00, 0x00, 0x97, 0x11]
    /// The three codes and the places they stand in every frame.
    private static let codes: [(at: Int, bytes: [UInt8])] = [(0, start), (30_708, middle), (frameBytes - end.count, end)]

    private var frame = [UInt8](repeating: 0, count: frameBytes)
    private var filled = 0
    private var code = 0
    private var samplesPerUnit: Int?
    private var previousTiming: Int?
    private var previousSize = 0
    private var debt = 0
    /// The output timing of the unit laid last: its restart header's, or the last one's moved on a unit
    /// at a time.
    private var outputTiming: Int?
    /// The next unit is laid one unit after the last, whatever its timing says (`follows()`).
    private var nextFollows = false
    /// Bytes of a unit split across two packets.
    private var partial: [UInt8] = []

    /// The next unit laid follows the last one directly, whatever its own timing says: where one run of
    /// units goes on into another (a track after its silence, `SilentTrueHD`, or silence after the
    /// track), so the join is laid as two units in a row and never read as padding or a jump.
    mutating func follows() {
        nextFollows = true
    }

    /// The frames `packet` completes. A packet holds one or more whole access units; from the start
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

    /// The frame gathering, padded to its end, so the last unit laid is whole on the carrier; nil when it
    /// holds no unit. Nothing is laid after it.
    mutating func finish() -> Data? {
        guard filled > Self.start.count else { return nil }
        for (at, bytes) in Self.codes[code...] {
            frame.replaceSubrange(at..<(at + bytes.count), with: bytes)
        }
        filled = 0
        return Data(frame)
    }

    private static func samples(majorSync unit: ArraySlice<UInt8>) -> Int? {
        let u = Array(unit)
        guard u.count > 9, u[4] == 0xF8, u[5] == 0x72, u[6] == 0x6F else { return nil }
        let bits = u[7] == 0xBA ? u[8] >> 4 : u[9] >> 4
        return 40 << Int(bits & 3)
    }

    /// The output timing in the restart header of a major sync's first substream, as FFmpeg's
    /// `truehd_parse_access_unit` reads it: after the major sync (and its extension) and one directory
    /// entry a substream, a block header and a restart header with its sync, then the noise type.
    private static func outputTiming(majorSync unit: ArraySlice<UInt8>) -> Int? {
        let u = Array(unit.dropFirst(4))
        guard u.count >= 27, u[0] == 0xF8, u[1] == 0x72, u[2] == 0x6F, u[3] == 0xBA || u[3] == 0xBB else { return nil }
        var at = 28 + (u[3] == 0xBA && u[25] & 1 == 1 ? 2 + Int(u[26] >> 4) * 2 : 0)
        for _ in 0..<(u[16] >> 4) {
            guard at + 2 <= u.count else { return nil }
            at += u[at] >> 7 == 1 ? 4 : 2
        }
        guard at + 4 <= u.count else { return nil }
        let bits = UInt32(u[at]) << 24 | UInt32(u[at + 1]) << 16 | UInt32(u[at + 2]) << 8 | UInt32(u[at + 3])
        guard u[16] >> 4 > 0, bits >> 30 == 3, bits >> 17 & 0x1FFF == 0x31EA >> 1 else { return nil }
        return Int(bits & 0xFFFF)
    }

    private mutating func lay(_ unit: ArraySlice<UInt8>, into done: inout [Data]) {
        if let spu = Self.samples(majorSync: unit) { samplesPerUnit = spu }
        guard let spu = samplesPerUnit else { return }
        let timing = Int(unit[unit.startIndex + 2]) << 8 | Int(unit[unit.startIndex + 3])
        // How far this unit's output timing has stepped from where the units before lead, which moves
        // its input timing onto their clock.
        var step = 0
        let led = outputTiming.map { ($0 + spu) & 0xFFFF }
        if let output = Self.outputTiming(majorSync: unit) {
            if let led, !nextFollows { step = Int(Int16(truncatingIfNeeded: led - output)) }
            outputTiming = output
        } else {
            outputTiming = nextFollows ? nil : led
        }
        var padding = 0
        if let previous = previousTiming {
            let samples = nextFollows ? spu : ((timing - previous) & 0xFFFF) + step
            let due = samples * Self.room / spu
            padding = due - previousSize - debt
            if padding > Self.mostPadding || padding <= -Self.frameBytes / 2 {
                // A jump in the units' timing (a damaged stretch, a splice), or so far behind that
                // catching up means nothing: laid on from here with no padding and nothing owed, as
                // FFmpeg's `spdif_header_truehd` does for any timing it calls unusual.
                padding = 0
            }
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
        nextFollows = false
    }
}
