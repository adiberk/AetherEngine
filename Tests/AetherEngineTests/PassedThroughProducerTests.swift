import Foundation
import CoreMedia
import Testing
@testable import AetherEngine

/// The film's producer for a passed-through track, run over a real file (`film-eac3.mkv`: 8 s of
/// H.264 with a Dolby Digital Plus track of 250 packets of pink noise, each one distinct, the first stamped
/// 5 ms before the picture by the encoder's priming): the segments carry the picture alone, and every
/// packet of the track from the picture's start is kept beside them, at its place on the film's clock, in
/// the track's order. The primed packet before the picture is dropped, as every audio route drops it.
@Suite("The film's producer passes the track through beside its segments")
struct PassedThroughProducerTests {
    @Test("Picture-only segments, and every packet of the track kept in order from the film's start",
          .timeLimit(.minutes(1)))
    func keepsEveryPacketBesideThePicture() async throws {
        let engine = HLSVideoEngine(url: PassthroughClip.url("film-eac3.mkv"), dvModeAvailable: false,
                                    audioPassthrough: AudioPassthrough(formats: [.dolbyDigitalPlus]))
        _ = try engine.start()
        defer { engine.stop() }
        let mediaURL = try #require(engine.mediaPlaylistURL)
        try await waitFor { ((try? String(contentsOf: mediaURL, encoding: .utf8)) ?? "").contains("#EXT-X-ENDLIST") }

        #expect(engine.audioDelivery == .passthrough)
        let passed = try #require(engine.passedThroughTrack)
        #expect(passed.format == .dolbyDigitalPlus)
        let master = try String(contentsOf: try #require(engine.masterPlaylistURL), encoding: .utf8)
        #expect(!master.contains("ec-3") && !master.contains("ipcm") && !master.contains("TYPE=AUDIO"),
                "the picture's playlist names a sound:\n\(master)")

        var packet = try #require(passed.packets.packet(from: .zero))
        #expect(CMTimeGetSeconds(packet.film) < 0.05)
        var count = 1
        var gaps: [String] = []
        while let next = passed.packets.packet(after: packet) {
            #expect(CMTimeCompare(next.film, packet.film) > 0)
            let step = CMTimeGetSeconds(CMTimeSubtract(next.film, packet.film))
            if step > 0.04 { gaps.append(String(format: "%.3f+%.3f", CMTimeGetSeconds(packet.film), step)) }
            packet = next
            count += 1
        }
        #expect(count == 249, "\(count) packets; gaps: \(gaps)")
        #expect(abs(CMTimeGetSeconds(packet.film) - 7.968) < 0.05)
        try await waitFor { passed.packets.end == packet.film }
    }

    @Test("A file that stops short of the length it gives says no end of its track: what is missing is waited for",
          .timeLimit(.minutes(1)))
    @MainActor func aFileThatStopsShort() async throws {
        try await PassthroughClip.cutShort("film-eac3.mkv", to: 100_000) { url in
            let engine = HLSVideoEngine(url: url, dvModeAvailable: false,
                                        audioPassthrough: AudioPassthrough(formats: [.dolbyDigitalPlus]))
            _ = try engine.start()
            defer { engine.stop() }
            try await waitFor { engine.currentProducerFinished }
            let packets = try #require(engine.passedThroughTrack).packets
            #expect(packets.packet(from: .zero) != nil)
            #expect(packets.packet(from: CMTime(value: 7, timescale: 1)) == nil, "the copy holds less than its header says")
            #expect(packets.end == nil)
        }
    }
}
