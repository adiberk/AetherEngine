import Foundation
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil

/// A session's passed-through track: what the receiver's stream is opened for, and where it reads.
struct PassedThroughTrack: Sendable {
    let track: PassthroughTrack
    let format: PassthroughFormat
    let packets: TrackPacketStore
}

extension HLSVideoEngine {

    /// The producer for a track the host asked to pass through (`AudioPassthrough`) and that the
    /// receiver's stream sends by the track itself (`AudioPassthrough.trackVerdict`): the segments carry
    /// the picture alone, and the track's packets go to a store kept beside them, segment by segment
    /// (`passedThroughTrack`). The carrier is not asked here: the sound's owner asks it when the host
    /// opens the stream, and a refusal there moves the title to decoded sound. Nil means "not this
    /// route" and the cascade carries on as without it, with the reason in `audioPassthroughRefusal` for
    /// a format passthrough knows.
    func buildPassthroughProducerIfAsked(
        audioStream: UnsafeMutablePointer<AVStream>,
        sourceAudioStreamIndex: Int32,
        sourceCodecLabel: String,
        audioHLSCodecs: inout String?,
        audioLanguage: String?
    ) -> HLSSegmentProducer? {
        audioPassthroughRefusal = nil
        passedThroughTrack = nil
        guard let passthrough = audioPassthrough, !isLiveSession, let cache else { return nil }
        let codecpar = audioStream.pointee.codecpar!
        let track = PassthroughTrack(codecpar.pointee)
        let format: PassthroughFormat
        switch passthrough.trackVerdict(for: track) {
        case .sends(let sent, _): format = sent
        case .decodes(let reason):
            audioPassthroughRefusal = reason
            EngineLog.emit("[HLSVideoEngine] passthrough of \(sourceCodecLabel) refused (\(reason)); decoding as usual",
                           category: .session)
            return nil
        case .notAFormat:
            return nil
        }
        let packets = TrackPacketStore()
        let timeBase = audioStream.pointee.time_base
        savedAudioConfig = HLSSegmentProducer.AudioConfig(
            codecpar: UnsafePointer(codecpar),
            timeBase: timeBase,
            sourceStreamIndex: sourceAudioStreamIndex,
            inputTimeBase: timeBase,
            sourceTimeBase: timeBase,
            bridge: nil,
            passedThrough: packets,
            language: audioLanguage
        )
        audioBridge = nil
        do {
            let producer = try makeProducer(baseIndex: initialProducerBaseIndex)
            cache.keepTrackPackets(in: packets)
            audioHLSCodecs = nil
            audioPipelineDescription = "Passthrough (\(sourceCodecLabel))"
            audioDelivery = .passthrough
            passedThroughTrack = PassedThroughTrack(track: track, format: format, packets: packets)
            EngineLog.emit("[HLSVideoEngine] \(sourceCodecLabel) passed through: the segments carry the picture alone, "
                           + "the track's packets are kept beside them for the receiver's stream", category: .session)
            return producer
        } catch {
            EngineLog.emit("[HLSVideoEngine] passthrough producer header write failed (\(error)); decoding as usual",
                           category: .session)
            audioPassthroughRefusal = .couldNotStart(format)
            savedAudioConfig = nil
            return nil
        }
    }
}
