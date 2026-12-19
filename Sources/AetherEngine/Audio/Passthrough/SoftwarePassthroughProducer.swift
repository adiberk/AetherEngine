import Foundation
import CoreMedia
import AetherLibavformat
import AetherLibavcodec

/// A passed-through track for the software host: the same bursts as `PassthroughBridge`, handed to
/// `AVSampleBufferAudioRenderer` as two-channel 16-bit PCM at 192 kHz, on the synchronizer the picture
/// is presented by, so the receiver's sound stays in step with frames the engine still decodes.
final class SoftwarePassthroughProducer: SoftwareAudioProducing, @unchecked Sendable {
    let format: PassthroughFormat
    private let timeBase: AVRational
    private let stream: UnsafeMutablePointer<AVStream>
    private var packer: IEC61937Packer
    private var clock = PassthroughClock()
    private let lock = NSLock()
    /// Decodes for the audio tap only, opened on the first tap (`SoftwareEAC3Passthrough` does the same).
    private var tapDecoder: AudioDecoder?
    private var tapOpenFailed = false
    private var closed = false

    init?(format: PassthroughFormat, stream: UnsafeMutablePointer<AVStream>) {
        guard CarrierSamples.formatDescription != nil else { return nil }
        self.format = format
        self.stream = stream
        timeBase = stream.pointee.time_base
        packer = IEC61937Packer(format: format)
    }

    func decode(packet: UnsafeMutablePointer<AVPacket>) -> [CMSampleBuffer] {
        guard let data = packet.pointee.data, packet.pointee.size > 0 else { return [] }
        lock.lock()
        defer { lock.unlock() }
        let packed = packer.pack(UnsafeRawBufferPointer(start: data, count: Int(packet.pointee.size)))
        guard packed.took else { return [] }
        let ticks = packet.pointee.pts != Int64.min ? packet.pointee.pts : packet.pointee.dts
        clock.fed(at: ticks != Int64.min ? av_rescale_q(ticks, timeBase, AVRational(num: 1, den: Int32(IEC61937Packer.carrierRate))) : nil)
        var buffers: [CMSampleBuffer] = []
        for burst in packed.bursts {
            let frames = burst.count / IEC61937Packer.bytesPerFrame
            guard let placed = clock.place(frames: frames),
                  let buffer = CarrierSamples.buffer(burst, at: placed.start) else { continue }
            if placed.moved {
                EngineLog.emit("[SWHost] audio: the source jumped; bursts re-placed at its time", category: .swPlayback)
            }
            buffers.append(buffer)
        }
        return buffers
    }

    func flush() {
        lock.lock()
        packer.reset()
        clock.reset()
        let tap = tapDecoder
        lock.unlock()
        tap?.flush()
    }

    func close() {
        lock.lock()
        closed = true
        let tap = tapDecoder
        tapDecoder = nil
        lock.unlock()
        tap?.close()
    }

    func tapBuffers(for packet: UnsafeMutablePointer<AVPacket>, produced: [CMSampleBuffer]) -> [CMSampleBuffer] {
        lock.lock()
        if tapDecoder == nil, !tapOpenFailed, !closed {
            let decoder = AudioDecoder()
            if (try? decoder.open(stream: stream)) != nil { tapDecoder = decoder } else { tapOpenFailed = true }
        }
        let tap = tapDecoder
        lock.unlock()
        return tap?.decode(packet: packet) ?? []
    }
}
