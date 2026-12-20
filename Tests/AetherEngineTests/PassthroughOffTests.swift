import Testing
@testable import AetherEngine

/// With passthrough off (the host's switch off, its default: `LoadOptions.audioPassthrough` nil or
/// empty, the carrier never held) nothing of passthrough is made: the paths every title takes (play,
/// pause, stop, the host's lead-in choices, the carrier's held reading and its release) reach neither
/// the carrier nor the lead-in, so no session is written, no observer registered and no output built.
@Suite("Passthrough off makes nothing of it")
struct PassthroughOffTests {
    @MainActor
    @Test("a title's play, pause and stop, and the host's passthrough words, make no carrier and no lead-in")
    func nothingOfPassthroughIsMade() throws {
        let engine = try AetherEngine()
        AetherEngine.passthroughLeadIn = .pauseBursts
        defer { AetherEngine.passthroughLeadIn = nil }
        engine.play()
        engine.pause()
        engine.stop()
        #expect(!AetherEngine.passthroughCarrierIsHeld)
        AetherEngine.releasePassthroughCarrier()
        #expect(PassthroughCarrier.made == nil)
        #expect(CarrierHold.made == nil)
    }

    @MainActor
    @Test("a native load keeps no track packets, makes no sound, takes no clock and watches no timebase",
          .timeLimit(.minutes(1)))
    func nativeLoadMakesNothing() throws {
        let session = HLSVideoEngine(url: PassthroughClip.url("film-eac3.mkv"), dvModeAvailable: false)
        _ = try session.start()
        defer { session.stop() }
        #expect(session.passedThroughTrack == nil)
        #expect(session.audioDelivery != .passthrough)

        let engine = try AetherEngine()
        let host = NativeAVPlayerHost()
        engine.passThroughFilm(session: session, host: host)
        #expect(engine.passedThroughFilm == nil)
        #expect(host.passedThroughFilm == nil)
        host.play()
        host.pause()
        #expect(host.avPlayer.sourceClock == nil)
        #expect(host.pictureReading() == nil)
        #expect(CarrierHold.made == nil)
    }

    @MainActor
    @Test("a software load passes nothing through, ties no clock and makes no sound", .timeLimit(.minutes(1)))
    func softwareLoadMakesNothing() async throws {
        let engine = try AetherEngine()
        let host = SoftwarePlaybackHost(reposition: { _, _, _, _, _ in .landed })
        defer { host.stop() }
        engine.passThroughFilm(softwareHost: host)
        #expect(engine.passedThroughFilm == nil)
        #expect(host.passedThroughFilm == nil)
        let dem = Demuxer()
        try dem.open(url: PassthroughClip.url("film-eac3.mkv"))
        try await host.load(demuxer: dem, startPosition: nil, audioSourceStreamIndex: nil)
        host.play()
        try await waitFor { host.framesEnqueued > 0 }
        host.pause()
        #expect(host.passedThrough == nil)
        #expect(host.audioRoute == .pcm)
        #expect(host.audioDelivery == .decoded)
        #expect(host.audioPassthroughRefusal == nil)
        #expect(CarrierHold.made == nil)
    }
}
