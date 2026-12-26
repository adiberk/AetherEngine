import Foundation
import CoreMedia
import Testing
import AetherLibavcodec
@testable import AetherEngine

/// A passed-through film's sound as its picture's host drives it (`PassedThroughFilm`), against a fake sound: every event the
/// host reports becomes the sound's words in order, and everything the sound says back becomes what the
/// host must do (play now, or move the title to decoded sound).
@MainActor
@Suite("PassedThroughFilm", .timeLimit(.minutes(1)))
struct PassedThroughFilmTests {
    /// A sound that writes down what it is told and answers `open` when the test says.
    final class FakeSound: PassedThroughSound, @unchecked Sendable {
        private let lock = NSLock()
        private var _words: [String] = []
        private var answers: [@Sendable (StreamVerdict) -> Void] = []
        private var _heard: (@Sendable (ReceiverSoundHeard) -> Void)?
        private var closesHeld = false
        private var closesWaiting: [CheckedContinuation<Void, Never>] = []

        private var _opensFromRest = true

        var words: [String] { lock.withLock { _words } }
        /// What `opensFromRest` reads: true with nothing open, false once an open is said, true again from a
        /// close, as the line reads it; a test may set it.
        var opensFromRest: Bool {
            get { lock.withLock { _opensFromRest } }
            set { lock.withLock { _opensFromRest = newValue } }
        }
        func opensFromRest(on shape: Carrier) -> Bool { opensFromRest }
        var opensWaiting: Int { lock.withLock { answers.count } }
        private func say(_ word: String) { lock.withLock { _words.append(word) } }

        func open(_ track: PassthroughTrack, source: any TrackSource, asked: AudioPassthrough,
                  heard: @escaping @Sendable (ReceiverSoundHeard) -> Void,
                  answer: @escaping @Sendable (StreamVerdict) -> Void) {
            say("open")
            lock.withLock {
                _opensFromRest = false
                _heard = heard
                answers.append(answer)
            }
        }
        /// The oldest open waiting gets `verdict`.
        func answer(_ verdict: StreamVerdict) {
            lock.withLock { answers.removeFirst() }(verdict)
        }
        /// The sound says `heard` to the last open's listener.
        func tell(_ heard: ReceiverSoundHeard) { lock.withLock { _heard }?(heard) }

