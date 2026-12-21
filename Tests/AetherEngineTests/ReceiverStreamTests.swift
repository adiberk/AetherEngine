import XCTest
import CoreMedia
@testable import AetherEngine

/// The stream on a recorder in place of the renderer: its clock moved by the test, every piece handed
/// kept with the frame it was handed for, and a flush made as the system would make one. Nothing waits
/// on a real duration; the feed looks only when the test says (`feed(_:)`: the stream's start, then a
/// tick of its feed, as its timer would make one).
final class ReceiverStreamTests: XCTestCase {
    private static let silence = SilentFrames.silence(for: .dolbyDigitalPlus, sampleRate: 48_000, channels: 6, on: .twoChannel)!
    private static let lead = Carrier.frames(ReceiverStream.lead)
    private static let period = Int64(6144)

    /// What the stream told, in order.
    private final class Told: @unchecked Sendable {
        private let lock = NSLock()
        private var said: [ReceiverStream.Event] = []
        func add(_ event: ReceiverStream.Event) { lock.withLock { said.append(event) } }
        var all: [ReceiverStream.Event] { lock.withLock { said } }
    }

    private static let onCallbacks = DispatchSpecificKey<Bool>()
    private let callbacks: DispatchQueue = {
        let queue = DispatchQueue(label: "receiver-stream-tests.callbacks")
        queue.setSpecific(key: ReceiverStreamTests.onCallbacks, value: true)
        return queue
    }()
    private let told = Told()
    private let ticks = ManualTicks()

    private func stream(on recorder: RecordingOutput, source: any TrackSource = ClipSource()) -> ReceiverStream {
        let told = told
        return ReceiverStream(silence: Self.silence, source: source, opening: OpeningSilence.warm, output: recorder,
                              ticks: ticks, events: callbacks, tell: { told.add($0) })
    }

    /// One look of the feed: the stream's start the first time (its first look, then its clock), a tick
    /// after.
    private func feed(_ stream: ReceiverStream) {
        if ticks.running { ticks.tick() } else { stream.start() }
    }

    /// The Dolby Digital Plus clip, a packet a period.
    private static func track() throws -> ClipSource {
        let packets = try PassthroughClip.packets(PassthroughClip.url("passthrough-eac3.mka"))
        return ClipSource(packets.enumerated().map { (Int64($0.offset) * period, $0.element) })
    }

    /// The holes in what the output plays, in frames, each where the next burst came more than a period
    /// after the last one's start (or after the stream's start): asserting there is nothing else wrong
    /// with it (no burst cut, no overlap, nothing but zeros between bursts), so a hole is only ever
    /// whole periods missing, never a burst's tail.
    private static func holes(_ recorder: RecordingOutput) -> [Int64] {
        let reader = BurstReader(recorder.carrier)
        let others = reader.faults.filter { !$0.contains("frames after the last burst's start") && !$0.contains("doesn't start on a preamble") }
        XCTAssertEqual(others, [], "nothing wrong but holes")
        XCTAssertEqual(recorder.overlaps, [], "nothing handed twice")
        let starts = [Int64(0) - period] + reader.bursts.map { Int64($0.start) }
        return zip(starts, starts.dropFirst()).compactMap { $1 - $0 > period ? $1 - $0 - period : nil }
    }

    /// Waits until what the callbacks queue holds now has run: the callbacks a call sent.
    private func callbacksRan() {
        callbacks.sync {}
    }

    /// Each look hands pieces end to end until the output holds `lead` ahead of its clock, no more.
    func testTheFeedKeepsTheLeadAheadOfItsClockWithPiecesEndToEnd() {
        let recorder = RecordingOutput()
        let stream = stream(on: recorder)
        for clock in stride(from: Int64(0), through: 200_000, by: 9_000) {
            recorder.play(to: clock)
            feed(stream)
            XCTAssertGreaterThanOrEqual(recorder.end, clock + Self.lead, "at \(clock)")
            XCTAssertLessThan(recorder.end, clock + Self.lead + Self.period, "at \(clock): no more than the lead and a piece")
        }
        let pieces = recorder.pieces
        for (last, next) in zip(pieces, pieces.dropFirst()) {
            XCTAssertEqual(next.frame, last.frame + Int64(last.words.count / Carrier.twoChannel.bytesPerFrame), "end to end")
        }
        XCTAssertEqual(Self.holes(recorder), [])
        XCTAssertEqual(stream.counted.thin, 0)
        XCTAssertEqual(stream.counted.pieces, pieces.count)
    }

