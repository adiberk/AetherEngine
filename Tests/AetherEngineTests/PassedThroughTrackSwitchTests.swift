import Foundation
import Testing
@testable import AetherEngine

/// A sound-track switch on a passed-through title, through the engine's real rebuild
/// (`selectAudioTrack`) of `film-two-tracks.mkv` (`film-eac3.mkv`'s picture and Dolby Digital Plus track,
/// with the same track again as AC-3 beside it), the film's sound a fake: the switch holds the stream and
/// goes on into the new track on it; a rebuild that fails ends the stream and gives the carrier back.
@MainActor
@Suite("A passed-through title's sound-track switch", .serialized, .timeLimit(.minutes(1)))
struct PassedThroughTrackSwitchTests {
    private static let asked = AudioPassthrough(formats: [.dolbyDigitalPlus, .dolbyDigital])

    /// An engine playing `url` passed through on `rig`'s film, its opening over.
    private static func loaded(_ url: URL, on rig: PassedThroughFilmTests.Rig) async throws -> AetherEngine {
        let engine = try AetherEngine()
        engine.passedThroughFilm = rig.film
        var options = LoadOptions()
        options.audioPassthrough = asked
        options.autoplay = false
        try await engine.load(url: url, options: options)
        try await waitFor { rig.sound.opensWaiting == 1 }
        rig.sound.answer(PassedThroughFilmTests.sends)
        rig.sound.tell(.openingOver)
        try await waitFor { rig.film.pictureClock != nil }
        try #require(engine.audioTracks.count == 2)
        return engine
    }

    private static func otherTrack(of engine: AetherEngine) throws -> Int {
        try #require(engine.audioTracks.first { $0.id != engine.activeAudioTrackIndex }).id
    }

    @Test("A switch holds the stream, then goes on into the new track on it: no close between")
    func aSwitchHoldsThenGoesOn() async throws {
        let rig = PassedThroughFilmTests.Rig()
        let engine = try await Self.loaded(PassthroughClip.url("film-two-tracks.mkv"), on: rig)
        defer { engine.stop() }
        engine.selectAudioTrack(index: try Self.otherTrack(of: engine))
        try await waitFor { rig.sound.words.filter { $0 == "open" }.count == 2 }
        let words = rig.sound.words
        let first = try #require(words.firstIndex(of: "open"))
        let second = try #require(words.lastIndex(of: "open"))
        #expect(words[(first + 1)..<second].contains("hold"), "the last track ran on through the rebuild: \(words)")
        #expect(!words.contains("close"), "\(words)")
    }

    @Test("A switch whose rebuild fails ends the stream and lets the film go")
    func aFailedSwitchEndsTheStream() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let copy = folder.appendingPathComponent("film-two-tracks.mkv")
        try FileManager.default.copyItem(at: PassthroughClip.url("film-two-tracks.mkv"), to: copy)
        let rig = PassedThroughFilmTests.Rig()
        let engine = try await Self.loaded(copy, on: rig)
        defer { engine.stop() }
        try FileManager.default.removeItem(at: copy)
        engine.selectAudioTrack(index: try Self.otherTrack(of: engine))
        try await waitFor { engine.errorInfo?.kind == .audioTrackSwitchFailed }
        #expect(rig.sound.words.last == "close", "the stream left open in silence: \(rig.sound.words)")
        #expect(engine.passedThroughFilm == nil)
    }
}
