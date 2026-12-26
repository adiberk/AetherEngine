import Foundation
import CoreMedia
#if os(iOS) || os(tvOS)
import AVFAudio
#endif

/// What a host that plays a passed-through title's picture says to the title's sound, and hears back.
/// The host is the conductor: it says where the film is and when it stops; everything about the
/// receiver (the verdict, the reset, the carrier, the stream, its opening, keeping it open between
/// titles, the lip-sync offset) is the sound's.
///
/// Every word is taken in the order said. `open`, `close` and `outputChanged` change what plays: each is
/// handed over as a turn at the call (so the order said is the order they run in), and each runs to its
/// end (a reset, a stream ending on a whole burst) before the next; `run`, `hold`, `mute` and
/// `setLipSync` go to the stream at once. Heard, on a queue
/// of the sound's own: the opening is over, and "this title goes to decoded sound at its place", with
/// why. A source that runs dry is the stream's to count and log: its line lays the track again, in step,
/// as soon as the source has it.
protocol PassedThroughSound: AnyObject, Sendable {
    /// The one verdict for `track`: the track itself (confirmed, packs, has silence), then the carrier.
    /// Sent, its stream is open in its silence, read from `source`, and `heard` hears what follows; a
    /// stream open already goes on into it (the next title, another track: no reset) while the track rides
    /// its carrier's shape; a track of the other shape (`AudioPassthrough.carrier(for:)`: eight channels or two)
    /// ends it, and its own opens from rest. A stream that
    /// opens from rest always opens behind the receiver's reset (`ReceiverReset`), before the carrier
    /// is asked, while the sound leaves by HDMI; a track that decodes anyway never runs it. Refused, a stream kept open from the last title has ended on a
    /// whole burst and the carrier is given back before this returns, so decoded sound may start at
    /// once. A `close` said after it means no stream opens, and the answer is for a player already gone.
    /// `answer` hears the verdict once the turn has run.
    func open(_ track: PassthroughTrack, source: any TrackSource, asked: AudioPassthrough,
              heard: @escaping @Sendable (ReceiverSoundHeard) -> Void,
              answer: @escaping @Sendable (StreamVerdict) -> Void)
    /// The film is at `film` at `hostTime` (a start, a resume, a seek's landing). A run whose host time
    /// is earlier than `losesNothingFrom` loses the difference, laid as silence and counted.
    func run(film: CMTime, atHostTime hostTime: CMTime)
    /// Silence from the next burst that can still change: a pause, a seek, a stall.
    func hold()
    /// The title has played to its end (`ReceiverStream.titleEnded()`).
    func titleEnded()
    /// Whether the stream open has ended with its track: nothing plays in it again, so what plays next
    /// needs it closed first. False with no stream open.
    var hasEnded: Bool { get }
    /// The track's silence in its place while the film's time goes on.
    func mute(_ on: Bool)
    /// The lip-sync offset, added to every anchor from the next run: positive puts the sound later.
    func setLipSync(_ offset: CMTime)
    /// The earliest host time from which a run loses nothing of the track, true when read: past the
    /// opening's silence and past what the output already holds. Nil with no stream open, or before its
    /// clock runs.
    var losesNothingFrom: CMTime? { get }
    /// The clock the stream's output plays on, for the picture to follow (`AVPlayer.sourceClock`), so
    /// picture and sound never drift apart. Nil with no stream open.
    var pictureClock: CMClock? { get }
    /// Where the stream places the film at `hostTime` (the lip-sync offset taken back out), so a host can
    /// say how far its picture is from the sound; nil with no stream open or while held.
    func film(atHostTime hostTime: CMTime) -> CMTime?
    /// The open stream's counts so far (the holes a listener can't see among them); nil with none open.
    var counted: ReceiverStream.Counters? { get }
    /// The route changed: the carrier is asked again; refused, the stream stops at once, the carrier
    /// is given back, and the title goes to decoded sound.
    func outputChanged()
    /// The player goes: the stream ends on a whole burst (at once past `closeWithin`), then the carrier
    /// is given back; the turn, for whoever must wait for it to end.
    @discardableResult func close() -> Task<Void, Never>
    /// Whether an open said now of a track riding `shape` would open from rest behind the receiver's
    /// reset, as the open's own turn decides it: no stream of this player's open on that shape (or a
    /// close said since its last open) and the sound leaving by HDMI. False while its own stream goes on
    /// into the next open.
    func opensFromRest(on shape: Carrier) -> Bool
}

