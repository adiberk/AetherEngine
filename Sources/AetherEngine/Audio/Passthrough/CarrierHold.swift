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
    /// What the session had, put back write by write, each tried whatever the one before did:
    /// multichannel content, the rate (a rate of 0, no preference, is left as it stands: nothing clears
    /// one), the channels (0 is no preference). Each write the session refused, named with its error.
    func putBack(multichannel: Bool, sampleRate: Double, channels: Int) -> [String]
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

    func putBack(multichannel: Bool, sampleRate: Double, channels: Int) -> [String] {
        var refused: [String] = []
        do { try setSupportsMultichannelContent(multichannel) } catch { refused.append("multichannel \(multichannel): \(error)") }
        if sampleRate > 0 {
            do { try setPreferredSampleRate(sampleRate) } catch { refused.append("rate \(Int(sampleRate)): \(error)") }
        }
        do { try setPreferredOutputNumberOfChannels(channels) } catch {
            refused.append("channels \(channels == 0 ? "no preference" : String(channels)): \(error)")
        }
        return refused
    }
}
#endif

/// The carrier the bursts ride on, held in the audio session: two channels at 192 kHz, multichannel
/// content off, so nothing between the engine and HDMI mixes, resamples or wraps the words. It asks the
/// session, reads back whether the output took it (`verdict`), remembers what the session had before
/// its first write and puts that back when given back. The one writer of the session's rate for
/// passthrough: the receiver's reset asks its steps here too (`readyForReset()`, `askRate()`).
///
/// One per process, since the session is (`shared`), made only by what passes sound through: with
/// passthrough off nothing makes it (`isHeldNow` reads false without making it), and nothing here writes the session. Its users
/// keep the order that matters: a stream playing on the carrier is stopped before the carrier is
/// given back, since a rate asked away while bursts play is heard as noise and was heard to leave
/// the output in static for good (2026-12-17).
final class CarrierHold: @unchecked Sendable {
    enum Verdict: Equatable, Sendable {
        case held
        case refused(AudioPassthroughRefusal)
    }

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

    /// Whether the session as it reads back carries the bursts. With the Apple TV's Continuous Audio
    /// Connection on, every sound goes out wrapped in Dolby MAT: the session stays at 48 kHz whatever
    /// is asked, reports 32 channels and an IO buffer of one MAT frame (960 frames, 20 ms).
    static func verdict(grantedRate: Double, outputChannels: Int, ioBufferDuration: Double) -> Verdict {
        if abs(grantedRate - Double(Carrier.rate)) < 1, outputChannels <= Carrier.twoChannel.channels { return .held }
        if outputChannels >= 32 || abs(ioBufferDuration - 0.020) < 0.0005 {
            return .refused(.outputWrapsInDolbyMAT)
        }
        return .refused(.outputRefused(sampleRate: Int(grantedRate), channels: outputChannels))
    }

    private let session: (any CarrierSession)?
    private let lock = NSLock()
    /// What the session had before the first write: what giving back puts back.
    private var before: (rate: Double, channels: Int, multichannel: Bool)?

    init(session: (any CarrierSession)?) {
        self.session = session
    }

    /// Whether something of ours has written the session and not given it back.
    var isHeld: Bool { lock.withLock { before != nil } }

    /// Whether the sound leaves by HDMI, the only place bursts may go; false with no session. Read
    /// without the lock: a route read takes its own time.
    var leavesByHDMI: Bool { session?.leavesByHDMI ?? false }

    /// Asks the session for the carrier, only while the sound leaves by HDMI, and says whether the output
    /// took it. Held already, it asks for the same values again, which changes nothing the output plays
    /// at. Refused, nothing is put back here: the caller stops whatever plays on the carrier first, then
    /// gives it back (`giveBack()`). The HDMI port's channel count decides nothing (heard 2026-12-19: six
    /// with bursts decoding after the reset, two with the output stuck by the rate).
    func hold() -> Verdict {
        if session != nil, !leavesByHDMI {
            EngineLog.emit("[Passthrough] carrier not asked: the sound doesn't leave by HDMI", category: .engine)
            return .refused(.notHDMI)
        }
        lock.lock()
        defer { lock.unlock() }
        guard let session else { return .refused(.noAudioSession) }
        let wasHeld = before != nil
        noteBefore(session)
        do {
            try session.ask(multichannel: false, sampleRate: Double(Carrier.rate), channels: Carrier.twoChannel.channels, activate: true)
        } catch {
            EngineLog.emit("[Passthrough] the session refused the carrier: \(error)", category: .engine)
        }
        let verdict = Self.verdict(grantedRate: session.sampleRate, outputChannels: session.outputNumberOfChannels,
                                   ioBufferDuration: session.ioBufferDuration)
        EngineLog.emit("[Passthrough] carrier \(wasHeld ? "asked again" : "asked"): rate=\(Int(session.sampleRate)) "
                       + "channels=\(session.outputNumberOfChannels) of \(session.maximumOutputNumberOfChannels) "
                       + "io=\(String(format: "%.4f", session.ioBufferDuration)) -> \(verdict)", category: .engine)
        return verdict
    }

    /// Puts back the rate, channels and multichannel setting from before the first write, if something
    /// of ours wrote the session, "no channel preference" included, each write tried whatever another
    /// did. Only once nothing plays on the carrier.
    func giveBack() {
        lock.lock()
        defer { lock.unlock() }
        guard let session, let before else { return }
        self.before = nil
        for refused in session.putBack(multichannel: before.multichannel, sampleRate: before.rate, channels: before.channels) {
            EngineLog.emit("[Passthrough] putting the session back: refused \(refused)", category: .engine)
        }
        EngineLog.emit("[Passthrough] carrier given back: rate \(Int(before.rate)), "
                       + "channels \(before.channels == 0 ? "no preference" : String(before.channels)), "
                       + "multichannel \(before.multichannel); the session reads \(session.outputNumberOfChannels) channels "
                       + "at \(Int(session.sampleRate))", category: .engine)
    }

    // MARK: - The receiver's reset (`ReceiverReset`)

    /// The reset's steps before its silent Atmos: multichannel content off, the session active, then two
    /// channels asked and the preference cleared (upstream's `settleOnTransportChannels`, then
    /// `clearChannelPreference`), whatever the session reads: its count reads back late, and a session
    /// read as two just after the app asked for the output's all (32, heard 2026-12-20, 13:57:21) never
    /// had two asked, and the bar stayed in static.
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
        let read = session.outputNumberOfChannels
        do {
            try session.preferChannels(Carrier.twoChannel.channels)
        } catch {
            EngineLog.emit("[Passthrough] receiver reset: \(Carrier.twoChannel.channels) channels refused: \(error)", category: .engine)
        }
        let asked = session.outputNumberOfChannels
        clearChannelPreference(session)
        EngineLog.emit("[Passthrough] receiver reset: the session read \(read) channels, \(asked) with \(Carrier.twoChannel.channels) asked, "
                       + "\(session.outputNumberOfChannels) with no preference", category: .engine)
    }

    /// The reset's carrier rate, asked after its silent Atmos and before it settles: the rate alone,
    /// through the same ask as a hold. The stream's hold then asks the same rate again, with two channels.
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

    /// Caller holds `lock`.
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
}