        func run(film: CMTime, atHostTime hostTime: CMTime) {
            say("run \(CMTimeGetSeconds(film))@\(CMTimeGetSeconds(hostTime))")
        }
        func hold() { say("hold") }
        func titleEnded() { say("title ended") }
        private var _hasEnded = false
        /// Whether its stream has ended with its track, as the test sets it.
        var hasEnded: Bool {
            get { lock.withLock { _hasEnded } }
            set { lock.withLock { _hasEnded = newValue } }
        }
        func mute(_ on: Bool) { say("mute \(on)") }
        func setLipSync(_ offset: CMTime) { say("lip \(CMTimeGetSeconds(offset))") }
        var losesNothingFrom: CMTime? { nil }
        var pictureClock: CMClock? { CMClockGetHostTimeClock() }
        func film(atHostTime hostTime: CMTime) -> CMTime? { nil }
        var counted: ReceiverStream.Counters? { nil }
        func outputChanged() { say("outputChanged") }
        /// A close said from now on ends only when `letClosesEnd` is said.
        func holdCloses() { lock.withLock { closesHeld = true } }
        func letClosesEnd() {
            let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                closesHeld = false
                defer { closesWaiting = [] }
                return closesWaiting
            }
            waiting.forEach { $0.resume() }
        }
        func close() -> Task<Void, Never> {
            say("close")
            lock.withLock { _opensFromRest = true }
            return Task {
                await withCheckedContinuation { (ended: CheckedContinuation<Void, Never>) in
                    let waits = lock.withLock { () -> Bool in
                        if closesHeld { closesWaiting.append(ended) }
                        return closesHeld
                    }
                    if !waits { ended.resume() }
                }
            }
        }
    }

    /// The film, its fake sound, the picture as the test sets it, the orders.
    @MainActor final class Rig {
        let sound = FakeSound()
        var reading: PictureReading?
        var onHDMI = true
        /// The route has no output at all (the HDMI link down).
        var outputGone = false
        var orders: [PassedThroughFilm.Order] = []
        /// What an open from rest waits for, as the engine's fresh start; nil to open at once.
        var beforeFromRest: (@MainActor () async -> AudioPassthroughRefusal?)?
        /// The film's timers, as asked, fired by the test.
        var timers: [(wait: Duration, fire: @MainActor () -> Void)] = []
        lazy var film = PassedThroughFilm(
            sound: sound,
            soundLeavesByHDMI: { [unowned self] in onHDMI },
            outputIsGone: { [unowned self] in outputGone },
            picture: { [unowned self] in reading },
            order: { [unowned self] in orders.append($0) },
            beforeFromRest: { [unowned self] in beforeFromRest },
            after: { [unowned self] wait, fire in timers.append((wait, fire)) })

        /// The route gone altogether, or back on HDMI.
        func route(gone: Bool) {
            onHDMI = !gone
            outputGone = gone
        }

    }

    static let asked = AudioPassthrough(formats: [.dolbyDigitalPlus])
    static let silence = SilentFrames.silence(for: .dolbyDigitalPlus, sampleRate: 48_000, channels: 2, on: .twoChannel)!
    static let sends = StreamVerdict.sends(.dolbyDigitalPlus, silence)
    static func track(_ packets: TrackPacketStore = TrackPacketStore()) -> PassedThroughTrack {
        PassedThroughTrack(track: PassthroughTrack(codecID: AV_CODEC_ID_EAC3, sampleRate: 48_000, profile: 0, channels: 2),
                           format: .dolbyDigitalPlus, packets: packets)
    }
    static func at(_ film: Double, host: Double, rate: Double = 1) -> PictureReading {
        PictureReading(film: CMTime(seconds: film, preferredTimescale: 1000), hostTime: CMTime(seconds: host, preferredTimescale: 1000),
                       rate: rate, rateAgainstSound: 1)
    }

    /// A rig whose title is loaded and open, its opening over.
    static func playing(_ packets: TrackPacketStore = TrackPacketStore()) async throws -> Rig {
        let rig = Rig()
        rig.film.load(track(packets), asked: asked)
        try await waitFor { rig.sound.opensWaiting == 1 }
        #expect(!rig.film.playAsked())
        rig.sound.answer(sends)
        rig.sound.tell(.openingOver)
        try await waitFor { rig.orders == [.play] }
        rig.orders = []
        return rig
    }

    @Test("The first play waits for the opening's silence, then the host is told to play")
    func firstPlayWaitsForTheOpening() async throws {
        let rig = Rig()
        rig.film.load(Self.track(), asked: Self.asked)
        try await waitFor { rig.sound.opensWaiting == 1 }
        #expect(!rig.film.playAsked())
        rig.sound.answer(Self.sends)
        try await waitFor { rig.film.pictureClock != nil }
        #expect(rig.orders.isEmpty)
        rig.sound.tell(.openingOver)
        try await waitFor { rig.orders == [.play] }
        #expect(rig.film.playAsked())
        #expect(rig.sound.words == ["open"])
    }

    @Test("A pause asked while the first play waits for the opening means no play is ordered after it")
    func aPauseDuringTheOpeningStands() async throws {
        let rig = Rig()
        rig.film.load(Self.track(), asked: Self.asked)
        try await waitFor { rig.sound.opensWaiting == 1 }
        #expect(!rig.film.playAsked())
        rig.film.pauseAsked()
        rig.sound.answer(Self.sends)
        rig.sound.tell(.openingOver)
        try await waitFor { rig.film.pictureClock != nil }
        try await Task.yield()
        #expect(rig.orders.isEmpty, "the play the person paused was ordered anyway")
        #expect(rig.film.playAsked(), "a play asked now goes at once")
    }

    @Test("An opening told before the verdict comes back (a stream that goes on) still lets the play go")
    func openingToldBeforeTheVerdict() async throws {
        let rig = Rig()
        rig.film.load(Self.track(), asked: Self.asked)
        try await waitFor { rig.sound.opensWaiting == 1 }
        #expect(!rig.film.playAsked())
        rig.sound.tell(.openingOver)
        try await Task.yield()
        rig.sound.answer(Self.sends)
        try await waitFor { rig.orders == [.play] }
    }

    @Test("The picture's timebase moving runs the track from its place; stopping or jumping holds or runs again")
    func timebaseRunsAndHolds() async throws {
        let rig = try await Self.playing()
        rig.film.pictureMoved(Self.at(0, host: 100), road: "the test")
        rig.film.pictureMoved(Self.at(12, host: 112, rate: 0), road: "the test")
        rig.film.pictureMoved(Self.at(30, host: 140), road: "the test")
        #expect(rig.sound.words == ["open", "run 0.0@100.0", "hold", "run 30.0@140.0"])
    }

    @Test("A pause, a seek's start, a stall and the end hold; a seek while playing runs as the picture lands")
    func everyStopHolds() async throws {
        let rig = try await Self.playing()
        rig.film.pictureMoved(Self.at(0, host: 100), road: "the test")
        rig.film.held()
        rig.film.pictureMoved(Self.at(50, host: 103), road: "the test")
        #expect(rig.sound.words == ["open", "run 0.0@100.0", "hold", "run 50.0@103.0"])
    }

    @Test("Mute, lip sync and the route go to the sound as they are")
    func muteLipSyncRoute() async throws {
        let rig = try await Self.playing()
        rig.film.muted(true)
        rig.film.setLipSync(CMTime(value: 1, timescale: 10))
        rig.film.outputChanged()
        #expect(rig.sound.words == ["open", "mute true", "lip 0.1", "outputChanged"])
    }

    @Test("The next title holds through its load and opens on the same stream: never a close between")
    func nextTitleGoesOn() async throws {
        let rig = try await Self.playing()
        rig.film.pictureMoved(Self.at(0, host: 100), road: "the test")
        rig.film.nextTitle()
        #expect(rig.film.playAsked())
        rig.film.load(Self.track(), asked: Self.asked)
        try await waitFor { rig.sound.opensWaiting == 1 }
        #expect(!rig.film.playAsked())
        #expect(rig.sound.words == ["open", "run 0.0@100.0", "hold", "open"])
    }

    @Test("A title played to its end says so to its stream")
    func aTitleEndedSaysSo() async throws {
        let rig = try await Self.playing()
        rig.film.pictureMoved(Self.at(0, host: 100), road: "the test")
        rig.film.titleEnded()
        #expect(rig.sound.words == ["open", "run 0.0@100.0", "title ended"])
    }

    /// A rig playing at 58 s of a title whose track the source says ends at 60 s, its stream ended there.
    private static func endedAtSixty() async throws -> (Rig, TrackPacketStore) {
        let store = TrackPacketStore()
        store.add(Data([1]), film: CMTime(value: 60, timescale: 1), segment: 15, epoch: 1)
        store.fileEnded(epoch: 1)
        let rig = try await playing(store)
        rig.film.pictureMoved(at(58, host: 100), road: "the test")
        rig.sound.hasEnded = true
        return (rig, store)
    }

    @Test("A stream that ended with its track stays ended while the picture plays its tail; a seek back brings the sound back")
    func aSeekBackFromPastTheTracksEnd() async throws {
        let (rig, _) = try await Self.endedAtSixty()
        rig.reading = Self.at(59.7, host: 101.7)       // the stream reads ahead: it ends before the picture is there
        rig.film.tick()
        rig.film.seekAsked()
        rig.reading = Self.at(70, host: 104)
        rig.film.seekLanded()
        rig.film.tick()
        #expect(rig.orders.isEmpty, "no sound to bring back")
        rig.film.seekAsked()
        rig.reading = Self.at(40, host: 105)
        rig.film.seekLanded()
        #expect(rig.orders == [.passThroughAgain])
        #expect(rig.film.isReturning)
    }

    @Test("An end that was not the track's: packets past it bring the sound back by themselves, once, the picture playing on")
    func aWrongEndBringsTheSoundBack() async throws {
        let (rig, store) = try await Self.endedAtSixty()
        rig.reading = Self.at(65, host: 107)
        rig.film.tick()
        #expect(rig.orders.isEmpty, "nothing says the end was wrong yet")
        store.add(Data([2]), film: CMTime(value: 61, timescale: 1), segment: 15, epoch: 2)
        rig.film.tick()
        #expect(rig.orders == [.passThroughAgain])
        rig.film.tick()
        #expect(rig.orders == [.passThroughAgain], "ordered once")
    }

    @Test("A wrong end whose source has found the real one by the next look still brings the sound back")
    func aWrongEndWithTheRealOneFound() async throws {
        let (rig, store) = try await Self.endedAtSixty()
        store.add(Data([2]), film: CMTime(value: 90, timescale: 1), segment: 22, epoch: 2)
        store.fileEnded(epoch: 2)
        rig.reading = Self.at(65, host: 107)
        rig.film.tick()
        #expect(rig.orders == [.passThroughAgain])
    }

    @Test("A title the host ended is never reloaded, its source's end known or not")
    func aTitleEndedIsNotReloaded() async throws {
        let rig = try await Self.playing()
        rig.film.pictureMoved(Self.at(58, host: 100), road: "the test")
        rig.film.titleEnded()
        rig.sound.hasEnded = true
        rig.reading = Self.at(60, host: 102)           // a clock read back late, still moving
        rig.film.pictureMoved(Self.at(60, host: 102), road: "the test")
        rig.film.tick()
        #expect(rig.orders.isEmpty)
    }

    @Test("Sound set to play ahead of its picture ends ahead of it by as much, and nothing is missing")
    func lipSyncEndsTheSoundEarly() async throws {
        let (rig, _) = try await Self.endedAtSixty()
        rig.film.setLipSync(CMTime(value: -3, timescale: 1))
        rig.reading = Self.at(57, host: 99)
        rig.film.tick()
        #expect(rig.orders.isEmpty)
        rig.reading = Self.at(55, host: 97)
        rig.film.tick()
        #expect(rig.orders == [.passThroughAgain], "two seconds of sound short of the end")
    }

    @Test("A title with nothing passed through ends the last stream before its decoded sound plays")
    func decodedTitleClosesFirst() async throws {
        let rig = try await Self.playing()
        rig.film.nextTitle()
        rig.film.loadDecoded()
        #expect(!rig.film.playAsked())
        try await waitFor { rig.orders == [.play] }
        #expect(rig.sound.words.last == "close")
    }

    @Test("The player going closes the stream")
    func closeCloses() async throws {
        let rig = try await Self.playing()
        await rig.film.close().value
        #expect(rig.sound.words == ["open", "close"])
    }

    @Test("A speed other than 1 moves the title to decoded sound; 1 and a pause do not")
    func speedDecodes() async throws {
        let rig = try await Self.playing()
        rig.film.rateAsked(1)
        rig.film.rateAsked(0)
        #expect(rig.orders.isEmpty)
        rig.film.rateAsked(1.5)
        #expect(rig.orders == [.decode(.notNormalSpeed)])
        #expect(rig.sound.words.last == "hold", "the track played on at 1 under a picture at another speed")
    }

    @Test("A final stop lets the film go at once, so a load right after makes its own, and its close is said")
    func aFinalStopLetsTheFilmGoAtOnce() async throws {
        let rig = try await Self.playing()
        let engine = try AetherEngine()
        engine.passedThroughFilm = rig.film
        engine.stop()
        #expect(engine.passedThroughFilm == nil, "a load right after would take the film being closed")
        try await waitFor { rig.sound.words.last == "close" }
    }

    @Test("The player's awaited end returns once its stream has ended and the carrier is given back, not before")
    func theAwaitedEndWaitsForTheSound() async throws {
        let rig = try await Self.playing()
        let engine = try AetherEngine()
        engine.passedThroughFilm = rig.film
        rig.sound.holdCloses()
        final class Ended { var yes = false }
        let ended = Ended()
        let ending = Task { @MainActor in
            await engine.end()
            ended.yes = true
        }
        try await waitFor { rig.sound.words.last == "close" }
        #expect(!ended.yes, "the end returned with the stream still ending")
        rig.sound.letClosesEnd()
        await ending.value
        #expect(ended.yes)
        #expect(engine.passedThroughFilm == nil)
    }

    @Test("A passed-through title's item loads and buffers while its play waits for the opening: only the motion waits")
    func theItemLoadsDuringTheOpening() async throws {
        let session = HLSVideoEngine(url: PassthroughClip.url("film-eac3.mkv"), dvModeAvailable: false,
                                     audioPassthrough: Self.asked)
        _ = try session.start()
        defer { session.stop() }
        let rig = Rig()
        let host = NativeAVPlayerHost()
        host.passedThroughFilm = rig.film
        rig.film.load(try #require(session.passedThroughTrack), asked: Self.asked)
        host.load(url: try #require(session.masterPlaylistURL), startPosition: nil, contract: .init())
        host.play()
        try await waitFor { host.isReady && !(host.avPlayer.currentItem?.loadedTimeRanges.isEmpty ?? true) }
        #expect(host.avPlayer.rate == 0, "the picture moved before the opening ended")
        #expect(rig.orders.isEmpty)
    }

    @Test("With the timebase silent, the player playing or a tick runs the track from the picture now, once")
    func aSecondRoadToTheRun() async throws {
        let rig = try await Self.playing()
        rig.reading = Self.at(0, host: 100, rate: 0)
        rig.film.pictureMayMove(road: "the player playing")
        #expect(rig.sound.words == ["open"], "a picture standing still is no run")
        rig.reading = Self.at(2, host: 102)
        rig.film.pictureMayMove(road: "the player playing")
        rig.film.tick()
        #expect(rig.sound.words == ["open", "run 2.0@102.0"])
    }

    @Test("After a pause no road runs the track, though the picture's rate reads 1 a moment longer, until a play is asked")
    func aPauseStandsAgainstALateRate() async throws {
        let rig = try await Self.playing()
        rig.film.pictureMoved(Self.at(0, host: 100), road: "the test")
        rig.film.pauseAsked()
        rig.reading = Self.at(5, host: 105)
        rig.film.tick()
        rig.film.pictureMayMove(road: "the player playing")
        rig.film.pictureMoved(Self.at(5, host: 105), road: "the test")
        #expect(rig.sound.words == ["open", "run 0.0@100.0", "hold"], "the track ran through the pause")
        #expect(rig.film.playAsked())
        rig.reading = Self.at(5, host: 106)
        rig.film.tick()
        #expect(rig.sound.words == ["open", "run 0.0@100.0", "hold", "run 5.0@106.0"])
    }

    @Test("A seek holds, and no reading taken before it lands runs the track: it runs from where it lands")
    func aSeekRunsOnlyFromItsLanding() async throws {
        let rig = try await Self.playing()
        rig.film.pictureMoved(Self.at(0, host: 100), road: "the test")
        rig.film.seekAsked()
        rig.reading = Self.at(3, host: 103)
        rig.film.tick()
        rig.film.pictureMoved(Self.at(3, host: 103), road: "the test")
        #expect(rig.sound.words == ["open", "run 0.0@100.0", "hold"], "a reading from before the seek ran the track")
        rig.reading = Self.at(60, host: 104)
        rig.film.seekLanded()
        #expect(rig.sound.words == ["open", "run 0.0@100.0", "hold", "run 60.0@104.0"])
    }

    @Test("The engine's seek holds the sound where it begins: a picture moving at the old place before the host hears of it runs nothing")
    func theEnginesSeekHoldsWhereItBegins() async throws {
        let rig = try await Self.playing()
        rig.film.pictureMoved(Self.at(0, host: 100), road: "the test")
        let engine = try AetherEngine()
        engine.passedThroughFilm = rig.film
        engine.state = .playing
        await engine.seek(to: 30)
        rig.reading = Self.at(5, host: 105)
        rig.film.tick()
        #expect(rig.sound.words == ["open", "run 0.0@100.0", "hold"], "the old place ran during the seek")
        engine.passedThroughFilm = nil
    }

    @Test("An open from rest waits for what must come first (the engine's mode written again); one that goes on never waits")
    func anOpenFromRestWaitsForTheFreshStart() async throws {
        let rig = Rig()
        var release: CheckedContinuation<Void, Never>?
        rig.beforeFromRest = { await withCheckedContinuation { release = $0 }; return nil }
        rig.film.load(Self.track(), asked: Self.asked)
        try await waitFor { release != nil }
        #expect(rig.sound.words.isEmpty, "the stream was asked before the fresh start")
        #expect(!rig.film.playAsked())
        release?.resume()
        try await waitFor { rig.sound.opensWaiting == 1 }
        rig.sound.answer(Self.sends)
        rig.sound.tell(.openingOver)
        try await waitFor { rig.orders == [.play] }

        rig.film.nextTitle()
        rig.film.load(Self.track(), asked: Self.asked)
        #expect(rig.sound.words.filter { $0 == "open" }.count == 2, "the stream that goes on waited")
    }

    @Test("A title closed while its fresh start runs opens nothing")
    func closedDuringTheFreshStartOpensNothing() async throws {
        let rig = Rig()
        var release: CheckedContinuation<Void, Never>?
        rig.beforeFromRest = { await withCheckedContinuation { release = $0 }; return nil }
        rig.film.load(Self.track(), asked: Self.asked)
        try await waitFor { release != nil }
        rig.film.close()
        release?.resume()
        try await Task.yield()
        try await Task.yield()
        #expect(!rig.sound.words.contains("open"), "\(rig.sound.words)")
    }

    @Test("A lip-sync change while the track runs takes effect at once: the run is said again from the picture now")
    func lipSyncAtOnce() async throws {
        let rig = try await Self.playing()
        rig.film.setLipSync(CMTime(value: 1, timescale: 10))
        #expect(rig.sound.words == ["open", "lip 0.1"], "nothing runs: no run stood")
        rig.film.pictureMoved(Self.at(0, host: 100), road: "the test")
        rig.reading = Self.at(3, host: 103)
        rig.film.setLipSync(CMTime(value: 2, timescale: 10))
        #expect(rig.sound.words.suffix(2) == ["lip 0.2", "run 3.0@103.0"])
    }

    @Test("Refused by the sound, at the verdict or later, the host moves the title to decoded sound, once")
    func refusalsDecode() async throws {
        let rig = Rig()
        rig.film.load(Self.track(), asked: Self.asked)
        try await waitFor { rig.sound.opensWaiting == 1 }
        rig.sound.answer(.decodes(.notHDMI))
        try await waitFor { rig.orders == [.decode(.notHDMI)] }

        let playing = try await Self.playing()
        playing.sound.tell(.decodes(.streamFailed("gone")))
        playing.sound.tell(.decodes(.outputWrapsInDolbyMAT))
        try await waitFor { !playing.orders.isEmpty }
        try await Task.yield()
        #expect(playing.orders == [.decode(.streamFailed("gone"))])
    }

    @Test("The output left (the app off the front, an interruption) ends the stream; back, the title is reloaded at its place, once, never opened again on its own, and a play waits")
    func outputLeftAndBack() async throws {
        let rig = try await Self.playing()
        rig.film.pictureMoved(Self.at(10, host: 100), road: "the test")
        rig.film.outputLeft()
        try await waitFor { rig.sound.words.last == "close" }
        rig.film.outputChanged()
        rig.film.pictureMoved(Self.at(11, host: 101), road: "the test")
        #expect(!rig.film.playAsked())
        #expect(rig.sound.words == ["open", "run 10.0@100.0", "close"])

        rig.film.outputReturned(road: "the interruption's end")
        rig.film.outputReturned(road: "the app active")
        #expect(rig.orders == [.passThroughAgain])
        #expect(!rig.film.playAsked(), "a play before the reload lands waits")
        try await Task.yield()
        #expect(rig.sound.words == ["open", "run 10.0@100.0", "close"], "the stream opened on its own, from rest")
    }

    @Test("Back from away with the sound off HDMI, the title goes to decoded sound")
    func backOffHDMIDecodes() async throws {
        let rig = try await Self.playing()
        rig.film.outputLeft()
        rig.onHDMI = false
        rig.film.outputReturned(road: "the interruption's end")
        #expect(rig.orders == [.decode(.notHDMI)])
    }

    @Test("A title decoded because its sound left HDMI is passed through again when the route is back on HDMI, once")
    func backOnHDMIPassesThroughAgain() async throws {
        let rig = try await Self.playing()
        rig.onHDMI = false
        rig.film.outputChanged()
        rig.sound.tell(.decodes(.notHDMI))
        try await waitFor { rig.orders == [.decode(.notHDMI)] }
        rig.film.nextTitle()                // the reload at its place, decoded
        rig.film.loadDecoded()
        rig.film.outputChanged()
        #expect(rig.orders == [.decode(.notHDMI)])
        rig.onHDMI = true
        rig.film.outputChanged()
        rig.film.outputChanged()
        #expect(rig.orders == [.decode(.notHDMI), .passThroughAgain])
        #expect(rig.sound.words.filter { $0 == "outputChanged" }.count == 1)
    }

    @Test("The route gone altogether sends the title away, not to decoded sound, whichever of the line and the interruption says it first; whichever road sees it back first orders the reload once, and a play waits")
    func theOutputsReturnTakesOneRoad() async throws {
        for interruptionFirst in [false, true] {
            let rig = try await Self.playing()
            rig.film.pictureMoved(Self.at(10, host: 100), road: "the test")
            rig.route(gone: true)
            rig.film.outputChanged()
            if interruptionFirst { rig.film.outputLeft() }
            rig.sound.tell(.decodes(.notHDMI))
            if !interruptionFirst { try await waitFor { rig.sound.words.last == "close" } }
            rig.film.outputLeft()
            for _ in 0..<5 { await Task.yield() }
            #expect(rig.orders.isEmpty, "a short loss started a load: \(rig.orders)")
            #expect(rig.sound.words.last == "close")

            rig.film.outputReturned(road: "the interruption's end")
            #expect(rig.orders.isEmpty, "the route still gone, nothing is ordered")
            rig.route(gone: false)
            rig.film.outputChanged()
            rig.film.outputReturned(road: "the interruption's end")
            rig.film.outputReturned(road: "the app active")
            #expect(rig.orders == [.passThroughAgain])
            #expect(rig.film.isReturning)
            #expect(!rig.film.playAsked(), "a play before the reload lands waits")
        }
    }

    @Test("Gone past outputGoneLongest, the title goes to decoded sound, and its return passes it through again by the same road; back sooner, the timer does nothing")
    func aLongLossDecodesAShortOneWaits() async throws {
        let rig = try await Self.playing()
        rig.route(gone: true)
        rig.film.outputChanged()
        rig.sound.tell(.decodes(.notHDMI))
        try await waitFor { rig.timers.count == 1 }
        #expect(rig.timers[0].wait == PassedThroughFilm.outputGoneLongest)
        #expect(rig.orders.isEmpty)
        rig.timers[0].fire()
        #expect(rig.orders == [.decode(.notHDMI)])
        rig.film.nextTitle()                // the reload at its place, decoded
        rig.film.loadDecoded()
        rig.route(gone: false)
        rig.film.outputReturned(road: "the app active")
        #expect(rig.orders == [.decode(.notHDMI), .passThroughAgain])

        let short = try await Self.playing()
        short.route(gone: true)
        short.film.outputLeft()
        #expect(short.timers.count == 1)
        short.route(gone: false)
        short.film.outputChanged()
        short.timers[0].fire()
        #expect(short.orders == [.passThroughAgain])
    }

    @Test("A return seen while the decoded reload is on its way is ordered once that reload has landed, once, and a play waits for it")
    func aReturnWaitsForTheDecodedReload() async throws {
        for seenAfterTheLoadBegins in [false, true] {
            let rig = try await Self.playing()
            rig.route(gone: true)
            rig.film.outputLeft()
            rig.timers[0].fire()            // gone too long: to decoded sound
            #expect(rig.orders == [.decode(.notHDMI)])
            rig.route(gone: false)
            if seenAfterTheLoadBegins { rig.film.nextTitle() }
            rig.film.outputReturned(road: "the route")
            rig.film.outputReturned(road: "the app active")
            #expect(rig.orders == [.decode(.notHDMI)], "a return ordered under the decoded reload, which would end it")
            if !seenAfterTheLoadBegins { rig.film.nextTitle() }
            rig.film.loadDecoded()          // the decoded reload lands
            try await waitFor { rig.orders.count == 2 }
            #expect(rig.orders == [.decode(.notHDMI), .passThroughAgain])
            #expect(rig.film.isReturning)
            #expect(!rig.film.playAsked())
        }
    }

    @Test("A return the host cannot wait out (the display or the route still away) goes to decoded sound and says why, and a play then plays")
    func aReturnThatCannotSettleDecodes() async throws {
        let rig = try await Self.playing()
        rig.film.outputLeft()
        rig.film.outputReturned(road: "the interruption's end")
        #expect(rig.orders == [.passThroughAgain])
        rig.film.returnFailed(.displayNotBack)
        #expect(rig.orders == [.passThroughAgain, .decode(.displayNotBack)])
        #expect(!rig.film.isReturning)
        #expect(rig.film.playAsked())
    }

    @Test("A fresh start that did not set the display up again opens no stream: the title goes to decoded sound and says why")
    func aFailedFreshStartOpensNothing() async throws {
        let rig = Rig()
        rig.beforeFromRest = { .displayNotBack }
        rig.film.load(Self.track(), asked: Self.asked)
        try await waitFor { !rig.orders.isEmpty }
        #expect(rig.orders == [.decode(.displayNotBack)])
        #expect(!rig.sound.words.contains("open"), "\(rig.sound.words)")

        let native = Rig()                  // the native load runs its fresh start ahead and says how it went
        native.film.load(Self.track(), asked: Self.asked, freshStartRefused: .displayNotBack)
        #expect(native.orders == [.decode(.displayNotBack)])
        #expect(!native.sound.words.contains("open"), "\(native.sound.words)")
    }

    @Test("A late verdict for a title the player has moved past is let go")
    func lateVerdictLetGo() async throws {
        let rig = Rig()
        rig.film.load(Self.track(), asked: Self.asked)
        try await waitFor { rig.sound.opensWaiting == 1 }
        rig.film.nextTitle()
        rig.sound.answer(.decodes(.notHDMI))
        try await Task.yield()
        try await Task.yield()
        #expect(rig.orders.isEmpty)
        #expect(rig.film.pictureClock == nil)
    }
}
