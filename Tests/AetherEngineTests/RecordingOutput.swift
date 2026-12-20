import Foundation
import CoreMedia
@testable import AetherEngine

/// The stream's output in the tests, in place of the renderer: its clock moved by the test, host time
/// mapped to its frames one to one from host time zero, every piece handed kept with the frame it was
/// handed for, and a flush made as the system would make one (what was handed from its frame is gone).
/// What it plays (`carrier`) lays each piece at its own frame, zeros wherever nothing was handed, so a
/// hole is heard as the receiver would hear it; a piece handed over one still held is listed
/// (`overlaps`), never silently summed.
final class RecordingOutput: ReceiverOutput, @unchecked Sendable {
    private let lock = NSLock()
    /// Written "output stopped" when it stops, beside whatever else a test writes there.
    let log: StepLog?
    let outputClock = CMClockGetHostTimeClock()

    /// Whether its frames follow the host's clock from the moment it starts, as a renderer's do (no host
    /// time maps to a frame before then), rather than from host time zero with a clock the test moves.
    let playsOnTheHostClock: Bool
    private var startedAt = CMTime.zero
    /// The host time at its frame 0: zero, or when it started on the host's clock.
    var origin: CMTime { lock.withLock { startedAt } }

    /// The shape of the words it is handed.
    let shape: Carrier

    init(log: StepLog? = nil, shape: Carrier = .twoChannel, playsOnTheHostClock: Bool = false) {
        self.log = log
        self.shape = shape
        self.playsOnTheHostClock = playsOnTheHostClock
        restsUntilStarted = playsOnTheHostClock
    }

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
    /// Host time maps to the stream's frames one to one from `origin`.
    func frame(atHostTime hostTime: CMTime) -> Int64? {
        if restsUntilStarted, !lock.withLock({ started }) { return nil }
        return Carrier.frames(CMTimeSubtract(hostTime, origin))
    }
    func hostTime(atFrame frame: Int64) -> CMTime? {
        if restsUntilStarted, !lock.withLock({ started }) { return nil }
        return CMTimeAdd(Carrier.time(frame), origin)
    }
    func enqueue(_ words: Data, at frame: Int64) -> ReceiverOutputAnswer {
        lock.withLock {
            offered += 1
            if answering == .taken { handed.append((frame, words)) }
            return answering
        }
    }
    func onSystemFlush(_ flushed: @escaping @Sendable (Int64) -> Void) { self.flushed = flushed }
    /// The system's flush: everything handed from `frame` is gone (a piece it falls inside keeps only
    /// what comes before it), then the stream is told.
    func flush(from frame: Int64) {
        lock.withLock {
            handed = handed.compactMap { piece in
                guard piece.frame < frame else { return nil }
                let keep = Int(frame - piece.frame) * shape.bytesPerFrame
                return keep >= piece.words.count ? piece : (piece.frame, piece.words.prefix(keep))
            }
        }
        flushed?(frame)
    }
    func start() {
        endAtStart = end
        lock.withLock {
            started = true
            if playsOnTheHostClock { startedAt = CMClockGetTime(CMClockGetHostTimeClock()) }
        }
    }
    func stop() {
        lock.withLock { stopped = true }
        log?.add("output stopped")
    }

    var pieces: [(frame: Int64, words: Data)] { lock.withLock { handed } }
    /// Where what was handed ends.
    var end: Int64 { pieces.map { $0.frame + shape.frames(bytes: $0.words.count) }.max() ?? 0 }
    /// What the output plays from frame 0: each piece at its own frame, zeros where nothing was handed.
    var carrier: Data {
        var laid = Data(count: Int(end) * shape.bytesPerFrame)
        for piece in pieces {
            let at = Int(piece.frame) * shape.bytesPerFrame
            laid.replaceSubrange(at..<(at + piece.words.count), with: piece.words)
        }
        return laid
    }
    /// The frames at which a piece was handed over one handed before it and still held.
    var overlaps: [Int64] {
        let held = pieces
        return held.enumerated().compactMap { index, piece in
            held[..<index].contains { $0.frame < piece.frame + shape.frames(bytes: piece.words.count) && piece.frame < $0.frame + shape.frames(bytes: $0.words.count) }
                ? piece.frame : nil
        }
    }
}
