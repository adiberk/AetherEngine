import Foundation
import CoreMedia

/// What a host that plays a passed-through title's picture says to the title's sound, and hears back.
/// The host is the conductor: it says where the film is and when it stops; everything about the
/// receiver (the verdict, the stream, its opening, keeping it open between titles, the carrier, the
/// lip-sync offset) is the sound's.
///
/// Said: `open` a track (the verdict, the receiver's reset first when a stream opens from rest and the
/// receiver isn't warm, and its silence from that moment), `run` (the film is at this
/// time at this host time: a start, a resume, a seek's landing), `hold` (a pause, a seek, a stall, a
/// title's end: the stream stays open in silence until the next `open` or `close`), `mute`, `close`
/// (the player goes), `outputChanged` (the route moved), and `receiverWentCold` (something else of
/// ours sounded, or the app left the front). Asked: `trackMayStart`, the host time
/// from which a run loses nothing of the track to the opening. Heard, on the sound's own queue: the
/// opening is over, the track's source ran dry where it should have played, and "this title goes
/// to decoded sound at its place", with why.
protocol PassedThroughSound: AnyObject, Sendable {
    /// The one verdict for `track` (`AudioPassthrough.verdict(for:carrier:)`). Sent, its stream is
    /// open in its silence, read from `source`, and `heard` hears what follows. Refused, a stream kept
    /// open from the last title has closed on a whole burst before this returns, so decoded sound may
    /// start at once. A stream that opens from rest while the receiver isn't warm opens behind the
    /// receiver's reset (`ReceiverReset`, about six seconds), run once the track itself is known to be
    /// sent and before the carrier is asked; a second open crossing it waits on the same one, and a
    /// `close` while it runs means no stream opens.
    func open(_ track: PassthroughTrack, source: any TrackSource, asked: AudioPassthrough,
              heard: @escaping @Sendable (ReceiverSoundHeard) -> Void) async -> StreamVerdict
    func run(film: CMTime, atHostTime hostTime: CMTime)
    func hold()
    func mute(_ on: Bool)
    /// The host time from which a run loses nothing to the opening; nil with no stream open, or
    /// before its clock runs.
    var trackMayStart: CMTime? { get }
    /// The lip-sync offset, added to every anchor from the next run: positive puts the sound later.
    func setLipSync(_ offset: CMTime)
    /// The route changed: the carrier is asked again, and a refusal moves the title to decoded sound.
    func outputChanged()
    /// Ends the stream on a whole burst, if one is open.
    func close() async
    /// The receiver has heard, or may have heard, something other than this stream: our own decoded
    /// sound (a title that doesn't pass through, a sound of the app's), or the app left the front,
    /// where any other app's may have played. The next stream to open from rest opens cold, behind the
    /// reset; a stream open now plays on, and its close leaves the receiver cold.
    func receiverWentCold()
}

/// What a host hears from a passed-through title's sound.
enum ReceiverSoundHeard: Equatable, Sendable {
    /// The opening's silence has played: a run said now loses nothing to it.
    case openingOver
    /// The track's source had nothing where the track should have played: silence until it has.
    case dry
    /// The title goes to decoded sound at its place, and why: the carrier refused when asked again
    /// (the sound left HDMI, the output wraps in Dolby MAT or gives another rate), or the stream
    /// failed. The stream is closed already.
    case decodes(AudioPassthroughRefusal)
}

/// A passed-through title's sound: the one owner of the receiver's stream (`ReceiverStream`), which
/// both hosts talk to (`PassedThroughSound`). It asks the verdict, opens the stream for a track with
/// its silence and an opening chosen from what it last sent and when (`OpeningSilence` is read here
/// and nowhere else), from cold behind the receiver's reset (`ReceiverReset`, run here and nowhere
/// else), keeps it open in silence from one title's end to the next load's verdict, closes
/// it on a whole burst, hears the carrier asked again and the stream's failure, adds the lip-sync
/// offset to every anchor, and moves a title to decoded sound at its place through one function
/// (`moveToDecoded(_:)`), whatever the cause. Moving it is the engine's (a reload at the title's place,
/// as with Passthrough off); this says so to the host.
final class ReceiverSound: PassedThroughSound, @unchecked Sendable {
    /// The stream open now, what it carries, and who hears it.
    private struct Opened {
        let stream: ReceiverStream
        /// Counts the streams opened, so a late word from a closed one is let go.
        let number: Int
        var silence: SilentFrames.Silence
        var heard: @Sendable (ReceiverSoundHeard) -> Void
        /// The host said the receiver went cold while this stream was open: its close leaves it cold.
        var wentCold = false
    }

    /// How long a close waits for everything handed to play: twice the lead, and a second.
    static let closeWithin = 2 * ReceiverStream.lead + 1

