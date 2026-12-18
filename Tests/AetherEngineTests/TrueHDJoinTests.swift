import XCTest
@testable import AetherEngine

/// TrueHD's joins on the carrier: a track's units going on after units of its silence (`SilentTrueHD`)
/// are laid as two units in a row (`MATFramer.follows()`), never as padding, and silence, track and
/// silence again read back out of the MAT frames as the units fed, which a decoder takes as one stream.
final class TrueHDJoinTests: XCTestCase {
    private static let room = MATFramer.roomOnTheCarrier

    /// The clip's units from its first major sync.
    private func track() throws -> [Data] {
        let units = try PassthroughClip.packets(PassthroughClip.url("passthrough-truehd.mka")).flatMap(PassthroughClip.units)
        let sync = try XCTUnwrap(units.firstIndex { $0.count > 8 && $0[$0.startIndex + 4] == 0xF8 && $0[$0.startIndex + 5] == 0x72 })
        return Array(units[sync...]).map { Data($0) }
    }

    private static func timing(_ unit: Data) -> Int {
        Int(unit[unit.startIndex + 2]) << 8 | Int(unit[unit.startIndex + 3])
    }

    /// Lays `runs` in turn, `follows()` before each run after the first, and reads the carrier back.
    private static func carrier(_ runs: [[Data]]) -> (reader: BurstReader, laid: Int) {
        var framer = MATFramer(room: room)
        var carrier = Data()
        for (k, run) in runs.enumerated() {
            if k > 0 { framer.follows() }
            for unit in run {
                for frame in unit.withUnsafeBytes({ framer.frames(from: $0) }) { carrier += IEC61937Packer.matBurst(frame) }
            }
        }
        return (BurstReader(carrier), runs.joined().count)
    }

    func testATrackGoesOnFromItsSilenceAsTwoUnitsInARow() throws {
        var silence = SilentTrueHD(loop: SilentFrames.trueHD51, timing: 0)
        let silent = (0..<300).map { _ in silence.nextUnit() }
        // The track's units say they start ten units after the silence's next: laid by their timing,
        // that would be 6,400 bytes of padding, about 8 ms of nothing at the join.
        let shift = Self.timing(silent.last!) + SilentTrueHD.samplesPerUnit * 11 - Self.timing(try track()[0])
        let track = try track().map { unit -> Data in
            var unit = unit
            let timing = (Self.timing(unit) + shift) & 0xFFFF
            unit[unit.startIndex + 2] = UInt8(timing >> 8)
            unit[unit.startIndex + 3] = UInt8(timing & 0xFF)
            return unit
        }
        let read = Self.carrier([silent, track]).reader
        XCTAssertEqual(read.faults, [])
        let units = read.units
        XCTAssertGreaterThan(units.count, 300, "the track's units after the silence's")
        XCTAssertEqual(Array(units.prefix(300 + 50)), Array((silent + track).prefix(300 + 50)), "the units fed, in order")
        XCTAssertLessThanOrEqual(read.unitPlaces[300] - read.unitPlaces[299], Self.room, "the track's first unit one unit after the last silent one")
    }

    func testSilenceTrackAndSilenceAgainReadBackAsTheUnitsFedAndDecodeAsOneStream() throws {
        var silence = SilentTrueHD(loop: SilentFrames.trueHD51, timing: 0)
        let before = (0..<1200).map { _ in silence.nextUnit() }
        let track = try track()
        silence.restart(at: Self.timing(track.last!) + SilentTrueHD.samplesPerUnit)
        let after = (0..<1200).map { _ in silence.nextUnit() }
        let (read, laid) = Self.carrier([before, track, after])

        XCTAssertEqual(read.faults, [])
        XCTAssertTrue(read.bursts.allSatisfy { $0.dataType == 22 }, "MAT bursts only")
        XCTAssertTrue(zip(read.bursts, read.bursts.dropFirst()).allSatisfy { $1.start - $0.start == 15_360 }, "each on its period")
        let units = read.units
        XCTAssertGreaterThan(units.count, laid - 96, "every unit but those of a frame still gathering")
        XCTAssertEqual(units, Array((before + track + after).prefix(units.count)), "the units fed, in order")

        let decoded = try DecodedSound(.trueHD, units)
        XCTAssertEqual(decoded.channels, 6)
        XCTAssertEqual(decoded.samples, units.count * SilentTrueHD.samplesPerUnit, "every unit decoded")
        XCTAssertGreaterThan(decoded.loudest, 0.1, "the track's own sound among the silence")
    }
}
