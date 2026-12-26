import CoreMedia
import XCTest
import AetherLibavcodec
@testable import AetherEngine

/// A track's true end on the receiver's stream (`TrackSource.end`, `Carrier.endsWithItsTrack`): on eight
/// channels the last MAT frame is whole and nothing is handed after it, so the output plays zeros, which
/// no receiver can play as static; the track merely waited for is still waited for; two channels go on in
/// the track's silence.
final class ReceiverLineEndTests: XCTestCase {
    private static let unit = TrueHDUnitLaying.unitFrames
    private let events = DispatchQueue(label: "receiver-line-end.events")
    private let ticks = ManualTicks()

    /// The TrueHD clip's units from its first major sync, each at its place.
    private static func units() throws -> [(film: Int64, data: Data)] {
        let all = try PassthroughClip.packets(PassthroughClip.url("passthrough-truehd.mka")).flatMap(PassthroughClip.units).map { Data($0) }
        let sync = try XCTUnwrap(all.firstIndex(where: isMajorSync))
        return all[sync...].enumerated().map { (Int64($0.offset) * unit, $0.element) }
    }

    private static func isMajorSync(_ unit: Data) -> Bool {
        unit.count > 8 && unit[unit.startIndex + 4] == 0xF8 && unit[unit.startIndex + 5] == 0x72
    }

    private static func trueHD() throws -> SilentFrames.Silence { try PassthroughClip.silence("passthrough-truehd.mka", as: .trueHD) }

    /// A stream of `source` under way on `recorder`, the film's start placed at the opening's end.
    private func stream(_ silence: SilentFrames.Silence, _ source: ClipSource, on recorder: RecordingOutput) -> ReceiverStream {
        let stream = ReceiverStream(silence: silence, source: source, opening: OpeningSilence.warm, output: recorder,
                                    ticks: ticks, events: events, tell: { _ in })
        stream.start()
        stream.run(film: .zero, atHostTime: Carrier.time(Carrier.frames(OpeningSilence.warm)))
        return stream
    }

    /// The recorder plays `seconds` more, the feed looking every 10 ms.
    private func play(_ recorder: RecordingOutput, _ seconds: TimeInterval) {
        let end = recorder.playedFrame + Carrier.frames(seconds)
        while recorder.playedFrame < end {
            recorder.play(to: min(end, recorder.playedFrame + 1920))
            ticks.tick()
        }
    }

    /// The clip played to its end and `past` seconds on: what was read back off the carrier.
    private func playedThrough(_ stream: ReceiverStream, _ recorder: RecordingOutput, units: Int, past: TimeInterval) -> BurstReader {
        play(recorder, OpeningSilence.warm + Double(units) / 1200 + past)
        return BurstReader(recorder.carrier, on: recorder.shape)
    }

    func testBehindATrueHDTracksLastUnitItsFrameIsWholeAndNothingFollows() throws {
        let track = try Self.units()
        let source = ClipSource(track)
        source.endFile()
        let recorder = RecordingOutput(shape: .eightChannel)
        let stream = stream(try Self.trueHD(), source, on: recorder)
        let read = playedThrough(stream, recorder, units: track.count, past: 5)

        XCTAssertEqual(read.faults, [])
        XCTAssertEqual(Array(read.units.suffix(track.count)), track.map(\.data), "the whole track, its last unit the last on the carrier")
        let trackEnds = Carrier.frames(OpeningSilence.warm) + Int64(track.count) * Self.unit
        XCTAssertGreaterThanOrEqual(recorder.end, trackEnds)
        XCTAssertLessThanOrEqual(recorder.end - trackEnds, 3840, "within the MAT frame the last unit stands in, 20 ms")
        XCTAssertTrue(stream.hasEnded)
        let counted = stream.counted
        XCTAssertEqual([counted.dry, counted.thin, counted.late], [0, 0, 0], counted.summary)
        XCTAssertFalse(recorder.stopped, "the output plays on in zeros, its clock the picture's")

        let decoded = try DecodedSound(.trueHD, read.units)
        XCTAssertEqual(decoded.samples, read.units.count * SilentTrueHD.samplesPerUnit, "every unit decoded, the last too")

        stream.run(film: .zero, atHostTime: Carrier.time(recorder.playedFrame))
        stream.hold()
        play(recorder, 0.5)
        XCTAssertEqual(recorder.end, read.bursts.last.map { Int64($0.start) + 3840 }, "no word lays anything on a stream that has ended")
        stream.close {}
        XCTAssertTrue(recorder.stopped, "nothing left to play out")
    }