    private let carrier: PassthroughCarrier
    private let reset: any ReceiverResetting
    /// The silence behind the reset: `OpeningSilence.fromCold`, unless a probe asks another.
    private let fromCold: TimeInterval
    private let makeOutput: @Sendable () -> any ReceiverOutput
    private let now: @Sendable () -> Date
    private let callbacks = DispatchQueue(label: "aether.passthrough.receiver-sound")
    private let lock = NSLock()
    private var opened: Opened?
    private var streamsOpened = 0
    /// The silence the last stream carried and when it closed, while nothing but silence and zeros has
    /// reached the receiver since: what makes the next opening warm.
    private var lastSent: (silence: SilentFrames.Silence, closed: Date)?
    /// The reset running, or just run, for a stream about to open from rest: a second open crossing it
    /// waits on the same one. Let go once a stream opens behind it, or the open gives up.
    private var resetting: Task<Void, Never>?
    /// Counts the closes, so an open that waited on the reset across one opens nothing.
    private var closes = 0
    private var lipSync = CMTime.zero
    /// Read by the probe and the tests (`lastOpening`, `counted`); nothing here decides by them.
    private var chose: Opening?
    private var newest: ReceiverStream?

    /// What an open that sends chose before its track may start: whether the receiver's reset ran
    /// first, and the track's silence, in seconds; neither when a kept stream goes on in the same silence.
    struct Opening: Equatable, Sendable {
        let reset: Bool
        let silence: TimeInterval
    }

    /// `reset` is the receiver's reset on `carrier` unless given (the tests' fake); `fromCold` the
    /// silence behind it, `OpeningSilence.fromCold` unless a probe tries another for one launch.
    init(carrier: PassthroughCarrier, reset: (any ReceiverResetting)? = nil, fromCold: TimeInterval = OpeningSilence.fromCold,
         makeOutput: @escaping @Sendable () -> any ReceiverOutput = { RendererOutput() },
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.carrier = carrier
        self.reset = reset ?? ReceiverReset(carrier: carrier)
        self.fromCold = fromCold
        self.makeOutput = makeOutput
        self.now = now
    }

    // MARK: - What a host says

    func open(_ track: PassthroughTrack, source: any TrackSource, asked: AudioPassthrough,
              heard: @escaping @Sendable (ReceiverSoundHeard) -> Void) async -> StreamVerdict {
        let sent = asked.trackVerdict(for: track)
        guard case .sends = sent else { return await refuse(sent) }
        let closesBefore = lock.withLock { closes }
        if let resetting = resetDue() {
            await resetting.value
            guard lock.withLock({ closes == closesBefore }) else {
                lock.withLock { self.resetting = nil }
                EngineLog.emit("[Passthrough] closed while the receiver's reset ran: no stream opens", category: .engine)
                return sent
            }
        }
        let verdict = asked.verdict(for: track, carrier: carrier)
        guard case .sends(let format, let silence) = verdict else {
            lock.withLock { resetting = nil }
            return await refuse(verdict)
        }
        if openOrGoOn(silence, source: source, heard: heard) {
            EngineLog.emit("[Passthrough] the stream goes on into the next \(format.rawValue) track", category: .engine)
        }
        return verdict
    }

    func run(film: CMTime, atHostTime hostTime: CMTime) {
        let (stream, offset) = lock.withLock { (opened?.stream, lipSync) }
        stream?.run(film: film, atHostTime: CMTimeAdd(hostTime, offset))
    }

    func hold() {
        lock.withLock { opened?.stream }?.hold()
    }

    func mute(_ on: Bool) {
        lock.withLock { opened?.stream }?.mute(on)
    }

    var trackMayStart: CMTime? {
        lock.withLock { opened?.stream }?.trackMayStart
    }

    func setLipSync(_ offset: CMTime) {
        lock.withLock { lipSync = offset }
    }

    func outputChanged() {
        guard lock.withLock({ opened != nil }) else { return }
        if case .refused(let why) = carrier.holdForStream() { moveToDecoded(why) }
    }

    func close() async {
        lock.withLock { closes += 1 }
        guard let ended = take() else { return }
        await finish(ended)
        let closed = now()
        lock.withLock { lastSent = ended.wentCold ? nil : (ended.silence, closed) }
    }

    func receiverWentCold() {
        lock.withLock {
            lastSent = nil
            opened?.wentCold = true
        }
        EngineLog.emit("[Passthrough] the receiver went cold: the next stream from rest opens behind the reset", category: .engine)
    }

    // MARK: - Read by the probe and the tests

    /// The opening the last open that sent chose; nil before one.
    var lastOpening: Opening? { lock.withLock { chose } }

    /// The newest stream's counters, open or closed; nil before the first.
    var counted: ReceiverStream.Counters? { lock.withLock { newest }?.counted }

    // MARK: - The stream

    /// Caller holds `lock`. How long a stream opening from rest is silence first: warm, the warm three
    /// seconds, five after another format's; else from cold, behind the reset.
    private func openingFromRest(for silence: SilentFrames.Silence) -> TimeInterval {
        guard receiverIsWarm, let last = lastSent else { return fromCold }
        return Self.opening(after: last.silence, before: silence)
    }