    /// The output's clock starts only once the first lead is handed, so the first burst is never late.
    func testTheClockStartsOnceTheFirstLeadIsHanded() {
        let recorder = RecordingOutput()
        let stream = stream(on: recorder)
        stream.start()
        defer { stream.closeNow() }
        XCTAssertGreaterThanOrEqual(recorder.endAtStart ?? 0, Self.lead)
    }

    /// A run's anchor is given in host time; the track's first burst is handed for the stream frame that
    /// time plays at.
    func testARunsHostTimeIsPlacedOnTheStreamsClock() throws {
        let recorder = RecordingOutput()
        let stream = stream(on: recorder, source: try Self.track())
        let at = CMTime(seconds: OpeningSilence.warm + 0.5, preferredTimescale: CMTimeScale(Carrier.rate))
        stream.run(film: .zero, atHostTime: at)
        for clock in stride(from: Int64(0), through: Carrier.frames(OpeningSilence.warm + 1), by: 9_000) {
            recorder.play(to: clock)
            feed(stream)
        }
        let reader = BurstReader(recorder.carrier)
        XCTAssertEqual(reader.faults, [])
        let silent = try XCTUnwrap(reader.bursts.first?.payload)
        let first = try XCTUnwrap(reader.bursts.first { $0.payload != silent })
        XCTAssertEqual(Int64(first.start), Carrier.frames(at))
    }

    /// A run said before the clock starts is placed as it starts, never against a clock at rest.
    func testARunBeforeTheClockStartsIsPlacedOnceItRuns() throws {
        let recorder = RecordingOutput()
        recorder.restsUntilStarted = true
        let stream = stream(on: recorder, source: try Self.track())
        let at = CMTime(seconds: OpeningSilence.warm + 0.5, preferredTimescale: CMTimeScale(Carrier.rate))
        stream.run(film: .zero, atHostTime: at)
        stream.start()
        defer { stream.closeNow() }
        for clock in stride(from: Int64(0), through: Carrier.frames(OpeningSilence.warm + 1), by: 9_000) {
            recorder.play(to: clock)
            feed(stream)
        }
        let reader = BurstReader(recorder.carrier)
        let silent = try XCTUnwrap(reader.bursts.first?.payload)
        let first = try XCTUnwrap(reader.bursts.first { $0.payload != silent }, "the track")
        XCTAssertEqual(Int64(first.start), Carrier.frames(at))
    }

    /// The stream says the host time from which a run loses nothing (the opening's end, before it), and
    /// once that its opening is over, as its clock reaches it.
    func testTheStreamSaysWhenARunLosesNothingAndOnceThatTheOpeningIsOver() {
        let recorder = RecordingOutput()
        let stream = stream(on: recorder)
        let opening = Carrier.frames(OpeningSilence.warm)
        XCTAssertEqual(stream.losesNothingFrom, Carrier.time(opening))
        for clock in stride(from: Int64(0), to: opening, by: 9_000) {
            recorder.play(to: clock)
            feed(stream)
        }
        callbacksRan()
        XCTAssertEqual(told.all, [], "not before the opening's end")
        for clock in [opening, opening + 9_000, opening + 18_000] {
            recorder.play(to: clock)
            feed(stream)
        }
        callbacksRan()
        XCTAssertEqual(told.all, [.openingOver], "once")
    }

    /// A run said before the opening's end: the track joins where the opening ends, and what of it the
    /// opening covers is counted, never lost unsaid.
    func testARunInsideTheOpeningIsCounted() throws {
        let recorder = RecordingOutput()
        let stream = stream(on: recorder, source: try Self.track())
        stream.run(film: .zero, atHostTime: CMTime(seconds: 1, preferredTimescale: CMTimeScale(Carrier.rate)))
        XCTAssertEqual(stream.counted.runLost, Carrier.frames(OpeningSilence.warm) - Carrier.frames(1.0))
    }

