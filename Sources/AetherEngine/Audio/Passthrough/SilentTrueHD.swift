// The restart header's place, its checksum and the substream's parity and CRC follow FFmpeg's
// libavcodec/mlpenc.c and mlp.c (the layout of an access unit, `ff_mlp_restart_checksum`,
// `ff_mlp_checksum8`), so this file is under the GNU Lesser General Public License, version 2.1 or
// later, as those files are:
//
//   MLP / TrueHD encoder and shared tables
//   Copyright (c) 2008 Ramiro Polla
//   Copyright (c) 2007-2008 Ian Caulfield
//   Copyright (c) 2016-2019 Jai Luthra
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

/// TrueHD's silence as a run of access units: the sixteen silent units from one major sync to the next
/// (`SilentFrames.trueHD51`, `.trueHDStereo`) sent round, each stamped with the timing the unit before
/// it leads to, as the encoder stamps its own: one second of it is FFmpeg's silent stream byte for byte.
///
/// A unit's timing is in two places: the unit's own header (checked by a nibble of the header) and, in
/// a unit that opens with a major sync, each substream's restart header (checked by the restart
/// header's checksum, and by the substream's parity and CRC where it has them). Both move together.
struct SilentTrueHD {
    private let loop: [[UInt8]]
    /// The loop's units' own timing, and the input timing of each in turn.
    private let loopTiming: [Int]
    private var next = 0
    private var timing: Int

    /// Units of `loop`, the first stamped `timing`.
    init(loop: Data, timing: Int) {
        var units: [[UInt8]] = []
        var at = loop.startIndex
        while at + 4 <= loop.endIndex {
            let size = ((Int(loop[at]) << 8 | Int(loop[at + 1])) & 0x0FFF) * 2
            units.append([UInt8](loop[at..<(at + size)]))
            at += size
        }
        self.loop = units
        loopTiming = units.map { Int($0[2]) << 8 | Int($0[3]) }
        self.timing = timing & 0xFFFF
    }

    /// Samples an access unit lasts at 48 kHz: the stamp moves on by this much from one to the next.
    static let samplesPerUnit = 40

    /// The next unit, stamped one unit after the last.
    mutating func nextUnit() -> Data {
        let unit = Self.stamped(loop[next], from: loopTiming[next], to: timing)
        next = (next + 1) % loop.count
        timing = (timing + Self.samplesPerUnit) & 0xFFFF
        return Data(unit)
    }

    /// From the next unit on, the loop again from its major sync, the first stamped `timing`.
    mutating func restart(at timing: Int) {
        next = 0
        self.timing = timing & 0xFFFF
    }

    // MARK: - Stamping

    private static let majorSync: [UInt8] = [0xF8, 0x72, 0x6F, 0xBA]

    private static func stamped(_ source: [UInt8], from old: Int, to timing: Int) -> [UInt8] {
        var unit = source
        let delta = (timing - old) & 0xFFFF
        if Array(unit[4..<8]) == majorSync {
            // The major sync's 28 bytes and its optional channel meaning, then one directory entry a
            // substream: its end (in words, from the first substream's start) and whether it carries
            // a parity and CRC; an extra word follows an entry with its top bit set.
            let info = 28 + (unit[4 + 25] & 1 == 1 ? 2 + Int(unit[4 + 26] >> 4) * 2 : 0)
            let substreams = Int(unit[4 + 16] >> 4)
            var at = 4 + info
            var ends: [(end: Int, checked: Bool)] = []
            for _ in 0..<substreams {
                let word = Int(unit[at]) << 8 | Int(unit[at + 1])
                ends.append(((word & 0x0FFF) * 2, word >> 13 & 1 == 1))
                at += word >> 15 == 1 ? 4 : 2
            }
            var begin = at
            for (end, checked) in ends {
                let range = begin..<(at + end)
                var substream = Array(unit[range])
                restamp(&substream, by: delta, checked: checked)
                unit.replaceSubrange(range, with: substream)
                begin = at + end
            }
        }
        // The header's check nibble keeps its four nibbles' parity as the stamp changes.
        let change = (unit[2] ^ UInt8(timing >> 8)) ^ (unit[3] ^ UInt8(timing & 0xFF))
        unit[2] = UInt8(timing >> 8)
        unit[3] = UInt8(timing & 0xFF)
        unit[0] ^= ((change >> 4) ^ change) << 4 & 0xF0
        return unit
    }

    /// A substream opening with a restart header (its sync at bit 2): the output timing (bits 16 to 31)
    /// moved on, the header's checksum made again, and the substream's parity and CRC if it has them.
    private static func restamp(_ substream: inout [UInt8], by delta: Int, checked: Bool) {
        precondition(bits(substream, at: 2, count: 13) == 0x31EA >> 1, "a silent unit's substream opens with a restart header")
        setBits(&substream, at: 16, count: 16, to: (bits(substream, at: 16, count: 16) + delta) & 0xFFFF)
        let maxMatrixChannel = bits(substream, at: 2 + 38, count: 4)
        let headerBits = 113 + 6 * (maxMatrixChannel + 1)
        setBits(&substream, at: 2 + headerBits, count: 8, to: Int(restartChecksum(substream, bits: headerBits)))
        if checked {
            let parity = substream.dropLast(2).reduce(0, ^)
            substream[substream.count - 2] = parity ^ 0xA9
            substream[substream.count - 1] = crc(table63, 0x3C, substream.dropLast(3)) ^ substream[substream.count - 3]
        }
    }

    private static func restartChecksum(_ buffer: [UInt8], bits count: Int) -> UInt8 {
        let whole = (count + 2) / 8
        var c = Int(table1D[Int(buffer[0] & 0x3F)])
        c = Int(crc(table1D, UInt8(c), buffer[1..<(whole - 1)]))
        c ^= Int(buffer[whole - 1])
        for i in 0..<((count + 2) & 7) {
            c <<= 1
            if c & 0x100 != 0 { c ^= 0x11D }
            c ^= Int(buffer[whole] >> (7 - i)) & 1
        }
        return UInt8(c & 0xFF)
    }

    private static func crc<S: Sequence>(_ table: [UInt8], _ start: UInt8, _ bytes: S) -> UInt8 where S.Element == UInt8 {
        bytes.reduce(start) { table[Int($0 ^ $1)] }
    }

    private static func table(_ polynomial: UInt8) -> [UInt8] {
        (0..<256).map { i in
            (0..<8).reduce(UInt8(i)) { c, _ in c & 0x80 != 0 ? (c << 1) ^ polynomial : c << 1 }
        }
    }

    private static let table1D = table(0x1D)
    private static let table63 = table(0x63)

    private static func bits(_ bytes: [UInt8], at start: Int, count: Int) -> Int {
        (start..<(start + count)).reduce(0) { value, bit in value << 1 | Int(bytes[bit >> 3] >> (7 - (bit & 7))) & 1 }
    }

    private static func setBits(_ bytes: inout [UInt8], at start: Int, count: Int, to value: Int) {
        for i in 0..<count {
            let bit = start + i
            let mask = UInt8(0x80) >> (bit & 7)
            if value >> (count - 1 - i) & 1 == 1 { bytes[bit >> 3] |= mask } else { bytes[bit >> 3] &= ~mask }
        }
    }
}
