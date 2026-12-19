import Foundation
import CoreMedia

/// What a host that plays a passed-through title's picture says to the title's sound, and hears back.
/// The host is the conductor: it says where the film is and when it stops; everything about the
/// receiver (the verdict, the reset, the carrier, the stream, its opening, keeping it open between
/// titles, the lip-sync offset) is the sound's.
///
/// Every word is taken in the order said. `open`, `close` and `outputChanged` change what plays and run one at a time, each to its end (a reset, a stream ending on a whole burst)
/// before the next; `run`, `hold`, `mute` and `setLipSync` go to the stream at once. Heard, on a queue
/// of the sound's own: the opening is over, the track's source ran dry where it should have played,
/// and "this title goes to decoded sound at its place", with why.
protocol PassedThroughSound: AnyObject, Sendable {
    /// The one verdict for `track`: the track itself (confirmed, packs, has silence), then the carrier.
    /// Sent, its stream is open in its silence, read from `source`, and `heard` hears what follows; a
    /// stream open already goes on into it (the next title, another track: no reset). A stream that
    /// opens from rest always opens behind the receiver's reset (`ReceiverReset`), before the carrier
    /// is asked, while the sound leaves by HDMI; a track that decodes anyway never runs it. Refused, a stream kept open from the last title has ended on a
    /// whole burst and the carrier is given back before this returns, so decoded sound may start at
    /// once. A `close` said while it waits on the reset means no stream opens, and the answer is for a
    /// player already gone.
    func open(_ track: PassthroughTrack, source: any TrackSource, asked: AudioPassthrough,
              heard: @escaping @Sendable (ReceiverSoundHeard) -> Void) async -> StreamVerdict
    /// The film is at `film` at `hostTime` (a start, a resume, a seek's landing). A run whose host time
    /// is earlier than `losesNothingFrom` loses the difference, laid as silence and counted.
    func run(film: CMTime, atHostTime hostTime: CMTime)
    /// Silence from the next burst that can still change: a pause, a seek, a stall, a title's end.
    func hold()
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
    /// is given back.
    func close() async
}

/// What a host hears from a passed-through title's sound.
enum ReceiverSoundHeard: Equatable, Sendable {
    /// The opening's silence has played: a run said now loses nothing to it.
    case openingOver
    /// The track's source had nothing where the track should have played: silence until it has.
    case dry
    /// The title goes to decoded sound at its place, and why: the carrier refused when asked again
    /// (the sound left HDMI, the output wraps in Dolby MAT or gives another rate), or the stream
    /// failed. The stream is stopped and the carrier given back already.
    case decodes(AudioPassthroughRefusal)
}

