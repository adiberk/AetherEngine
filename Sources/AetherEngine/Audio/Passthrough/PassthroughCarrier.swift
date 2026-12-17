import Foundation
#if os(iOS) || os(tvOS)
import AVFAudio
#endif

/// The output the bursts ride on: the audio session at two channels, 192 kHz, multichannel content
/// off, so nothing between the engine and HDMI mixes, resamples or wraps the words. One per process,
/// since the session is.
///
/// A title whose track goes out as bursts holds it; the next title whose track does not gives it back
/// (the rate, channels and multichannel setting there were before). A track change within a title
/// keeps what the title began with, so the output never changes rate under a receiver that has locked
/// on to the bursts.
final class PassthroughCarrier: @unchecked Sendable {
    static let shared = PassthroughCarrier()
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

    private let lock = NSLock()
    /// What the session had before the first hold: what a release puts back.
    private var before: (rate: Double, channels: Int, multichannel: Bool)?

    var isHeld: Bool { lock.withLock { before != nil } }

    /// Holds the carrier, or says why the output refused it (and puts back what it had changed).
    func hold() -> Verdict {
        #if os(iOS) || os(tvOS)
        lock.lock()
        defer { lock.unlock() }
        let session = AVAudioSession.sharedInstance()
        let wasHeld = before != nil
        if !wasHeld {
            before = (session.preferredSampleRate, session.preferredOutputNumberOfChannels, session.supportsMultichannelContent)
        }
        do {
            try session.setSupportsMultichannelContent(false)
            try session.setPreferredSampleRate(Self.sampleRate)
            try session.setActive(true)
            try session.setPreferredOutputNumberOfChannels(2)
        } catch {
            EngineLog.emit("[Passthrough] the session refused the carrier: \(error)", category: .engine)
        }
        let verdict = Self.verdict(grantedRate: session.sampleRate, outputChannels: session.outputNumberOfChannels,
                                   ioBufferDuration: session.ioBufferDuration)
        EngineLog.emit("[Passthrough] carrier \(wasHeld ? "kept" : "asked"): rate=\(Int(session.sampleRate)) "
                       + "channels=\(session.outputNumberOfChannels) of \(session.maximumOutputNumberOfChannels) "
                       + "io=\(String(format: "%.4f", session.ioBufferDuration)) -> \(verdict)", category: .engine)
        if case .refused = verdict { putBack(session) }
        return verdict
        #else
        return .refused(.noAudioSession)
        #endif
    }

    /// Gives the carrier back, if it is held.
    func release() {
        #if os(iOS) || os(tvOS)
        lock.lock()
        defer { lock.unlock() }
        guard before != nil else { return }
        putBack(AVAudioSession.sharedInstance())
        EngineLog.emit("[Passthrough] carrier given back", category: .engine)
        #endif
    }

    #if os(iOS) || os(tvOS)
    /// Caller holds `lock`.
    private func putBack(_ session: AVAudioSession) {
        guard let before else { return }
        self.before = nil
        do {
            try session.setSupportsMultichannelContent(before.multichannel)
            try session.setPreferredSampleRate(before.rate)
            if before.channels > 0 { try session.setPreferredOutputNumberOfChannels(before.channels) }
        } catch {
            EngineLog.emit("[Passthrough] putting the session back failed: \(error)", category: .engine)
        }
    }
    #endif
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
