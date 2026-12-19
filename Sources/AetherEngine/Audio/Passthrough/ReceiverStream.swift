import Foundation
import AVFoundation

/// Where the stream's words go: the renderer on its own synchronizer on a device (`RendererOutput`),
/// a recorder in the tests. Its clock is the stream's: carrier frames played since the stream opened.
protocol ReceiverOutput: AnyObject, Sendable {
    /// The frame playing now: 0 until `start()`.
    var playedFrame: Int64 { get }
    /// The frame that plays at `hostTime` (the host clock's, as a picture's anchor carries it).
    func frame(atHostTime hostTime: CMTime) -> Int64
    /// Words to play from `frame` on; false when the output takes nothing more.
    func enqueue(_ words: Data, at frame: Int64) -> Bool
    /// The system flushed the output by itself: what was handed from the frame it says is gone.
    func onSystemFlush(_ flushed: @escaping @Sendable (Int64) -> Void)
    /// Starts the clock at frame 0, once, with the first lead already handed.
    func start()
    func stop()
}

/// The receiver's one stream while a passed-through title is open (`docs/plans/passthrough-one-stream.md`
/// in HomeTV, piece 2): `BurstLine`'s pieces handed to the output a fixed `lead` ahead of its clock, never
/// stopped, flushed or re-timed by us until it closes, and closed only once everything handed has
/// played, so it ends on a whole burst. The host's words (the track's packets, run, hold, mute, another
/// silence) go to the line through it; a run's anchor is given in host time and placed on the stream's
/// clock here.
///
/// Counts what a listener can't see: the pieces and frames handed over, the looks that found less than
/// a piece waiting (a starving feed is a hole), and the flushes the system made. The session's own events
/// (an interruption, the sound off HDMI) are the carrier's, which closes the stream at once
/// (`closeNow()`).
final class ReceiverStream: @unchecked Sendable {
    struct Counters: Equatable, Sendable {
        var pieces = 0
        var frames: Int64 = 0
        /// Looks that found less than a piece waiting ahead of the clock.
        var thin = 0
        var systemFlushes = 0
        /// Pieces the output refused.
        var refused = 0
    }

    /// How far ahead of the clock the feed keeps the output: far enough that a busy app never starves
    /// it, near enough that a hold is quick.
    static let lead: TimeInterval = 0.2
    /// How often the feed looks.
    static let look: TimeInterval = 0.02

    private let queue = DispatchQueue(label: "aether.passthrough.receiver-stream", qos: .userInteractive)
    private let output: any ReceiverOutput
    private var line: BurstLine
    private let leadFrames = BurstLine.frames(ReceiverStream.lead)
    /// Pieces handed and not yet played, kept to hand again after a flush the system makes.
    private var handed: [BurstLine.Piece] = []
    private var timer: DispatchSourceTimer?
    private var closing: (@Sendable () -> Void)?
    private var closed = false
    private var wasThin = false
    /// A piece the output refused, handed first at the next look so nothing of the line is lost.
    private var waiting: BurstLine.Piece?
    /// The last piece's length: what a look should find waiting at the least.
    private var pieceFrames: Int64 = 0
    private var counters = Counters()

    /// A stream that opens with `pauses` seconds of pause bursts, then `silence` for `opening`
    /// seconds (`OpeningSilence`), on `output`.
    init(silence: SilentFrames.Silence, pauses: TimeInterval, opening: TimeInterval, output: any ReceiverOutput) {
        self.output = output
        line = BurstLine(silence: silence, pauses: pauses, opening: opening)
        output.onSystemFlush { [weak self] frame in
            guard let self else { return }
            queue.async { [weak self] in self?.systemFlushed(from: frame) }
        }
        EngineLog.emit("[Passthrough] stream opened: \(silence.format.rawValue) silence, \(pauses) s of pause bursts, "
                       + "\(opening) s before the track", category: .engine)
    }