    func testATrackOnlyWaitedForMidFilmGoesOnInStep() throws {
        let track = try Self.units()
        let source = ClipSource(Array(track.prefix(200)))
        let recorder = RecordingOutput(shape: .eightChannel)
        let stream = stream(try Self.trueHD(), source, on: recorder)
        play(recorder, OpeningSilence.warm + 0.1)
        XCTAssertFalse(stream.hasEnded)
        XCTAssertGreaterThan(stream.counted.dry, 0, "silence while the source has nothing yet")
        source.add(Array(track[200...]))
        source.endFile()
        let read = playedThrough(stream, recorder, units: track.count, past: 1)

        XCTAssertEqual(read.faults, [])
        let units = read.units
        let back = try XCTUnwrap(units.lastIndex { unit in !track.contains { $0.data == unit } }) + 1
        guard back < units.count else { return XCTFail("the carrier ends in silence, not on the track") }
        let first = try XCTUnwrap(track.firstIndex { $0.data == units[back] })
        XCTAssertGreaterThan(first, 200, "the track goes on where the film has got to")
        XCTAssertTrue(Self.isMajorSync(units[back]))
        XCTAssertEqual(Array(units[back...]), track[first...].map(\.data), "in order to its last unit")
        XCTAssertEqual(back, Int(OpeningSilence.warm * 1200) + first, "at its place, to the unit")
        XCTAssertTrue(stream.hasEnded)
    }

    /// The picture ended before the track, or the track was muted to the end: the host says the title ended.
    func testATitleEndedBeforeItsTrackEndsTheStreamOnAWholeFrame() throws {
        let track = try Self.units()
        let recorder = RecordingOutput(shape: .eightChannel)
        let stream = stream(try Self.trueHD(), ClipSource(track), on: recorder)
        play(recorder, OpeningSilence.warm + 0.1)
        let handed = recorder.end
        stream.titleEnded()
        play(recorder, 3)
        XCTAssertTrue(stream.hasEnded)
        XCTAssertLessThanOrEqual(recorder.end - handed, 3840, "the frame gathering, no more")
        let read = BurstReader(recorder.carrier, on: .eightChannel)
        XCTAssertEqual(read.faults, [])
        let laid = read.units.suffix(from: Int(OpeningSilence.warm * 1200)).map { $0 }
        XCTAssertLessThan(laid.count, track.count)
        XCTAssertEqual(laid, track.prefix(laid.count).map(\.data), "ends on one of the track's own units")
    }

    /// Dolby Digital Plus on two channels goes on in its silence past its end, as through a pause.
    func testTwoChannelsGoOnInTheTracksSilence() throws {
        let packets = try PassthroughClip.packets(PassthroughClip.url("passthrough-eac3.mka"))
        let source = ClipSource(packets.enumerated().map { (Int64($0.offset) * 6144, $0.element) })
        source.endFile()
        let recorder = RecordingOutput()
        let stream = stream(try PassthroughClip.silence("passthrough-eac3.mka", as: .dolbyDigitalPlus), source, on: recorder)
        play(recorder, OpeningSilence.warm + 1.5)
        stream.titleEnded()
        play(recorder, 1)
        XCTAssertFalse(stream.hasEnded)
        XCTAssertGreaterThanOrEqual(recorder.end, recorder.playedFrame + Carrier.frames(ReceiverStream.lead) - 6144)
        XCTAssertEqual(BurstReader(recorder.carrier).faults, [])
    }

    /// DTS-HD on eight channels ends with its track too: a burst is whole by itself, and none follows the last.
    func testDTSHDOnEightChannelsEndsOnItsLastBurst() throws {
        let packets = try PassthroughClip.packets(PassthroughClip.url("passthrough-dtshd.mka"))
        let period: Int64 = 2048
        let source = ClipSource(packets.enumerated().map { (Int64($0.offset) * period, $0.element) })
        source.endFile()
        let recorder = RecordingOutput(shape: .eightChannel)
        let silence = try XCTUnwrap(SilentFrames.silence(for: .dtsHD, sampleRate: 48_000, channels: 6, on: .eightChannel))
        let stream = stream(silence, source, on: recorder)
        play(recorder, OpeningSilence.warm + 1.5)
        XCTAssertTrue(stream.hasEnded)
        XCTAssertEqual(recorder.end, Carrier.frames(OpeningSilence.warm) + Int64(packets.count) * period)
    }
}
