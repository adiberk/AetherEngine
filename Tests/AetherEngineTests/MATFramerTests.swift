import XCTest
@testable import AetherEngine

/// Where `MATFramer` stands an access unit after an encoder's segment join: there the units' input
/// timing jumps ahead as the decoder's buffer starts again (the delay from a unit coming in to its
/// sound going out falls from about 38 ms to 2 ms), and the restart header's output timing steps back a
/// unit. As FFmpeg's `spdif` muxer has done since July 2026, the unit stands where its output timing,
/// the one clock that runs on through the join, less its own delay says, so the carrier keeps the
/// sound's time and the decoder's buffer is never handed more than the encoder planned for. The units
/// are synthetic, shaped as a film's joins measured on 2026-12-22.
final class MATFramerTests: XCTestCase {
    private static let delayBefore = 1840

    /// An access unit of `size` bytes stamped `input`; with `output`, it opens with a major sync (48 kHz,
    /// one substream) whose restart header carries that output timing.
    private static func unit(size: Int = 700, input: Int, output: Int? = nil) -> Data {
        var unit = [UInt8](repeating: 0, count: size)
        unit[0] = UInt8((size / 2) >> 8)
        unit[1] = UInt8((size / 2) & 0xFF)
        unit[2] = UInt8(input >> 8 & 0xFF)
        unit[3] = UInt8(input & 0xFF)
        if let output {
            unit.replaceSubrange(4..<8, with: [0xF8, 0x72, 0x6F, 0xBA])
            unit[4 + 16] = 0x10
            // The substream after its directory word: a block header, a restart header, its sync, the
            // noise type, the output timing.
            let bits = UInt32(1) << 31 | 1 << 30 | UInt32(0x31EA >> 1) << 17 | UInt32(output & 0xFFFF)
            unit.replaceSubrange(34..<38, with: [24, 16, 8, 0].map { UInt8(bits >> $0 & 0xFF) })
        }
        return Data(unit)
    }

    /// A segment of 240 units from input timing `start`, each 40 samples on, a major sync every 16,
    /// its sound `delay` samples after it comes in.
    private static func segment(from start: Int, delay: Int) -> [Data] {
        (0..<240).map { k in
            let input = (start + 40 * k) & 0xFFFF
            return unit(input: input, output: k % 16 == 0 ? (input + 40 + delay) & 0xFFFF : nil)
        }
    }

    /// The places, in MAT payload bytes, of the units in `before` and then a join to `first` and the
    /// units after it.
    private static func places(_ before: [Data], _ after: [Data]) -> (BurstReader, [Int]) {
        var framer = MATFramer()
        var carrier = Data()
        for unit in before + after {
            for frame in unit.withUnsafeBytes({ framer.frames(from: $0) }) { carrier += IEC61937Packer.matBurst(frame) }
        }
        let read = BurstReader(carrier, on: .eightChannel)
        return (read, read.unitPlaces)
    }

    func testAJoinWhereTheBufferStartsAgainIsLaidAsTheRoomItDrainsIn() {
        let before = Self.segment(from: 1000, delay: Self.delayBefore)
        let last = 1000 + 40 * 239
        // The next unit comes in 1,784 samples (37 ms) on, its output timing a unit back from where the
        // units before lead: its delay is now 56 samples.
        let afterStart = last + 40 + 1744
        let outputBack = last + 40 + Self.delayBefore
        var after = Self.segment(from: afterStart, delay: 56)
        after[0] = Self.unit(input: afterStart, output: outputBack)

        let (read, places) = Self.places(before, after)
        XCTAssertEqual(read.faults, [])
        XCTAssertEqual(Array(read.units.prefix(400)), Array((before + after).prefix(400)), "the units fed, in order")
        // The room from the last unit before to the first after: one unit's, and the 1,784 samples the
        // buffer drains by at 64 bytes a sample, less the MAT codes and gaps the reader leaves out.
        XCTAssertEqual(places[240] - places[239], 2560 + (Self.delayBefore - 56) * 64, accuracy: 3 * 64,
                       "the new segment laid where its output timing less its delay says, never at once")
    }

    func testAnOutputTimingAUnitBackMovesTheUnitsAfterItAUnitOn() {
        let before = Self.segment(from: 1000, delay: Self.delayBefore)
        let last = 1000 + 40 * 239
        // Its input timing only 66 samples on, its output timing a unit back: by input timing alone it
        // would stand 4,224 bytes on, a unit earlier than its sound's place.
        let afterStart = last + 66
        var after = Self.segment(from: afterStart, delay: Self.delayBefore - 26 - 40)
        after[0] = Self.unit(input: afterStart, output: last + 40 + Self.delayBefore)

        let (read, places) = Self.places(before, after)
        XCTAssertEqual(read.faults, [])
        XCTAssertEqual(places[240] - places[239], 2560 + 66 * 64, accuracy: 64, "a unit's room more than the input timing alone gives")
    }

    func testTheLastFrameIsPaddedOutWholeBehindItsLastUnit() throws {
        var framer = MATFramer()
        XCTAssertNil(framer.finish(), "no unit laid, no frame owed")
        let units = Array(Self.segment(from: 1000, delay: 56).prefix(40))
        var carrier = Data()
        for unit in units {
            for frame in unit.withUnsafeBytes({ framer.frames(from: $0) }) { carrier += IEC61937Packer.matBurst(frame) }
        }
        XCTAssertLessThan(BurstReader(carrier, on: .eightChannel).units.count, units.count, "units still in the frame gathering")
        let last = try XCTUnwrap(framer.finish())
        XCTAssertEqual(last.count, MATFramer.frameBytes)
        XCTAssertEqual(last.suffix(16), carrier[(8 + MATFramer.frameBytes - 16)..<(8 + MATFramer.frameBytes)].swappedPairs, "its end code")
        carrier += IEC61937Packer.matBurst(last)
        let read = BurstReader(carrier, on: .eightChannel)
        XCTAssertEqual(read.faults, [])
        XCTAssertEqual(read.units, units, "every unit fed, and nothing after the last")
    }
}

private extension Data {
    /// The carrier's words back in the frame's byte order.
    var swappedPairs: Data {
        var out = Data(self)
        for i in stride(from: 0, to: out.count - 1, by: 2) { out.swapAt(i, i + 1) }
        return out
    }
}
