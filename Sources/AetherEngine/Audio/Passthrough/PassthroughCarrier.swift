import Foundation
#if os(iOS) || os(tvOS)
import AVFAudio
#endif

/// The session the carrier writes: the shared `AVAudioSession` on a device, a fake in the tests.
protocol CarrierSession: AnyObject {
    var preferredSampleRate: Double { get }
    var preferredOutputNumberOfChannels: Int { get }
    var supportsMultichannelContent: Bool { get }
    var sampleRate: Double { get }
    var outputNumberOfChannels: Int { get }
    var maximumOutputNumberOfChannels: Int { get }
    var ioBufferDuration: TimeInterval { get }
    /// Whether the sound leaves by HDMI and not over AirPlay: the only place bursts may go.
    var leavesByHDMI: Bool { get }
    /// Multichannel content off, the rate, the session active, the channels: in that order.
    func ask(multichannel: Bool, sampleRate: Double, channels: Int?, activate: Bool) throws
    /// Multichannel content as asked, then the session active: no rate (the receiver's reset).
    func activate(multichannel: Bool) throws
    /// The preferred output channel count, 0 for no preference.
    func preferChannels(_ count: Int) throws
}

#if os(iOS) || os(tvOS)
extension AVAudioSession: CarrierSession {
    var leavesByHDMI: Bool {
        let ports = currentRoute.outputs.map(\.portType)
        return ports.contains(.HDMI) && !ports.contains(.airPlay)
    }

    func ask(multichannel: Bool, sampleRate: Double, channels: Int?, activate: Bool) throws {
        try setSupportsMultichannelContent(multichannel)
        try setPreferredSampleRate(sampleRate)
        if activate { try setActive(true) }
        if let channels, channels > 0 { try setPreferredOutputNumberOfChannels(channels) }
    }

    func activate(multichannel: Bool) throws {
        try setSupportsMultichannelContent(multichannel)
        try setActive(true)
    }

    func preferChannels(_ count: Int) throws {
        try setPreferredOutputNumberOfChannels(count)
    }
}
#endif

