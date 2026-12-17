import Foundation
import AetherLibavcodec
import AetherLibavutil

/// A passed-through track for the native path: the source's packets packed as IEC 61937 bursts and
/// muxed as two-channel 16-bit PCM at 192 kHz (`ipcm`), which AVPlayer plays without touching a word,
/// on the same timeline as the picture, so the native route keeps Dolby Vision, HDR and the display
/// match while the receiver decodes the sound.
final class PassthroughBridge: AudioTranscodingBridge, @unchecked Sendable {
    /// The bursts go out in packets of at most this many frames, the size the PCM bed uses; PCM has no
    /// state between packets, so a burst split across two (or two segments) arrives whole.
    static let framesPerPacket = 1024
    static let hlsCodecs = "ipcm"

    let format: PassthroughFormat
    private(set) var encoderCodecpar: UnsafeMutablePointer<AVCodecParameters>?
    let encoderTimeBase = AVRational(num: 1, den: Int32(IEC61937Packer.carrierRate))
    var soundSampleEntryOverride: Data? { nil }
    var servedChannelCount: Int? { nil }
    let peakOutputBitRate = Int64(IEC61937Packer.carrierRate * IEC61937Packer.bytesPerFrame * 8)

    private let srcTimeBase: AVRational
    private var packer: IEC61937Packer
    private var clock = PassthroughClock()
    private let lock = NSLock()
    private var stats = AudioBridge.FeedStats()
    private(set) var outputBytesLifetime: Int64 = 0
    private static let noPTS = Int64.min

    init?(format: PassthroughFormat, srcTimeBase: AVRational) {
        guard let cp = Self.makeCodecpar() else { return nil }
        self.format = format
        self.srcTimeBase = srcTimeBase
        packer = IEC61937Packer(format: format)
        encoderCodecpar = cp
    }

    deinit {
        if encoderCodecpar != nil { avcodec_parameters_free(&encoderCodecpar) }
    }

    /// `pcm_s16le`, stereo, 192 kHz: what movenc writes as `ipcm`.
    static func makeCodecpar() -> UnsafeMutablePointer<AVCodecParameters>? {
        guard let cp = avcodec_parameters_alloc() else { return nil }
        cp.pointee.codec_type = AVMEDIA_TYPE_AUDIO
        cp.pointee.codec_id = AV_CODEC_ID_PCM_S16LE
        cp.pointee.sample_rate = Int32(IEC61937Packer.carrierRate)
        cp.pointee.frame_size = Int32(framesPerPacket)
        cp.pointee.bits_per_raw_sample = 16
        cp.pointee.bits_per_coded_sample = 16
        cp.pointee.block_align = Int32(IEC61937Packer.bytesPerFrame)
        cp.pointee.bit_rate = Int64(IEC61937Packer.carrierRate * IEC61937Packer.bytesPerFrame * 8)
        av_channel_layout_default(&cp.pointee.ch_layout, 2)
        return cp
    }

    var feedStats: AudioBridge.FeedStats { lock.withLock { stats } }
    var fifoSampleCount: Int { 0 }
    var liveBytes: AudioBridge.LiveBytes {
        AudioBridge.LiveBytes(fifoSamples: 0, fifoBytes: 0, swrDelaySamples: 0, swrDelayBytes: 0)
    }

    func feed(packet: UnsafePointer<AVPacket>) throws -> [UnsafeMutablePointer<AVPacket>] {
        lock.lock()
        defer { lock.unlock() }
        stats.packetsFed += 1
        stats.packetsFedSinceLastEnqueue += 1
        guard let data = packet.pointee.data, packet.pointee.size > 0 else { return [] }
        let packed = packer.pack(UnsafeRawBufferPointer(start: data, count: Int(packet.pointee.size)))
        guard packed.took else { return [] }
        let ts = packet.pointee.pts != Self.noPTS ? packet.pointee.pts : packet.pointee.dts
        clock.fed(at: ts != Self.noPTS ? av_rescale_q(ts, srcTimeBase, encoderTimeBase) : nil)
        stats.framesDecoded += 1
        var results: [UnsafeMutablePointer<AVPacket>] = []
        for burst in packed.bursts {
            let frames = burst.count / IEC61937Packer.bytesPerFrame
            guard let placed = clock.place(frames: frames) else { continue }
            if placed.moved {
                EngineLog.emit("[Passthrough] the source jumped; bursts re-placed at its time", category: .session)
            }
            wrap(burst, startingAt: placed.start, into: &results)
        }
        return results
    }

    private func wrap(_ burst: Data, startingAt start: Int64, into results: inout [UnsafeMutablePointer<AVPacket>]) {
        let bytesPerPacket = Self.framesPerPacket * IEC61937Packer.bytesPerFrame
        var offset = 0
        while offset < burst.count {
            let count = min(bytesPerPacket, burst.count - offset)
            guard let avpkt = trackedPacketAlloc() else { return }
            guard av_new_packet(avpkt, Int32(count)) >= 0 else {
                var p: UnsafeMutablePointer<AVPacket>? = avpkt
                trackedPacketFree(&p)
                return
            }
            burst.withUnsafeBytes { raw in
                avpkt.pointee.data.update(from: raw.bindMemory(to: UInt8.self).baseAddress! + offset, count: count)
            }
            let frames = count / IEC61937Packer.bytesPerFrame
            avpkt.pointee.pts = start + Int64(offset / IEC61937Packer.bytesPerFrame)
            avpkt.pointee.dts = avpkt.pointee.pts
            avpkt.pointee.duration = Int64(frames)
            avpkt.pointee.flags |= AV_PKT_FLAG_KEY
            outputBytesLifetime += Int64(count)
            stats.packetsEmitted += 1
            stats.samplesEnqueued += Int64(frames)
            stats.packetsFedSinceLastEnqueue = 0
            results.append(avpkt)
            offset += count
        }
    }

    /// Nothing is encoding: a burst is out as soon as its last packet is fed.
    func settle() -> [UnsafeMutablePointer<AVPacket>] { [] }
    /// A burst still gathering at the end of the source is never heard as one: dropped.
    func flush() -> [UnsafeMutablePointer<AVPacket>] { [] }

    func startSegment() {
        lock.lock()
        defer { lock.unlock() }
        packer.reset()
        clock.reset()
    }

    /// Passthrough is VOD only (`AudioPassthrough`), so no splice ever moves it.
    func noteTimelineJump(deltaSeconds: Double) {}

    func close() {}
}
