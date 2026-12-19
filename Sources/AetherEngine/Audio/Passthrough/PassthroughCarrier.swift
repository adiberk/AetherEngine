import Foundation
#if os(iOS) || os(tvOS)
import AVFAudio
#endif

/// The old lead-in around a passed-through title, as the two hosts still play it until they move onto
/// the receiver's stream (`ReceiverSound`), when this file goes whole. The carrier itself (the session
/// at two channels, 192 kHz) is `CarrierHold`'s; this asks it through `hold()` and `release()` and ends
/// its lead-in before the carrier is given back.
///
/// Around a passed-through title it plays quiet bursts (`startLeadIn(_:)`): from the moment a load
/// commits a track to passthrough until just before its first burst, and while it is paused. Never
/// while anything of the engine renders sound, since the output sums every sound and a burst summed
/// with anything is noise, and never around anything not passed through. Every change of what the
/// output carries goes one way (`handOver(to:endingOnly:)`): the lead-in has played its minimum
/// (`leadInMinimum`, a load's), and then it ends by its cause (`PassthroughHandOver`).
///
/// Made only by what passes sound through (`shared`): the engine's paths that run for every title
/// reach it through `made`, nil while nothing has used passthrough, so with passthrough off nothing of
/// it is made, no observer registered and no quiet output built.
final class PassthroughCarrier: @unchecked Sendable {
    /// The host's choices for the lead-in (`AetherEngine.passthroughLeadIn` and its two neighbours),
    /// kept apart from the carrier so setting them makes nothing.
    struct Choices: Sendable {
        var bursts: PassthroughQuiet?
        var handOver = PassthroughHandOver.byCause
        var minimum: TimeInterval = 1.5
    }

    private static let making = NSLock()
    nonisolated(unsafe) private static var one: PassthroughCarrier?
    nonisolated(unsafe) private static var chosen = Choices()