    /// The track's source running out where it should play is counted while it lasts, and told to no one:
    /// the line lays the track again by itself, in step, the moment the source has it.
    func testADrySourceIsCountedAndToldToNoOne() throws {
        let recorder = RecordingOutput()
        let packets = try PassthroughClip.packets(PassthroughClip.url("passthrough-eac3.mka")).prefix(8)
        let stream = stream(on: recorder, source: ClipSource(packets.enumerated().map { (Int64($0.offset) * Self.period, $0.element) }))
        let opening = Carrier.frames(OpeningSilence.warm)
        stream.run(film: .zero, atHostTime: Carrier.time(opening))
        for clock in stride(from: Int64(0), through: opening + Carrier.frames(1.0), by: 9_000) {
            recorder.play(to: clock)
            feed(stream)
        }
        callbacksRan()
        XCTAssertEqual(told.all.filter { $0 != .openingOver }, [])
        XCTAssertGreaterThan(stream.counted.dry, 1)
    }

    /// A look that finds less than a piece waiting is counted once, however long it lasts.
    func testAStarvedFeedIsCountedThin() {
        let recorder = RecordingOutput()
        let stream = stream(on: recorder)
        feed(stream)
        recorder.play(to: recorder.end + Self.period)
        feed(stream)
        XCTAssertEqual(stream.counted.thin, 1)
        feed(stream)
        XCTAssertEqual(stream.counted.thin, 1, "filled again, not thin")
    }

    /// The system's own flush: the pieces it took that have not begun to play are handed again whole,
    /// and it's counted; those the clock had reached are a hole of whole periods, never a burst's tail.
    func testWhatTheSystemFlushedIsHandedAgainWholeFromTheClock() {
        let recorder = RecordingOutput()
        let stream = stream(on: recorder)
        feed(stream)
        let before = recorder.pieces
        let flushed = before[1].frame
        let clock = before[3].frame + 10
        recorder.play(to: clock)
        recorder.flush(from: flushed)
        XCTAssertEqual(stream.counted.systemFlushes, 1)
        let expected = before.filter { $0.frame >= clock }
        let again = recorder.pieces.filter { $0.frame >= flushed }.prefix(expected.count)
        XCTAssertFalse(expected.isEmpty)
        XCTAssertEqual(again.map(\.frame), expected.map(\.frame))
        XCTAssertEqual(again.map(\.words), expected.map(\.words))
        XCTAssertEqual(stream.counted.late, 3, "the three flushed pieces the clock had reached")
        XCTAssertEqual(Self.holes(recorder), [3 * Self.period], "they are the hole, whole")
    }

    /// Closing hands nothing more and stops the output only once everything handed has played: the
    /// stream ends on a whole burst.
    func testClosingStopsOnceEverythingHandedHasPlayed() {
        let recorder = RecordingOutput()
        let stream = stream(on: recorder)
        feed(stream)
        let handed = recorder.pieces.count
        let end = recorder.end
        let done = expectation(description: "closed")
        stream.close { done.fulfill() }
        recorder.play(to: end - 1)
        feed(stream)
        XCTAssertFalse(recorder.stopped, "a burst still playing")
        XCTAssertEqual(recorder.pieces.count, handed, "nothing handed after close")
        recorder.play(to: end)
        feed(stream)
        XCTAssertTrue(recorder.stopped)
        wait(for: [done], timeout: 5)
        XCTAssertEqual(Self.holes(recorder), [])
    }

    /// `done` comes on the callbacks queue, never the stream's own, so it may call into the stream.
    func testDoneMayCallIntoTheStream() {
        let recorder = RecordingOutput()
        let stream = stream(on: recorder)
        feed(stream)
        let done = expectation(description: "closed")
        stream.close {
            guard DispatchQueue.getSpecific(key: Self.onCallbacks) == true else {
                return XCTFail("done came on the stream's own queue")
            }
            XCTAssertEqual(stream.counted.pieces, recorder.pieces.count)
            stream.close { done.fulfill() }
        }
        recorder.play(to: recorder.end)
        feed(stream)
        wait(for: [done], timeout: 5)
    }

