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
    /// Multichannel content off, the rate, the session active, the channels: in that order.
    func ask(multichannel: Bool, sampleRate: Double, channels: Int?, activate: Bool) throws
}

#if os(iOS) || os(tvOS)
extension AVAudioSession: CarrierSession {
    func ask(multichannel: Bool, sampleRate: Double, channels: Int?, activate: Bool) throws {
        try setSupportsMultichannelContent(multichannel)
        try setPreferredSampleRate(sampleRate)
        if activate { try setActive(true) }
        if let channels, channels > 0 { try setPreferredOutputNumberOfChannels(channels) }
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
final class PassthroughCarrier: @unchecked Sendable {
    #if os(iOS) || os(tvOS)
    static let shared = PassthroughCarrier(session: AVAudioSession.sharedInstance(), quietOutput: QuietEngineOutput())
    #else
    static let shared = PassthroughCarrier(session: nil)
    #endif
    static let sampleRate = Double(IEC61937Packer.carrierRate)

    enum Verdict: Equatable, Sendable {
        case held
        case refused(AudioPassthroughRefusal)
    }

    /// Whether the session as it reads back carries the bursts. With the Apple TV's Continuous Audio
    /// Connection on, every sound goes out wrapped in Dolby MAT: the session stays at 48 kHz whatever
    /// is asked, reports 32 channels and an IO buffer of one MAT frame (960 frames, 20 ms).
    static func verdict(grantedRate: Double, outputChannels: Int, ioBufferDuration: Double) -> Verdict {
        if abs(grantedRate - sampleRate) < 1, outputChannels <= 2 { return .held }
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
    private var leadInChoice: PassthroughLeadIn?
    private var leadIn: (kind: PassthroughQuiet, cause: LeadInCause, since: Date)?
    /// The passed-through track's format, from its load until it stops: what a pause's lead-in is made for.
    private var leadInFormat: PassthroughFormat?
    /// When the lead-in last gave way and to what, until the sound it gave way to began.
    private var gaveWay: (at: Date, to: String)?
    /// What of the engine renders sound now (a native host playing, a software clock running).
    private var renderers: Set<ObjectIdentifier> = []

    init(session: (any CarrierSession)?, quietOutput: (any QuietOutput)? = nil) {
        self.session = session
        self.quietOutput = quietOutput
    }

    var isHeld: Bool { lock.withLock { before != nil } }

    // MARK: - The lead-in

    /// What starts a lead-in, and so what ends it: a load's ends as the film is ready to play (or its
    /// clock starts), a pause's only as it plays on.
    enum LeadInCause: String, Sendable {
        case load
        case paused
    }

    /// Which lead-in each format gets (`AetherEngine.passthroughLeadIn`), nil for none.
    var leadInBursts: PassthroughLeadIn? {
        get { lock.withLock { leadInChoice } }
        set {
            lock.lock()
            defer { lock.unlock() }
            leadInChoice = newValue
            EngineLog.emit("[Passthrough] lead-in around a passed-through title: \(newValue?.rawValue ?? "none")", category: .engine)
            if newValue == nil { endLocked("the lead-in was turned off") }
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
        let kind = choice.quiet(for: format)
        guard renderers.isEmpty else {
            EngineLog.emit("[Passthrough] no lead-in for a \(cause.rawValue): the engine's sound still renders", category: .engine)
            return false
        }
        if let leadIn, leadIn.kind == kind, quietOutput.isPlaying {
            self.leadIn = (kind, cause, leadIn.since)
            return true
        }
        guard quietOutput.play(QuietBursts.loop(kind, for: format)) else {
            leadIn = nil
            return false
        }
        leadIn = (kind, cause, Date())
        gaveWay = nil
        EngineLog.emit("[Passthrough] lead-in \(kind.rawValue) for a \(cause.rawValue) of \(format.rawValue)", category: .engine)
        return true
    }

    /// Stops the lead-in at once if one plays (only a `cause` one, when given): the sound `to` names is
    /// about to render.
    func giveWay(to what: String, endingOnly cause: LeadInCause? = nil) {
        lock.lock()
        defer { lock.unlock() }
        guard let leadIn, cause == nil || leadIn.cause == cause else { return }
        stopLocked()
        let now = Date()
        gaveWay = (now, what)
        EngineLog.emit("[Passthrough] lead-in \(leadIn.kind.rawValue) gave way to \(what) after "
                       + String(format: "%.3f s", now.timeIntervalSince(leadIn.since)), category: .engine)
    }

    /// Stops the lead-in and forgets it: the title stopped, another load began, the carrier went.
    func endLeadIn(_ why: String) {
        lock.lock()
        defer { lock.unlock() }
        endLocked(why)
    }

    /// `renderer` (a native host, a software clock) starts or stops rendering sound. Starting, any
    /// lead-in gives way at once, and the gap since the lead-in gave way is logged.
    func rendering(_ renderer: ObjectIdentifier, _ on: Bool, what: String) {
        lock.lock()
        defer { lock.unlock() }
        guard on else {
            renderers.remove(renderer)
            return
        }
        renderers.insert(renderer)
        if let leadIn {
            stopLocked()
            EngineLog.emit("[Passthrough] lead-in \(leadIn.kind.rawValue) stopped as \(what) began: nothing had made it give way",
                           category: .engine)
        } else if let gaveWay {
            EngineLog.emit("[Passthrough] \(what) began "
                           + String(format: "%.0f ms", Date().timeIntervalSince(gaveWay.at) * 1000)
                           + " after the lead-in gave way to \(gaveWay.to)", category: .engine)
        }
        gaveWay = nil
    }

    /// Caller holds `lock`.
    private func stopLocked() {
        quietOutput?.stop()
        leadIn = nil
    }

    /// Caller holds `lock`.
    private func endLocked(_ why: String) {
        gaveWay = nil
        leadInFormat = nil
        guard let leadIn else { return }
        stopLocked()
        EngineLog.emit("[Passthrough] lead-in \(leadIn.kind.rawValue) stopped: \(why)", category: .engine)
    }

    /// Holds the carrier, or says why the output refused it (and puts back what it had changed). Held
    /// already, it asks for the same values again, which changes nothing the output plays at.
    func hold() -> Verdict {
        lock.lock()
        defer { lock.unlock() }
        guard let session else { return .refused(.noAudioSession) }
        let wasHeld = before != nil
        if !wasHeld {
            before = (session.preferredSampleRate, session.preferredOutputNumberOfChannels, session.supportsMultichannelContent)
        }
        do {
            try session.ask(multichannel: false, sampleRate: Self.sampleRate, channels: 2, activate: true)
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
        endLocked("the carrier is no longer held")
        self.before = nil
        do {
            try session.ask(multichannel: before.multichannel, sampleRate: before.rate, channels: before.channels, activate: false)
        } catch {
            EngineLog.emit("[Passthrough] putting the session back failed: \(error)", category: .engine)
        }
    }
}

/// Where each burst goes on the source's clock, in carrier frames. Bursts last exactly as long as
/// the audio in them, so they are laid end to end from the first packet's time; a gap in the source
/// (a damaged stretch the demuxer skipped) moves the line to where the source says it is.
struct PassthroughClock {
    /// How far the line may drift from the packets before it is moved: well past a burst held back
    /// (80 ms for TrueHD) and short of anything heard as out of step.
    static let tolerance = Int64(IEC61937Packer.carrierRate / 4)

    private var next: Int64?
    private var firstFed: Int64?
    private var lastFed: Int64?

    mutating func reset() {
        next = nil
        firstFed = nil
        lastFed = nil
    }

    /// A packet of the source was fed, at `frame` on the carrier's clock (nil when it had no stamp).
    mutating func fed(at frame: Int64?) {
        guard let frame else { return }
        if firstFed == nil { firstFed = frame }
        lastFed = frame
    }

    /// The carrier frame a burst of `frames` starts at, or nil before any stamped packet; `moved` when
    /// the line had drifted and was put back.
    mutating func place(frames: Int) -> (start: Int64, moved: Bool)? {
        var moved = false
        if next == nil {
            guard let firstFed else { return nil }
            next = firstFed
        } else if let lastFed, abs(next! + Int64(frames) - lastFed) > Self.tolerance {
            next = lastFed - Int64(frames)
            moved = true
        }
        let start = next!
        next = start + Int64(frames)
        return (start, moved)
    }
}
