import Foundation
import Testing
@testable import AetherEngine

/// A second load on an engine the first left as it was (no final stop between: the app's quality change,
/// a rebuild as the app comes back), through the engine's real native path on `film-eac3.mkv`, the film's
/// sound a fake: a passed-through track that opens the receiver's stream from rest lets the native host
/// kept from the first load go, as a load after a final stop would have none; a stream that goes on, and
/// a load with no passthrough asked, keep it as before. (The panel's mode is the same rule's other half,
/// written on tvOS alone.)
@MainActor
@Suite("A passed-through load opening the receiver's stream from rest starts fresh", .serialized, .timeLimit(.minutes(1)))
struct PassedThroughFreshStartTests {
    private static let asked = AudioPassthrough(formats: [.dolbyDigitalPlus])

    private static func options(passthrough: Bool) -> LoadOptions {
        var options = LoadOptions()
        options.audioPassthrough = passthrough ? asked : nil
        options.autoplay = false
        return options
    }

    /// An engine that played the film passed through on `rig`'s film, its opening over, and its host.
    private static func firstLoad(on rig: PassedThroughFilmTests.Rig) async throws -> (AetherEngine, NativeAVPlayerHost) {
        let engine = try AetherEngine()
        engine.passedThroughFilm = rig.film
        try await engine.load(url: PassthroughClip.url("film-eac3.mkv"), options: options(passthrough: true))
        try await waitFor { rig.sound.opensWaiting == 1 }
        rig.sound.answer(PassedThroughFilmTests.sends)
        rig.sound.tell(.openingOver)
        try await waitFor { rig.film.pictureClock != nil }
        return (engine, try #require(engine.nativeHost))
    }

    @Test("A load whose track opens the stream from rest lets the kept host go")
    func fromRestLetsTheKeptHostGo() async throws {
        let rig = PassedThroughFilmTests.Rig()
        let (engine, first) = try await Self.firstLoad(on: rig)
        defer { engine.stop() }
        rig.sound.opensFromRest = true
        try await engine.load(url: PassthroughClip.url("film-eac3.mkv"), options: Self.options(passthrough: true))
        try await waitFor { rig.sound.opensWaiting == 1 }
        let second = try #require(engine.nativeHost)
        #expect(second !== first, "the host and its AVPlayer kept from the last session")
    }

    @Test("A load whose stream goes on keeps the host")
    func aStreamThatGoesOnKeepsTheHost() async throws {
        let rig = PassedThroughFilmTests.Rig()
        let (engine, first) = try await Self.firstLoad(on: rig)
        defer { engine.stop() }
        rig.sound.opensFromRest = false
        try await engine.load(url: PassthroughClip.url("film-eac3.mkv"), options: Self.options(passthrough: true))
        try await waitFor { rig.sound.opensWaiting == 1 }
        #expect(engine.nativeHost === first)
    }

    @Test("A load with no passthrough asked keeps the host")
    func noPassthroughKeepsTheHost() async throws {
        let rig = PassedThroughFilmTests.Rig()
        let (engine, first) = try await Self.firstLoad(on: rig)
        defer { engine.stop() }
        rig.sound.opensFromRest = true
        try await engine.load(url: PassthroughClip.url("film-eac3.mkv"), options: Self.options(passthrough: false))
        #expect(engine.nativeHost === first)
    }
}
