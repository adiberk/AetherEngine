import Foundation
#if os(iOS) || os(tvOS)
import AVFAudio
#endif

/// The output that plays the quiet bursts: one stretch repeated on a player node straight to the
/// output, at the carrier's rate, so every word reaches HDMI as it is (an `AVAudioEngine` player node
/// carried bursts intact in the probe, 2026-12-16). The carrier decides when (its lead-in,
/// `startLeadIn(_:)` and `handOver(to:endingOnly:)`); this only plays, plays out and stops.
protocol QuietOutput: AnyObject, Sendable {
    /// Starts repeating `loop` (the carrier's words, whole bursts), from silence, in place of anything
    /// playing; false when it couldn't start.
    func play(_ loop: Data) -> Bool
    /// Plays to the end of the last whole loop already queued, then a moment of zeros, and stops;
    /// `done` once those zeros have left the output, so nothing of the loop can still come out.
    func finish(_ done: @escaping @Sendable () -> Void)
    /// Stops at once, wherever it is in a burst: for a carrier that is going, or an output the system
    /// already stopped.
    func stop()
    var isPlaying: Bool { get }
}

#if os(iOS) || os(tvOS)
final class QuietEngineOutput: QuietOutput, @unchecked Sendable {
    private let lock = NSLock()
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    /// What is queued again each time the player has taken one (`QuietBursts.chunk(of:)`); nil once
    /// it is playing out.
    private var chunk: AVAudioPCMBuffer?

    var isPlaying: Bool { lock.withLock { engine?.isRunning ?? false } }

    func play(_ loop: Data) -> Bool {
        stop()
        let rate = Double(Carrier.rate)
        guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: AVAudioChannelCount(Carrier.channels)),
              let buffer = Self.buffer(QuietBursts.chunk(of: loop), format: format) else { return false }
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        engine.connect(engine.mainMixerNode, to: engine.outputNode, format: format)
        lock.withLock {
            self.engine = engine
            self.player = player
            chunk = buffer
            for _ in 0..<QuietBursts.chunksAhead { queueLocked(buffer, on: player) }
        }
        do {
            try engine.start()
        } catch {
            EngineLog.emit("[Passthrough] quiet bursts couldn't start: \(error)", category: .engine)
            stop()
            return false
        }
        player.play()
        return true
    }

    /// Caller holds `lock`. Queued under the lock, as the tail is, so nothing is queued after it.
    private func queueLocked(_ buffer: AVAudioPCMBuffer, on player: AVAudioPlayerNode) {
        player.scheduleBuffer(buffer, completionCallbackType: .dataConsumed) { [weak self, weak player] _ in
            guard let self, let player else { return }
            self.lock.withLock {
                guard self.player === player, let chunk = self.chunk else { return }
                self.queueLocked(chunk, on: player)
            }
        }
    }

    func finish(_ done: @escaping @Sendable () -> Void) {
        lock.lock()
        guard let engine, let player, engine.isRunning,
              let tail = Self.buffer(QuietBursts.tail, format: player.outputFormat(forBus: 0)) else {
            lock.unlock()
            stop()
            done()
            return
        }
        chunk = nil
        // Played back: the player's own word that the buffer has left the output, its latency counted.
        player.scheduleBuffer(tail, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            let output = self
            // Not stopped on the render thread that tells it.
            DispatchQueue.global(qos: .userInitiated).async {
                output?.playedOut(engine)
                done()
            }
        }
        lock.unlock()
    }

    /// `engine` has played its last words out: stopped, and forgotten unless another has taken its place.
    private func playedOut(_ engine: AVAudioEngine) {
        lock.withLock {
            guard self.engine === engine else { return }
            self.engine = nil
            player = nil
        }
        engine.stop()
    }

    func stop() {
        let engine: AVAudioEngine? = lock.withLock {
            let engine = self.engine
            self.engine = nil
            player = nil
            chunk = nil
            return engine
        }
        engine?.stop()
    }

    /// The words as floats: a 16-bit word over 32,768 is exact in a float and comes back the same word
    /// at the output, through a mixer at unity with one input.
    private static func buffer(_ words: Data, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let frames = words.count / Carrier.bytesPerFrame
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let channels = buffer.floatChannelData else { return nil }
        buffer.frameLength = AVAudioFrameCount(frames)
        words.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for frame in 0..<frames {
                channels[0][frame] = Float(Int16(littleEndian: samples[frame * 2])) / 32_768
                channels[1][frame] = Float(Int16(littleEndian: samples[frame * 2 + 1])) / 32_768
            }
        }
        return buffer
    }
}
#endif
