import XCTest
import CoreMedia
import AetherLibavcodec
@testable import AetherEngine

/// A passed-through title's sound (`ReceiverSound`) as both hosts will talk to it, on a fake session,
/// recorders in place of the renderer and feeds that look when the test says: every stream from rest
/// behind the receiver's reset (a fake, written in the session's log beside the carrier's asks), the
/// stream kept open inside one player, its words taken one at a time so two streams never play at once,
/// the stream always stopped before the carrier is given back and given back at every close, and every
/// cause that moves a playing title to decoded sound told.
final class ReceiverSoundTests: XCTestCase {
    /// What the sound made, told and scheduled, kept from its queues.
    private final class Kept: @unchecked Sendable {
        private let lock = NSLock()
        private var made: [(output: RecordingOutput, ticks: ManualTicks)] = []
        private var told: [ReceiverSoundHeard] = []
        private var overlapped = false

        /// A new output; noted if one made before it still plays.
        func make(_ log: StepLog, _ carrier: Carrier) -> RecordingOutput {
            let output = RecordingOutput(log: log, shape: carrier)
            lock.withLock {
                if made.contains(where: { !$0.output.stopped }) { overlapped = true }
                made.append((output, ManualTicks()))
            }
            return output
        }
        func ticksForNewest() -> ManualTicks { lock.withLock { made.last?.ticks ?? ManualTicks() } }
        var outputs: [RecordingOutput] { lock.withLock { made.map(\.output) } }
        /// One look of every feed still looking.
        func tick() { lock.withLock { made.map(\.ticks) }.forEach { $0.tick() } }
        var twoAtOnce: Bool { lock.withLock { overlapped } }
        func hear(_ event: ReceiverSoundHeard) { lock.withLock { told.append(event) } }
        var heard: [ReceiverSoundHeard] { lock.withLock { told } }

        /// One verdict, kept from the line's turn.
        final class Answer: @unchecked Sendable {
            private let lock = NSLock()
            private var kept: StreamVerdict?
            func set(_ verdict: StreamVerdict) { lock.withLock { kept = verdict } }
            var value: StreamVerdict? { lock.withLock { kept } }
        }
    }

    /// The receiver's reset as a fake: counts its runs, writes "reset" in the session's log, and waits
    /// while its gate is shut.
    private final class FakeReset: ReceiverResetting, @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        private var shut = false
        let log: StepLog

        init(_ log: StepLog) { self.log = log }
        var runs: Int { lock.withLock { count } }
        func shutGate() { lock.withLock { shut = true } }
        func openGate() { lock.withLock { shut = false } }

