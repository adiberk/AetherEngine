import Foundation
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil

extension HLSVideoEngine {

    /// The passed-through track's producer when the host asked for passthrough (`AudioPassthrough`)
    /// and the track is one it sends. Nil means "not this route" and the cascade carries on as without
    /// it, with the reason in `audioPassthroughRefusal` for a format passthrough knows. The carrier is
    /// never given back here: the host holds it for as long as passthrough is on.
    func buildPassthroughProducerIfAsked(
        audioStream: UnsafeMutablePointer<AVStream>,
        sourceAudioStreamIndex: Int32,
        sourceCodecLabel: String,
        audioHLSCodecs: inout String?,
        audioLanguage: String?
    ) -> HLSSegmentProducer? {
        audioPassthroughRefusal = nil
        guard let passthrough = audioPassthrough, !isLiveSession else { return nil }
        let format: PassthroughFormat
        switch passthrough.choice(for: audioStream.pointee.codecpar.pointee) {
        case .sends(let sent): format = sent
        case .decodes(let reason):
            audioPassthroughRefusal = reason
            return nil
        case .notAFormat:
            return nil
        }
        if case .refused(let reason) = PassthroughCarrier.shared.hold() {
            audioPassthroughRefusal = reason
            EngineLog.emit("[HLSVideoEngine] passthrough of \(sourceCodecLabel) refused (\(reason)); decoding as usual",
                           category: .session)
            return nil
        }
        guard let bridge = PassthroughBridge(format: format, srcTimeBase: audioStream.pointee.time_base),
              let cp = bridge.encoderCodecpar else {
            audioPassthroughRefusal = .couldNotStart(format)
            EngineLog.emit("[HLSVideoEngine] passthrough bridge for \(sourceCodecLabel) couldn't be built; decoding as usual",
                           category: .session)
            return nil
        }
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
            // The receiver hears the lead-in from here until the item is ready to play.
            PassthroughCarrier.shared.startLeadIn(.load, format: format)
            EngineLog.emit("[HLSVideoEngine] \(sourceCodecLabel) passed through as IEC 61937 bursts on a "
                           + "2-channel \(IEC61937Packer.carrierRate) Hz carrier", category: .session)
            return producer
        } catch {
            EngineLog.emit("[HLSVideoEngine] passthrough producer header write failed (\(error)); decoding as usual",
                           category: .session)
            audioPassthroughRefusal = .couldNotStart(format)
            savedAudioConfig = nil
            audioBridge = nil
            return nil
        }
    }
}
