import Foundation
import AVFoundation

/// Where the stream's words go: on a device, by the carrier's shape (`Carrier.output`), the renderer on
/// its own synchronizer (`RendererOutput`) or the system's output unit (`UnitOutput`); a recorder in the
/// tests. Its clock is the stream's: carrier frames played since the stream opened.
protocol ReceiverOutput: AnyObject, Sendable {
    /// The frame playing now: 0 until `start()`.
    var playedFrame: Int64 { get }
    /// The frame that plays at `hostTime` (the host clock's, as a picture's anchor carries it); nil
    /// until `start()`, while the clock rests and no host time maps to a frame.
    func frame(atHostTime hostTime: CMTime) -> Int64?
    /// The host time `frame` plays at; nil until `start()`.
    func hostTime(atFrame frame: Int64) -> CMTime?
    /// Words to play from `frame` on.
    func enqueue(_ words: Data, at frame: Int64) -> ReceiverOutputAnswer
    /// The system flushed the output by itself: what was handed from the frame it says is gone.
    func onSystemFlush(_ flushed: @escaping @Sendable (Int64) -> Void)
    /// Starts the clock at frame 0, once, with the first lead already handed.
    func start()
    func stop()
    /// The clock the output plays on, for a picture to follow (`AVPlayer.sourceClock`).
    var outputClock: CMClock { get }
}

/// What makes the stream's feed look: a timer on the stream's queue on a device (`TimerTicks`), the
/// test's own hand in the tests.
protocol FeedTicks: AnyObject, Sendable {
    /// Calls `look` on `queue` every `every` seconds until `stop()`.
    func start(on queue: DispatchQueue, every: TimeInterval, _ look: @escaping @Sendable () -> Void)
    func stop()
}

/// The feed's looks on a device: a timer on the stream's own queue.
final class TimerTicks: FeedTicks, @unchecked Sendable {
    private var timer: DispatchSourceTimer?

    func start(on queue: DispatchQueue, every: TimeInterval, _ look: @escaping @Sendable () -> Void) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + every, repeating: every, leeway: .milliseconds(2))
        timer.setEventHandler(handler: look)
        timer.resume()
        self.timer = timer
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }
}

/// What an output says to a piece handed to it.
enum ReceiverOutputAnswer: Equatable, Sendable {
    case taken
    /// Not ready for more now; the piece is handed again at the next look.
    case full
    /// The output's clock had already reached the piece's start, so it took none of it: let go whole as
    /// any late piece is, never played from its middle. For an output whose clock can pass a piece
    /// between the stream's look and the handing (`UnitOutput`'s render runs on its own thread).
    case late
    /// The output takes nothing ever again, and why.
    case failed(String)
}

/// The receiver's one stream while a passed-through title is open (`docs/plans/passthrough-one-stream.md`
/// in HomeTV): `BurstLine`'s pieces handed to the output a fixed `lead` ahead of its clock, never
/// stopped, flushed or re-timed by us until it closes, and closed only once everything handed has
/// played, so it ends on a whole burst. The line reads the track from its source as it goes; the host's
/// words (run, hold, mute, another track or silence) go to the line through it; a run's anchor is given in host time and placed on the stream's
/// clock here, once that clock runs. After a close they change nothing.
///
/// It says the earliest host time from which a run loses nothing (`losesNothingFrom`: past the opening
/// and past what the output already holds) and, once, that the opening is over; a run placed sooner is
/// laid from where it can be, and what of the track that leaves out is counted and logged, never lost
/// unsaid. An output that takes nothing, or whose clock stands, for `stuckAfter` fails the stream as a
/// failed renderer does, so the title goes to decoded sound rather than playing silent.
///
/// On a carrier that ends with its track (`Carrier.endsWithItsTrack`) the stream ends behind the track's last
/// packet, or where the host says the title ended: the last burst whole, nothing handed after it, its
/// output playing zeros on the same clock for the picture until it is closed. It never goes on from
/// there: whatever plays next opens a stream of its own, from rest.
///
/// Counts what a listener can't see: the pieces and frames handed over, the looks that found less than
/// a piece waiting (a starving feed is a hole), the flushes the system made, and the pieces laid as
/// silence because the track's source had nothing where it should have played (dry). The session's own events
/// (an interruption, the sound off HDMI) are its owner's (`ReceiverSound`), which closes it at once
/// (`closeNow()`). A failed output closes the stream and is told once.
///
/// Every call is safe from any thread but the stream's own queue; what it tells (`Event`, `close`'s
/// `done`) comes on the `events` queue given at `init`, so it may call into it.
final class ReceiverStream: @unchecked Sendable {
    /// What the stream tells its owner.
    enum Event: Equatable, Sendable {
        /// The opening's silence has played to its end: a run said now loses nothing to it. Once an
        /// opening (again after `change`).
        case openingOver
        /// The output failed and the stream has closed, and why: once.
        case failed(String)
    }

