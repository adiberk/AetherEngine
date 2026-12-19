import XCTest
import CoreMedia
@testable import AetherEngine

/// The stream on a recorder in place of the renderer: its clock moved by the test, every piece handed
/// kept with the frame it was handed for, and a flush made as the system would make one. Nothing waits
/// on a real duration; each look is the feed's own (`feed()`), as its timer would make it.
final class ReceiverStreamTests: XCTestCase {
    private final class Recorder: ReceiverOutput, @unchecked Sendable {
        private let lock = NSLock()
        private var clock: Int64 = 0
        private var handed: [(frame: Int64, words: Data)] = []
        private var flushed: (@Sendable (Int64) -> Void)?
        private(set) var stopped = false
        /// Where what was handed ended when the clock was started; nil until it is.
        private(set) var endAtStart: Int64?
        var takes = true

        var playedFrame: Int64 { lock.withLock { clock } }
        func play(to frame: Int64) { lock.withLock { clock = frame } }
        /// Host time maps to the stream's frames one to one from host time zero.
        func frame(atHostTime hostTime: CMTime) -> Int64 {
            hostTime.convertScale(Int32(IEC61937Packer.carrierRate), method: .roundHalfAwayFromZero).value
        }
        func enqueue(_ words: Data, at frame: Int64) -> Bool {
            lock.withLock {
                guard takes else { return false }
                handed.append((frame, words))
                return true
            }
        }
        func onSystemFlush(_ flushed: @escaping @Sendable (Int64) -> Void) { self.flushed = flushed }
        func flush(from frame: Int64) { flushed?(frame) }
        func start() { endAtStart = end }
        func stop() { lock.withLock { stopped = true } }

        var pieces: [(frame: Int64, words: Data)] { lock.withLock { handed } }
        /// Where what was handed ends.
        var end: Int64 { pieces.last.map { $0.frame + Int64($0.words.count / IEC61937Packer.bytesPerFrame) } ?? 0 }
        /// The words in the order handed, each piece where its frame says.
        var carrier: Data { pieces.reduce(into: Data()) { $0 += $1.words } }
    }

    private static let silence = SilentFrames.silence(for: .dolbyDigitalPlus, like: SilentFrames.dolbyDigitalPlus51)!
    private static let lead = BurstLine.frames(ReceiverStream.lead)
    private static let period = Int64(6144)

    private func stream(on recorder: Recorder) -> ReceiverStream {
        ReceiverStream(silence: Self.silence, pauses: 0, opening: OpeningSilence.warm, output: recorder)
    }

    /// Each look hands pieces end to end until the output holds `lead` ahead of its clock, no more.
    func testTheFeedKeepsTheLeadAheadOfItsClockWithPiecesEndToEnd() {
        let recorder = Recorder()
        let stream = stream(on: recorder)
        for clock in stride(from: Int64(0), through: 200_000, by: 9_000) {
            recorder.play(to: clock)
            stream.feed()
            XCTAssertGreaterThanOrEqual(recorder.end, clock + Self.lead, "at \(clock)")
            XCTAssertLessThan(recorder.end, clock + Self.lead + Self.period, "at \(clock): no more than the lead and a piece")
        }
        let pieces = recorder.pieces
        for (last, next) in zip(pieces, pieces.dropFirst()) {
            XCTAssertEqual(next.frame, last.frame + Int64(last.words.count / IEC61937Packer.bytesPerFrame), "end to end")
        }
        XCTAssertEqual(BurstReader(recorder.carrier).faults, [])
        XCTAssertEqual(stream.counted.thin, 0)
        XCTAssertEqual(stream.counted.pieces, pieces.count)
    }

    /// The output's clock starts only once the first lead is handed, so the first burst is never late.
    func testTheClockStartsOnceTheFirstLeadIsHanded() {
        let recorder = Recorder()
        let stream = stream(on: recorder)
        stream.start()
        defer { stream.closeNow() }
        XCTAssertGreaterThanOrEqual(recorder.endAtStart ?? 0, Self.lead)
    }

