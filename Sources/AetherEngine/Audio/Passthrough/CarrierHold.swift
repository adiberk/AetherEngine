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
    /// Whether the route has no output at all (the HDMI link down: `ports=[]` in the log).
    var hasNoOutput: Bool { get }
    /// Multichannel content as asked, the rate, the session active, the channels: in that order.
    func ask(multichannel: Bool, sampleRate: Double, channels: Int?, activate: Bool) throws
    /// Multichannel content as asked, then the session active: no rate (the receiver's reset).
    func activate(multichannel: Bool) throws
    /// The preferred output channel count, 0 for no preference.
    func preferChannels(_ count: Int) throws
    /// What the session had, put back write by write, each tried whatever the one before did:
    /// multichannel content, the rate (a rate of 0, no preference, is left as it stands: nothing clears
    /// one), the channels (0 is no preference). Each write the session refused, with its error.
    func putBack(multichannel: Bool, sampleRate: Double, channels: Int) -> [PutBackRefusal]
    /// The session's mode, by name (`AVAudioSession.Mode`'s raw value).
    var modeName: String { get }
    /// The session in the mode named `name`.
    func setMode(named name: String) throws
}

/// A write `CarrierSession.putBack` was refused, and the session's error.
struct PutBackRefusal: Equatable, Sendable {
    enum Write: Equatable, Sendable { case multichannel, rate, channels }
    let write: Write
    let error: String
}

#if os(iOS) || os(tvOS)
extension AVAudioSession: CarrierSession {
    var leavesByHDMI: Bool {
        let ports = currentRoute.outputs.map(\.portType)
        return ports.contains(.HDMI) && !ports.contains(.airPlay)
    }

    var hasNoOutput: Bool { currentRoute.outputs.isEmpty }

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

    func putBack(multichannel: Bool, sampleRate: Double, channels: Int) -> [PutBackRefusal] {
        var refused: [PutBackRefusal] = []
        do { try setSupportsMultichannelContent(multichannel) } catch { refused.append(.init(write: .multichannel, error: "\(error)")) }
        if sampleRate > 0 {
            do { try setPreferredSampleRate(sampleRate) } catch { refused.append(.init(write: .rate, error: "\(error)")) }
        }
        do { try setPreferredOutputNumberOfChannels(channels) } catch { refused.append(.init(write: .channels, error: "\(error)")) }
        return refused
    }

    var modeName: String { mode.rawValue }

    func setMode(named name: String) throws {
        try setMode(Mode(rawValue: name))
    }
}
#endif

/// The carrier the bursts ride on, held in the audio session in one of its shapes (`Carrier`), so nothing
/// between the engine and HDMI mixes, resamples or wraps the words. It asks the session for the shape
/// in the shape's order, reads back whether the output took it (`verdict`), remembers what the session
/// had before its first write and puts that back when given back. The one writer of the session's rate
/// and channels for passthrough: the receiver's reset asks its steps here too (`readyForReset(_:)`,
/// `askRate(_:)`).
///
/// One per process, since the session is (`shared`), made only by what passes sound through: with
/// passthrough off nothing makes it (`isHeldNow` reads false without making it), and nothing here writes the session. Its users
/// keep the order that matters: a stream playing on the carrier is stopped before the carrier is
/// given back, since a rate asked away while bursts play is heard as noise and was heard to leave
/// the output in static for good (2026-12-17). It never deactivates the session: the system's audio
/// service crashed on the tvOS 27.4 beta as a session holding eight channels at 192 kHz was deactivated.
final class CarrierHold: @unchecked Sendable {
    enum Verdict: Equatable, Sendable {
        case held
        case refused(AudioPassthroughRefusal)
    }

    /// How long after a shape barred by an audio service reset is asked a reset still bars it: upstream's.
    static let audioServerResetWindow: TimeInterval = 10
    /// The session's default mode by name: `AVAudioSession.Mode.default`'s raw value.
    static let defaultMode = "AVAudioSessionModeDefault"

    private static let making = NSLock()
    nonisolated(unsafe) private static var one: CarrierHold?

    /// The process's carrier, made at the first use of passthrough.
    static var shared: CarrierHold {
        making.withLock {
            if let one { return one }
            #if os(iOS) || os(tvOS)
            let made = CarrierHold(session: AVAudioSession.sharedInstance())
            #else
            let made = CarrierHold(session: nil)
            #endif
            one = made
            return made
        }
    }

