import Foundation
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil

extension HLSVideoEngine {

    /// The passed-through track's producer when the host asked for passthrough (`AudioPassthrough`)
    /// and the track is in a confirmed format. Nil means "not this route" and the cascade carries on
    /// as without it; when the title's first track goes that way, the carrier a previous title held is
    /// given back, so the next film's 7.1 is not sent as stereo.
    func buildPassthroughProducerIfAsked(
        audioStream: UnsafeMutablePointer<AVStream>,
        sourceAudioStreamIndex: Int32,
        sourceCodecLabel: String,
        audioHLSCodecs: inout String?,
        audioLanguage: String?
    ) -> HLSSegmentProducer? {
        guard let passthrough = audioPassthrough else { return nil }
        let par = audioStream.pointee.codecpar.pointee
        guard let format = passthrough.sends(codecID: par.codec_id), !isLiveSession else {
            if passthroughDecidesCarrier { PassthroughCarrier.shared.release() }
            if !isLiveSession, let format = PassthroughFormat.of(codecID: par.codec_id) {
                audioPassthroughRefusal = .notConfirmed(format)
            }
            return nil
        }
        if case .refused(let reason) = PassthroughCarrier.shared.hold() {
            audioPassthroughRefusal = reason
            EngineLog.emit("[HLSVideoEngine] passthrough of \(sourceCodecLabel) refused (\(reason)); decoding as usual",
                           category: .session)
            return nil
        }
        guard let bridge = PassthroughBridge(format: format, srcTimeBase: audioStream.pointee.time_base),
              let cp = bridge.encoderCodecpar else { return nil }
        let cfg = HLSSegmentProducer.AudioConfig(
            codecpar: cp,
            timeBase: bridge.encoderTimeBase,
            sourceStreamIndex: sourceAudioStreamIndex,
            inputTimeBase: bridge.encoderTimeBase,
            sourceTimeBase: audioStream.pointee.time_base,
            bridge: bridge,
            language: audioLanguage
        )
        savedAudioConfig = cfg
        audioBridge = bridge
        do {
            let producer = try makeProducer(baseIndex: initialProducerBaseIndex)
            audioHLSCodecs = PassthroughBridge.hlsCodecs
            audioPipelineDescription = "Passthrough (\(sourceCodecLabel))"
            audioDelivery = .passthrough
            audioPassthroughRefusal = nil
            EngineLog.emit("[HLSVideoEngine] \(sourceCodecLabel) passed through as IEC 61937 bursts on a "
                           + "2-channel \(IEC61937Packer.carrierRate) Hz carrier", category: .session)
            return producer
        } catch {
            EngineLog.emit("[HLSVideoEngine] passthrough producer header write failed (\(error)); decoding as usual",
                           category: .session)
            savedAudioConfig = nil
            audioBridge = nil
            return nil
        }
    }
}