/// What a host hears from a passed-through title's sound.
enum ReceiverSoundHeard: Equatable, Sendable {
    /// The opening's silence has played: a run said now loses nothing to it.
    case openingOver
    /// The title goes to decoded sound at its place, and why: the carrier refused when asked again
    /// (the sound left HDMI, the output wraps in Dolby MAT or gives another rate), or the stream
    /// failed. The stream is stopped and the carrier given back already.
    case decodes(AudioPassthroughRefusal)
}

/// One film's passed-through sound (`PassedThroughSound`): a caller of the process's one receiver line
/// (`ReceiverLine`), which owns everything the receiver hears from us. Every film, on either picture
/// path and in every engine of the process, has its own; its words reach the stream only while the
/// stream open is its own, so a late word from a film that has gone never touches the next one's. Its
/// mute and lip-sync offset are its own too.
final class ReceiverSound: PassedThroughSound, @unchecked Sendable {
    /// How long a close waits for everything handed to play: twice the lead, and a second.
    static let closeWithin = 2 * ReceiverStream.lead + 1

    let line: ReceiverLine
    private let caller: Int

    /// A new caller of `line` (the process's in production, `ReceiverLine.shared`).
    init(line: ReceiverLine) {
        self.line = line
        caller = line.newCaller()
    }

    /// Its film has gone: what the line kept for it goes, after every turn it said.
    deinit { line.forget(caller) }

    func open(_ track: PassthroughTrack, source: any TrackSource, asked: AudioPassthrough,
              heard: @escaping @Sendable (ReceiverSoundHeard) -> Void,
              answer: @escaping @Sendable (StreamVerdict) -> Void) {
        line.open(track, source: source, asked: asked, heard: heard, caller: caller, answer: answer)
    }
    func run(film: CMTime, atHostTime hostTime: CMTime) { line.run(film: film, atHostTime: hostTime, caller: caller) }
    func hold() { line.hold(caller: caller) }
    func titleEnded() { line.stream(of: caller)?.titleEnded() }
    var hasEnded: Bool { line.stream(of: caller)?.hasEnded ?? false }
    func mute(_ on: Bool) { line.mute(on, caller: caller) }
    func setLipSync(_ offset: CMTime) { line.setLipSync(offset, caller: caller) }
    var losesNothingFrom: CMTime? { line.losesNothingFrom(caller: caller) }
    var pictureClock: CMClock? { line.stream(of: caller)?.pictureClock }
    func film(atHostTime hostTime: CMTime) -> CMTime? { line.film(atHostTime: hostTime, caller: caller) }
    var counted: ReceiverStream.Counters? { line.stream(of: caller)?.counted }
    func outputChanged() { line.outputChanged(caller: caller) }
    func close() -> Task<Void, Never> { line.close(caller: caller) }
    func opensFromRest(on shape: Carrier) -> Bool { line.opensFromRest(caller: caller, on: shape) }
}

