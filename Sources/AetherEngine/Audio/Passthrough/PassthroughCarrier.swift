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
final class PassthroughCarrier: @unchecked Sendable {
    #if os(iOS) || os(tvOS)
    static let shared = PassthroughCarrier(session: AVAudioSession.sharedInstance())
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

    init(session: (any CarrierSession)?) {
        self.session = session
    }

    var isHeld: Bool { lock.withLock { before != nil } }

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