/// A passed-through title's sound: the one owner of everything the receiver hears from us, in one
/// order: at rest, the reset, the carrier held, the stream open (silence, the track, silence...), the
/// stream closed, the carrier given back, at rest. The stream's life is the player's: inside one player
/// it stays open through a pause of any length, a seek, a stall, the next title and another track;
/// every stream from rest opens behind the reset, by rule, so a rate asked away and back and whatever
/// else the receiver heard between players never matter. Its changes are turns (`TurnLine`), each run
/// to its end before the next, so two streams never play at once and the carrier is never given back
/// while one plays. `OpeningSilence` is read here and nowhere else.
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

    private let carrier: CarrierHold
    private let reset: any ReceiverResetting
    private let makeOutput: @Sendable () -> any ReceiverOutput
    private let makeTicks: @Sendable () -> any FeedTicks
    private let turns = TurnLine()
    /// Where the streams tell what they see.
    private let events = DispatchQueue(label: "aether.passthrough.receiver-sound.events")
    /// Where the host hears, never under a lock or inside a turn.
    private let hostCalls = DispatchQueue(label: "aether.passthrough.receiver-sound.host")
    private let lock = NSLock()
    private var opened: Opened?
    private var streamsOpened = 0
    private var lipSync = CMTime.zero
    private var muted = false
    /// Counts the closes said, so an open that waited on the reset across one opens nothing.
    private var closesSaid = 0

    /// `carrier` and the reset on it, the renderer and its feed's timer: the device's unless a test gives
    /// its own.
    init(carrier: CarrierHold, reset: (any ReceiverResetting)? = nil,
         makeOutput: @escaping @Sendable () -> any ReceiverOutput = { RendererOutput() },
         makeTicks: @escaping @Sendable () -> any FeedTicks = { TimerTicks() }) {
        self.carrier = carrier
        self.reset = reset ?? ReceiverReset(carrier: carrier)
        self.makeOutput = makeOutput
        self.makeTicks = makeTicks
    }

    // MARK: - What a host says

    func open(_ track: PassthroughTrack, source: any TrackSource, asked: AudioPassthrough,
              heard: @escaping @Sendable (ReceiverSoundHeard) -> Void) async -> StreamVerdict {
        let sent = asked.trackVerdict(for: track)
        let closes = lock.withLock { closesSaid }
        return await withCheckedContinuation { (answer: CheckedContinuation<StreamVerdict, Never>) in
            turns.take { [self] in
                answer.resume(returning: await opening(sent, source: source, heard: heard, closesWhenSaid: closes))
            }
        }
    }

    func run(film: CMTime, atHostTime hostTime: CMTime) {
        let (stream, offset) = lock.withLock { (opened?.stream, lipSync) }
        stream?.run(film: film, atHostTime: CMTimeAdd(hostTime, offset))
    }

    func hold() {
        lock.withLock { opened?.stream }?.hold()
    }

    func mute(_ on: Bool) {
        let stream = lock.withLock { () -> ReceiverStream? in
            muted = on
            return opened?.stream
        }
        stream?.mute(on)
    }

    func setLipSync(_ offset: CMTime) {
        lock.withLock { lipSync = offset }
    }

    var losesNothingFrom: CMTime? {
        lock.withLock { opened?.stream }?.losesNothingFrom
    }

    var pictureClock: CMClock? {
        lock.withLock { opened?.stream }?.pictureClock
    }

    func film(atHostTime hostTime: CMTime) -> CMTime? {
        let (stream, offset) = lock.withLock { (opened?.stream, lipSync) }
        return stream?.film(atHostTime: CMTimeAdd(hostTime, offset))
    }

    var counted: ReceiverStream.Counters? {
        lock.withLock { opened?.stream }?.counted
    }

    func outputChanged() {
        turns.take { [self] in
            guard let current = lock.withLock({ opened }) else { return }
            if case .refused(let why) = carrier.holdForStream() { moveToDecoded(current, why) }
        }
    }

    func close() async {
        lock.withLock { closesSaid += 1 }
        await turns.take { [self] in await closing() }.value
    }

    // MARK: - The turns

    private func opening(_ sent: StreamVerdict, source: any TrackSource, heard: @escaping @Sendable (ReceiverSoundHeard) -> Void,
                         closesWhenSaid: Int) async -> StreamVerdict {
        guard case .sends(let format, let silence) = sent else {
            if let kept = take() {
                await finish(kept)
                giveBackCarrier("the next track decodes")
            }
            return sent
        }
        if let current = lock.withLock({ opened }) {
            if case .refused(let why) = carrier.holdForStream() {
                stopAndGiveBack(current, "the carrier was refused for the next track")
                return .decodes(why)
            }
            goOn(current, into: silence, source: source, heard: heard)
            EngineLog.emit("[Passthrough] the stream goes on into the next \(format.rawValue) track", category: .engine)
            return sent
        }
        if carrier.leavesByHDMI {
            await reset.run()
            guard lock.withLock({ closesSaid == closesWhenSaid }) else {
                EngineLog.emit("[Passthrough] closed while the receiver's reset ran: no stream opens", category: .engine)
                giveBackCarrier("no stream opened behind the reset")
                return sent
            }
        }
        if case .refused(let why) = carrier.holdForStream() {
            giveBackCarrier("the carrier was refused")
            return .decodes(why)
        }
        openStream(silence, source: source, heard: heard)
        return sent
    }

    private func closing() async {
        guard let ended = take() else { return }
        await finish(ended)
        giveBackCarrier("the player went")
    }

    // MARK: - The stream

    /// The opening between one silence and the next on a stream the receiver is decoding: another
    /// format's was heard to need five seconds; the same format in another layout the three a decoding
    /// receiver was heard to need (not heard apart).
    private static func opening(after old: SilentFrames.Silence, before new: SilentFrames.Silence) -> TimeInterval {
        old.format == new.format ? OpeningSilence.warm : OpeningSilence.afterAnotherFormat
    }

    private func goOn(_ current: Opened, into silence: SilentFrames.Silence, source: any TrackSource,
                      heard: @escaping @Sendable (ReceiverSoundHeard) -> Void) {
        if current.silence == silence {
            current.stream.read(from: source)
        } else {
            current.stream.change(to: silence, source: source, opening: Self.opening(after: current.silence, before: silence))
        }
        lock.withLock {
            opened?.silence = silence
            opened?.heard = heard
        }
    }

    private func openStream(_ silence: SilentFrames.Silence, source: any TrackSource,
                            heard: @escaping @Sendable (ReceiverSoundHeard) -> Void) {
        let (number, muted) = lock.withLock { () -> (Int, Bool) in
            streamsOpened += 1
            return (streamsOpened, self.muted)
        }
        let stream = ReceiverStream(silence: silence, source: source, opening: OpeningSilence.fromCold, output: makeOutput(), ticks: makeTicks(),
                                    events: events) { [weak self] event in self?.streamSaid(event, number: number) }
        if muted { stream.mute(true) }
        lock.withLock { opened = Opened(stream: stream, number: number, silence: silence, heard: heard) }
        stream.start()
    }

    private func streamSaid(_ event: ReceiverStream.Event, number: Int) {
        guard let current = lock.withLock({ opened }), current.number == number else { return }
        switch event {
        case .openingOver: hostCalls.async { current.heard(.openingOver) }
        case .dry: hostCalls.async { current.heard(.dry) }
        case .failed(let why):
            turns.take { [self] in
                guard let still = lock.withLock({ opened }), still.number == number else { return }
                moveToDecoded(still, .streamFailed(why))
            }
        }
    }

    /// Every cause that moves a playing title off its bursts: the stream stops at once, then the carrier
    /// is given back, and the host is told.
    private func moveToDecoded(_ current: Opened, _ why: AudioPassthroughRefusal) {
        stopAndGiveBack(current, "the title goes to decoded sound")
        EngineLog.emit("[Passthrough] the title goes to decoded sound at its place: \(why)", category: .engine)
        hostCalls.async { current.heard(.decodes(why)) }
    }

    private func stopAndGiveBack(_ current: Opened, _ why: String) {
        guard let ended = take(), ended.number == current.number else { return }
        ended.stream.closeNow()
        giveBackCarrier(why)
    }

    /// The carrier given back: only with no stream playing. The next stream opens behind the reset.
    private func giveBackCarrier(_ why: String) {
        guard carrier.isHeld else { return }
        EngineLog.emit("[Passthrough] the carrier goes: \(why)", category: .engine)
        carrier.giveBack()
    }

    private func take() -> Opened? {
        lock.withLock {
            let current = opened
            opened = nil
            return current
        }
    }

    /// Ends `ended` on a whole burst, or at once past `closeWithin`, so a load or a stop never waits on
    /// an output whose clock has stopped.
    private func finish(_ ended: Opened) async {
        let stream = ended.stream
        events.asyncAfter(deadline: .now() + Self.closeWithin) { stream.closeNow() }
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