    struct Counters: Equatable, Sendable {
        var pieces = 0
        var frames: Int64 = 0
        /// Looks that found less than a piece waiting ahead of the clock.
        var thin = 0
        /// Pieces whose time had come before they could be handed (the feed late, the output full,
        /// the system's flush), let go whole: a hole, never a burst's tail.
        var late = 0
        var systemFlushes = 0
        /// Pieces the output was not ready for, each counted once however many looks it waits.
        var refused = 0
        /// Pieces laid as silence where the track should have played, for want of its packets.
        var dry = 0
        /// Frames of the track that runs placed where they could no longer be laid (inside the opening,
        /// or inside what the output already held), laid as silence.
        var runLost: Int64 = 0

        /// Every count, for the log.
        var summary: String {
            "\(pieces) pieces, \(frames) frames, \(thin) thin, \(late) late, \(systemFlushes) flushed by the system, "
                + "\(refused) refused, \(dry) dry, \(runLost * 1000 / Int64(Carrier.rate)) ms lost to runs"
        }
    }

    /// How far ahead of the clock the feed keeps the output: far enough that a busy app never starves
    /// it, near enough that a hold is quick.
    static let lead: TimeInterval = 0.2
    /// How often the feed looks.
    static let look: TimeInterval = 0.02
    /// How long an output may take nothing it is offered, or stand with its clock still, before the
    /// stream fails: the receiver goes silent three seconds at any missing burst, so past two seconds the
    /// title would play silent.
    static let stuckAfter: TimeInterval = 2
    /// `stuckAfter` in looks.
    static let stuckLooks = Int(stuckAfter / look)

    private let queue = DispatchQueue(label: "aether.passthrough.receiver-stream", qos: .userInteractive)
    private let events: DispatchQueue
    private let ticks: any FeedTicks
    private let tell: @Sendable (Event) -> Void
    private let output: any ReceiverOutput
    private var line: BurstLine
    private let leadFrames = Carrier.frames(ReceiverStream.lead)
    /// Pieces handed and not yet played, kept to hand again after a flush the system makes.
    private var handed: [BurstLine.Piece] = []
    /// Pieces owed to the output before the line's next, oldest first: one it was not ready for, or
    /// what the system flushed.
    private var owed: [BurstLine.Piece] = []
    /// Whether the first owed piece was refused already, so it is counted once.
    private var firstOwedRefused = false
    private var closing: (@Sendable () -> Void)?
    private var closed = false
    private var wasThin = false
    private var wasLate = false
    private var wasDry = false
    private var endLogged = false
    private var openingOverTold = false
    /// Looks in a row that found the output taking nothing it was offered, or its clock standing.
    private var stalledLooks = 0
    private var lastClock: Int64?
    /// The last piece's length: what a look should find waiting at the least.
    private var pieceFrames: Int64 = 0
    private var counters = Counters()
    /// A run said and not yet placed on the stream's clock: the film's place, in carrier frames, and
    /// the host time it plays at. Placed as soon as the output's clock runs.
    private var unplacedRun: (film: Int64, hostTime: CMTime)?

    /// A stream of `source`'s track that opens with `silence` for `opening` seconds (`OpeningSilence`),
    /// on `output`, its feed looking at `ticks`; what it tells goes to `tell`, on `events`.
    init(silence: SilentFrames.Silence, source: any TrackSource, opening: TimeInterval,
         output: any ReceiverOutput, ticks: any FeedTicks, events: DispatchQueue, tell: @escaping @Sendable (Event) -> Void) {
        self.output = output
        self.ticks = ticks
        self.events = events
        self.tell = tell
        line = BurstLine(silence: silence, source: source, opening: opening)
        output.onSystemFlush { [weak self] frame in
            guard let self else { return }
            queue.async { [weak self] in self?.systemFlushed(from: frame) }
        }
        EngineLog.emit("[Passthrough] stream opened: \(silence.format.rawValue) silence, \(opening) s before the track",
                       category: .engine)
    }