/// The process's one receiver line: the one owner of everything the receiver hears from us, in one
/// order: at rest, the reset, the carrier held, the stream open (silence, the track, silence...), the
/// stream closed, the carrier given back, at rest. It is as wide as the carrier (`CarrierHold.shared`,
/// one per process), so two players, in one engine or two, never overlap a close and an open: an old
/// player's drain and carrier given back and a new one's reset and hold are turns of the same line.
///
/// The stream's life is its player's: a caller's stream stays open through a pause of any length, a
/// seek, a stall, the next title and another track of its carrier's shape (`AudioPassthrough.carrier(for:)`); a track of
/// the other shape, another caller's open, or any open once the stream has ended with its track, ends it on a
/// whole burst, gives the carrier back and opens from rest behind the reset, by rule, so a rate asked away and
/// back and whatever else the receiver heard between players never matter. A caller's close ends only its
/// own stream, and cancels only its own opens said before it, so the order a close and another caller's
/// open are said in never decides what plays. Its changes are turns (`TurnLine`), handed over at the
/// call, so the order said is the order run, and each run to its end before the next, so two streams
/// never play at once and the carrier is never given back while one plays. `OpeningSilence` is read
/// here and nowhere else.
final class ReceiverLine: @unchecked Sendable {
    /// The stream open now, whose it is, what it carries, and who hears it.
    private struct Opened {
        let stream: ReceiverStream
        /// Counts the streams opened, so a late word from a closed one is let go.
        let number: Int
        let caller: Int
        /// The caller's last open this stream carries (numbered as said), against which a close said since is told.
        var openSaid: Int
        var silence: SilentFrames.Silence
        var heard: @Sendable (ReceiverSoundHeard) -> Void
    }

    /// The process's line, made at the first use of passthrough (never while it is off), on the
    /// process's carrier.
    static let shared = ReceiverLine(carrier: .shared)

    private let carrier: CarrierHold
    private let reset: any ReceiverResetting
    private let makeOutput: @Sendable (Carrier) -> any ReceiverOutput
    private let makeTicks: @Sendable () -> any FeedTicks
    private let turns = TurnLine()
    /// Where the streams tell what they see.
    private let events = DispatchQueue(label: "aether.passthrough.receiver-sound.events")
    /// Where the host hears, never under a lock or inside a turn.
    private let hostCalls = DispatchQueue(label: "aether.passthrough.receiver-sound.host")
    private let lock = NSLock()
    private var opened: Opened?
    private var streamsOpened = 0
    private var callers = 0
    private var lipSync: [Int: CMTime] = [:]
    private var muted: Set<Int> = []
    /// Numbers the opens in the order said.
    private var opensSaid = 0
    /// For each caller, the last open said before its last close: an open of that caller numbered no
    /// higher opens nothing, though its turn comes after the close was said (behind the reset, say).
    private var closedThrough: [Int: Int] = [:]
    /// The reset running now inside an open's turn: whose open, which, and the task running it, which
    /// that caller's close said after the open cuts short.
    private var resetting: (caller: Int, number: Int, task: Task<Void, Never>)?

    init(carrier: CarrierHold, reset: (any ReceiverResetting)? = nil,
         makeOutput: @escaping @Sendable (Carrier) -> any ReceiverOutput = ReceiverLine.output(for:),
         makeTicks: @escaping @Sendable () -> any FeedTicks = { TimerTicks() }) {
        self.carrier = carrier
        self.reset = reset ?? ReceiverReset(carrier: carrier)
        self.makeOutput = makeOutput
        self.makeTicks = makeTicks
    }

    /// The output that plays `carrier`'s words untouched on a device (`Carrier.output`): the one place
    /// a shape's output is chosen. The output unit's latency and the route's output device it is timed
    /// by are read here, off any lock.
    static func output(for carrier: Carrier) -> any ReceiverOutput {
        switch carrier.output {
        case .renderer:
            return RendererOutput()
        case .outputUnit:
            #if os(iOS) || os(tvOS)
            let session = AVAudioSession.sharedInstance()
            return UnitOutput(carrier: carrier, latency: session.outputLatency, clockDevice: session.currentRoute.outputs.first?.uid)
            #else
            return UnitOutput(carrier: carrier, latency: 0, clockDevice: nil)
            #endif
        }
    }

    func newCaller() -> Int {
        lock.withLock {
            callers += 1
            return callers
        }
    }

    // MARK: - What a caller says