    /// The process's lead-in, made at the first use of passthrough with the host's choices, and the
    /// session's events it needs (the route's, an interruption's) observed from then on.
    static var shared: PassthroughCarrier {
        making.withLock {
            if let one { return one }
            #if os(iOS) || os(tvOS)
            let carrier = PassthroughCarrier(carrier: .shared, quietOutput: QuietEngineOutput())
            let center = NotificationCenter.default
            _ = center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) { _ in
                carrier.routeChanged()
            }
            _ = center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { note in
                let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init(rawValue:))
                if type == .began { carrier.setAside("an interruption began") }
            }
            #else
            let carrier = PassthroughCarrier(carrier: .shared)
            #endif
            carrier.adopt(chosen)
            one = carrier
            return carrier
        }
    }

    /// The process's lead-in if passthrough has made it.
    static var made: PassthroughCarrier? { making.withLock { one } }

    /// The host's lead-in choices; set, they reach the lead-in if it is made, and make nothing.
    static var choices: Choices {
        get { making.withLock { chosen } }
        set {
            let carrier = making.withLock { () -> PassthroughCarrier? in
                chosen = newValue
                return one
            }
            carrier?.adopt(newValue)
        }
    }

    private func adopt(_ choices: Choices) {
        leadInBursts = choices.bursts
        handOverWay = choices.handOver
        leadInMinimum = choices.minimum
    }

    private let carrier: CarrierHold
    private let lock = NSLock()
    private let quietOutput: (any QuietOutput)?
    private var leadInChoice: PassthroughQuiet?
    private var way = PassthroughHandOver.byCause
    private var leadIn: (kind: PassthroughQuiet, cause: LeadInCause, since: Date)?
    /// The passed-through track's format, from its load until it stops: what a pause's lead-in is made for.
    private var leadInFormat: PassthroughFormat?
    /// The receiver heard something else, or nothing, since the track last played (an interruption, the
    /// app away, the sound off HDMI): the next play leads in again (`takeOwedLeadIn()`).
    private var owed = false
    /// When the lead-in last gave way and to what, until the sound it gave way to began.
    private var gaveWay: (at: Date, to: String)?
    /// What of the engine renders sound now (a native host playing, a software clock running).
    private var renderers: Set<ObjectIdentifier> = []

    /// How long a load's lead-in plays at least before its track starts, counted from when it began
    /// (`AetherEngine.passthroughLeadInMinimum`): a receiver finding the bursts takes a second or two.
    var leadInMinimum: TimeInterval {
        get { lock.withLock { minimum } }
        set { lock.withLock { minimum = max(0, newValue) } }
    }
    private var minimum: TimeInterval = 1.5
    /// How long a hand-over waits to hear that the lead-in has left the output: past its queue (60 ms)
    /// and the route's latency (80 ms on the owner's HDMI) with room; an output the system stopped
    /// says nothing, and is stopped once this passes.
    var playOutLimit: TimeInterval = 0.5
    /// Counts each `play` of the quiet output, so a late word about an earlier one touches nothing.
    private var outputTurn = 0
    private let now: @Sendable () -> Date

    init(carrier: CarrierHold, quietOutput: (any QuietOutput)? = nil, now: @escaping @Sendable () -> Date = { Date() }) {
        self.carrier = carrier
        self.quietOutput = quietOutput
        self.now = now
    }

    var isHeld: Bool { carrier.isHeld }

    // MARK: - The lead-in

    /// What starts a lead-in, and so what ends it: a load's ends as the film is ready to play (or its
    /// clock starts), a pause's only as it plays on.
    enum LeadInCause: String, Sendable {
        case load
        case paused
    }

    /// How a lead-in ends as its track starts (`AetherEngine.passthroughHandOver`).
    var handOverWay: PassthroughHandOver {
        get { lock.withLock { way } }
        set { lock.withLock { way = newValue } }
    }

    /// The gap at the last start, in seconds: when the track's sound began less when the lead-in's
    /// output stopped, negative where both played at once; nil before any.
    private(set) var lastGap: TimeInterval? {
        get { lock.withLock { gap } }
        set { lock.withLock { gap = newValue } }
    }
    private var gap: TimeInterval?

    /// Which lead-in plays before every format (`AetherEngine.passthroughLeadIn`), nil for none.
    var leadInBursts: PassthroughQuiet? {
        get { lock.withLock { leadInChoice } }
        set {
            lock.lock()
            defer { lock.unlock() }
            leadInChoice = newValue
            EngineLog.emit("[Passthrough] lead-in around a passed-through title: \(newValue?.rawValue ?? "none")", category: .engine)
            if newValue == nil { endLocked("the lead-in was turned off", playingOut: false) }
        }
    }

    /// The lead-in playing, if any.
    var leadInPlaying: (kind: PassthroughQuiet, cause: LeadInCause)? {
        lock.withLock { quietOutput?.isPlaying == true ? leadIn.map { ($0.kind, $0.cause) } : nil }
    }

    /// Starts the lead-in for `cause`, made for a track of `format` (a load's; a pause's is the one its
    /// load gave): only with a lead-in chosen, on a held carrier, and while nothing of the engine renders
    /// sound. One already playing carries on and takes the new cause. False when none plays.
    @discardableResult
    func startLeadIn(_ cause: LeadInCause, format: PassthroughFormat? = nil) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if let format { leadInFormat = format }
        guard let choice = leadInChoice, let format = leadInFormat, carrier.isHeld, let quietOutput else { return false }
        guard carrier.leavesByHDMI else {
            EngineLog.emit("[Passthrough] no lead-in for a \(cause.rawValue): the sound doesn't leave by HDMI", category: .engine)
            return false
        }
        let kind = choice
        guard renderers.isEmpty else {
            EngineLog.emit("[Passthrough] no lead-in for a \(cause.rawValue): the engine's sound still renders", category: .engine)
            return false
        }
        if let leadIn, leadIn.kind == kind, quietOutput.isPlaying {
            self.leadIn = (kind, cause, leadIn.since)
            return true
        }
        outputTurn &+= 1
        guard quietOutput.play(QuietBursts.loop(kind, for: format)) else {
            leadIn = nil
            return false
        }
        leadIn = (kind, cause, now())
        gaveWay = nil
        EngineLog.emit("[Passthrough] lead-in \(kind.rawValue) for a \(cause.rawValue) of \(format.rawValue)", category: .engine)
        return true
    }

    /// How much of its minimum the `cause` lead-in still has to play, 0 once played; nil when none of
    /// that cause plays. Only a load's has a minimum: a pause's stands between two stretches of the
    /// same track, which the receiver was already decoding.
    func minimumRemaining(_ cause: LeadInCause) -> TimeInterval? {
        lock.lock()
        defer { lock.unlock() }
        guard let leadIn, leadIn.cause == cause, quietOutput?.isPlaying == true else { return nil }
        return cause == .load ? max(0, minimum - now().timeIntervalSince(leadIn.since)) : 0
    }

    /// Ends the lead-in for the sound `what` names, if one of `cause` plays (any, for nil), and returns
    /// once nothing of it can still come out: it plays to the end of its last whole burst, then a
    /// moment of zeros, and the output says when those have left it (or `playOutLimit` passes, and it
    /// is stopped). So the track's first burst never meets the lead-in's last at the output, and no
    /// burst is cut. The caller starts the track after this.
    func handOver(to what: String, endingOnly cause: LeadInCause? = nil) async {
        if playsOnToTheTracksSound(cause) {
            // It plays on: the track's sound stops it as it begins (`rendering`).
            return
        }
        guard let ending = takeLeadIn(cause) else { return }
        let left = await Self.playOut(ending.output, within: playOutLimit)
        handedOver(ending, left: left, to: what)
    }

    /// Whether the lead-in of `cause` (any, for nil) that plays ends at the track's sound, by the way asked.
    private func playsOnToTheTracksSound(_ cause: LeadInCause?) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let leadIn, cause == nil || leadIn.cause == cause else { return false }
        return way.way(for: leadIn.cause) == .atTrackSound
    }

    private struct Ending {
        let kind: PassthroughQuiet
        let since: Date
        let endedAt: Date
        let turn: Int
        let output: any QuietOutput
    }

    /// The lead-in of `cause` (any, for nil) taken off the carrier for a hand-over, if one plays.
    private func takeLeadIn(_ cause: LeadInCause?) -> Ending? {
        lock.lock()
        defer { lock.unlock() }
        guard let leadIn, cause == nil || leadIn.cause == cause, let quietOutput else { return nil }
        self.leadIn = nil
        return Ending(kind: leadIn.kind, since: leadIn.since, endedAt: now(), turn: outputTurn, output: quietOutput)
    }

    /// The hand-over done: stopped where the output never said it had played out (and nothing has
    /// played on it since), and logged.
    private func handedOver(_ ending: Ending, left: Bool, to what: String) {
        lock.lock()
        defer { lock.unlock() }
        if !left, ending.turn == outputTurn, leadIn == nil { ending.output.stop() }
        let gone = now()
        gaveWay = (gone, what)
        EngineLog.emit("[Passthrough] lead-in \(ending.kind.rawValue) played "
                       + String(format: "%.3f s", ending.endedAt.timeIntervalSince(ending.since))
                       + (left ? ", ended on its last whole burst and left the output in " : ", ended and was stopped after ")
                       + String(format: "%.0f ms", gone.timeIntervalSince(ending.endedAt) * 1000)
                       + "; handed over to \(what)", category: .engine)
    }

    /// Asks `output` to play out, and says whether it heard back within `limit`.
    private static func playOut(_ output: any QuietOutput, within limit: TimeInterval) async -> Bool {
        let once = OnceAnswer()
        return await withCheckedContinuation { (answer: CheckedContinuation<Bool, Never>) in
            once.set(answer)
            output.finish { once.answer(true) }
            Task {
                try? await Task.sleep(for: .seconds(limit))
                once.answer(false)
            }
        }
    }

    /// The output was taken or moved under the lead-in (an interruption, the app leaving the screen,
    /// the sound off HDMI): stopped where it is, since the output is no longer the receiver's, and the
    /// title's next play leads in again. The track's format is kept for it.
    func setAside(_ why: String) {
        lock.lock()
        defer { lock.unlock() }
        guard leadInFormat != nil else { return }
        owed = true
        guard let leadIn else { return }
        stopLocked()
        EngineLog.emit("[Passthrough] lead-in \(leadIn.kind.rawValue) stopped at once: \(why)", category: .engine)
    }

    /// The route changed: off HDMI, the lead-in stops and none plays until it is back.
    func routeChanged() {
        guard !carrier.leavesByHDMI else { return }
        setAside("the sound left HDMI")
    }

    /// Whether the receiver heard something else since the track last played (`setAside(_:)`); asked
    /// once by the play that answers it.
    func takeOwedLeadIn() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let owes = owed
        owed = false
        return owes
    }

    /// Stops the lead-in and forgets it: the title stopped, another load began, the carrier went.
    func endLeadIn(_ why: String) {
        lock.lock()
        defer { lock.unlock() }
        endLocked(why)
    }

    /// `renderer` (a native host, a software clock) starts or stops rendering sound. Starting, a lead-in
    /// still playing stops at once, no tail (the default way to end it, `PassthroughHandOver.atTrackSound`),
    /// and the gap is logged, signed: when the sound began less when the lead-in's output stopped.
    func rendering(_ renderer: ObjectIdentifier, _ on: Bool, what: String) {
        lock.lock()
        defer { lock.unlock() }
        guard on else {
            renderers.remove(renderer)
            return
        }
        renderers.insert(renderer)
        let began = now()
        if let leadIn {
            stopLocked()
            gap = began.timeIntervalSince(now())
            EngineLog.emit("[Passthrough] gap " + String(format: "%+.1f ms", gap! * 1000) + " (negative: both at once): "
                           + "\(what) began, the lead-in \(leadIn.kind.rawValue) stopped at once after "
                           + String(format: "%.3f s", began.timeIntervalSince(leadIn.since))
                           + (way.way(for: leadIn.cause) == .drained ? " (it was to be played out first: nothing had handed it over)" : ""), category: .engine)
        } else if let gaveWay {
            gap = began.timeIntervalSince(gaveWay.at)
            EngineLog.emit("[Passthrough] gap " + String(format: "%+.1f ms", gap! * 1000) + " (negative: both at once): "
                           + "\(what) began after the lead-in had left the output for \(gaveWay.to)", category: .engine)
        }
        gaveWay = nil
    }

    /// Caller holds `lock`.
    private func stopLocked() {
        quietOutput?.stop()
        leadIn = nil
    }

    /// Caller holds `lock`. Played out to the end of its last whole burst, nothing waiting on it (a
    /// title's stop, the next load: seconds of silence follow); at once where the carrier goes or the
    /// lead-in is turned off.
    private func endLocked(_ why: String, playingOut: Bool = true) {
        gaveWay = nil
        leadInFormat = nil
        owed = false
        guard let leadIn else { return }
        if playingOut, let quietOutput {
            self.leadIn = nil
            quietOutput.finish {}
        } else {
            stopLocked()
        }
        EngineLog.emit("[Passthrough] lead-in \(leadIn.kind.rawValue) stopped: \(why)", category: .engine)
    }

    /// The carrier for a lead-in load (`CarrierHold.hold()`); refused, the lead-in ends and the
    /// carrier is given back, so nothing is left changed.
    func hold() -> CarrierHold.Verdict {
        let verdict = carrier.hold()
        if case .refused = verdict { release() }
        return verdict
    }

    /// The lead-in ends at once, then the carrier is given back.
    func release() {
        lock.withLock { endLocked("the carrier is no longer held", playingOut: false) }
        carrier.giveBack()
    }
}

/// A continuation answered once, by whichever comes first.
private final class OnceAnswer: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: CheckedContinuation<Bool, Never>?
    private var answered: Bool?

    func set(_ continuation: CheckedContinuation<Bool, Never>) {
        lock.lock()
        if let answered {
            lock.unlock()
            continuation.resume(returning: answered)
            return
        }
        waiting = continuation
        lock.unlock()
    }

    func answer(_ value: Bool) {
        lock.lock()
        guard answered == nil else { return lock.unlock() }
        answered = value
        let waiting = waiting
        self.waiting = nil
        lock.unlock()
        waiting?.resume(returning: value)
    }
}