    /// The feed late by more than the lead: the pieces whose time came while nobody looked are let go
    /// whole and counted, never handed for the output to play from the clock on, and the feed goes on
    /// with a whole burst.
    func testALatePieceIsLetGoWholeNeverHandedInPart() throws {
        let recorder = RecordingOutput()
        let stream = stream(on: recorder)
        feed(stream)
        let before = recorder.pieces.count
        let end = recorder.end
        let clock = end + 3 * Self.period + Self.period / 2
        recorder.play(to: clock)
        feed(stream)
        let after = recorder.pieces.dropFirst(before)
        let first = try XCTUnwrap(after.first)
        XCTAssertTrue(after.allSatisfy { $0.frame >= clock }, "nothing handed starts behind the clock")
        XCTAssertEqual(stream.counted.late, Int((first.frame - end) / Self.period))
        XCTAssertEqual(stream.counted.late, 4)
        XCTAssertEqual(Self.holes(recorder), [4 * Self.period], "the hole the receiver hears: four whole periods")
    }

    /// The output fails: the stream stops it, tells the host once on the callbacks queue, and hands
    /// nothing more.
    func testAFailedOutputClosesTheStreamAndIsToldOnce() {
        let recorder = RecordingOutput()
        let stream = stream(on: recorder)
        feed(stream)
        recorder.answer = .failed("gone")
        recorder.play(to: recorder.end)
        feed(stream)
        feed(stream)
        callbacksRan()
        XCTAssertEqual(told.all, [.failed("gone")])
        XCTAssertTrue(recorder.stopped)
        XCTAssertEqual(recorder.offered, stream.counted.pieces + 1, "nothing offered after the failure")
    }

    /// The output taken from the receiver (the carrier's word): stopped at once, nothing handed after.
    func testClosingNowStopsAtOnce() {
        let recorder = RecordingOutput()
        let stream = stream(on: recorder)
        feed(stream)
        let handed = recorder.pieces.count
        stream.closeNow()
        XCTAssertTrue(recorder.stopped)
        recorder.play(to: recorder.end)
        feed(stream)
        XCTAssertEqual(recorder.pieces.count, handed)
    }

    /// A piece the output is not ready for is counted once and handed first at the next look that
    /// finds it ready: nothing of the line is lost to it.
    func testAPieceTheOutputRefusesIsCountedOnceAndHandedNext() {
        let recorder = RecordingOutput()
        recorder.answer = .full
        let stream = stream(on: recorder)
        feed(stream)
        feed(stream)
        XCTAssertEqual(stream.counted.refused, 1, "one piece, however many looks")
        XCTAssertEqual(stream.counted.pieces, 0)
        recorder.answer = .taken
        feed(stream)
        XCTAssertEqual(recorder.pieces.first?.frame, 0, "the refused piece first")
        XCTAssertEqual(Self.holes(recorder), [])
    }

    /// A refused piece whose time comes while it waits is let go whole, like any late one.
    func testARefusedPieceWhoseTimeCameIsLetGoWhole() {
        let recorder = RecordingOutput()
        recorder.answer = .full
        let stream = stream(on: recorder)
        feed(stream)
        recorder.answer = .taken
        recorder.play(to: Self.period + 10)
        feed(stream)
        XCTAssertTrue(recorder.pieces.allSatisfy { $0.frame >= Self.period + 10 })
        XCTAssertEqual(stream.counted.late, 2)
        XCTAssertEqual(Self.holes(recorder), [2 * Self.period], "the two let go are the hole at the start")
    }

    /// A piece the output was not ready for while the flushed ones were handed again is owed, not lost.
    func testAFlushedPieceTheOutputRefusesIsOwedNotLost() {
        let recorder = RecordingOutput()
        let stream = stream(on: recorder)
        feed(stream)
        let before = recorder.pieces
        recorder.answer = .full
        recorder.flush(from: before[1].frame)
        feed(stream)
        recorder.answer = .taken
        feed(stream)
        let again = recorder.pieces.filter { $0.frame >= before[1].frame }
        XCTAssertEqual(Array(again.prefix(before.count - 1).map(\.frame)), before.dropFirst().map(\.frame))
        XCTAssertEqual(stream.counted.late, 0)
    }