    func open(_ track: PassthroughTrack, source: any TrackSource, asked: AudioPassthrough,
              heard: @escaping @Sendable (ReceiverSoundHeard) -> Void, caller: Int,
              answer: @escaping @Sendable (StreamVerdict) -> Void) {
        let sent = asked.trackVerdict(for: track)
        let number = lock.withLock { () -> Int in
            opensSaid += 1
            return opensSaid
        }
        turns.take { [self] in
            answer(await opening(sent, source: source, heard: heard, caller: caller, number: number))
        }
    }

    /// The stream open now if it is `caller`'s.
    func stream(of caller: Int) -> ReceiverStream? {
        lock.withLock { opened?.caller == caller ? opened?.stream : nil }
    }

    /// Whether an open `caller` said now of a track riding `shape` would open from rest behind the reset,
    /// read as its turn (`opening`) will decide it: unless a stream of the caller's own is open on that
    /// shape, not ended with its track, with no close said since its last open, it opens from rest (a
    /// stream on another shape ends first), and the reset runs while the sound leaves by HDMI.
    func opensFromRest(caller: Int, on shape: Carrier) -> Bool {
        let open = lock.withLock { () -> ReceiverStream? in
            guard let opened, opened.caller == caller, opened.silence.carrier == shape,
                  (closedThrough[caller] ?? 0) < opened.openSaid else { return nil }
            return opened.stream
        }
        return (open?.hasEnded ?? true) && carrier.leavesByHDMI
    }

    func run(film: CMTime, atHostTime hostTime: CMTime, caller: Int) {
        let (stream, offset) = lock.withLock { (opened?.caller == caller ? opened?.stream : nil, lipSync[caller] ?? .zero) }
        stream?.run(film: film, atHostTime: CMTimeAdd(hostTime, offset))
    }

    func hold(caller: Int) {
        stream(of: caller)?.hold()
    }

    func mute(_ on: Bool, caller: Int) {
        let stream = lock.withLock { () -> ReceiverStream? in
            if on { muted.insert(caller) } else { muted.remove(caller) }
            return opened?.caller == caller ? opened?.stream : nil
        }
        stream?.mute(on)
    }

    func setLipSync(_ offset: CMTime, caller: Int) {
        lock.withLock { lipSync[caller] = offset }
    }

    /// The stream's floor as `caller`'s runs see it: a run's host time has the lip-sync offset added, so
    /// a negative offset needs the run that much later to lose nothing.
    func losesNothingFrom(caller: Int) -> CMTime? {
        let (stream, offset) = lock.withLock { (opened?.caller == caller ? opened?.stream : nil, lipSync[caller] ?? .zero) }
        return stream?.losesNothingFrom.map { CMTimeSubtract($0, offset) }
    }

    func film(atHostTime hostTime: CMTime, caller: Int) -> CMTime? {
        let (stream, offset) = lock.withLock { (opened?.caller == caller ? opened?.stream : nil, lipSync[caller] ?? .zero) }
        return stream?.film(atHostTime: CMTimeAdd(hostTime, offset))
    }

    func outputChanged(caller: Int) {
        turns.take { [self] in
            guard let current = lock.withLock({ opened }), current.caller == caller else { return }
            if case .refused(let why) = carrier.hold(current.silence.carrier) { moveToDecoded(current, why) }
        }
    }

    func close(caller: Int) -> Task<Void, Never> {
        let cut = lock.withLock { () -> Task<Void, Never>? in
            closedThrough[caller] = opensSaid
            guard let running = resetting, running.caller == caller, running.number <= opensSaid else { return nil }
            return running.task
        }
        cut?.cancel()
        return turns.take { [self] in await closing(caller) }
    }

    /// `caller` has gone: what is kept for it goes, after every turn it said.
    func forget(_ caller: Int) {
        turns.take { [self] in
            lock.withLock {
                lipSync[caller] = nil
                muted.remove(caller)
                closedThrough[caller] = nil
            }
        }
    }

    /// Whether `caller` closed after its open numbered `number` was said.
    private func closed(after number: Int, caller: Int) -> Bool {
        lock.withLock { closedThrough[caller].map { $0 >= number } ?? false }
    }

    // MARK: - The turns