    /// Whether the process's carrier is held, without making it.
    static var isHeldNow: Bool { making.withLock { one }?.isHeld ?? false }

    /// Whether the session as it reads back carries `carrier`'s bursts. With the Apple TV's Continuous
    /// Audio Connection on, every sound goes out wrapped in Dolby MAT: the session stays at 48 kHz
    /// whatever is asked, reports 32 channels and an IO buffer of one MAT frame (960 frames, 20 ms).
    static func verdict(grantedRate: Double, outputChannels: Int, ioBufferDuration: Double, carrier: Carrier) -> Verdict {
        if abs(grantedRate - Double(Carrier.rate)) < 1, carrier.grantedChannels.contains(outputChannels) { return .held }
        if outputChannels >= 32 || abs(ioBufferDuration - 0.020) < 0.0005 {
            return .refused(.outputWrapsInDolbyMAT)
        }
        return .refused(.outputRefused(sampleRate: Int(grantedRate), channels: outputChannels))
    }

    private let session: (any CarrierSession)?
    private let now: @Sendable () -> TimeInterval
    private let lock = NSLock()
    /// What the session had before the first write: what giving back puts back.
    private var before: (rate: Double, channels: Int, multichannel: Bool, mode: String)?
    /// The shape last asked that an audio service reset bars, and when.
    private var barrable: (carrier: Carrier, askedAt: TimeInterval)?
    /// The shapes an audio service reset has barred until the app starts again.
    private var barred: [Carrier] = []
    private var heldShape: Carrier?
    private var resetObserver: NSObjectProtocol?

    /// A carrier on `session`, reading the time from `now` (the system's uptime unless a test gives its own).
    init(session: (any CarrierSession)?, now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.session = session
        self.now = now
    }

    /// Whether something of ours has written the session and not given it back.
    var isHeld: Bool { lock.withLock { before != nil } }

    /// Whether the sound leaves by HDMI, the only place bursts may go; false with no session. Read
    /// without the lock: a route read takes its own time.
    var leavesByHDMI: Bool { session?.leavesByHDMI ?? false }

    /// Whether the route has no output at all; false with no session.
    var outputIsGone: Bool { session?.hasNoOutput ?? false }

    /// The refusals of `carrier` that cost nothing, said before a reset or a rate is asked: the sound off
    /// HDMI, no session, the shape barred by an audio service reset, and, for a shape that reads the
    /// route's maximum first (`Carrier.readsMaximumFirst`: eight), a route offering fewer: the session
    /// made active with the shape's multichannel setting first (the channel count is to be asked of an
    /// active session, and the maximum read there), then the maximum read, nothing asked past it.
    func refusal(before carrier: Carrier) -> AudioPassthroughRefusal? {
        if session != nil, !leavesByHDMI {
            EngineLog.emit("[Passthrough] carrier not asked: the sound doesn't leave by HDMI", category: .engine)
            return .notHDMI
        }
        lock.lock()
        defer { lock.unlock() }
        guard let session else { return .noAudioSession }
        if barred.contains(carrier) {
            EngineLog.emit("[Passthrough] \(carrier.channels)-channel carrier not asked: the audio service was reset under it", category: .engine)
            return .audioServerReset
        }
        guard carrier.readsMaximumFirst else { return nil }
        noteBefore(session)
        askDefaultMode(carrier, session)
        do {
            try session.activate(multichannel: carrier.multichannelContent)
        } catch {
            EngineLog.emit("[Passthrough] the session refused multichannel \(carrier.multichannelContent) or activation: \(error)",
                           category: .engine)
        }
        let available = session.maximumOutputNumberOfChannels
        guard available < carrier.channels else { return nil }
        EngineLog.emit("[Passthrough] \(carrier.channels)-channel carrier not asked: the route offers \(available)", category: .engine)
        return .notEnoughChannels(available: available)
    }