    /// An output that takes nothing it is offered (not ready, or every piece late) for `stuckAfter`
    /// fails the stream, as a failed renderer does, told once: one look sooner, it only counts. Not ready
    /// while it still holds the lead is nothing: nothing was asked of it.
    func testAnOutputThatTakesNothingFailsTheStreamOnceStuck() {
        let recorder = RecordingOutput()
        let stream = stream(on: recorder)
        feed(stream)
        recorder.answer = .full
        var clock: Int64 = 0
        repeat {
            clock += 1000
            recorder.play(to: clock)
            feed(stream)
        } while stream.counted.refused == 0
        // That look was the first to offer a piece and have nothing taken.
        for _ in 2 ..< ReceiverStream.stuckLooks {
            clock += 1000
            recorder.play(to: clock)
            feed(stream)
        }
        callbacksRan()
        XCTAssertEqual(told.all, [], "not yet")
        recorder.play(to: clock + 1000)
        feed(stream)
        callbacksRan()
        XCTAssertEqual(told.all.count, 1)
        guard case .failed(let why) = told.all.first else { return XCTFail("told \(told.all)") }
        XCTAssertTrue(why.contains("stuck"), why)
        XCTAssertTrue(recorder.stopped)
    }

    /// An output whose clock stands (nothing it holds ever plays) fails the stream the same way.
    func testAnOutputWhoseClockStandsFailsTheStreamOnceStuck() {
        let recorder = RecordingOutput()
        let stream = stream(on: recorder)
        feed(stream)
        for _ in 1 ..< ReceiverStream.stuckLooks { feed(stream) }
        callbacksRan()
        XCTAssertEqual(told.all, [], "not yet")
        feed(stream)
        callbacksRan()
        XCTAssertEqual(told.all.count, 1, "failed once: \(told.all)")
        XCTAssertTrue(recorder.stopped)
    }

    /// Past the opening, the earliest host time a run loses nothing from is where what the output holds
    /// ends; a run placed a tenth of a second sooner loses that tenth, counted, and the track joins on
    /// its own place after what was handed, nothing cut.
    func testARunBehindWhatTheOutputHoldsLosesOnlyThatAndIsCounted() throws {
        let recorder = RecordingOutput()
        let stream = stream(on: recorder, source: try Self.track())
        let past = Carrier.frames(OpeningSilence.warm + 1)
        for clock in stride(from: Int64(0), through: past, by: 9_000) {
            recorder.play(to: clock)
            feed(stream)
        }
        let held = recorder.end
        XCTAssertEqual(stream.losesNothingFrom, Carrier.time(held), "where what the output holds ends")
        let tenth = Carrier.frames(0.1)
        stream.run(film: .zero, atHostTime: Carrier.time(held - tenth))
        XCTAssertEqual(stream.counted.runLost, tenth)
        for clock in stride(from: past, through: past + Carrier.frames(1.0), by: 9_000) {
            recorder.play(to: clock)
            feed(stream)
        }
        let reader = BurstReader(recorder.carrier)
        let silent = try XCTUnwrap(reader.bursts.first?.payload)
        let first = try XCTUnwrap(reader.bursts.first { $0.payload != silent }, "the track")
        XCTAssertGreaterThanOrEqual(Int64(first.start), held, "nothing laid where the output already held silence")
        XCTAssertEqual((Int64(first.start) - (held - tenth)) % Self.period, 0, "on its own place")
        XCTAssertEqual(Self.holes(recorder), [])
    }

    /// The clock a picture follows is the output's own.
    func testThePictureFollowsTheOutputsClock() {
        let recorder = RecordingOutput()
        let stream = stream(on: recorder)
        XCTAssertTrue(stream.pictureClock === recorder.outputClock)
    }

    /// An output whose clock passed a piece between the look and the handing answers it late: let go
    /// whole and counted late, never owed or handed again, and the line goes on with its next pieces.
    func testAPieceTheOutputAnswersLateIsLetGoWholeAndTheLineGoesOn() {
        let recorder = RecordingOutput()
        recorder.answer = .late
        let stream = stream(on: recorder)
        feed(stream)
        let late = stream.counted.late
        XCTAssertGreaterThan(late, 0)
        XCTAssertEqual(stream.counted.refused, 0, "not owed")
        XCTAssertEqual(recorder.pieces.count, 0)
        recorder.answer = .taken
        recorder.play(to: Self.period)
        feed(stream)
        XCTAssertEqual(stream.counted.late, late, "nothing let go twice")
        XCTAssertGreaterThanOrEqual(recorder.pieces.first?.frame ?? 0, Int64(late) * Self.period, "the line's next pieces, none handed again")
    }
}