    private func opening(_ sent: StreamVerdict, source: any TrackSource, heard: @escaping @Sendable (ReceiverSoundHeard) -> Void,
                         caller: Int, number: Int) async -> StreamVerdict {
        guard !closed(after: number, caller: caller) else {
            EngineLog.emit("[Passthrough] an open said before its player's close: nothing opens", category: .engine)
            return sent
        }
        guard case .sends(let format, let silence) = sent else {
            await endTheStream(for: caller, "the next track decodes")
            return sent
        }
        if let current = lock.withLock({ opened }) {
            let ended = current.stream.hasEnded
            if current.caller == caller, current.silence.carrier == silence.carrier, !ended {
                if case .refused(let why) = carrier.hold(silence.carrier) {
                    stopAndGiveBack(current, "the carrier was refused for the next track")
                    return .decodes(why)
                }
                goOn(current, into: silence, source: source, heard: heard, said: number)
                EngineLog.emit("[Passthrough] the stream goes on into the next \(format.rawValue) track", category: .engine)
                return sent
            }
            // Another player's stream, this player's on another shape (a channel count changed under live
            // bursts is the rate's case again), or one that has ended with its track: it ends first, and
            // this one opens from rest.
            await endTheStream(for: caller, current.caller != caller ? "another player opens its own stream"
                                            : ended ? "the last track has ended" : "the next track rides another carrier")
        }
        if let refused = carrier.refusal(before: silence.carrier) {
            giveBackCarrier("the carrier was refused before anything was asked")
            return .decodes(refused)
        }
        if carrier.leavesByHDMI {
            await runReset(for: caller, number: number, shape: silence.carrier)
            guard !closed(after: number, caller: caller) else {
                EngineLog.emit("[Passthrough] closed while the receiver's reset ran: no stream opens", category: .engine)
                giveBackCarrier("no stream opened behind the reset")
                return sent
            }
        }
        if case .refused(let why) = carrier.hold(silence.carrier) {
            giveBackCarrier("the carrier was refused")
            return .decodes(why)
        }
        openStream(silence, source: source, heard: heard, caller: caller, said: number)
        return sent
    }

    /// The receiver's reset for `caller`'s open numbered `number`, run inside its turn and cut short by
    /// that caller's close, said before it starts or while it runs.
    private func runReset(for caller: Int, number: Int, shape: Carrier) async {
        let running = Task { [reset] in await reset.run(for: shape) }
        let closedAlready = lock.withLock { () -> Bool in
            let closed = closedThrough[caller].map { $0 >= number } ?? false
            if !closed { resetting = (caller, number, running) }
            return closed
        }
        if closedAlready { running.cancel() }
        await running.value
        lock.withLock { resetting = nil }
    }

    private func closing(_ caller: Int) async {
        guard let ended = take(ifCaller: caller) else { return }
        await finish(ended)
        giveBackCarrier("the player went")
    }

    // MARK: - The stream

    /// The opening between one silence and the next on a stream the receiver is decoding: another
    /// format's was heard to need five seconds; the same format in another layout the three a decoding
    /// receiver was heard to need (not heard apart).
    static func opening(after old: SilentFrames.Silence, before new: SilentFrames.Silence) -> TimeInterval {
        old.format == new.format ? OpeningSilence.warm : OpeningSilence.afterAnotherFormat
    }

    /// The caller's next track on its open stream. Who hears is swapped before the stream is told, so
    /// the new track's opening is told to the new title's listener, never the last one's.
    private func goOn(_ current: Opened, into silence: SilentFrames.Silence, source: any TrackSource,
                      heard: @escaping @Sendable (ReceiverSoundHeard) -> Void, said: Int) {
        lock.withLock {
            opened?.openSaid = said
            opened?.silence = silence
            opened?.heard = heard
        }
        if current.silence == silence {
            current.stream.read(from: source)
        } else {
            current.stream.change(to: silence, source: source, opening: Self.opening(after: current.silence, before: silence))
        }
    }

