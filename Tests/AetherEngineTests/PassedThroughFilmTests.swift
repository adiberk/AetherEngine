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
        private var answers: [CheckedContinuation<StreamVerdict, Never>] = []
        private var _heard: (@Sendable (ReceiverSoundHeard) -> Void)?

        var words: [String] { lock.withLock { _words } }
        var opensWaiting: Int { lock.withLock { answers.count } }
        private func say(_ word: String) { lock.withLock { _words.append(word) } }

        func open(_ track: PassthroughTrack, source: any TrackSource, asked: AudioPassthrough,
                  heard: @escaping @Sendable (ReceiverSoundHeard) -> Void) async -> StreamVerdict {
            say("open")
            return await withCheckedContinuation { answer in
                lock.withLock {
                    _heard = heard
                    answers.append(answer)
                }
            }
        }
        /// The oldest open waiting gets `verdict`.
        func answer(_ verdict: StreamVerdict) {
            lock.withLock { answers.removeFirst() }.resume(returning: verdict)
        }
        /// The sound says `heard` to the last open's listener.
        func tell(_ heard: ReceiverSoundHeard) { lock.withLock { _heard }?(heard) }

        func run(film: CMTime, atHostTime hostTime: CMTime) {
            say("run \(CMTimeGetSeconds(film))@\(CMTimeGetSeconds(hostTime))")
        }
        func hold() { say("hold") }
        func mute(_ on: Bool) { say("mute \(on)") }
        func setLipSync(_ offset: CMTime) { say("lip \(CMTimeGetSeconds(offset))") }
        var losesNothingFrom: CMTime? { nil }
        var pictureClock: CMClock? { CMClockGetHostTimeClock() }
        func film(atHostTime hostTime: CMTime) -> CMTime? { nil }
        var counted: ReceiverStream.Counters? { nil }
        func outputChanged() { say("outputChanged") }
        func close() async { say("close") }
    }

    /// The film, its fake sound, the picture as the test sets it, the work left for later, the orders.
    @MainActor final class Rig {
        let sound = FakeSound()
        var reading: PictureReading?
        var onHDMI = true
        var later: [() -> Void] = []
        var orders: [PassedThroughFilm.Order] = []
        lazy var film = PassedThroughFilm(
            sound: sound,
            soundLeavesByHDMI: { [unowned self] in onHDMI },
            picture: { [unowned self] in reading },
            after: { [unowned self] _, work in later.append(work) },
            order: { [unowned self] in orders.append($0) })

        func runLater() {
            let work = later
            later = []
            work.forEach { $0() }
        }
    }

    static let asked = AudioPassthrough(formats: [.dolbyDigitalPlus])
    static let silence = SilentFrames.silence(for: .dolbyDigitalPlus, sampleRate: 48_000, channels: 2)!
    static let sends = StreamVerdict.sends(.dolbyDigitalPlus, silence)
    static func track() -> PassedThroughTrack {
        PassedThroughTrack(track: PassthroughTrack(codecID: AV_CODEC_ID_EAC3, sampleRate: 48_000, profile: 0, channels: 2),
                           format: .dolbyDigitalPlus, packets: TrackPacketStore())
    }
    static func at(_ film: Double, host: Double, rate: Double = 1) -> PictureReading {
        PictureReading(film: CMTime(seconds: film, preferredTimescale: 1000), hostTime: CMTime(seconds: host, preferredTimescale: 1000),
                       rate: rate, rateAgainstSound: 1)
    }

    /// A rig whose title is loaded and open, its opening over.
    static func playing() async throws -> Rig {
        let rig = Rig()
        rig.film.load(track(), asked: asked)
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
        rig.film.pictureMoved(Self.at(0, host: 100))
        rig.film.pictureMoved(Self.at(12, host: 112, rate: 0))
        rig.film.pictureMoved(Self.at(30, host: 140))
        #expect(rig.sound.words == ["open", "run 0.0@100.0", "hold", "run 30.0@140.0"])
    }

    @Test("A pause, a seek's start, a stall and the end hold; a seek while playing runs as the picture lands")
    func everyStopHolds() async throws {
        let rig = try await Self.playing()
        rig.film.pictureMoved(Self.at(0, host: 100))
        rig.film.held()
        rig.film.pictureMoved(Self.at(50, host: 103))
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
        rig.film.pictureMoved(Self.at(0, host: 100))
        rig.film.nextTitle()
        #expect(rig.film.playAsked())
        rig.film.load(Self.track(), asked: Self.asked)
        try await waitFor { rig.sound.opensWaiting == 1 }
        #expect(!rig.film.playAsked())
        #expect(rig.sound.words == ["open", "run 0.0@100.0", "hold", "open"])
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
        await rig.film.close()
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
    }

    @Test("Dry is a stall: hold, then run at the picture's place if it still moves")
    func dryHoldsThenRuns() async throws {
        let rig = try await Self.playing()
        rig.film.pictureMoved(Self.at(0, host: 100))
        rig.sound.tell(.dry)
        try await waitFor { rig.later.count == 1 }
        rig.reading = Self.at(5, host: 105)
        rig.runLater()
        #expect(rig.sound.words == ["open", "run 0.0@100.0", "hold", "run 5.0@105.0"])

        rig.sound.tell(.dry)
        try await waitFor { rig.later.count == 1 }
        rig.reading = Self.at(6, host: 107, rate: 0)
        rig.runLater()
        #expect(rig.sound.words.suffix(2) == ["hold", "hold"])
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

    @Test("The output left (the app off the front, an interruption) ends the stream; back, it opens again from rest and a play waits")
    func outputLeftAndBack() async throws {
        let rig = try await Self.playing()
        rig.film.pictureMoved(Self.at(10, host: 100))
        rig.film.outputLeft()
        try await waitFor { rig.sound.words.last == "close" }
        rig.film.outputChanged()
        rig.film.pictureMoved(Self.at(11, host: 101))
        #expect(!rig.film.playAsked())
        #expect(rig.sound.words == ["open", "run 10.0@100.0", "close"])

        rig.film.outputBack()
        try await waitFor { rig.sound.opensWaiting == 1 }
        rig.sound.answer(Self.sends)
        rig.sound.tell(.openingOver)
        try await waitFor { rig.orders == [.play] }
        #expect(rig.sound.words == ["open", "run 10.0@100.0", "close", "open"])
    }

    @Test("Back from away with the sound off HDMI, the title goes to decoded sound")
    func backOffHDMIDecodes() async throws {
        let rig = try await Self.playing()
        rig.film.outputLeft()
        rig.onHDMI = false
        rig.film.outputBack()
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