    /// Fills the first `lead`, starts the output's clock, then looks at every tick.
    func start() {
        queue.sync {
            look()
            guard !closed else { return }
            output.start()
            placeRun()
            ticks.start(on: queue, every: Self.look) { [weak self] in self?.look() }
        }
    }

    // MARK: - The host's words

    func hold() {
        word {
            $0.unplacedRun = nil
            $0.line.hold()
        }
    }
    func mute(_ on: Bool) { word { $0.line.mute(on) } }
    /// The title has played to its end: the stream ends here, or on a carrier that goes on past its track
    /// holds in its silence.
    func titleEnded() {
        word {
            $0.unplacedRun = nil
            if $0.line.carrier.endsWithItsTrack { $0.line.end() } else { $0.line.hold() }
        }
    }
    /// Whether the stream has ended with its track: no word changes it any more but a close.
    var hasEnded: Bool { queue.sync { line.hasEnded } }
    /// Another track in the same silence, held: read from `source` from the next run. Its opening is
    /// told again once the stream is past it, as for any new track.
    func read(from source: any TrackSource) {
        word {
            $0.unplacedRun = nil
            $0.line.read(from: source)
            $0.openingOverTold = false
        }
    }

    /// Another track whose silence differs, held: its silence from the next piece, its track from
    /// `source` no sooner than `opening` seconds from there.
    func change(to silence: SilentFrames.Silence, source: any TrackSource, opening: TimeInterval) {
        word {
            $0.unplacedRun = nil
            $0.line.change(to: silence, source: source, opening: opening)
            $0.openingOverTold = false
        }
    }

    /// The earliest host time from which a run loses nothing: past the opening and past what the
    /// output already holds; nil until the clock runs.
    var losesNothingFrom: CMTime? {
        queue.sync { output.hostTime(atFrame: max(line.trackMayStart, line.position)) }
    }

    /// The clock the output plays on, for the picture to follow.
    var pictureClock: CMClock { output.outputClock }

    /// The film is at `film` at `hostTime`: placed on the stream's clock now if it runs, else as it starts.
    func run(film: CMTime, atHostTime hostTime: CMTime) {
        word {
            $0.unplacedRun = (Carrier.frames(film), hostTime)
            $0.placeRun()
        }
    }

    /// A host's word, on the queue, unless the stream has closed or ended.
    private func word(_ change: (ReceiverStream) -> Void) {
        queue.sync {
            guard !closed, !line.hasEnded else { return }
            change(self)
        }
    }

    private func placeRun() {
        guard let run = unplacedRun, let stream = output.frame(atHostTime: run.hostTime) else { return }
        unplacedRun = nil
        let lost = line.run(from: BurstLine.Anchor(film: run.film, stream: stream))
        counters.runLost += lost
        EngineLog.emit("[Passthrough] stream: run from film \(String(format: "%.3f", CMTimeGetSeconds(Carrier.time(run.film)))) s, "
                       + "\(lost * 1000 / Int64(Carrier.rate)) ms of the track lost (laid as silence: the opening, or what the "
                       + "output held)", category: .engine)
    }

    var counted: Counters { queue.sync { counters } }

    /// Where the stream places the film at `hostTime`: the track's place there under the last run; nil
    /// while held or before the clock runs.
    func film(atHostTime hostTime: CMTime) -> CMTime? {
        queue.sync {
            guard let anchor = line.anchor, let frame = output.frame(atHostTime: hostTime) else { return nil }
            return Carrier.time(anchor.film + frame - anchor.stream)
        }
    }

    // MARK: - Closing

    /// Hands nothing more, and stops the output once everything handed has played, so the stream
    /// ends on a whole burst; then `done`, on `callbacks`. Closed already, `done` comes at once.
    func close(_ done: @escaping @Sendable () -> Void) {
        queue.sync {
            guard !closed else { return events.async(execute: done) }
            closing = done
            look()
        }
    }

    /// The output is no longer the receiver's (an interruption, the sound off HDMI): stopped at once.
    func closeNow() {
        queue.sync { finish("at once") }
    }

    // MARK: - The feed