    /// Fills the first `lead`, starts the output's clock, then looks every `look` seconds.
    func start() {
        feed()
        output.start()
        queue.sync {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + Self.look, repeating: Self.look, leeway: .milliseconds(2))
            timer.setEventHandler { [weak self] in self?.look() }
            timer.resume()
            self.timer = timer
        }
    }

    // MARK: - The host's words

    func add(_ packet: BurstLine.Packet) { queue.sync { line.add(packet) } }
    func dropTrack() { queue.sync { line.dropTrack() } }
    func hold() { queue.sync { line.hold() } }
    func mute(_ on: Bool) { queue.sync { line.mute(on) } }
    func change(to silence: SilentFrames.Silence, opening: TimeInterval) { queue.sync { line.change(to: silence, opening: opening) } }

    /// The film is at `film` (carrier frames on its clock) at `hostTime`.
    func run(film: Int64, atHostTime hostTime: CMTime) {
        let stream = output.frame(atHostTime: hostTime)
        queue.sync { line.run(from: BurstLine.Anchor(film: film, stream: stream)) }
    }

    var counted: Counters { queue.sync { counters } }

    // MARK: - Closing

    /// Hands nothing more, and stops the output once everything handed has played, so the stream
    /// ends on a whole burst; then `done`.
    func close(_ done: @escaping @Sendable () -> Void) {
        queue.sync {
            guard !closed else { return done() }
            closing = done
            look()
        }
    }

    /// The output is no longer the receiver's (an interruption, the sound off HDMI): stopped at once.
    func closeNow() {
        queue.sync { finish("at once") }
    }

    // MARK: - The feed

    /// One look now, as the feed's timer makes them.
    func feed() {
        queue.sync { look() }
    }

    /// What has played is let go, and pieces are handed until the output holds `lead` ahead of its
    /// clock. Closing, nothing is handed, and the output stops once the clock is past the last.
    private func look() {
        guard !closed else { return }
        let clock = output.playedFrame
        handed.removeAll { $0.start + $0.frames <= clock }
        if let closing {
            if clock >= line.position {
                finish("on a whole burst")
                closing()
            }
            return
        }
        let ahead = (waiting?.start ?? line.position) - clock
        let thin = counters.pieces > 0 && ahead < pieceFrames
        if thin {
            counters.thin += 1
            if !wasThin {
                EngineLog.emit("[Passthrough] stream thin: \(ahead) frames waiting at frame \(clock)", category: .engine)
            }
        }
        wasThin = thin
        while line.position < clock + leadFrames || waiting != nil {
            let piece = waiting ?? line.next()
            guard output.enqueue(piece.bytes, at: piece.start) else {
                if waiting == nil {
                    EngineLog.emit("[Passthrough] stream: the output refused the piece at frame \(piece.start)", category: .engine)
                }
                waiting = piece
                counters.refused += 1
                return
            }
            waiting = nil
            handed.append(piece)
            pieceFrames = piece.frames
            counters.pieces += 1
            counters.frames += piece.frames
        }
    }

    /// The system flushed the output from `frame`: the pieces it took that have not begun to play are
    /// handed again whole; up to the first of them, from the flush or the clock, whichever is later,
    /// the receiver hears a hole, never the tail of a burst.
    private func systemFlushed(from frame: Int64) {
        guard !closed else { return }
        counters.systemFlushes += 1
        let from = max(frame, output.playedFrame)
        let again = handed.filter { $0.start >= from }
        EngineLog.emit("[Passthrough] stream: the system flushed the output from frame \(frame) (#\(counters.systemFlushes)); "
                       + "a hole to frame \(again.first?.start ?? from), \(again.count) pieces handed again", category: .engine)
        for piece in again where !output.enqueue(piece.bytes, at: piece.start) {
            counters.refused += 1
        }
    }

    private func finish(_ how: String) {
        guard !closed else { return }
        closed = true
        timer?.cancel()
        timer = nil
        output.stop()
        EngineLog.emit("[Passthrough] stream closed \(how): \(counters.pieces) pieces, \(counters.frames) frames, "
                       + "\(counters.thin) thin, \(counters.systemFlushes) flushed by the system, \(counters.refused) refused",
                       category: .engine)
    }
}

/// The stream's output on a device: an `AVSampleBufferAudioRenderer` on a synchronizer of its own,
/// started once at rate 1 and stopped only when the stream closes; its words are never spatialized.
final class RendererOutput: ReceiverOutput, @unchecked Sendable {
    private let renderer = AVSampleBufferAudioRenderer()
    private let synchronizer = AVSampleBufferRenderSynchronizer()
    private var flushObserver: NSObjectProtocol?

    private var failureLogged = false

    init() {
        renderer.allowedAudioSpatializationFormats = []
        synchronizer.addRenderer(renderer)
    }

    func start() {
        synchronizer.setRate(1, time: .zero)
    }

    var playedFrame: Int64 { Self.frames(synchronizer.currentTime()) }

    func frame(atHostTime hostTime: CMTime) -> Int64 {
        Self.frames(CMSyncConvertTime(hostTime, from: CMClockGetHostTimeClock(), to: synchronizer.timebase))
    }

    func enqueue(_ words: Data, at frame: Int64) -> Bool {
        if renderer.status == .failed, !failureLogged {
            failureLogged = true
            EngineLog.emit("[Passthrough] stream: the renderer failed: \(renderer.error.map { "\($0)" } ?? "no error given")",
                           category: .engine)
        }
        guard renderer.status != .failed, renderer.isReadyForMoreMediaData,
              let buffer = CarrierSamples.buffer(words, at: frame) else { return false }
        renderer.enqueue(buffer)
        return true
    }

    func onSystemFlush(_ flushed: @escaping @Sendable (Int64) -> Void) {
        flushObserver = NotificationCenter.default.addObserver(
            forName: .AVSampleBufferAudioRendererWasFlushedAutomatically, object: renderer, queue: nil
        ) { note in
            let time = (note.userInfo?[AVSampleBufferAudioRendererFlushTimeKey] as? NSValue)?.timeValue ?? .zero
            flushed(Self.frames(time))
        }
    }

    func stop() {
        if let flushObserver { NotificationCenter.default.removeObserver(flushObserver) }
        flushObserver = nil
        synchronizer.setRate(0, time: synchronizer.currentTime())
        renderer.flush()
        synchronizer.removeRenderer(renderer, at: .invalid)
    }

    private static func frames(_ time: CMTime) -> Int64 {
        guard time.isValid else { return 0 }
        return time.convertScale(Int32(IEC61937Packer.carrierRate), method: .roundHalfAwayFromZero).value
    }
}