    private func openStream(_ silence: SilentFrames.Silence, source: any TrackSource,
                            heard: @escaping @Sendable (ReceiverSoundHeard) -> Void, caller: Int, said: Int) {
        let (number, muted) = lock.withLock { () -> (Int, Bool) in
            streamsOpened += 1
            return (streamsOpened, self.muted.contains(caller))
        }
        let stream = ReceiverStream(silence: silence, source: source, opening: OpeningSilence.fromCold, output: makeOutput(silence.carrier),
                                    ticks: makeTicks(),
                                    events: events) { [weak self] event in self?.streamSaid(event, number: number) }
        if muted { stream.mute(true) }
        lock.withLock { opened = Opened(stream: stream, number: number, caller: caller, openSaid: said, silence: silence, heard: heard) }
        stream.start()
    }

    private func streamSaid(_ event: ReceiverStream.Event, number: Int) {
        guard let current = lock.withLock({ opened }), current.number == number else { return }
        switch event {
        case .openingOver: hostCalls.async { current.heard(.openingOver) }
        case .failed(let why):
            turns.take { [self] in
                guard let still = lock.withLock({ opened }), still.number == number else { return }
                moveToDecoded(still, .streamFailed(why))
            }
        }
    }

    /// The stream open now ends on a whole burst and the carrier is given back, for `caller`'s next
    /// title. Another caller's stream ended this way is that caller's loss, told as a failed stream: its
    /// title goes to decoded sound at its place, by its engine's one mover.
    private func endTheStream(for caller: Int, _ why: String) async {
        guard let ended = take() else { return }
        await finish(ended)
        giveBackCarrier(why)
        guard ended.caller != caller else { return }
        let refusal = AudioPassthroughRefusal.streamFailed("another player opened its own stream")
        EngineLog.emit("[Passthrough] the title goes to decoded sound at its place: \(refusal)", category: .engine)
        hostCalls.async { ended.heard(.decodes(refusal)) }
    }

    /// Every cause that moves a playing title off its bursts: the stream stops at once, then the carrier
    /// is given back, and the host is told.
    private func moveToDecoded(_ current: Opened, _ why: AudioPassthroughRefusal) {
        stopAndGiveBack(current, "the title goes to decoded sound")
        EngineLog.emit("[Passthrough] the title goes to decoded sound at its place: \(why)", category: .engine)
        hostCalls.async { current.heard(.decodes(why)) }
    }

    private func stopAndGiveBack(_ current: Opened, _ why: String) {
        guard let ended = take(ifNumber: current.number) else { return }
        ended.stream.closeNow()
        giveBackCarrier(why)
    }

    /// The carrier given back: only with no stream playing. The next stream opens behind the reset.
    private func giveBackCarrier(_ why: String) {
        guard carrier.isHeld else { return }
        EngineLog.emit("[Passthrough] the carrier goes: \(why)", category: .engine)
        carrier.giveBack()
    }

    /// The stream open now, taken off the line: any, or only the one numbered `number`, or only
    /// `caller`'s.
    private func take(ifNumber number: Int? = nil, ifCaller caller: Int? = nil) -> Opened? {
        lock.withLock {
            guard let current = opened, number.map({ $0 == current.number }) ?? true,
                  caller.map({ $0 == current.caller }) ?? true else { return nil }
            opened = nil
            return current
        }
    }

    /// Ends `ended` on a whole burst, or at once past `closeWithin`, so a load or a stop never waits on
    /// an output whose clock has stopped.
    private func finish(_ ended: Opened) async {
        let stream = ended.stream
        events.asyncAfter(deadline: .now() + ReceiverSound.closeWithin) { stream.closeNow() }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            stream.close { done.resume() }
        }
    }
}

/// Work run one piece at a time, in the order it was handed over: each runs to its end, awaits and all,
/// before the next begins. Handing over is synchronous, so the order is the order said.
final class TurnLine: @unchecked Sendable {
    private let lock = NSLock()
    private var last: Task<Void, Never>?

    @discardableResult
    func take(_ work: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
        lock.withLock {
            let before = last
            let next = Task {
                await before?.value
                await work()
            }
            last = next
            return next
        }
    }
}