    /// What has played is let go, and pieces are handed until the output holds `lead` ahead of its
    /// clock: what is owed first, then the line's next. Closing, nothing is handed, and the output stops
    /// once the clock is past the last.
    private func look() {
        guard !closed else { return }
        placeRun()
        let clock = output.playedFrame
        handed.removeAll { $0.start + $0.frames <= clock }
        if !openingOverTold, output.hostTime(atFrame: clock) != nil, clock >= line.trackMayStart {
            openingOverTold = true
            events.async { [tell] in tell(.openingOver) }
        }
        if closing != nil {
            if clock >= line.position { finish("on a whole burst") }
            return
        }
        let clockMoved = lastClock.map { clock != $0 } ?? true
        lastClock = clock
        var wanted = false
        var took = false
        defer { stalled(wanted: wanted, took: took, clockMoved: clockMoved, at: clock) }
        let ahead = (owed.first?.start ?? line.position) - clock
        let thin = counters.pieces > 0 && ahead < pieceFrames && !line.hasEnded
        if thin {
            counters.thin += 1
            if !wasThin {
                EngineLog.emit("[Passthrough] stream thin: \(ahead) frames waiting at frame \(clock)", category: .engine)
            }
        }
        wasThin = thin
        while !owed.isEmpty || line.position < clock + leadFrames {
            let wasOwed = !owed.isEmpty
            guard let piece = wasOwed ? owed.removeFirst() : line.next() else { return logTheEnd() }
            wanted = true
            let refusedBefore = wasOwed && firstOwedRefused
            firstOwedRefused = false
            guard Self.mayHand(piece, at: clock) else {
                letGoLate(piece, at: clock)
                continue
            }
            switch output.enqueue(piece.bytes, at: piece.start) {
            case .taken:
                took = true
                wasLate = false
                countDry(piece)
                handed.append(piece)
                pieceFrames = piece.frames
                counters.pieces += 1
                counters.frames += piece.frames
            case .full:
                owed.insert(piece, at: 0)
                firstOwedRefused = true
                if !refusedBefore {
                    counters.refused += 1
                    EngineLog.emit("[Passthrough] stream: the output was not ready for the piece at frame \(piece.start)",
                                   category: .engine)
                }
                return
            case .late:
                letGoLate(piece, at: clock)
            case .failed(let why):
                fail(why)
                return
            }
        }
    }

    private func logTheEnd() {
        guard !endLogged else { return }
        endLogged = true
        EngineLog.emit("[Passthrough] stream: the track has ended, its last burst whole at frame \(line.position); zeros from there",
                       category: .engine)
    }

    private func countDry(_ piece: BurstLine.Piece) {
        if piece.dry {
            counters.dry += 1
            if !wasDry {
                EngineLog.emit("[Passthrough] stream dry: the track had nothing to lay at frame \(piece.start); it goes on "
                               + "in step with the picture as soon as the source has it", category: .engine)
            }
        }
        wasDry = piece.dry
    }

    /// Whether `piece` may still be handed with the output's clock at `clock`: only while the clock has
    /// not gone into it, since an output plays a late piece from the clock on, and the receiver would
    /// hear the tail of a burst with no preamble. A piece starting where the clock stands is in time:
    /// before `start()` the clock rests at 0, where the first piece starts. The one rule for the feed,
    /// a piece owed, and a flush.
    /// Counts a look that offered and had nothing taken, or found the clock where it was, and fails the
    /// stream once `stuckLooks` come in a row; a look that hands a piece with the clock moving clears it.
    private func stalled(wanted: Bool, took: Bool, clockMoved: Bool, at clock: Int64) {
        guard !closed else { return }
        guard (wanted && !took) || !clockMoved else {
            stalledLooks = 0
            return
        }
        stalledLooks += 1
        if stalledLooks >= Self.stuckLooks {
            fail("stuck: the output took nothing, or its clock stood at frame \(clock), for \(Self.stuckAfter) s")
        }
    }

    private static func mayHand(_ piece: BurstLine.Piece, at clock: Int64) -> Bool {
        piece.start >= clock
    }

    private func letGoLate(_ piece: BurstLine.Piece, at clock: Int64) {
        counters.late += 1
        if !wasLate {
            wasLate = true
            EngineLog.emit("[Passthrough] stream late: the piece at frame \(piece.start) let go whole at frame \(clock)",
                           category: .engine)
        }
    }

    /// The system flushed the output from `frame`: what it took is owed again, whole pieces only, and
    /// the next look hands what is still in time and lets go, as late, what the clock has reached.
    ///
    /// Not known, and not heard: a look between the system's flush and this notice has handed the
    /// line's next pieces after the flush, and they are owed again here, so the output is handed them
    /// twice, the second time behind pieces of a later time. What the renderer plays then is unknown;
    /// the device proof is where it shows, as `systemFlushes` beside what the receiver did.
    private func systemFlushed(from frame: Int64) {
        guard !closed else { return }
        counters.systemFlushes += 1
        let again = handed.filter { $0.start >= frame }
        handed.removeAll { $0.start >= frame }
        owed = again + owed
        firstOwedRefused = false
        EngineLog.emit("[Passthrough] stream: the system flushed the output from frame \(frame) (#\(counters.systemFlushes)); "
                       + "\(again.count) pieces owed again", category: .engine)
        look()
    }

