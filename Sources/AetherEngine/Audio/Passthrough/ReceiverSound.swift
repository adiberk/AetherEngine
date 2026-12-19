import Foundation
import CoreMedia

/// What a host that plays a passed-through title's picture says to the title's sound, and hears back.
/// The host is the conductor: it says where the film is and when it stops; everything about the
/// receiver (the verdict, the stream, its opening, keeping it open between titles, the carrier, the
/// lip-sync offset) is the sound's.
///
/// Said: `open` a track (the verdict, and its silence from that moment), `run` (the film is at this
/// time at this host time: a start, a resume, a seek's landing), `hold` (a pause, a seek, a stall, a
/// title's end: the stream stays open in silence until the next `open` or `close`), `mute`, `close`
/// (the player goes), and `outputChanged` (the route moved). Asked: `trackMayStart`, the host time
/// from which a run loses nothing of the track to the opening. Heard, on the sound's own queue: the
/// opening is over, the track's source ran dry where it should have played, and "this title goes
/// to decoded sound at its place", with why.
protocol PassedThroughSound: AnyObject, Sendable {
    /// The one verdict for `track` (`AudioPassthrough.verdict(for:carrier:)`). Sent, its stream is
    /// open in its silence, read from `source`, and `heard` hears what follows. Refused, a stream kept
    /// open from the last title has closed on a whole burst before this returns, so decoded sound may
    /// start at once.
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
}

/// What a host hears from a passed-through title's sound.
enum ReceiverSoundHeard: Equatable, Sendable {
    /// The opening's silence has played: a run said now loses nothing to it.
    case openingOver
    /// The track's source had nothing where the track should have played: silence until it has.
    case dry
    /// The title goes to decoded sound at its place, and why: the carrier refused when asked again
    /// (the sound left HDMI, the link heard other sound, the output wraps in Dolby MAT), or the stream
    /// failed. The stream is closed already.
    case decodes(AudioPassthroughRefusal)
}

/// A passed-through title's sound: the one owner of the receiver's stream (`ReceiverStream`), which
/// both hosts talk to (`PassedThroughSound`). It asks the verdict, opens the stream for a track with
/// its silence and an opening chosen from what it last sent and when (`OpeningSilence` is read here
/// and nowhere else), keeps it open in silence from one title's end to the next load's verdict, closes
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
    }

    /// How long a close waits for everything handed to play: twice the lead, and a second.
    static let closeWithin = 2 * ReceiverStream.lead + 1

    private let carrier: PassthroughCarrier
    private let makeOutput: @Sendable () -> any ReceiverOutput
    private let now: @Sendable () -> Date
    private let callbacks = DispatchQueue(label: "aether.passthrough.receiver-sound")
    private let lock = NSLock()
    private var opened: Opened?
    private var streamsOpened = 0
    /// The silence the last stream carried and when it closed, while nothing but silence and zeros has
    /// reached the receiver since: what makes the next opening warm.
    private var lastSent: (silence: SilentFrames.Silence, closed: Date)?
    private var lipSync = CMTime.zero
    /// Read by the probe and the tests (`lastOpening`, `counted`); nothing here decides by them.
    private var chose: Opening?
    private var newest: ReceiverStream?

    /// What an open that sends chose before its track may start, in seconds: pause bursts, then the
    /// track's silence. Both nothing when a kept stream goes on in the same silence.
    struct Opening: Equatable, Sendable {
        let pauses: TimeInterval
        let silence: TimeInterval
    }

    init(carrier: PassthroughCarrier, makeOutput: @escaping @Sendable () -> any ReceiverOutput = { RendererOutput() },
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.carrier = carrier
        self.makeOutput = makeOutput
        self.now = now
    }

    // MARK: - What a host says

    func open(_ track: PassthroughTrack, source: any TrackSource, asked: AudioPassthrough,
              heard: @escaping @Sendable (ReceiverSoundHeard) -> Void) async -> StreamVerdict {
        let verdict = asked.verdict(for: track, carrier: carrier)
        guard case .sends(let format, let silence) = verdict else {
            if let ended = take() {
                await finish(ended)
                lock.withLock { lastSent = nil }
            }
            return verdict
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
        guard let ended = take() else { return }
        await finish(ended)
        let closed = now()
        lock.withLock { lastSent = (ended.silence, closed) }
    }

    // MARK: - Read by the probe and the tests

    /// The opening the last open that sent chose; nil before one.
    var lastOpening: Opening? { lock.withLock { chose } }

    /// The newest stream's counters, open or closed; nil before the first.
    var counted: ReceiverStream.Counters? { lock.withLock { newest }?.counted }

    // MARK: - The stream

    /// How long a stream opening from rest is silence first: warm while the receiver was sent this
    /// format's bursts within `OpeningSilence.staysWarmFor`, five seconds after another format's, else
    /// from cold, with pause bursts before it.
    private func openingFromRest(for silence: SilentFrames.Silence) -> (pauses: TimeInterval, opening: TimeInterval) {
        guard let last = lastSent, now().timeIntervalSince(last.closed) <= OpeningSilence.staysWarmFor else {
            return (OpeningSilence.coldPauses, OpeningSilence.fromCold)
        }
        return (0, Self.opening(after: last.silence, before: silence))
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
            chose = Opening(pauses: 0, silence: 0)
        } else {
            let opening = Self.opening(after: current.silence, before: silence)
            current.stream.change(to: silence, source: source, opening: opening)
            chose = Opening(pauses: 0, silence: opening)
        }
        current.silence = silence
        current.heard = heard
        opened = current
        return true
    }

    /// Caller holds `lock`.
    private func openStream(_ silence: SilentFrames.Silence, source: any TrackSource,
                            heard: @escaping @Sendable (ReceiverSoundHeard) -> Void) {
        let (pauses, opening) = openingFromRest(for: silence)
        streamsOpened += 1
        let number = streamsOpened
        let stream = ReceiverStream(silence: silence, source: source, pauses: pauses, opening: opening, output: makeOutput(),
                                    callbacks: callbacks) { [weak self] event in self?.streamSaid(event, number: number) }
        opened = Opened(stream: stream, number: number, silence: silence, heard: heard)
        chose = Opening(pauses: pauses, silence: opening)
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
