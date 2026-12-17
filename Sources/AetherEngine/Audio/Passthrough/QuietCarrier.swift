import Foundation
#if os(iOS) || os(tvOS)
import AVFAudio
#endif

/// The output that plays the quiet bursts: one stretch looped on a player node straight to the
/// output, at the carrier's rate, so every word reaches HDMI as it is (an `AVAudioEngine` player node
/// carried bursts intact in the probe, 2026-12-16). The carrier decides when (its lead-in,
/// `startLeadIn(_:)` and `giveWay(to:endingOnly:)`); this only plays and stops.
protocol QuietOutput: AnyObject {
    /// Starts looping `loop` (the carrier's words), from silence; false when it couldn't start.
    func play(_ loop: Data) -> Bool
    /// Stops at once: the output plays nothing of the loop after this returns.
    func stop()
    var isPlaying: Bool { get }
}

#if os(iOS) || os(tvOS)
final class QuietEngineOutput: QuietOutput {
    private var engine: AVAudioEngine?

    var isPlaying: Bool { engine?.isRunning ?? false }

    func play(_ loop: Data) -> Bool {
        stop()
        let rate = Double(IEC61937Packer.carrierRate)
        guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2),
              let buffer = Self.buffer(loop, format: format) else { return false }
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        engine.connect(engine.mainMixerNode, to: engine.outputNode, format: format)
        player.scheduleBuffer(buffer, at: nil, options: .loops)
        do {
            try engine.start()
        } catch {
            EngineLog.emit("[Passthrough] quiet bursts couldn't start: \(error)", category: .engine)
            return false
        }
        player.play()
        self.engine = engine
        return true
    }

    func stop() {
        guard let engine else { return }
        self.engine = nil
        engine.stop()
    }

    /// The words as floats: a 16-bit word over 32,768 is exact in a float and comes back the same word
    /// at the output, through a mixer at unity with one input.
    private static func buffer(_ loop: Data, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let frames = loop.count / IEC61937Packer.bytesPerFrame
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let channels = buffer.floatChannelData else { return nil }
        buffer.frameLength = AVAudioFrameCount(frames)
        loop.withUnsafeBytes { raw in
            let words = raw.bindMemory(to: Int16.self)
            for frame in 0..<frames {
                channels[0][frame] = Float(Int16(littleEndian: words[frame * 2])) / 32_768
                channels[1][frame] = Float(Int16(littleEndian: words[frame * 2 + 1])) / 32_768
            }
        }
        return buffer
    }
}
#endif