    /// The output failed: the stream closes, and the host is told once, so it can play the sound
    /// another way.
    private func fail(_ why: String) {
        guard !closed else { return }
        EngineLog.emit("[Passthrough] stream: the output failed: \(why)", category: .engine)
        finish("as its output failed")
        events.async { [tell] in tell(.failed(why)) }
    }

    private func finish(_ how: String) {
        guard !closed else { return }
        closed = true
        ticks.stop()
        output.stop()
        if let closing {
            self.closing = nil
            events.async(execute: closing)
        }
        EngineLog.emit("[Passthrough] stream closed \(how): \(counters.summary)", category: .engine)
    }
}

/// The two-channel shape's output (`Carrier.Output.renderer`): an `AVSampleBufferAudioRenderer` on a synchronizer of its own,
/// started once at rate 1 and stopped only when the stream closes; its words are never spatialized.
final class RendererOutput: ReceiverOutput, @unchecked Sendable {
    private let renderer = AVSampleBufferAudioRenderer()
    private let synchronizer = AVSampleBufferRenderSynchronizer()
    private var flushObserver: NSObjectProtocol?
    private let lock = NSLock()
    private var running = false
    /// The device's audio output clock, which the synchronizer runs on once an audio renderer is on it.
    let outputClock: CMClock

    init() {
        renderer.allowedAudioSpatializationFormats = []
        synchronizer.addRenderer(renderer)
        outputClock = AudioOutputClock.make()
    }

    func start() {
        synchronizer.setRate(1, time: .zero)
        lock.withLock { running = true }
    }

    var playedFrame: Int64 { Carrier.frames(synchronizer.currentTime()) }

    func frame(atHostTime hostTime: CMTime) -> Int64? {
        guard lock.withLock({ running }) else { return nil }
        return Carrier.frames(CMSyncConvertTime(hostTime, from: CMClockGetHostTimeClock(), to: synchronizer.timebase))
    }

    func hostTime(atFrame frame: Int64) -> CMTime? {
        guard lock.withLock({ running }) else { return nil }
        return CMSyncConvertTime(Carrier.time(frame), from: synchronizer.timebase, to: CMClockGetHostTimeClock())
    }

    func enqueue(_ words: Data, at frame: Int64) -> ReceiverOutputAnswer {
        if renderer.status == .failed {
            return .failed(renderer.error.map { "\($0)" } ?? "the renderer failed, no error given")
        }
        guard renderer.isReadyForMoreMediaData else { return .full }
        guard let buffer = CarrierSamples.buffer(words, at: frame) else {
            return .failed("no sample buffer could be made for the carrier")
        }
        renderer.enqueue(buffer)
        return .taken
    }

    func onSystemFlush(_ flushed: @escaping @Sendable (Int64) -> Void) {
        flushObserver = NotificationCenter.default.addObserver(
            forName: .AVSampleBufferAudioRendererWasFlushedAutomatically, object: renderer, queue: nil
        ) { note in
            let time = (note.userInfo?[AVSampleBufferAudioRendererFlushTimeKey] as? NSValue)?.timeValue ?? .zero
            flushed(Carrier.frames(time))
        }
    }

    func stop() {
        if let flushObserver { NotificationCenter.default.removeObserver(flushObserver) }
        flushObserver = nil
        lock.withLock { running = false }
        synchronizer.setRate(0, time: synchronizer.currentTime())
        renderer.flush()
        synchronizer.removeRenderer(renderer, at: .invalid)
    }
}

/// The device's audio output clock (`CMAudioClock`), which a picture follows so it runs at the rate the
/// receiver's stream is played at; the host's clock on the Mac, where there is none.
enum AudioOutputClock {
    static func make() -> CMClock {
        #if os(macOS)
        return CMClockGetHostTimeClock()
        #else
        var made: CMClock?
        guard CMAudioClockCreate(allocator: kCFAllocatorDefault, clockOut: &made) == noErr, let made else {
            return CMClockGetHostTimeClock()
        }
        return made
        #endif
    }
}
