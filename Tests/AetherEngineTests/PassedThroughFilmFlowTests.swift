import Foundation
import CoreMedia
import AetherLibavcodec
import Testing
@testable import AetherEngine

/// A passed-through film from end to end on the Mac: the real producer keeps the track of
/// `film-eac3.mkv` beside its segments, and the AVPlayer host's sound (`PassedThroughFilm`) drives the
/// real `ReceiverSound` on a fake session, a recorder in place of the renderer and a feed that looks
/// when the script says. Open, run, pause, run, seek, run, the next title, close: the burst reader finds
/// no fault in everything played, nothing is handed twice, and the track is heard in exactly the stretches
/// the script makes (a resume goes on where the pause stopped, nothing heard twice; a seek and the next
/// title each start a stretch of their own). And a TrueHD title whose file was read short and then further.
@MainActor
@Suite("A passed-through film from end to end")
struct PassedThroughFilmFlowTests {
    private final class NoWaitReset: ReceiverResetting, @unchecked Sendable {
        func run(for carrier: Carrier) async {}
    }

    /// The outputs the sound made, oldest first.
    private final class Made: @unchecked Sendable {
        private let lock = NSLock()
        private var outputs: [RecordingOutput] = []
        func output(_ shape: Carrier) -> RecordingOutput {
            lock.withLock {
                outputs.append(RecordingOutput(shape: shape))
                return outputs[outputs.count - 1]
            }
        }
        var all: [RecordingOutput] { lock.withLock { outputs } }
    }

    /// The film, its sound on recorders, and the clock the script moves: each output's from its own start.
    @MainActor private final class Rig {
        let ticks = ManualTicks()
        let made = Made()
        var output: RecordingOutput { made.all[made.all.count - 1] }
        var clock: Int64 = 0
        private var outputsPlayed = 0
        /// Where the picture started and the clock then; it plays on from there. Nil before.
        private var pictureStarted: (film: Double, clock: Int64)?
        var orders: [PassedThroughFilm.Order] = []
        lazy var film: PassedThroughFilm = {
            let (made, ticks) = (made, ticks)
            let sound = ReceiverSound(carrier: CarrierHold(session: FakeCarrierSession()), reset: NoWaitReset(),
                                      makeOutput: { made.output($0) }, makeTicks: { ticks })
            return PassedThroughFilm(sound: sound, soundLeavesByHDMI: { true }, picture: { [unowned self] in reading },
                                     order: { [unowned self] in orders.append($0) })
        }()

        private var reading: PictureReading? {
            pictureStarted.map {
                PictureReading(film: CMTime(seconds: $0.film + Double(clock - $0.clock) / Double(Carrier.rate), preferredTimescale: 48_000),
                               hostTime: Carrier.time(clock), rate: 1, rateAgainstSound: 1)
            }
        }

        /// The newest output plays `seconds` on, a look every 20 ms.
        func play(_ seconds: Double) async {
            let step = Carrier.frames(0.02)
            for _ in 0..<Int(seconds / 0.02) {
                if made.all.count != outputsPlayed { (outputsPlayed, clock) = (made.all.count, 0) }
                clock += step
                output.play(to: clock)
                ticks.tick()
                await Task.yield()
            }
        }

        /// The picture starts at `film` now.
        func picture(at film: Double) {
            pictureStarted = (film, clock)
            self.film.pictureMoved(reading!, road: "the test")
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

    /// The TrueHD clip's units over and over, 1200 a second: each at its place, its data its own unit's.
    private static func trueHD(seconds: Range<Double>) throws -> [(film: CMTime, data: Data)] {
        let units = try PassthroughClip.packets(PassthroughClip.url("passthrough-truehd.mka")).flatMap(PassthroughClip.units).map { Data($0) }
        return (Int(seconds.lowerBound * 1200)..<Int(seconds.upperBound * 1200)).map {
            (CMTime(value: Int64($0), timescale: 1200), units[$0 % units.count])
        }
    }

    @Test("A TrueHD file read short of its end, then further: the sound that ended comes back by itself and plays on",
          .timeLimit(.minutes(1)))
    func aWrongEnd() async throws {
        let store = TrackPacketStore()
        for unit in try Self.trueHD(seconds: 0..<1.5) { store.add(unit.data, film: unit.film, segment: 0, epoch: 1) }
        store.fileEnded(epoch: 1)
        let track = PassedThroughTrack(track: PassthroughTrack(codecID: AV_CODEC_ID_TRUEHD, sampleRate: 48_000, profile: 0, channels: 8),
                                       format: .trueHD, packets: store)
        let asked = AudioPassthrough(formats: [.trueHD])
        let rig = Rig()
        rig.film.load(track, asked: asked)
        #expect(!rig.film.playAsked())
        try await waitFor { rig.ticks.running }
        while rig.orders.isEmpty { await rig.play(0.1) }
        rig.picture(at: 0)
        await rig.play(3)
        rig.film.tick()
        #expect(rig.orders == [.play], "the end stands while nothing says it is wrong")
        #expect(rig.output.end < rig.clock, "the stream has ended: only zeros play")

        // A restarted producer reads on where the first one stopped.
        for unit in try Self.trueHD(seconds: 1.5..<8) { store.add(unit.data, film: unit.film, segment: 1, epoch: 2) }
        await rig.play(0.5)
        #expect(rig.output.end < rig.clock, "a stream that has ended lays nothing again by itself")
        rig.film.tick()
        try #require(rig.orders == [.play, .passThroughAgain])

        // The host's reload at its place: another stream, from rest.
        rig.film.load(track, asked: asked)
        #expect(!rig.film.playAsked())
        try await waitFor { rig.made.all.count == 2 && rig.ticks.running }
        while rig.orders.count < 3 { await rig.play(0.1) }
        rig.picture(at: 3.5)
        await rig.play(2)
        #expect(rig.made.all[0].stopped)
        let units = BurstReader(rig.output.carrier, on: .eightChannel).units
        let sent = Set(try Self.trueHD(seconds: 0..<0.5).map(\.data))
        #expect(units.filter { sent.contains($0) }.count > 1200, "the track is laid again, for well over a second")
    }
}
