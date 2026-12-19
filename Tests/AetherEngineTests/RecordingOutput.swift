import Foundation
import CoreMedia
@testable import AetherEngine

/// The stream's output in the tests, in place of the renderer: its clock moved by the test, host time
/// mapped to its frames one to one from host time zero, every piece handed kept with the frame it was
/// handed for, and a flush made as the system would make one.
final class RecordingOutput: ReceiverOutput, @unchecked Sendable {
    private let lock = NSLock()
    private var clock: Int64 = 0
    private var handed: [(frame: Int64, words: Data)] = []
    private var flushed: (@Sendable (Int64) -> Void)?
    private(set) var stopped = false
    /// Where what was handed ended when the clock was started; nil until it is.
    private(set) var endAtStart: Int64?
    private var answering = ReceiverOutputAnswer.taken
    /// What it says to each piece offered.
    var answer: ReceiverOutputAnswer {
        get { lock.withLock { answering } }
        set { lock.withLock { answering = newValue } }
    }
    /// The renderer's own way before its clock starts: no host time maps to a frame.
    var restsUntilStarted = false
    private var started = false
    /// How many pieces were offered, taken or not.
    private(set) var offered = 0

    var playedFrame: Int64 { lock.withLock { clock } }
    func play(to frame: Int64) { lock.withLock { clock = frame } }
    /// Host time maps to the stream's frames one to one from host time zero.
    func frame(atHostTime hostTime: CMTime) -> Int64? {
        if restsUntilStarted, !lock.withLock({ started }) { return nil }
        return Carrier.frames(hostTime)
    }
    func hostTime(atFrame frame: Int64) -> CMTime? {
        if restsUntilStarted, !lock.withLock({ started }) { return nil }
        return Carrier.time(frame)
    }
    func enqueue(_ words: Data, at frame: Int64) -> ReceiverOutputAnswer {
        lock.withLock {
            offered += 1
            if answering == .taken { handed.append((frame, words)) }
            return answering
        }
    }
    func onSystemFlush(_ flushed: @escaping @Sendable (Int64) -> Void) { self.flushed = flushed }
    func flush(from frame: Int64) { flushed?(frame) }
    func start() {
        endAtStart = end
        lock.withLock { started = true }
    }
    func stop() { lock.withLock { stopped = true } }

    var pieces: [(frame: Int64, words: Data)] { lock.withLock { handed } }
    /// Where what was handed ends.
    var end: Int64 { pieces.last.map { $0.frame + Int64($0.words.count / Carrier.bytesPerFrame) } ?? 0 }
    /// The words in the order handed, each piece where its frame says.
    var carrier: Data { pieces.reduce(into: Data()) { $0 += $1.words } }
}
