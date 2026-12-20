import Foundation
import CoreMedia
import Testing
import AetherLibavcodec
@testable import AetherEngine

/// A passed-through film on the engine's own picture path, from end to end on the Mac: the real software
/// host plays `film-eac3.mkv`, its demux loop hands the track's packets to its queue and its clock's
/// writes to the film (`PassedThroughFilm`), which drives the real `ReceiverSound` on a fake session, a
/// recorder in place of the renderer, its clock the host's clock. Open, run, pause, run, seek, run, the
/// next title, close: the burst reader finds no fault in everything played, nothing is handed twice, and
/// the track is heard in exactly the stretches the script makes (the resume goes on where the pause
/// stopped, nothing heard twice; the seek and the next title each start a stretch of their own).
///
/// The script waits on where the picture is, never on a duration; the host's clock is real, so the run
/// takes the film's own time (about twenty seconds, five of them the opening's silence from rest).
@MainActor
@Suite("A passed-through film on the software path from end to end", .serialized)
struct SoftwarePassedThroughFlowTests {
    private final class NoWaitReset: ReceiverResetting, @unchecked Sendable {
        func run() async {}
    }

    /// The film, its sound on a recorder whose clock is the host's, and the hosts that play its picture.
    @MainActor private final class Rig {
        let ticks = ManualTicks()
        let output = RecordingOutput(playsOnTheHostClock: true)
        var orders: [PassedThroughFilm.Order] = []
        var host: SoftwarePlaybackHost?
        private var clockTask: Task<Void, Never>?
        lazy var sound: ReceiverSound = {
            let (output, ticks) = (output, ticks)
            return ReceiverSound(carrier: CarrierHold(session: FakeCarrierSession()), reset: NoWaitReset(),
                                 makeOutput: { output }, makeTicks: { ticks })
        }()
        lazy var film: PassedThroughFilm = {
            PassedThroughFilm(
                sound: sound, soundLeavesByHDMI: { true }, picture: { [unowned self] in host?.pictureReading() },
                after: { delay, work in
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated(work) }
                },
                order: { [unowned self] order in
                    orders.append(order)
                    if order == .play { host?.play() }
                })
        }()

        /// The recorder plays on the host's clock, the stream looking every 10 ms, until `stop`.
        func startClock() {
            let (output, ticks) = (output, ticks)
            clockTask = Task.detached {
                while !Task.isCancelled {
                    if let frame = output.frame(atHostTime: CMClockGetTime(CMClockGetHostTimeClock())) { output.play(to: frame) }
                    ticks.tick()
                    try? await Task.sleep(for: .milliseconds(10))
                }
            }
        }

        func stopClock() { clockTask?.cancel() }

        /// A host for the next title, driving the film, loaded with the clip.
        func load() async throws -> SoftwarePlaybackHost {
            let host = SoftwarePlaybackHost()
            host.audioPassthrough = AudioPassthrough(formats: [.dolbyDigitalPlus])
            host.passedThroughFilm = film
            self.host = host
            let dem = Demuxer()
            try dem.open(url: PassthroughClip.url("film-eac3.mkv"))
            try await host.load(demuxer: dem, startPosition: nil, audioSourceStreamIndex: nil)
            #expect(host.passedThrough?.format == .dolbyDigitalPlus)
            #expect(host.audioDelivery == .passthrough)
            return host
        }

        /// Waits until the picture of `host` stands past `seconds` of the film.
        func picture(of host: SoftwarePlaybackHost, past seconds: Double) async throws {
            try await waitFor { (host.pictureReading().map { CMTimeGetSeconds($0.film) } ?? 0) > seconds }
        }

        /// Waits until the recorder has played `seconds` more.
        func output(plays seconds: Double) async throws {
            let until = output.playedFrame + Carrier.frames(seconds)
            try await waitFor { self.output.playedFrame >= until }
        }
    }

    @Test("Open, run, pause, run, seek, run, the next title, close: no fault, no hole the script didn't make",
          .timeLimit(.minutes(2)))
    func wholeFlow() async throws {
        let rig = Rig()
        rig.startClock()
        defer { rig.stopClock() }

        var host = try await rig.load()
        host.play()
        #expect(!host.isPlaying, "the play waits for the opening's silence")
        try await waitFor { !rig.orders.isEmpty }
        #expect(rig.orders == [.play], "the opening ended in a play")
        try await rig.picture(of: host, past: 2)
        host.pause()                            // a pause at about 2 s
        try await rig.output(plays: 1)
        host.play()                             // the play: the picture where it stopped, the sound goes on
        try await rig.picture(of: host, past: 3.5)
        _ = await host.seek(to: 6)              // a seek while playing
        try await rig.picture(of: host, past: 7)

        rig.film.nextTitle()                    // the next title: held through its load, the stream goes on
        host.stop()
        try await rig.output(plays: 0.5)
        host = try await rig.load()
        host.play()
        try await waitFor { rig.orders.count >= 2 }
        #expect(rig.orders == [.play, .play])
        try await rig.picture(of: host, past: 1.5)
        let counted = try #require(rig.sound.counted)
        #expect(counted.runLost == 0, "a start the sound lost some of: \(counted.summary)")
        #expect(counted.late == 0 && counted.thin == 0 && counted.dry == 0, "\(counted.summary)")
        host.stop()
        await rig.film.close()

        let read = BurstReader(rig.output.carrier)
        #expect(read.faults.isEmpty, "\(read.faults.prefix(5))")
        #expect(rig.output.overlaps.isEmpty)
        #expect(rig.output.stopped)

        // The clip's packets in order (each E-AC-3 frame is 32 ms), and the stretches the bursts heard them in.
        let dem = Demuxer()
        try dem.open(url: PassthroughClip.url("film-eac3.mkv"))
        defer { dem.close() }
        var order: [Data: Int] = [:]
        while let packet = try dem.readPacket() {
            if packet.pointee.stream_index == dem.firstAudioStreamIndexByType, let data = packet.pointee.data {
                order[Data(bytes: data, count: Int(packet.pointee.size))] = order.count
            }
            av_packet_free_safe(packet)
        }
        let heard = read.bursts.compactMap { order[$0.payload] }
        var stretches: [[Int]] = []
        for place in heard {
            if let last = stretches.last?.last, place == last + 1 { stretches[stretches.count - 1].append(place) }
            else { stretches.append([place]) }
        }
        #expect(stretches.count == 3, "stretches start at packets \(stretches.map { $0.first! }) and end at \(stretches.map { $0.last! })")
        if stretches.count == 3 {
            #expect(stretches[1].first! > stretches[0].last!, "a packet of the first title heard twice")
            #expect(stretches[0].first! < 3, "the start: the track joins the picture's first frame")
            #expect(abs(stretches[1].first! - 6 * 1000 / 32) < 15, "the seek: from about 6 s")
            #expect(stretches[2].first! < 3, "the next title: from its start")
        }
    }
}