    /// Asks the session for `carrier`, in its order, and says whether the output took it: its refusals
    /// that cost nothing first (`refusal(before:)`, which makes an eight-channel session active), then two
    /// channels with the rate, or eight asked, read and cleared before the rate. Held already (a route
    /// change, the next track): two channels are asked the same values again, which changes nothing the
    /// output plays at; eight are only read back (`Carrier.asksAgainWhileHeld`): the sound still by
    /// HDMI, the shape not barred, the session still at the carrier's rate and channels, and refused on a
    /// mismatch. Refused, nothing is put back here: the caller stops whatever plays on the carrier first,
    /// then gives it back (`giveBack()`). An ask the session throws on is answered once, never asked
    /// again in a loop. The HDMI port's channel count decides nothing (heard 2026-12-19: six with bursts
    /// decoding after the reset, two with the output stuck by the rate).
    func hold(_ carrier: Carrier) -> Verdict {
        if !carrier.asksAgainWhileHeld, lock.withLock({ heldShape == carrier }) { return readBack(carrier) }
        if let refused = refusal(before: carrier) { return .refused(refused) }
        lock.lock()
        defer { lock.unlock() }
        guard let session else { return .refused(.noAudioSession) }
        let wasHeld = before != nil
        if heldShape == carrier { sayWhatMoved(carrier, session) }
        noteBefore(session)
        noteAsked(carrier)
        askDefaultMode(carrier, session)
        do {
            if carrier.clearsChannelPreference {
                if let refused = askAndClear(carrier, session) { return .refused(refused) }
                try session.ask(multichannel: carrier.multichannelContent, sampleRate: Double(Carrier.rate), channels: nil, activate: true)
            } else {
                try session.ask(multichannel: carrier.multichannelContent, sampleRate: Double(Carrier.rate), channels: carrier.channels,
                                activate: true)
            }
        } catch {
            EngineLog.emit("[Passthrough] the session refused the carrier: \(error)", category: .engine)
        }
        let verdict = Self.verdict(grantedRate: session.sampleRate, outputChannels: session.outputNumberOfChannels,
                                   ioBufferDuration: session.ioBufferDuration, carrier: carrier)
        if verdict == .held { heldShape = carrier }
        EngineLog.emit("[Passthrough] \(carrier.channels)-channel carrier \(wasHeld ? "asked again" : "asked"): rate=\(Int(session.sampleRate)) "
                       + "channels=\(session.outputNumberOfChannels) of \(session.maximumOutputNumberOfChannels) "
                       + "io=\(String(format: "%.4f", session.ioBufferDuration)) -> \(verdict)", category: .engine)
        return verdict
    }

    /// The held shape read back, nothing written: off HDMI, barred, or the session no longer at the
    /// carrier's rate and channels, it is refused.
    private func readBack(_ carrier: Carrier) -> Verdict {
        if session != nil, !leavesByHDMI {
            EngineLog.emit("[Passthrough] the held \(carrier.channels)-channel carrier read back: the sound no longer leaves by HDMI",
                           category: .engine)
            return .refused(.notHDMI)
        }
        lock.lock()
        defer { lock.unlock() }
        guard let session else { return .refused(.noAudioSession) }
        if barred.contains(carrier) { return .refused(.audioServerReset) }
        sayWhatMoved(carrier, session)
        let verdict = Self.verdict(grantedRate: session.sampleRate, outputChannels: session.outputNumberOfChannels,
                                   ioBufferDuration: session.ioBufferDuration, carrier: carrier)
        EngineLog.emit("[Passthrough] the held \(carrier.channels)-channel carrier read back, nothing asked: rate=\(Int(session.sampleRate)) "
                       + "channels=\(session.outputNumberOfChannels) -> \(verdict)", category: .engine)
        return verdict
    }

