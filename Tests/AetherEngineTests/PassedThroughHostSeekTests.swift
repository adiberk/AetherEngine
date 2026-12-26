import Foundation
import CoreMedia
import Testing
@testable import AetherEngine

/// A seek while a passed-through title plays, on each host that plays its picture, against the film's
/// fake sound: the host says the seek to the film, the sound holds at once, and the track runs again
/// only from where the picture lands, never from a reading taken before it. And each host says the title's
/// end, which ends the stream.
@MainActor
@Suite("A passed-through title's seek on each picture path", .serialized, .timeLimit(.minutes(1)))
struct PassedThroughHostSeekTests {
    @MainActor private final class Rig {
        let sound = PassedThroughFilmTests.FakeSound()
        var reading: () -> PictureReading? = { nil }
        var play: () -> Void = {}
        lazy var film = PassedThroughFilm(
            sound: sound, soundLeavesByHDMI: { true },
            picture: { [unowned self] in reading() },
            order: { [unowned self] order in if order == .play { play() } })

        /// The opening answered and over: the film orders the play.
        func openAndPlay() async throws {
            try await waitFor { self.sound.opensWaiting == 1 }
            sound.answer(PassedThroughFilmTests.sends)
            sound.tell(.openingOver)
        }

        /// The films of the runs said after the first `count` words.
        func runs(after count: Int) -> [Double] {
            sound.words.dropFirst(count).compactMap { word in
                word.hasPrefix("run ") ? Double(word.dropFirst(4).prefix { $0 != "@" }) : nil
            }
        }
    }

    @Test("software: a seek while playing holds, and the track runs only from where the picture lands")
    func softwareSeekWhilePlaying() async throws {
        let rig = Rig()
        let sound = rig.sound
        let wordsAtTheReposition = Locked<[String]?>(nil)
        let host = SoftwarePlaybackHost(reposition: { dem, target, budget, queue, superseded in
            wordsAtTheReposition.set(sound.words)
            return await dem.seekBounded(to: target, timeout: budget, on: queue, isSuperseded: superseded)
        })
        defer { host.stop() }
        host.audioPassthrough = PassedThroughFilmTests.asked
        host.passedThroughFilm = rig.film
        rig.reading = { [unowned host] in host.pictureReading() }
        rig.play = { [unowned host] in host.play() }
        let dem = Demuxer()
        try dem.open(url: PassthroughClip.url("film-eac3.mkv"))
        try await host.load(demuxer: dem, startPosition: nil, audioSourceStreamIndex: nil)
        host.play()
        try await rig.openAndPlay()
        try await waitFor { !rig.runs(after: 0).isEmpty }
        let said = rig.sound.words.count
        _ = await host.seek(to: 6)
        #expect(wordsAtTheReposition.value?.dropFirst(said).first == "hold",
                "the track ran on over the emptied queue while the seek moved: \(wordsAtTheReposition.value ?? [])")
        try await waitFor { !rig.runs(after: said).isEmpty }
        #expect(rig.runs(after: said).allSatisfy { $0 >= 5.9 }, "a run from before the landing: \(rig.runs(after: said))")
    }

    @Test("AVPlayer: a seek while playing holds, and the track runs only from where the picture lands")
    func nativeSeekWhilePlaying() async throws {
        let session = HLSVideoEngine(url: PassthroughClip.url("film-eac3.mkv"), dvModeAvailable: false,
                                     audioPassthrough: PassedThroughFilmTests.asked)
        _ = try session.start()
        defer { session.stop() }
        let rig = Rig()
        let host = NativeAVPlayerHost()
        host.passedThroughFilm = rig.film
        rig.reading = { [unowned host] in host.pictureReading() }
        rig.play = { [unowned host] in host.play() }
        rig.film.load(try #require(session.passedThroughTrack), asked: PassedThroughFilmTests.asked)
        host.load(url: try #require(session.masterPlaylistURL), startPosition: nil, contract: .init())
        host.play()
        try await rig.openAndPlay()
        try await waitFor { !rig.runs(after: 0).isEmpty }
        let said = rig.sound.words.count
        _ = await host.seek(to: 6)
        try await waitFor { !rig.runs(after: said).isEmpty }
        #expect(rig.sound.words.dropFirst(said).first == "hold", "\(rig.sound.words.dropFirst(said))")
        #expect(rig.runs(after: said).allSatisfy { $0 >= 5.9 }, "a run from before the landing: \(rig.runs(after: said))")
        host.pause()
    }

    @Test("software: a title played to its end says so to the sound, once its track's end is known")
    func softwareEnd() async throws {
        let rig = Rig()
        let host = SoftwarePlaybackHost()
        defer { host.stop() }
        host.audioPassthrough = PassedThroughFilmTests.asked
        host.passedThroughFilm = rig.film
        rig.reading = { [unowned host] in host.pictureReading() }
        rig.play = { [unowned host] in host.play() }
        let dem = Demuxer()
        try dem.open(url: PassthroughClip.url("film-eac3.mkv"))
        try await host.load(demuxer: dem, startPosition: nil, audioSourceStreamIndex: nil)
        let packets = try #require(host.passedThrough?.packets)
        host.play()
        try await rig.openAndPlay()
        try await waitFor { !rig.runs(after: 0).isEmpty }
        _ = await host.seek(to: 7)
        try await waitFor { rig.sound.words.contains("title ended") }
        #expect(abs(CMTimeGetSeconds(try #require(packets.end)) - 7.968) < 0.05)
    }

    @Test("software: a file that stops short of the length it gives says no end of its track, and still ends its title")
    func softwareStopsShort() async throws {
        try await PassthroughClip.cutShort("film-eac3.mkv", to: 100_000) { url in
            let rig = Rig()
            let host = SoftwarePlaybackHost()
            defer { host.stop() }
            host.audioPassthrough = PassedThroughFilmTests.asked
            host.passedThroughFilm = rig.film
            rig.reading = { [unowned host] in host.pictureReading() }
            rig.play = { [unowned host] in host.play() }
            let dem = Demuxer()
            try dem.open(url: url)
            try await host.load(demuxer: dem, startPosition: nil, audioSourceStreamIndex: nil)
            let packets = try #require(host.passedThrough?.packets)
            host.play()
            try await rig.openAndPlay()
            try await waitFor { rig.sound.words.contains("title ended") }
            #expect(packets.held.packets > 0)
            #expect(packets.end == nil)
        }
    }

    @Test("AVPlayer: a title played to its end says so to the sound")
    func nativeEnd() async throws {
        let session = HLSVideoEngine(url: PassthroughClip.url("film-eac3.mkv"), dvModeAvailable: false,
                                     audioPassthrough: PassedThroughFilmTests.asked)
        _ = try session.start()
        defer { session.stop() }
        let rig = Rig()
        let host = NativeAVPlayerHost()
        host.passedThroughFilm = rig.film
        rig.reading = { [unowned host] in host.pictureReading() }
        rig.play = { [unowned host] in host.play() }
        rig.film.load(try #require(session.passedThroughTrack), asked: PassedThroughFilmTests.asked)
        host.load(url: try #require(session.masterPlaylistURL), startPosition: nil, contract: .init())
        host.play()
        try await rig.openAndPlay()
        try await waitFor { !rig.runs(after: 0).isEmpty }
        _ = await host.seek(to: 7)
        try await waitFor { host.didReachEnd }
        #expect(rig.sound.words.last == "title ended", "\(rig.sound.words)")
    }
}

/// A value read and written from any thread.
private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func set(_ value: Value) { lock.withLock { stored = value } }
}