    /// Caller holds `lock`. Warm while the last stream closed within `OpeningSilence.staysWarmFor` and
    /// nothing else of ours has reached the receiver since (a refusal, a move to decoded sound and
    /// `receiverWentCold` forget it).
    private var receiverIsWarm: Bool {
        guard let last = lastSent else { return false }
        return now().timeIntervalSince(last.closed) <= OpeningSilence.staysWarmFor
    }

    /// The reset this open waits on before it asks the carrier: one running already (a second open
    /// crossing it), else one begun now when a stream would open from rest with the receiver not warm,
    /// while the sound leaves by HDMI (off it the carrier refuses untouched, so nothing is reset). Nil
    /// when a stream is open (it goes on) or the receiver is warm. The route is read outside the lock.
    private func resetDue() -> Task<Void, Never>? {
        let byHDMI = carrier.leavesByHDMI
        return lock.withLock {
            guard opened == nil else { return nil }
            if let resetting { return resetting }
            guard !receiverIsWarm, byHDMI else { return nil }
            let reset = self.reset
            let running = Task { await reset.run() }
            resetting = running
            return running
        }
    }

    /// A verdict that decodes: a stream kept open from the last title ends on a whole burst first, and
    /// the receiver will hear decoded sound next.
    private func refuse(_ verdict: StreamVerdict) async -> StreamVerdict {
        if let ended = take() {
            await finish(ended)
            lock.withLock { lastSent = nil }
        }
        return verdict
    }

    /// The opening between one silence and the next on a stream the receiver is decoding: another
    /// format's was heard to need five seconds; the same format in another layout is the warm three
    /// (not heard apart).
    private static func opening(after old: SilentFrames.Silence, before new: SilentFrames.Silence) -> TimeInterval {
        old.format == new.format ? OpeningSilence.warm : OpeningSilence.afterAnotherFormat
    }

    /// The stream open now goes on into the track (its silence changed when the track's differs), else
    /// a stream opens from rest; true when it went on. Under one hold of the lock, so two opens at once
    /// (a host's words crossing) never both find no stream and open two, summed on the output: the
    /// second goes on in the first's.
    private func openOrGoOn(_ silence: SilentFrames.Silence, source: any TrackSource,
                            heard: @escaping @Sendable (ReceiverSoundHeard) -> Void) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard var current = opened else {
            openStream(silence, source: source, heard: heard)
            return false
        }
        if current.silence == silence {
            current.stream.read(from: source)
            chose = Opening(reset: false, silence: 0)
        } else {
            let opening = Self.opening(after: current.silence, before: silence)
            current.stream.change(to: silence, source: source, opening: opening)
            chose = Opening(reset: false, silence: opening)
        }
        current.silence = silence
        current.heard = heard
        opened = current
        return true
    }

    /// Caller holds `lock`.
    private func openStream(_ silence: SilentFrames.Silence, source: any TrackSource,
                            heard: @escaping @Sendable (ReceiverSoundHeard) -> Void) {
        let opening = openingFromRest(for: silence)
        streamsOpened += 1
        let number = streamsOpened
        let stream = ReceiverStream(silence: silence, source: source, opening: opening, output: makeOutput(),
                                    callbacks: callbacks) { [weak self] event in self?.streamSaid(event, number: number) }
        opened = Opened(stream: stream, number: number, silence: silence, heard: heard)
        chose = Opening(reset: resetting != nil, silence: opening)
        resetting = nil
        newest = stream
        stream.start()
    }

    private func streamSaid(_ event: ReceiverStream.Event, number: Int) {
        guard let current = lock.withLock({ opened }), current.number == number else { return }
        switch event {
        case .openingOver: current.heard(.openingOver)
        case .dry: current.heard(.dry)
        case .failed(let why): moveToDecoded(.streamFailed(why))
        }
    }

    /// Every cause that moves a playing title off its bursts comes here: the stream closes at once,
    /// the receiver will hear decoded sound next (so the next opening is cold), and the host is told.
    private func moveToDecoded(_ why: AudioPassthroughRefusal) {
        guard let ended = take() else { return }
        ended.stream.closeNow()
        lock.withLock { lastSent = nil }
        EngineLog.emit("[Passthrough] the title goes to decoded sound at its place: \(why)", category: .engine)
        callbacks.async { ended.heard(.decodes(why)) }
    }

    private func take() -> Opened? {
        lock.withLock {
            let current = opened
            opened = nil
            return current
        }
    }

    /// Ends `ended` on a whole burst, or at once past `closeWithin`, so a load or a stop never waits
    /// on an output whose clock has stopped.
    private func finish(_ ended: Opened) async {
        let stream = ended.stream
        callbacks.asyncAfter(deadline: .now() + Self.closeWithin) { stream.closeNow() }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            stream.close { done.resume() }
        }
    }
}