    /// Puts back the rate, channels and multichannel setting from before the first write, if something
    /// of ours wrote the session, "no channel preference" included, each write tried whatever another
    /// did, then the mode, if a shape set the default one and it still reads so. Only once nothing plays
    /// on the carrier (for eight, once the output unit has stopped). A channel count the route refuses
    /// (the host's eight on a route of six, or on the empty route of an HDMI link gone: -50, at every
    /// give-back on 2026-12-21) is cleared to no preference instead, rather than leave the carrier's.
    func giveBack() {
        lock.lock()
        defer { lock.unlock() }
        guard let session, let before else { return }
        self.before = nil
        heldShape = nil
        for refused in session.putBack(multichannel: before.multichannel, sampleRate: before.rate, channels: before.channels) {
            switch refused.write {
            case .multichannel:
                EngineLog.emit("[Passthrough] putting the session back: refused multichannel \(before.multichannel): \(refused.error)",
                               category: .engine)
            case .rate:
                EngineLog.emit("[Passthrough] putting the session back: refused rate \(Int(before.rate)): \(refused.error)",
                               category: .engine)
            case .channels:
                let cleared: String
                if before.channels == 0 {
                    cleared = "nothing else to put"
                } else {
                    do {
                        try session.preferChannels(0)
                        cleared = "no channel preference instead"
                    } catch {
                        cleared = "no channel preference refused too: \(error)"
                    }
                }
                EngineLog.emit("[Passthrough] putting the session back: channels \(before.channels == 0 ? "no preference" : String(before.channels)) "
                               + "refused (\(refused.error)), the route's maximum \(session.maximumOutputNumberOfChannels): \(cleared)",
                               category: .engine)
            }
        }
        // The mode only if it is still the one a shape set: another's change is that one's.
        if before.mode != Self.defaultMode, session.modeName == Self.defaultMode {
            do {
                try session.setMode(named: before.mode)
                EngineLog.emit("[Passthrough] session mode default -> \(before.mode), put back", category: .engine)
            } catch {
                EngineLog.emit("[Passthrough] the session mode \(before.mode) not put back: \(error)", category: .engine)
            }
        }
        EngineLog.emit("[Passthrough] carrier given back: rate \(Int(before.rate)), "
                       + "channels \(before.channels == 0 ? "no preference" : String(before.channels)), "
                       + "multichannel \(before.multichannel); the session reads \(session.outputNumberOfChannels) channels "
                       + "at \(Int(session.sampleRate))", category: .engine)
    }

    /// The system's audio service was reset (`AVAudioSession.mediaServicesWereResetNotification`): a
    /// shape that bars itself on it, held now or asked within `audioServerResetWindow`, is refused until
    /// the app starts again.
    func audioServerWasReset() {
        lock.withLock {
            guard let barrable, heldShape == barrable.carrier || now() - barrable.askedAt <= Self.audioServerResetWindow,
                  !barred.contains(barrable.carrier) else { return }
            barred.append(barrable.carrier)
            EngineLog.emit("[Passthrough] the audio service was reset under the \(barrable.carrier.channels)-channel carrier: "
                           + "not asked again until the app starts again", category: .engine)
        }
    }

    // MARK: - The receiver's reset (`ReceiverReset`)

    /// The reset's steps before its silent Atmos, for `carrier`: the default mode where the shape runs in
    /// it, multichannel content as the shape has it, the session active, then the shape's channels asked
    /// and the preference cleared (upstream's `settleOnTransportChannels`, then `clearChannelPreference`),
    /// whatever the session reads: its count reads back late, and a session read as two just after the
    /// app asked for the output's all (32, heard 2026-12-20, 13:57:21) never had two asked, and the bar
    /// stayed in static; and after an eight-channel run the output was seen to stay at eight with its
    /// preference cleared until two were asked then cleared (upstream issue 1302, 2026-12-20). Never past
    /// the route's maximum where the shape reads it (`Carrier.readsMaximumFirst`).
    func readyForReset(_ carrier: Carrier) {
        lock.lock()
        defer { lock.unlock() }
        guard let session else { return }
        noteBefore(session)
        noteAsked(carrier)
        askDefaultMode(carrier, session)
        do {
            try session.activate(multichannel: carrier.multichannelContent)
        } catch {
            EngineLog.emit("[Passthrough] receiver reset: the session refused multichannel \(carrier.multichannelContent) or activation: \(error)",
                           category: .engine)
        }
        let read = session.outputNumberOfChannels
        guard !carrier.readsMaximumFirst || session.maximumOutputNumberOfChannels >= carrier.channels else {
            EngineLog.emit("[Passthrough] receiver reset: \(carrier.channels) channels not asked, the route offers "
                           + "\(session.maximumOutputNumberOfChannels)", category: .engine)
            return
        }
        do {
            try session.preferChannels(carrier.channels)
        } catch {
            EngineLog.emit("[Passthrough] receiver reset: \(carrier.channels) channels refused: \(error)", category: .engine)
        }
        let asked = session.outputNumberOfChannels
        clearChannelPreference(session)
        EngineLog.emit("[Passthrough] receiver reset: the session read \(read) channels, \(asked) with \(carrier.channels) asked, "
                       + "\(session.outputNumberOfChannels) with no preference", category: .engine)
    }