        func run(for carrier: Carrier) async {
            lock.withLock { count += 1 }
            log.add(carrier == .twoChannel ? "reset" : "reset \(carrier.channels)")
            while lock.withLock({ shut }) { try? await Task.sleep(nanoseconds: 1_000_000) }
        }
    }

    private let kept = Kept()
    private let session = FakeCarrierSession()
    private lazy var carrier = CarrierHold(session: session)
    private lazy var reset = FakeReset(session.log)
    private let asked = AudioPassthrough(formats: Set(PassthroughFormat.allCases))
    private static let dolbyPlus = PassthroughTrack(codecID: AV_CODEC_ID_EAC3, sampleRate: 48_000, profile: 0, channels: 6)
    private static let dts = PassthroughTrack(codecID: AV_CODEC_ID_DTS, sampleRate: 48_000, profile: AV_PROFILE_DTS, channels: 6)
    private static let dtsHD = PassthroughTrack(codecID: AV_CODEC_ID_DTS, sampleRate: 48_000, profile: AV_PROFILE_DTS_HD_MA, channels: 6)
    private static let trueHD96 = PassthroughTrack(codecID: AV_CODEC_ID_TRUEHD, sampleRate: 96_000, profile: 0, channels: 6)
    private static let trueHD = PassthroughTrack(codecID: AV_CODEC_ID_TRUEHD, sampleRate: 48_000, profile: 0, channels: 6)
    /// The session's ask that gives the carrier back: the rate, channels and multichannel from before.
    private static let givenBack = "put back true 48000 6"

    /// Each output it makes is written "output" in the session's log ("output 8" for eight channels), and
    /// "output stopped" as it stops.
    private func sound() -> ReceiverSound {
        let (kept, log) = (kept, session.log)
        return ReceiverSound(carrier: carrier, reset: reset,
                             makeOutput: { shape in
                                 log.add(shape == .twoChannel ? "output" : "output \(shape.channels)")
                                 return kept.make(log, shape)
                             },
                             makeTicks: { kept.ticksForNewest() })
    }

    private func open(_ sound: ReceiverSound, _ track: PassthroughTrack, source: any TrackSource = ClipSource()) async -> StreamVerdict {
        let kept = kept
        return await sound.open(track, source: source, asked: asked) { kept.hear($0) }
    }

    /// Moves `output`'s clock to the end of what was handed, and lets every feed look, until it stops:
    /// what lets a close on a whole burst finish.
    private func playOut(_ output: RecordingOutput) {
        let kept = kept
        eventually("stopped") {
            output.play(to: output.end)
            kept.tick()
            return output.stopped
        }
    }

    /// Closes the newest stream, its output played out.
    private func close(_ sound: ReceiverSound) async {
        guard let output = kept.outputs.last else { return }
        let closing = Task { await sound.close().value }
        playOut(output)
        await closing.value
    }

    /// Waits for what `done` says, the sound's own turns doing the work; fails at the deadline.
    private func eventually(_ what: String, within seconds: TimeInterval = 5, _ done: () -> Bool) {
        let deadline = Date().addingTimeInterval(seconds)
        while !done() {
            guard Date() < deadline else { return XCTFail("never: \(what)") }
            Thread.sleep(forTimeInterval: 0.005)
        }
    }

    private static func seconds(_ time: CMTime?) -> Double? {
        time.map { Double(Carrier.frames($0)) / Double(Carrier.rate) }
    }

    /// The steps the session's log holds from `step` on.
    private func steps(from step: String) -> [String] {
        let all = session.log.steps
        guard let at = all.firstIndex(of: step) else { return [] }
        return Array(all[at...])
    }

    // MARK: - The opening

    /// Every open from rest runs the reset before the carrier is asked and before any output is made,
    /// and opens with the silence from cold; a close ends the stream and gives the carrier back at once,
    /// so the next title's open runs the reset again.
    func testEveryOpenFromRestRunsTheResetAndACloseGivesTheCarrierBack() async {
        let sound = sound()
        let verdict = await open(sound, Self.dolbyPlus)
        XCTAssertEqual(verdict, .sends(.dolbyDigitalPlus, SilentFrames.silence(for: .dolbyDigitalPlus, sampleRate: 48_000, channels: 6, on: .twoChannel)!))
        XCTAssertEqual(session.log.steps, ["reset", "carrier 192000 2 true", "output"], "the reset, then the carrier, then the stream")
        XCTAssertEqual(Self.seconds(sound.losesNothingFrom), OpeningSilence.fromCold)
        await close(sound)
        XCTAssertFalse(carrier.isHeld, "given back at the close")
        XCTAssertEqual(Array(session.log.steps.suffix(2)), ["output stopped", Self.givenBack])
        _ = await open(sound, Self.dts)
        XCTAssertEqual(Array(session.log.steps.suffix(3)), ["reset", "carrier 192000 2 true", "output"], "the next player's open, behind the reset again")
        XCTAssertEqual(Self.seconds(sound.losesNothingFrom), OpeningSilence.fromCold)
        XCTAssertEqual(reset.runs, 2)
        await close(sound)
        XCTAssertEqual(kept.outputs.count, 2)
    }

    /// A track that decodes anyway, by itself or because the sound doesn't leave by HDMI, never runs
    /// the reset nor writes the session.
    func testATrackThatDecodesNeverRunsTheReset() async {
        let sound = sound()
        let byItself = await open(sound, Self.trueHD96)
        XCTAssertEqual(byItself, .decodes(.notThisStream(.trueHD)))
        session.leavesByHDMI = false
        let offHDMI = await open(sound, Self.dolbyPlus)
        XCTAssertEqual(offHDMI, .decodes(.notHDMI))
        XCTAssertEqual(reset.runs, 0)
        XCTAssertEqual(session.log.steps, [], "the session untouched")
        XCTAssertEqual(kept.outputs.count, 0)
    }

    /// The carrier refusing a cold opening (everything wrapped in Dolby MAT): the title decodes, and the
    /// carrier the reset and the ask wrote is given back.
    func testARefusedCarrierAtAnOpeningIsGivenBack() async {
        let sound = sound()
        session.wrapsInMAT = true
        let verdict = await open(sound, Self.dolbyPlus)
        XCTAssertEqual(verdict, .decodes(.outputWrapsInDolbyMAT))
        XCTAssertFalse(carrier.isHeld)
        XCTAssertEqual(kept.outputs.count, 0)
    }

    /// Next episode: the stream stays open in silence between the titles; another format changes its
    /// silence on the same stream, the opening counted from the change. Neither runs the reset.
    func testTheStreamStaysOpenFromOneTitleToTheNext() async {
        let sound = sound()
        _ = await open(sound, Self.dolbyPlus)
        let first = Self.seconds(sound.losesNothingFrom)
        sound.hold()
        _ = await open(sound, Self.dolbyPlus, source: ClipSource())
        XCTAssertEqual(kept.outputs.count, 1, "the same stream")
        XCTAssertEqual(Self.seconds(sound.losesNothingFrom), first, "no new opening in the same silence")
        _ = await open(sound, Self.dts)
        XCTAssertEqual(kept.outputs.count, 1)
        XCTAssertGreaterThanOrEqual(Self.seconds(sound.losesNothingFrom) ?? 0, OpeningSilence.afterAnotherFormat, "another format's opening")
        XCTAssertEqual(reset.runs, 1, "a stream that goes on never runs the reset")
        XCTAssertTrue(carrier.isHeld)
        await close(sound)
    }

    /// A TrueHD title that played to its end: its stream has ended and never goes on, whoever asks next (the
    /// next title, another sound track, the title again from a seek back): it is closed, the carrier given
    /// back, and the open gets an output of its own behind the reset, its opening told.
    func testAnOpenAfterANaturalEndIsFromRest() async {
        let sound = sound()
        _ = await open(sound, Self.trueHD)
        XCTAssertFalse(sound.hasEnded)
        XCTAssertFalse(sound.opensFromRest(on: .eightChannel), "its own stream goes on")
        sound.titleEnded()
        XCTAssertTrue(sound.hasEnded)
        XCTAssertTrue(sound.opensFromRest(on: .eightChannel), "so the load gets its fresh start")
        let (kept, asked) = (kept, asked)
        let next = Task { await sound.open(Self.trueHD, source: ClipSource(), asked: asked) { kept.hear($0) } }
        playOut(kept.outputs[0])
        _ = await next.value
        XCTAssertEqual(kept.outputs.count, 2)
        XCTAssertEqual(reset.runs, 2)
        let after = steps(from: "output stopped")
        XCTAssertEqual(Array(after.prefix(2)), ["output stopped", Self.givenBack])
        XCTAssertEqual(after.filter { $0.hasPrefix("reset") || $0.hasPrefix("output ") }, ["output stopped", "reset 8", "output 8"])
        XCTAssertFalse(kept.twoAtOnce)
        XCTAssertFalse(sound.hasEnded)
        XCTAssertEqual(kept.heard, [], "closed for the open, not failed under it")
        await close(sound)
    }

    /// An open said now opens from rest unless the player's own stream is open with no close said since
    /// its open: another player's stream, or a close said and not yet run, opens from rest; off HDMI no
    /// reset runs, so nothing opens from rest.
    func testAnOpenOpensFromRestUnlessItsOwnStreamGoesOn() async {
        let (kept, log) = (kept, session.log)
        let line = ReceiverLine(carrier: carrier, reset: reset,
                                makeOutput: { log.add("output"); return kept.make(log, $0) },
                                makeTicks: { kept.ticksForNewest() })
        let first = ReceiverSound(line: line), second = ReceiverSound(line: line)
        XCTAssertTrue(first.opensFromRest(on: .twoChannel), "nothing open")
        _ = await open(first, Self.dolbyPlus)
        XCTAssertFalse(first.opensFromRest(on: .twoChannel), "its own stream goes on")
        XCTAssertTrue(first.opensFromRest(on: .eightChannel), "a track of another shape ends the stream and opens from rest")
        XCTAssertTrue(second.opensFromRest(on: .twoChannel), "another player's stream ends first")
        first.hold()
        _ = await open(first, Self.dolbyPlus, source: ClipSource())
        XCTAssertFalse(first.opensFromRest(on: .twoChannel), "the stream went on into the next title")
        guard let output = kept.outputs.last else { return XCTFail("no output") }
        let closing = first.close()
        XCTAssertTrue(first.opensFromRest(on: .twoChannel), "a close said since its open, its turn not yet run")
        playOut(output)
        await closing.value
        session.leavesByHDMI = false
        XCTAssertFalse(first.opensFromRest(on: .twoChannel), "off HDMI no reset runs")
    }

    /// DTS's core and DTS-HD are two formats on the stream: from a track of one to a track of the other
    /// the stream changes silence with another format's opening, never going on in the same silence.
    func testFromDTSToDTSHDIsAnotherFormatsOpening() {
        guard case .sends(_, let core) = asked.trackVerdict(for: Self.dts),
              case .sends(_, let hd) = asked.trackVerdict(for: Self.dtsHD) else { return XCTFail("not sent") }
        XCTAssertNotEqual(core, hd, "the same silence: the next track goes on with no opening")
        XCTAssertEqual(ReceiverLine.opening(after: core, before: hd), OpeningSilence.afterAnotherFormat)
    }

    /// TrueHD rides eight channels and every other format two: a TrueHD title after a Dolby Digital Plus
    /// one on the same player ends the stream on a whole burst, gives its carrier back, and opens from
    /// rest behind the eight-channel reset, on an output made for eight channels, the carrier asked in
    /// its own order, in the default mode; back to Dolby Digital Plus the same way, the mode from before
    /// put back once the output unit has stopped. Never one stream changing its shape.
    func testATrackOfAnotherShapeEndsTheStreamAndOpensFromRestOnItsOwn() async {
        let sound = sound()
        let (asked, kept) = (asked, kept)
        _ = await open(sound, Self.dolbyPlus)
        sound.hold()
        let toTrueHD = Task { await sound.open(Self.trueHD, source: ClipSource(), asked: asked) { kept.hear($0) } }
        playOut(kept.outputs[0])
        let verdict = await toTrueHD.value
        XCTAssertEqual(verdict, .sends(.trueHD, SilentFrames.silence(for: .trueHD, sampleRate: 48_000, channels: 6, on: .eightChannel)!))
        XCTAssertEqual(steps(from: "output stopped"), ["output stopped", Self.givenBack, "mode AVAudioSessionModeDefault",
                                                       "active multichannel true", "reset 8",
                                                       "active multichannel true", "channels 8", "channels 0", "carrier 192000 - true",
                                                       "output 8"])
        XCTAssertEqual(kept.outputs.count, 2)
        XCTAssertEqual(kept.outputs[1].shape, .eightChannel)
        sound.hold()
        let back = Task { await sound.open(Self.dolbyPlus, source: ClipSource(), asked: asked) { kept.hear($0) } }
        playOut(kept.outputs[1])
        _ = await back.value
        XCTAssertEqual(Array(session.log.steps.suffix(6)), ["output stopped", Self.givenBack, "mode AVAudioSessionModeMoviePlayback",
                                                            "reset", "carrier 192000 2 true", "output"],
                       "the default mode put back once the output unit has stopped, before the two-channel reset")
        XCTAssertEqual(reset.runs, 3)
        await close(sound)
    }

    /// DTS-HD on eight channels, where the host asks it: a DTS-HD title after a Dolby Digital Plus one ends
    /// the stream and opens from rest behind the eight-channel reset, in the default mode, on an output
    /// made for eight; back to Dolby Digital Plus the same way, the mode put back. The eight-channel
    /// shape's every rule holds for it as for TrueHD.
    func testDTSHDOnEightChannelsAndDolbyDigitalPlusEachOpenFromRest() async {
        let sound = sound()
        let kept = kept
        let eight = AudioPassthrough(formats: Set(PassthroughFormat.allCases), onEightChannels: [.dtsHD])
        _ = await sound.open(Self.dolbyPlus, source: ClipSource(), asked: eight) { kept.hear($0) }
        sound.hold()
        let toDTSHD = Task { await sound.open(Self.dtsHD, source: ClipSource(), asked: eight) { kept.hear($0) } }
        playOut(kept.outputs[0])
        let verdict = await toDTSHD.value
        XCTAssertEqual(verdict, .sends(.dtsHD, SilentFrames.silence(for: .dtsHD, sampleRate: 48_000, channels: 6, on: .eightChannel)!))
        XCTAssertEqual(steps(from: "output stopped"), ["output stopped", Self.givenBack, "mode AVAudioSessionModeDefault",
                                                       "active multichannel true", "reset 8",
                                                       "active multichannel true", "channels 8", "channels 0", "carrier 192000 - true",
                                                       "output 8"])
        guard kept.outputs.count == 2 else { return XCTFail("no output of its own: \(kept.outputs.count)") }
        XCTAssertEqual(kept.outputs[1].shape, .eightChannel)
        sound.hold()
        let back = Task { await sound.open(Self.dolbyPlus, source: ClipSource(), asked: eight) { kept.hear($0) } }
        playOut(kept.outputs[1])
        _ = await back.value
        XCTAssertEqual(Array(session.log.steps.suffix(6)), ["output stopped", Self.givenBack, "mode AVAudioSessionModeMoviePlayback",
                                                            "reset", "carrier 192000 2 true", "output"])
        await close(sound)
    }

    /// DTS-HD asked on eight channels where the route offers fewer decodes, and says why: the host chose
    /// eight, and two in its place would be a guess. Asked on two, the same track is sent.
    func testDTSHDOnEightChannelsTheRouteCannotTakeDecodes() async {
        session.maximumOutputNumberOfChannels = 6
        let kept = kept
        let eight = AudioPassthrough(formats: Set(PassthroughFormat.allCases), onEightChannels: [.dtsHD])
        let refused = await sound().open(Self.dtsHD, source: ClipSource(), asked: eight) { kept.hear($0) }
        XCTAssertEqual(refused, .decodes(.notEnoughChannels(available: 6)))
        XCTAssertTrue(kept.outputs.isEmpty)
        let sent = await open(sound(), Self.dtsHD)
        XCTAssertEqual(sent, .sends(.dtsHD, SilentFrames.silence(for: .dtsHD, sampleRate: 48_000, channels: 6, on: .twoChannel)!))
    }

    // MARK: - One word at a time

    /// The player goes while the reset runs: no stream opens behind it and the carrier is never asked;
    /// the next open from rest runs the reset again.
    func testACloseWhileTheResetRunsOpensNoStream() async {
        let sound = sound()
        let (asked, kept) = (asked, kept)
        reset.shutGate()
        let opening = Task { await sound.open(Self.dolbyPlus, source: ClipSource(), asked: asked) { kept.hear($0) } }
        eventually("the reset running") { reset.runs == 1 }
        // The gate opens as the close is said, so the reset ends with the close already said.
        let gate = reset
        let closing = Task {
            gate.openGate()
            await sound.close().value
        }
        _ = await (opening.value, closing.value)
        XCTAssertEqual(kept.outputs.count, 0, "no stream")
        XCTAssertNil(sound.losesNothingFrom)
        XCTAssertEqual(session.asks, 0, "the carrier never asked")
        _ = await open(sound, Self.dolbyPlus)
        XCTAssertEqual(reset.runs, 2)
        XCTAssertEqual(kept.outputs.count, 1)
        await close(sound)
    }

    /// A second open said while the reset runs (a rebuild and a load) waits its turn and goes on in the
    /// stream the first opens: one reset, one stream.
    func testASecondOpenDuringTheResetMakesOneStreamBehindOneReset() async {
        let sound = sound()
        let asked = asked
        reset.shutGate()
        let first = Task { await sound.open(Self.dolbyPlus, source: ClipSource(), asked: asked) { _ in } }
        eventually("the reset running") { reset.runs == 1 }
        let second = Task { await sound.open(Self.dolbyPlus, source: ClipSource(), asked: asked) { _ in } }
        reset.openGate()
        _ = await (first.value, second.value)
        XCTAssertEqual(reset.runs, 1, "one reset")
        XCTAssertEqual(kept.outputs.count, 1, "one stream")
        await close(sound)
    }

    /// A close and an open said together, round after round, in whichever order they land: never a
    /// second output made while the first still plays (a close drains up to `closeWithin`, and an open
    /// that found no stream meanwhile once made a second renderer beside it).
    func testACloseAndAnOpenTogetherNeverPlayTwoStreamsAtOnce() async {
        let sound = sound()
        let (asked, kept) = (asked, kept)
        _ = await open(sound, Self.dolbyPlus)
        for round in 0 ..< 50 {
            guard let playing = kept.outputs.last else { return XCTFail("round \(round): no stream") }
            let closing = Task { await sound.close().value }
            let opening = Task { await sound.open(Self.dolbyPlus, source: ClipSource(), asked: asked) { _ in } }
            playOut(playing)
            _ = await (closing.value, opening.value)
            guard !kept.twoAtOnce else { return XCTFail("round \(round): two streams at once") }
            if sound.losesNothingFrom == nil { _ = await open(sound, Self.dolbyPlus) }
        }
        await close(sound)
    }

    /// Two players on the process's one line: one player's close and the next player's open, said
    /// together in either order, end the first player's stream and give the carrier back, then open the
    /// second's from rest behind the reset; never two streams at once, and the close never cancels the
    /// other player's open.
    func testOnePlayersCloseAndTheNextPlayersOpenInEitherOrder() async {
        for closeFirst in [true, false] {
            let made = Kept()
            let log = StepLog()
            let reset = FakeReset(log)
            let line = ReceiverLine(carrier: CarrierHold(session: FakeCarrierSession()), reset: reset,
                                    makeOutput: { made.make(log, $0) }, makeTicks: { made.ticksForNewest() })
            let (first, second) = (ReceiverSound(line: line), ReceiverSound(line: line))
            let asked = asked
            _ = await first.open(Self.dolbyPlus, source: ClipSource(), asked: asked) { _ in }
            // Each word hands its turn over at its call: the order said is the order run.
            let answered = Kept.Answer()
            let closing: Task<Void, Never>
            if closeFirst {
                closing = first.close()
                second.open(Self.dolbyPlus, source: ClipSource(), asked: asked, heard: { _ in }) { answered.set($0) }
            } else {
                second.open(Self.dolbyPlus, source: ClipSource(), asked: asked, heard: { _ in }) { answered.set($0) }
                closing = first.close()
            }
            let firstOutput = made.outputs[0]
            eventually("the first stream played out") {
                firstOutput.play(to: firstOutput.end)
                made.tick()
                return firstOutput.stopped
            }
            await closing.value
            eventually("the second open answered") { answered.value != nil }
            XCTAssertEqual(answered.value, .sends(.dolbyDigitalPlus, SilentFrames.silence(for: .dolbyDigitalPlus, sampleRate: 48_000, channels: 6, on: .twoChannel)!),
                           "close first: \(closeFirst)")
            XCTAssertEqual(reset.runs, 2, "close first: \(closeFirst): the second player's stream opens from rest")
            XCTAssertEqual(made.outputs.count, 2, "close first: \(closeFirst)")
            guard made.outputs.count == 2 else { continue }
            XCTAssertFalse(made.outputs[1].stopped, "close first: \(closeFirst): the second player's stream closed by the first's close")
            XCTAssertFalse(made.twoAtOnce, "close first: \(closeFirst)")
            XCTAssertNotNil(second.counted, "the open stream is the second player's")
            XCTAssertNil(first.counted, "the first player's words reach no stream")
            let closingSecond = Task { await second.close().value }
            let secondOutput = made.outputs[1]
            eventually("the second stream played out") {
                secondOutput.play(to: secondOutput.end)
                made.tick()
                return secondOutput.stopped
            }
            await closingSecond.value
        }
    }

    /// A film's load and the word that ends its stream, said back to back on the main actor, in every
    /// order a test can force: the turns run in the order said, so no stream is left open behind the
    /// player and the carrier is not held (the open once hopped through a task and reached the line after
    /// the close, and opened a stream nobody would ever close).
    @MainActor
    func testALoadAndItsCloseSaidBackToBackLeaveNothingOpen() async {
        enum Ending: CaseIterable { case close, outputLeft, decodedTitle, closeWhileTheResetRuns }
        for ending in Ending.allCases {
            let made = Kept()
            let log = StepLog()
            let reset = FakeReset(log)
            let carrier = CarrierHold(session: FakeCarrierSession())
            let line = ReceiverLine(carrier: carrier, reset: reset,
                                    makeOutput: { made.make(log, $0) }, makeTicks: { made.ticksForNewest() })
            let film = PassedThroughFilm(sound: ReceiverSound(line: line), soundLeavesByHDMI: { true },
                                         picture: { nil }, order: { _ in })
            let track = PassedThroughTrack(track: Self.dolbyPlus, format: .dolbyDigitalPlus, packets: ClipSource())
            if ending == .closeWhileTheResetRuns { reset.shutGate() }
            film.load(track, asked: asked)
            switch ending {
            case .close: film.close()
            case .outputLeft: film.outputLeft()
            case .decodedTitle: film.loadDecoded()
            case .closeWhileTheResetRuns:
                eventually("the reset running") { reset.runs == 1 }
                film.close()
                reset.openGate()
            }
            // A later caller's close is a turn behind every word said so far.
            await ReceiverSound(line: line).close().value
            for output in made.outputs {
                eventually("\(ending): played out") {
                    output.play(to: output.end)
                    made.tick()
                    return output.stopped
                }
            }
            XCTAssertTrue(made.outputs.allSatisfy(\.stopped), "\(ending): a stream left open behind the player")
            XCTAssertFalse(carrier.isHeld, "\(ending): the carrier left held")
        }
    }

    /// Another player's open ends the first player's stream: the first player is told, as a failed
    /// stream, so its title goes to decoded sound at its place rather than playing on silent.
    func testAnotherPlayersOpenMovesTheFirstPlayersTitleToDecodedSound() async {
        let made = Kept()
        let told = Kept()
        let log = StepLog()
        let line = ReceiverLine(carrier: CarrierHold(session: FakeCarrierSession()), reset: FakeReset(log),
                                makeOutput: { made.make(log, $0) }, makeTicks: { made.ticksForNewest() })
        let (first, second) = (ReceiverSound(line: line), ReceiverSound(line: line))
        let asked = asked
        _ = await first.open(Self.dolbyPlus, source: ClipSource(), asked: asked) { told.hear($0) }
        let opening = Task { await second.open(Self.dolbyPlus, source: ClipSource(), asked: asked) { _ in } }
        let firstOutput = made.outputs[0]
        eventually("the first stream played out") {
            firstOutput.play(to: firstOutput.end)
            made.tick()
            return firstOutput.stopped
        }
        _ = await opening.value
        eventually("the first player told") { !told.heard.isEmpty }
        XCTAssertEqual(told.heard, [.decodes(.streamFailed("another player opened its own stream"))])
        XCTAssertNil(first.counted)
        XCTAssertNotNil(second.counted)
        let closing = second.close()
        let secondOutput = made.outputs[1]
        eventually("the second stream played out") {
            secondOutput.play(to: secondOutput.end)
            made.tick()
            return secondOutput.stopped
        }
        await closing.value
    }

    /// The reset's waits as a test holds them: each is written "wait N" in the log and lasts until the
    /// test lets it end or the task waiting is cancelled; no real time passes.
    private final class HeldWaits: @unchecked Sendable {
        private let lock = NSLock()
        private let log: StepLog
        private var waiting: [Int: CheckedContinuation<Void, Never>] = [:]
        private var cancelled: Set<Int> = []
        private var count = 0
        init(_ log: StepLog) { self.log = log }

        var inFlight: Int { lock.withLock { waiting.count } }

        func wait(_ seconds: TimeInterval) async {
            log.add("wait \(seconds)")
            let id = lock.withLock { () -> Int in
                count += 1
                return count
            }
            await withTaskCancellationHandler {
                await withCheckedContinuation { (ended: CheckedContinuation<Void, Never>) in
                    let now = lock.withLock { () -> Bool in
                        if cancelled.contains(id) { return true }
                        waiting[id] = ended
                        return false
                    }
                    if now { ended.resume() }
                }
            } onCancel: {
                lock.withLock { () -> CheckedContinuation<Void, Never>? in
                    cancelled.insert(id)
                    return waiting.removeValue(forKey: id)
                }?.resume()
            }
        }

        /// Ends every wait in flight.
        func endAll() {
            let all = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                defer { waiting = [:] }
                return Array(waiting.values)
            }
            all.forEach { $0.resume() }
        }
    }

    /// The silent Atmos clip, written in the log as it starts and stops.
    private final class LoggedClip: SilentAtmosPlaying {
        let log: StepLog
        init(_ log: StepLog) { self.log = log }
        func start() { log.add("atmos start") }
        func stop() { log.add("atmos stop") }
    }

    /// Polls `done` without holding the main actor, up to five seconds.
    @MainActor
    private func soon(_ done: () -> Bool) async -> Bool {
        for _ in 0 ..< 1000 {
            if done() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return done()
    }

    /// A person backs out of a film during its opening: the close cuts the receiver's reset short, in
    /// order (its wait wakes, the clip stops, the rate is never asked), no stream opens, the carrier is
    /// given back, and the player's awaited end returns without the reset's remaining seconds.
    @MainActor
    func testAClosedPlayerCutsItsResetShortAndItsEndReturns() async throws {
        let session = FakeCarrierSession()
        let log = session.log
        let carrier = CarrierHold(session: session)
        let waits = HeldWaits(log)
        let made = Kept()
        let line = ReceiverLine(carrier: carrier, reset: ReceiverReset(carrier: carrier, clip: LoggedClip(log), wait: waits.wait),
                                makeOutput: { made.make(log, $0) }, makeTicks: { made.ticksForNewest() })
        let film = PassedThroughFilm(sound: ReceiverSound(line: line), soundLeavesByHDMI: { true }, picture: { nil }, order: { _ in })
        let engine = try AetherEngine()
        engine.passedThroughFilm = film
        film.load(PassedThroughTrack(track: Self.dolbyPlus, format: .dolbyDigitalPlus, packets: ClipSource()), asked: asked)
        let resetting = await soon { waits.inFlight == 1 }
        XCTAssertTrue(resetting, "the reset's Atmos wait never began")

        final class Ended: @unchecked Sendable { var yes = false }
        let ended = Ended()
        let ending = Task { @MainActor in
            await engine.end()
            ended.yes = true
        }
        let returned = await soon { ended.yes }
        // Not returned: every wait is let go until it does, so a failure ends instead of hanging.
        while !ended.yes {
            waits.endAll()
            try await Task.sleep(for: .milliseconds(5))
        }
        await ending.value
        XCTAssertTrue(returned, "end() waited out the reset")
        let steps = log.steps
        XCTAssertEqual(steps.filter { $0 == "atmos stop" }.count, 1, "the clip left playing: \(steps)")
        XCTAssertFalse(steps.contains("carrier 192000 - false"), "the rate asked after the cut: \(steps)")
        XCTAssertFalse(steps.contains("wait 2.0"), "the settle waited after the cut: \(steps)")
        XCTAssertFalse(carrier.isHeld, "the carrier left held")
        XCTAssertTrue(made.outputs.isEmpty, "a stream opened for a player that had gone")
    }

    /// Another player's close never cuts a reset: it runs to its end, the rate asked and the settle
    /// waited, and its own player's stream opens behind it.
    func testAnotherPlayersCloseLeavesTheResetRunning() async {
        let session = FakeCarrierSession()
        let log = session.log
        let carrier = CarrierHold(session: session)
        let waits = HeldWaits(log)
        let made = Kept()
        let line = ReceiverLine(carrier: carrier, reset: ReceiverReset(carrier: carrier, clip: LoggedClip(log), wait: waits.wait),
                                makeOutput: { made.make(log, $0) }, makeTicks: { made.ticksForNewest() })
        let (first, second) = (ReceiverSound(line: line), ReceiverSound(line: line))
        let asked = asked
        let opening = Task { await first.open(Self.dolbyPlus, source: ClipSource(), asked: asked) { _ in } }
        eventually("the Atmos wait") { waits.inFlight == 1 }
        let otherClose = second.close()
        waits.endAll()
        eventually("the settle") { waits.inFlight == 1 }
        waits.endAll()
        _ = await opening.value
        await otherClose.value
        let steps = log.steps
        XCTAssertTrue(steps.contains("carrier 192000 - false"), "the reset was cut by another player's close: \(steps)")
        XCTAssertTrue(steps.contains("wait 2.0"), "\(steps)")
        XCTAssertEqual(made.outputs.count, 1, "the first player's stream behind its reset")
        let closing = first.close()
        if let output = made.outputs.first {
            eventually("played out") {
                output.play(to: output.end)
                made.tick()
                return output.stopped
            }
        }
        await closing.value
    }

    /// Two opens at once make one stream, round after round.
    func testTwoOpensAtOnceMakeOneStream() async {
        for round in 0 ..< 100 {
            let made = Kept()
            let log = StepLog()
            let sound = ReceiverSound(carrier: CarrierHold(session: FakeCarrierSession()), reset: FakeReset(log),
                                      makeOutput: { made.make(log, $0) }, makeTicks: { made.ticksForNewest() })
            let asked = asked
            async let first = sound.open(Self.dolbyPlus, source: ClipSource(), asked: asked) { _ in }
            async let second = sound.open(Self.dolbyPlus, source: ClipSource(), asked: asked) { _ in }
            _ = await (first, second)
            guard made.outputs.count == 1 else {
                return XCTFail("round \(round): \(made.outputs.count) streams for two opens at once")
            }
            let closing = Task { await sound.close().value }
            eventually("stopped") {
                made.outputs[0].play(to: made.outputs[0].end)
                made.tick()
                return made.outputs[0].stopped
            }
            await closing.value
        }
    }

    // MARK: - The carrier

    /// The stream is always stopped before the carrier is given back: when the sound leaves HDMI, when
    /// the carrier is refused for the next track, and when the next track decodes by itself (the kept
    /// stream ending on a whole burst first). A rate asked away under playing bursts is noise and was
    /// heard to leave the output in static.
    func testTheStreamIsStoppedBeforeTheCarrierIsGivenBack() async {
        let sound = sound()
        _ = await open(sound, Self.dolbyPlus)
        session.leavesByHDMI = false
        sound.outputChanged()
        eventually("told") { kept.heard.contains(.decodes(.notHDMI)) }
        XCTAssertEqual(steps(from: "output stopped").prefix(2), ["output stopped", Self.givenBack], "off HDMI")

        session.leavesByHDMI = true
        _ = await open(sound, Self.dolbyPlus)
        session.wrapsInMAT = true
        let refused = await open(sound, Self.dolbyPlus)
        XCTAssertEqual(refused, .decodes(.outputWrapsInDolbyMAT))
        XCTAssertEqual(kept.outputs.count, 2)
        XCTAssertTrue(kept.outputs[1].stopped)
        XCTAssertEqual(Array(session.log.steps.suffix(2)), ["output stopped", Self.givenBack], "the carrier refused for the next track")

        session.wrapsInMAT = false
        _ = await open(sound, Self.dolbyPlus)
        let output = kept.outputs[2]
        let (asked, kept) = (asked, kept)
        let decoding = Task { await sound.open(Self.trueHD96, source: ClipSource(), asked: asked) { kept.hear($0) } }
        playOut(output)
        let verdict = await decoding.value
        XCTAssertEqual(verdict, .decodes(.notThisStream(.trueHD)))
        XCTAssertEqual(Array(session.log.steps.suffix(2)), ["output stopped", Self.givenBack], "the next track decodes")
        XCTAssertFalse(carrier.isHeld)
    }

    // MARK: - Decoded sound

    /// The next load decides to decode: the stream kept open ends on a whole burst before the verdict
    /// comes back, so decoded sound never meets bursts, and the next opening is cold.
    func testARefusalAtTheNextLoadClosesTheKeptStreamFirst() async {
        let sound = sound()
        _ = await open(sound, Self.dolbyPlus)
        let output = kept.outputs[0]
        let (asked, kept) = (asked, kept)
        let refused = Task { () -> (StreamVerdict, Bool) in
            let verdict = await sound.open(Self.trueHD96, source: ClipSource(), asked: asked) { kept.hear($0) }
            return (verdict, output.stopped)
        }
        playOut(output)
        let (verdict, stoppedFirst) = await refused.value
        XCTAssertEqual(verdict, .decodes(.notThisStream(.trueHD)))
        XCTAssertTrue(stoppedFirst, "closed before the verdict came back")
        _ = await open(sound, Self.dolbyPlus)
        XCTAssertEqual(reset.runs, 2, "the next opening behind the reset")
        await close(sound)
    }

    /// An output whose clock has stopped never plays out what was handed: a close still ends, at once
    /// past its limit, so a load or the player's stop never waits on it.
    func testACloseEndsEvenWhenTheOutputsClockHasStopped() async {
        let sound = sound()
        _ = await open(sound, Self.dolbyPlus)
        let closing = Task { await sound.close().value }
        eventually("closed", within: ReceiverSound.closeWithin + 3) { kept.outputs[0].stopped }
        await closing.value
    }

    /// The output failing mid-title: the title goes to decoded sound, told once, the carrier given back.
    func testAFailedStreamMovesTheTitleToDecodedSound() async {
        let sound = sound()
        _ = await open(sound, Self.dolbyPlus)
        kept.outputs[0].answer = .failed("gone")
        kept.outputs[0].play(to: 50_000)
        kept.tick()
        eventually("told") { kept.heard.contains(.decodes(.streamFailed("gone"))) }
        XCTAssertEqual(kept.heard.filter { if case .decodes = $0 { return true } else { return false } }.count, 1)
        XCTAssertNil(sound.losesNothingFrom)
        eventually("given back") { !carrier.isHeld }
    }

    // MARK: - The picture

    /// The lip-sync offset is added to every anchor: the track's first burst plays that much later
    /// than the picture's host time; the opening's end is told once; the picture follows the output's
    /// clock while a stream is open.
    func testTheLipSyncOffsetMovesTheAnchorAndThePictureFollowsTheOutput() async throws {
        let sound = sound()
        let packets = try PassthroughClip.packets(PassthroughClip.url("passthrough-eac3.mka"))
        let source = ClipSource(packets.enumerated().map { (Int64($0.offset) * 6144, $0.element) })
        _ = await open(sound, Self.dolbyPlus, source: source)
        let output = kept.outputs[0]
        XCTAssertTrue(sound.pictureClock === output.outputClock)
        let start = try XCTUnwrap(sound.losesNothingFrom)
        let offset = CMTime(seconds: 0.1, preferredTimescale: CMTimeScale(Carrier.rate))
        sound.setLipSync(offset)
        sound.run(film: .zero, atHostTime: start)
        for clock in stride(from: Int64(0), through: Carrier.frames(start) + Carrier.frames(1.0), by: 9_000) {
            output.play(to: clock)
            kept.tick()
        }
        eventually("the opening's end told") { kept.heard.contains(.openingOver) }
        XCTAssertEqual(kept.heard.filter { $0 == .openingOver }.count, 1)
        let reader = BurstReader(output.carrier)
        XCTAssertEqual(reader.faults, [])
        let silent = try XCTUnwrap(reader.bursts.last { $0.start < Int(Carrier.frames(start)) }?.payload)
        let first = try XCTUnwrap(reader.bursts.first { $0.payload != silent && $0.start >= Int(Carrier.frames(start)) - 1 })
        XCTAssertEqual(Int64(first.start), Carrier.frames(CMTimeAdd(start, offset)))
        await close(sound)
        XCTAssertNil(sound.pictureClock)
    }

    /// A negative lip sync puts every run that much earlier on the stream, so the floor a host schedules
    /// its starts by is that much later; a positive one, earlier.
    func testTheFloorCountsTheLipSync() async throws {
        let sound = sound()
        _ = await open(sound, Self.dolbyPlus)
        let floor = try XCTUnwrap(sound.losesNothingFrom)
        sound.setLipSync(CMTime(value: -1, timescale: 10))
        XCTAssertEqual(Self.seconds(sound.losesNothingFrom)! - Self.seconds(floor)!, 0.1, accuracy: 0.0001)
        sound.setLipSync(CMTime(value: 1, timescale: 10))
        XCTAssertEqual(Self.seconds(sound.losesNothingFrom)! - Self.seconds(floor)!, -0.1, accuracy: 0.0001)
        await close(sound)
    }

    /// The track of `passthrough-eac3.mka`, its packets a burst apart.
    private static func clipSource() throws -> ClipSource {
        let packets = try PassthroughClip.packets(PassthroughClip.url("passthrough-eac3.mka"))
        return ClipSource(packets.enumerated().map { (Int64($0.offset) * 6144, $0.element) })
    }

    /// Closes `sound`'s stream and opens it again from rest (away and back, a decoded title then a
    /// passed-through one), runs from the film's start where nothing is lost, plays a second of it.
    private func reopenAndPlay(_ sound: ReceiverSound, _ source: ClipSource) async throws -> (BurstReader, start: Int64, silent: Data) {
        await close(sound)
        _ = await open(sound, Self.dolbyPlus, source: source)
        let output = try XCTUnwrap(kept.outputs.last)
        let start = try XCTUnwrap(sound.losesNothingFrom)
        sound.run(film: .zero, atHostTime: start)
        for clock in stride(from: Int64(0), through: Carrier.frames(start) + Carrier.frames(1.0), by: 9_000) {
            output.play(to: clock)
            kept.tick()
        }
        let reader = BurstReader(output.carrier)
        let silent = try XCTUnwrap(reader.bursts.last { $0.start < Int(Carrier.frames(start)) }?.payload)
        return (reader, Carrier.frames(start), silent)
    }

    /// A film whose stream closes and opens again keeps its lip sync: it goes only with the film.
    func testTheLipSyncStandsAcrossACloseAndTheNextOpen() async throws {
        let sound = sound()
        let source = try Self.clipSource()
        let offset = CMTime(seconds: 0.1, preferredTimescale: CMTimeScale(Carrier.rate))
        _ = await open(sound, Self.dolbyPlus, source: source)
        sound.setLipSync(offset)
        let (reader, start, silent) = try await reopenAndPlay(sound, source)
        let first = try XCTUnwrap(reader.bursts.first { $0.payload != silent && $0.start >= Int(start) - 1 })
        XCTAssertEqual(Int64(first.start), start + Carrier.frames(offset), "the lip sync lost at the close")
        await close(sound)
    }

    /// A film whose stream closes and opens again stays muted: the mute goes only with the film.
    func testTheMuteStandsAcrossACloseAndTheNextOpen() async throws {
        let sound = sound()
        let source = try Self.clipSource()
        _ = await open(sound, Self.dolbyPlus, source: source)
        sound.mute(true)
        let (reader, _, silent) = try await reopenAndPlay(sound, source)
        XCTAssertEqual(reader.bursts.filter { $0.payload != silent }.count, 0, "the mute lost at the close")
        await close(sound)
    }
}

extension ReceiverSound {
    /// A caller of a line of its own, on `carrier`, the reset on it, each stream's output for its shape and
    /// its feed's timer.
    convenience init(carrier: CarrierHold, reset: (any ReceiverResetting)? = nil,
                     makeOutput: @escaping @Sendable (Carrier) -> any ReceiverOutput,
                     makeTicks: @escaping @Sendable () -> any FeedTicks) {
        self.init(line: ReceiverLine(carrier: carrier, reset: reset, makeOutput: makeOutput, makeTicks: makeTicks))
    }

    /// The verdict, awaited: the turn is handed over as this starts.
    func open(_ track: PassthroughTrack, source: any TrackSource, asked: AudioPassthrough,
              heard: @escaping @Sendable (ReceiverSoundHeard) -> Void) async -> StreamVerdict {
        await withCheckedContinuation { answer in
            open(track, source: source, asked: asked, heard: heard) { answer.resume(returning: $0) }
        }
    }
}
