import Foundation
import CoreMedia
import Testing
@testable import AetherEngine

/// A passed-through film from end to end on the Mac: the real producer keeps the track of
/// `film-eac3.mkv` beside its segments, and the AVPlayer host's sound (`PassedThroughFilm`) drives the
/// real `ReceiverSound` on a fake session, a recorder in place of the renderer and a feed that looks
/// when the script says. Open, run, pause, run, seek, run, the next title, close: the burst reader finds
/// no fault in everything played, nothing is handed twice, and the track is heard in exactly the stretches
/// the script makes (a resume goes on where the pause stopped, nothing heard twice; a seek and the next
/// title each start a stretch of their own).
@MainActor
@Suite("A passed-through film from end to end")
struct PassedThroughFilmFlowTests {
    private final class NoWaitReset: ReceiverResetting, @unchecked Sendable {
        func run(for carrier: Carrier) async {}
    }

    /// The film, its sound on a recorder, and the clock the script moves.
    @MainActor private final class Rig {
        let ticks = ManualTicks()
        let output = RecordingOutput()
        var clock: Int64 = 0
        var orders: [PassedThroughFilm.Order] = []
        lazy var film: PassedThroughFilm = {
            let (output, ticks) = (output, ticks)
            let sound = ReceiverSound(carrier: CarrierHold(session: FakeCarrierSession()), reset: NoWaitReset(),
                                      makeOutput: { _ in output }, makeTicks: { ticks })
            return PassedThroughFilm(sound: sound, soundLeavesByHDMI: { true }, picture: { nil },
                                     order: { [unowned self] in orders.append($0) })
        }()

        /// The output plays `seconds` on, a look every 20 ms.
        func play(_ seconds: Double) async {
            let step = Carrier.frames(0.02)
            for _ in 0..<Int(seconds / 0.02) {
                clock += step
                output.play(to: clock)
                ticks.tick()
                await Task.yield()
            }
        }

        /// The picture starts at `film` now.
        func picture(at film: Double) {
            self.film.pictureMoved(PictureReading(film: CMTime(seconds: film, preferredTimescale: 48_000),
                                                  hostTime: Carrier.time(clock), rate: 1, rateAgainstSound: 1), road: "the test")
        }
    }

    private static func keptTrack() async throws -> (PassedThroughTrack, HLSVideoEngine) {
        let engine = HLSVideoEngine(url: PassthroughClip.url("film-eac3.mkv"), dvModeAvailable: false,
                                    audioPassthrough: AudioPassthrough(formats: [.dolbyDigitalPlus]))
        _ = try engine.start()
        let mediaURL = try #require(engine.mediaPlaylistURL)
        try await waitFor { ((try? String(contentsOf: mediaURL, encoding: .utf8)) ?? "").contains("#EXT-X-ENDLIST") }
        return (try #require(engine.passedThroughTrack), engine)
    }

    @Test("Open, run, pause, run, seek, run, the next title, close: no fault, no hole the script didn't make",
          .timeLimit(.minutes(2)))
    func wholeFlow() async throws {
        let (track, engine) = try await Self.keptTrack()
        defer { engine.stop() }
        let asked = AudioPassthrough(formats: [.dolbyDigitalPlus])
        let rig = Rig()

        rig.film.load(track, asked: asked)
        #expect(!rig.film.playAsked())
        try await waitFor { rig.ticks.running }
        while rig.orders.isEmpty { await rig.play(0.1) }
        #expect(rig.orders == [.play])

        rig.picture(at: 0)
        await rig.play(2)
        rig.film.held()                     // a pause at about 2 s
        await rig.play(1.5)
        rig.picture(at: 1.95)               // play: the picture a moment behind where the sound stopped
        await rig.play(1.5)
        rig.film.held()                     // a seek
        await rig.play(0.3)
        rig.picture(at: 6)                  // the seek lands
        await rig.play(1.5)

        rig.film.nextTitle()                // the next title: held through its load, the stream goes on
        await rig.play(1)
        rig.film.load(track, asked: asked)
        #expect(!rig.film.playAsked())
        while rig.orders.count < 2 { await rig.play(0.1) }
        #expect(rig.orders == [.play, .play])
        rig.picture(at: 0)
        await rig.play(1.5)

        let closing = Task { await rig.film.close().value }
        while !rig.output.stopped {
            rig.clock = rig.output.end
            rig.output.play(to: rig.clock)
            rig.ticks.tick()
            await Task.yield()
        }
        await closing.value

        let read = BurstReader(rig.output.carrier)
        #expect(read.faults.isEmpty, "\(read.faults.prefix(5))")
        #expect(rig.output.overlaps.isEmpty)

        // The track's packets in order, and the stretches the bursts heard them in.
        var order: [Data: Int] = [:]
        var packet = try #require(track.packets.packet(from: .zero))
        order[packet.data] = 0
        while let next = track.packets.packet(after: packet) { order[next.data] = order.count; packet = next }
        let heard = read.bursts.compactMap { order[$0.payload] }
        var stretches: [[Int]] = []
        for place in heard {
            if let last = stretches.last?.last, place == last + 1 { stretches[stretches.count - 1].append(place) }
            else { stretches.append([place]) }
        }
        #expect(stretches.count == 3, "stretches start at packets \(stretches.map { $0.first! }) and end at \(stretches.map { $0.last! })")
        if stretches.count == 3 {
            #expect(stretches[1].first! > stretches[0].last!, "a packet of the first title heard twice")
            #expect(stretches[0].first! < 15, "the start: the track joins within its lead of the film's start")
            #expect(abs(stretches[1].first! - 6 * 1000 / 32) < 15, "the seek: from about 6 s")
            #expect(stretches[2].first! < 15, "the next title: from its start")
        }
    }
}