    /// The reset's carrier rate, asked after its silent Atmos (where the shape plays one) and before it
    /// settles: the rate alone, through the same ask as a hold. The stream's hold then asks the same rate
    /// again, with the shape's channels.
    func askRate(_ carrier: Carrier) {
        lock.lock()
        defer { lock.unlock() }
        guard let session else { return }
        noteBefore(session)
        do {
            try session.ask(multichannel: carrier.multichannelContent, sampleRate: Double(Carrier.rate), channels: nil, activate: false)
        } catch {
            EngineLog.emit("[Passthrough] receiver reset: the session refused the carrier's rate: \(error)", category: .engine)
        }
        EngineLog.emit("[Passthrough] receiver reset: the carrier's rate asked, \(Int(session.sampleRate)) granted", category: .engine)
    }

    /// Caller holds `lock`.
    private func noteBefore(_ session: any CarrierSession) {
        guard before == nil else { return }
        before = (session.preferredSampleRate, session.preferredOutputNumberOfChannels, session.supportsMultichannelContent,
                  session.modeName)
    }

    /// Caller holds `lock`. The default mode, for a shape that runs in it and a session not in it yet.
    private func askDefaultMode(_ carrier: Carrier, _ session: any CarrierSession) {
        let mode = session.modeName
        guard carrier.runsInDefaultMode, mode != Self.defaultMode else { return }
        do {
            try session.setMode(named: Self.defaultMode)
            EngineLog.emit("[Passthrough] session mode \(mode) -> default while the \(carrier.channels)-channel carrier plays",
                           category: .engine)
        } catch {
            EngineLog.emit("[Passthrough] the session refused the default mode: \(error)", category: .engine)
        }
    }

    /// Caller holds `lock`, with `carrier` held. Says so when the rate, or the mode where the shape set
    /// it, has moved from what was asked: something outside the engine wrote the session while bursts
    /// play (a host's own session setup at a play or a seek turned every 192 kHz stream to white noise,
    /// upstream issue 1302). Read where the session is already looked at again, never observed.
    private func sayWhatMoved(_ carrier: Carrier, _ session: any CarrierSession) {
        let rate = Int(session.sampleRate)
        if rate != Carrier.rate {
            EngineLog.emit("[Passthrough] the session's rate went from \(Carrier.rate) to \(rate) Hz while bursts play: "
                           + "something outside the engine changed it", category: .engine)
        }
        let mode = session.modeName
        if carrier.runsInDefaultMode, mode != Self.defaultMode {
            EngineLog.emit("[Passthrough] the session's mode went from default to \(mode) while bursts play: "
                           + "something outside the engine changed it", category: .engine)
        }
    }

    /// Caller holds `lock`. A shape an audio service reset bars is noted as asked now, and the reset is
    /// listened for from its first ask (never while passthrough is off).
    private func noteAsked(_ carrier: Carrier) {
        guard carrier.barredAfterAudioServerReset else { return }
        barrable = (carrier, now())
        #if os(iOS) || os(tvOS)
        if resetObserver == nil {
            resetObserver = NotificationCenter.default.addObserver(
                forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: nil
            ) { [weak self] _ in self?.audioServerWasReset() }
        }
        #endif
    }

    /// Caller holds `lock`. The shape's channels asked, read back and the preference cleared, never past
    /// what the route offers; a refusal when the session throws on the ask, carrying the channels the
    /// output reads after it and the clear.
    private func askAndClear(_ carrier: Carrier, _ session: any CarrierSession) -> AudioPassthroughRefusal? {
        do {
            try session.preferChannels(carrier.channels)
        } catch {
            EngineLog.emit("[Passthrough] \(carrier.channels) channels refused by the session: \(error)", category: .engine)
            clearChannelPreference(session)
            // What the output stayed at, never the maximum: on tvOS the maximum read 32 where every ask
            // above six threw (a 5.1 bar, 2026-12-20, 22:43).
            return .notEnoughChannels(available: session.outputNumberOfChannels)
        }
        let granted = session.outputNumberOfChannels
        clearChannelPreference(session)
        EngineLog.emit("[Passthrough] \(carrier.channels) channels asked: \(granted) granted, \(session.outputNumberOfChannels) "
                       + "with no preference", category: .engine)
        return nil
    }

    /// Caller holds `lock`. No channel preference, if there is one.
    private func clearChannelPreference(_ session: any CarrierSession) {
        let now = session.preferredOutputNumberOfChannels
        guard now != 0 else { return }
        do {
            try session.preferChannels(0)
        } catch {
            EngineLog.emit("[Passthrough] the channel preference \(now) not cleared: \(error)", category: .engine)
        }
    }
}