    /// A run's anchor is given in host time; the track's first burst is handed for the stream frame that
    /// time plays at.
    func testARunsHostTimeIsPlacedOnTheStreamsClock() throws {
        let recorder = Recorder()
        let stream = stream(on: recorder)
        let packets = try PassthroughClip.packets(PassthroughClip.url("passthrough-eac3.mka"))
        for (k, packet) in packets.enumerated() {
            stream.add(BurstLine.Packet(film: Int64(k) * Self.period, data: packet))
        }
        let at = CMTime(seconds: OpeningSilence.warm + 0.5, preferredTimescale: CMTimeScale(IEC61937Packer.carrierRate))
        stream.run(film: 0, atHostTime: at)
        for clock in stride(from: Int64(0), through: BurstLine.frames(OpeningSilence.warm + 1), by: 9_000) {
            recorder.play(to: clock)
            stream.feed()
        }
        let reader = BurstReader(recorder.carrier)
        XCTAssertEqual(reader.faults, [])
        let silent = try XCTUnwrap(reader.bursts.first?.payload)
        let first = try XCTUnwrap(reader.bursts.first { $0.payload != silent })
        XCTAssertEqual(Int64(first.start), recorder.frame(atHostTime: at))
    }

    /// A look that finds less than a piece waiting is counted once, however long it lasts.
    func testAStarvedFeedIsCountedThin() {
        let recorder = Recorder()
        let stream = stream(on: recorder)
        stream.feed()
        recorder.play(to: recorder.end + Self.period)
        stream.feed()
        XCTAssertEqual(stream.counted.thin, 1)
        stream.feed()
        XCTAssertEqual(stream.counted.thin, 1, "filled again, not thin")
    }

    /// The system's own flush: the pieces it took that have not begun to play are handed again whole,
    /// and it's counted; one the clock is already inside is a hole, never a burst's tail.
    func testWhatTheSystemFlushedIsHandedAgainWholeFromTheClock() {
        let recorder = Recorder()
        let stream = stream(on: recorder)
        stream.feed()
        let before = recorder.pieces
        let flushed = before[1].frame + 100
        let clock = before[3].frame + 10
        recorder.play(to: clock)
        recorder.flush(from: flushed)
        XCTAssertEqual(stream.counted.systemFlushes, 1)
        let again = recorder.pieces.dropFirst(before.count)
        let expected = before.filter { $0.frame >= clock }
        XCTAssertFalse(expected.isEmpty)
        XCTAssertEqual(again.map(\.frame), expected.map(\.frame))
        XCTAssertEqual(again.map(\.words), expected.map(\.words))
    }

    /// Closing hands nothing more and stops the output only once everything handed has played: the
    /// stream ends on a whole burst.
    func testClosingStopsOnceEverythingHandedHasPlayed() {
        let recorder = Recorder()
        let stream = stream(on: recorder)
        recorder.play(to: 5000)
        stream.feed()
        let handed = recorder.pieces.count
        let end = recorder.end
        let done = expectation(description: "closed")
        stream.close { done.fulfill() }
        recorder.play(to: end - 1)
        stream.feed()
        XCTAssertFalse(recorder.stopped, "a burst still playing")
        XCTAssertEqual(recorder.pieces.count, handed, "nothing handed after close")
        recorder.play(to: end)
        stream.feed()
        XCTAssertTrue(recorder.stopped)
        wait(for: [done], timeout: 0)
        XCTAssertEqual(BurstReader(recorder.carrier).faults, [])
    }

    /// The output taken from the receiver (the carrier's word): stopped at once, nothing handed after.
    func testClosingNowStopsAtOnce() {
        let recorder = Recorder()
        let stream = stream(on: recorder)
        stream.feed()
        let handed = recorder.pieces.count
        stream.closeNow()
        XCTAssertTrue(recorder.stopped)
        recorder.play(to: recorder.end)
        stream.feed()
        XCTAssertEqual(recorder.pieces.count, handed)
    }

    /// A piece the output refuses is counted and handed first when it takes again: nothing of the line
    /// is lost to it.
    func testAPieceTheOutputRefusesIsCountedAndHandedNext() {
        let recorder = Recorder()
        recorder.takes = false
        let stream = stream(on: recorder)
        stream.feed()
        XCTAssertEqual(stream.counted.refused, 1)
        XCTAssertEqual(stream.counted.pieces, 0)
        recorder.takes = true
        stream.feed()
        XCTAssertEqual(recorder.pieces.first?.frame, 0, "the refused piece first")
        XCTAssertEqual(BurstReader(recorder.carrier).faults, [])
    }
}