/// The output the bursts ride on: the audio session at two channels, 192 kHz, multichannel content
/// off, so nothing between the engine and HDMI mixes, resamples or wraps the words. One per process,
/// since the session is.
///
/// The output keeps the first rate it plays at for as long as the link runs, so the carrier is held
/// for the host's whole use of passthrough (`AetherEngine.holdPassthroughCarrier()`), from before the
/// first sound, and given back only when the host stops using it (`releasePassthroughCarrier()`):
/// never between titles, seeks, track changes or engine restarts. A load that passes a track through
/// asks again (the same values, no change of rate) for its verdict. While it is held every other
/// track plays as stereo at 192 kHz, and nothing in the engine writes the session's rate, channels or
/// multichannel setting, nor lets the session go at a teardown.
///
/// Around a passed-through title the carrier plays quiet bursts, the lead-in (`startLeadIn(_:)`):
/// from the moment a load commits a track to passthrough until just before its first burst, and
/// while it is paused, so the receiver is already decoding when the track's bursts come. Never
/// while anything of the engine renders sound, since the output sums every sound and a burst summed
/// with anything is noise, and never around anything not passed through.
///
/// Every change of what the output carries goes one way (`handOver(to:endingOnly:)`): the lead-in
/// has played its minimum (`leadInMinimum`, a load's), and then it ends by its cause (`PassthroughHandOver`):
/// a load's plays on while the host starts and stops at once as the track's sound begins
/// (`rendering(_:_:what:)`), so the receiver never meets a silent stretch before a track it hasn't
/// decoded yet; a pause's ends on the edge of its last whole burst and leaves the output before the track
/// plays on.
final class PassthroughCarrier: @unchecked Sendable {
    #if os(iOS) || os(tvOS)
    static let shared: PassthroughCarrier = {
        let carrier = PassthroughCarrier(session: AVAudioSession.sharedInstance(), quietOutput: QuietEngineOutput())
        let center = NotificationCenter.default
        _ = center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) { _ in
            carrier.routeChanged()
        }
        _ = center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { note in
            let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init(rawValue:))
            if type == .began { carrier.setAside("an interruption began") }
        }
        return carrier
    }()
    #else
    static let shared = PassthroughCarrier(session: nil)
    #endif

    enum Verdict: Equatable, Sendable {
        case held
        case refused(AudioPassthroughRefusal)
    }

    /// Whether the session as it reads back carries the bursts. With the Apple TV's Continuous Audio
    /// Connection on, every sound goes out wrapped in Dolby MAT: the session stays at 48 kHz whatever
    /// is asked, reports 32 channels and an IO buffer of one MAT frame (960 frames, 20 ms).
    static func verdict(grantedRate: Double, outputChannels: Int, ioBufferDuration: Double) -> Verdict {
        if abs(grantedRate - Double(Carrier.rate)) < 1, outputChannels <= Carrier.channels { return .held }
        if outputChannels >= 32 || abs(ioBufferDuration - 0.020) < 0.0005 {
            return .refused(.outputWrapsInDolbyMAT)
        }
        return .refused(.outputRefused(sampleRate: Int(grantedRate), channels: outputChannels))
    }

    private let session: (any CarrierSession)?
    private let lock = NSLock()
    /// What the session had before the first hold: what a release puts back.
    private var before: (rate: Double, channels: Int, multichannel: Bool)?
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

    init(session: (any CarrierSession)?, quietOutput: (any QuietOutput)? = nil, now: @escaping @Sendable () -> Date = { Date() }) {
        self.session = session
        self.quietOutput = quietOutput
        self.now = now
    }

    var isHeld: Bool { lock.withLock { before != nil } }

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
        guard let choice = leadInChoice, let format = leadInFormat, before != nil, let quietOutput else { return false }
        guard session?.leavesByHDMI != false else {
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
        guard session?.leavesByHDMI == false else { return }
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

    /// Holds the carrier, or says why the output refused it (and puts back what it had changed). Held
    /// already, it asks for the same values again, which changes nothing the output plays at.
    func hold() -> Verdict {
        lock.lock()
        defer { lock.unlock() }
        guard let session else { return .refused(.noAudioSession) }
        let wasHeld = before != nil
        noteBefore(session)
        do {
            try session.ask(multichannel: false, sampleRate: Double(Carrier.rate), channels: Carrier.channels, activate: true)
        } catch {
            EngineLog.emit("[Passthrough] the session refused the carrier: \(error)", category: .engine)
        }
        let verdict = Self.verdict(grantedRate: session.sampleRate, outputChannels: session.outputNumberOfChannels,
                                   ioBufferDuration: session.ioBufferDuration)
        EngineLog.emit("[Passthrough] carrier \(wasHeld ? "asked again" : "asked"): rate=\(Int(session.sampleRate)) "
                       + "channels=\(session.outputNumberOfChannels) of \(session.maximumOutputNumberOfChannels) "
                       + "io=\(String(format: "%.4f", session.ioBufferDuration)) -> \(verdict)", category: .engine)
        if case .refused = verdict { putBack(session) }
        return verdict
    }

    /// The carrier for the receiver's stream: `hold()`, asked only while the sound leaves by HDMI. The
    /// HDMI port's channel count decides nothing (rule 3 of HomeTV's `docs/plans/passthrough-one-stream.md`,
    /// 2026-12-19): it read six with bursts decoding after the receiver's reset, and two with the link
    /// stuck by the rate. The lead-in's loads still ask `hold()` alone, which reads no route; the two
    /// become one when the lead-in goes (piece 5).
    func holdForStream() -> Verdict {
        if let session, !session.leavesByHDMI {
            EngineLog.emit("[Passthrough] carrier not asked: the sound doesn't leave by HDMI", category: .engine)
            return .refused(.notHDMI)
        }
        return hold()
    }

    /// Whether the sound leaves by HDMI, the only place bursts may go; false with no session. Read
    /// without the carrier's lock, as `holdForStream()` reads it: a route read takes its own time.
    var leavesByHDMI: Bool { session?.leavesByHDMI ?? false }

    // MARK: - The receiver's reset (`ReceiverReset`), whose every write to the session is made here

    /// The reset's steps before its silent Atmos: multichannel content off, the session active, and no
    /// channel preference, two asked first while the session reads another count (as upstream's
    /// `settleOnTransportChannels`, then `clearChannelPreference`). What the session had is noted first,
    /// as a hold notes it, so a release puts it back.
    func readyForReset() {
        lock.lock()
        defer { lock.unlock() }
        guard let session else { return }
        noteBefore(session)
        do {
            try session.activate(multichannel: false)
        } catch {
            EngineLog.emit("[Passthrough] receiver reset: the session refused multichannel off or activation: \(error)", category: .engine)
        }
        clearChannelPreference(session)
        let read = session.outputNumberOfChannels
        if read != Carrier.channels {
            do {
                try session.preferChannels(Carrier.channels)
            } catch {
                EngineLog.emit("[Passthrough] receiver reset: \(Carrier.channels) channels refused: \(error)", category: .engine)
            }
            let asked = session.outputNumberOfChannels
            clearChannelPreference(session)
            EngineLog.emit("[Passthrough] receiver reset: the session read \(read) channels, \(asked) with \(Carrier.channels) asked, "
                           + "\(session.outputNumberOfChannels) with no preference", category: .engine)
        } else {
            EngineLog.emit("[Passthrough] receiver reset: the session active, multichannel off, \(read) channels, no preference",
                           category: .engine)
        }
    }

    /// The reset's carrier rate, asked after its silent Atmos and before it settles: the rate alone,
    /// through the same ask as a hold, so the session's rate has this one writer. The stream's hold then
    /// asks the same rate again, with its two channels.
    func askRate() {
        lock.lock()
        defer { lock.unlock() }
        guard let session else { return }
        noteBefore(session)
        do {
            try session.ask(multichannel: false, sampleRate: Double(Carrier.rate), channels: nil, activate: false)
        } catch {
            EngineLog.emit("[Passthrough] receiver reset: the session refused the carrier's rate: \(error)", category: .engine)
        }
        EngineLog.emit("[Passthrough] receiver reset: the carrier's rate asked, \(Int(session.sampleRate)) granted", category: .engine)
    }

    /// Caller holds `lock`. What the session had before the first write of ours: what a release puts back.
    private func noteBefore(_ session: any CarrierSession) {
        guard before == nil else { return }
        before = (session.preferredSampleRate, session.preferredOutputNumberOfChannels, session.supportsMultichannelContent)
    }

    /// Caller holds `lock`. No channel preference, if there is one.
    private func clearChannelPreference(_ session: any CarrierSession) {
        let now = session.preferredOutputNumberOfChannels
        guard now != 0 else { return }
        do {
            try session.preferChannels(0)
        } catch {
            EngineLog.emit("[Passthrough] receiver reset: the channel preference \(now) not cleared: \(error)", category: .engine)
        }
    }

    /// Gives the carrier back, if it is held: the rate, channels and multichannel setting from before.
    func release() {
        lock.lock()
        defer { lock.unlock() }
        guard let session, before != nil else { return }
        putBack(session)
        EngineLog.emit("[Passthrough] carrier given back", category: .engine)
    }

    /// Caller holds `lock`.
    private func putBack(_ session: any CarrierSession) {
        guard let before else { return }
        endLocked("the carrier is no longer held", playingOut: false)
        self.before = nil
        do {
            try session.ask(multichannel: before.multichannel, sampleRate: before.rate, channels: before.channels, activate: false)
        } catch {
            EngineLog.emit("[Passthrough] putting the session back failed: \(error)", category: .engine)
        }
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
