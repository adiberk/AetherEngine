import XCTest
import CoreMedia
import AetherLibavcodec
@testable import AetherEngine

/// A passed-through title's sound (`ReceiverSound`) as both hosts will talk to it, on a fake session,
/// recorders in place of the renderer and feeds that look when the test says: the opening it picks from
/// what it last sent and when, the receiver's reset in front of a cold one only (a fake, written in the
/// session's log beside the carrier's asks), its words taken one at a time so two streams never play
/// at once, the stream always stopped before the carrier is given back, the carrier kept a while after
/// a close and then given back, and every cause that moves a playing title to decoded sound told.
final class ReceiverSoundTests: XCTestCase {
    /// What the sound made, told and scheduled, kept from its queues.
    private final class Kept: @unchecked Sendable {
        private let lock = NSLock()
        private var made: [(output: RecordingOutput, ticks: ManualTicks)] = []
        private var told: [ReceiverSoundHeard] = []
        private var scheduled: [@Sendable () -> Void] = []
        private var overlapped = false
        var now = Date(timeIntervalSince1970: 0)

        /// A new output; noted if one made before it still plays.
        func make(_ log: StepLog) -> RecordingOutput {
            let output = RecordingOutput(log: log)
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
        func pass(_ seconds: TimeInterval) { lock.withLock { now += seconds } }
        var clock: Date { lock.withLock { now } }
        func schedule(_ work: @escaping @Sendable () -> Void) { lock.withLock { scheduled.append(work) } }
        /// Runs what was scheduled (the carrier's keeping running out).
        func runScheduled() {
            let due = lock.withLock { () -> [@Sendable () -> Void] in
                defer { scheduled.removeAll() }
                return scheduled
            }
            due.forEach { $0() }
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

        func run() async {
            lock.withLock { count += 1 }
            log.add("reset")
            while lock.withLock({ shut }) { try? await Task.sleep(nanoseconds: 1_000_000) }
        }
    }

    private let kept = Kept()
    private let session = FakeCarrierSession()
    private lazy var carrier = CarrierHold(session: session)
    private lazy var reset = FakeReset(session.log)
    private let asked = AudioPassthrough(formats: Set(PassthroughFormat.allCases))
    private static let dolbyPlus = PassthroughTrack(codecID: AV_CODEC_ID_EAC3, sampleRate: 48_000, profile: 0, channels: 6)
    private static let dts = PassthroughTrack(codecID: AV_CODEC_ID_DTS, sampleRate: 48_000, profile: 0, channels: 6)
    private static let trueHD96 = PassthroughTrack(codecID: AV_CODEC_ID_TRUEHD, sampleRate: 96_000, profile: 0, channels: 6)
    /// The session's ask that gives the carrier back: the rate, channels and multichannel from before.
    private static let givenBack = "carrier 48000 6 false"

    /// Each output it makes is written "output" in the session's log, and "output stopped" as it stops.
    private func sound() -> ReceiverSound {
        let (kept, log) = (kept, session.log)
        return ReceiverSound(carrier: carrier, reset: reset,
                             makeOutput: { log.add("output"); return kept.make(log) },
                             makeTicks: { kept.ticksForNewest() },
                             now: { kept.clock }, after: { _, work in kept.schedule(work) })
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
        let closing = Task { await sound.close() }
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

    /// From cold the first time, behind the reset, which runs before the carrier is asked and before
    /// any output is made; warm within a minute of the last stream in the same format, no reset; five
    /// seconds after another format's; cold again past the minute, the reset again.
    func testTheOpeningComesFromWhatWasLastSentAndWhen() async {
        let sound = sound()
        let verdict = await open(sound, Self.dolbyPlus)
        XCTAssertEqual(verdict, .sends(.dolbyDigitalPlus, SilentFrames.silence(for: .dolbyDigitalPlus, sampleRate: 48_000, channels: 6)!))
        XCTAssertEqual(session.log.steps, ["reset", "carrier 192000 2 true", "output"], "the reset, then the carrier, then the stream")
        XCTAssertEqual(Self.seconds(sound.losesNothingFrom), OpeningSilence.fromCold, "from cold")
        XCTAssertEqual(sound.lastOpening, .init(reset: true, silence: OpeningSilence.fromCold))
        await close(sound)
        kept.pass(30)
        _ = await open(sound, Self.dolbyPlus)
        XCTAssertEqual(Self.seconds(sound.losesNothingFrom), OpeningSilence.warm, "warm within a minute")
        XCTAssertEqual(sound.lastOpening, .init(reset: false, silence: OpeningSilence.warm))
        await close(sound)
        kept.pass(30)
        _ = await open(sound, Self.dts)
        XCTAssertEqual(Self.seconds(sound.losesNothingFrom), OpeningSilence.afterAnotherFormat, "after another format")
        XCTAssertEqual(sound.lastOpening, .init(reset: false, silence: OpeningSilence.afterAnotherFormat))
        XCTAssertEqual(reset.runs, 1, "no reset while warm")
        await close(sound)
        kept.pass(OpeningSilence.staysWarmFor + 1)
        _ = await open(sound, Self.dts)
        XCTAssertEqual(sound.lastOpening, .init(reset: true, silence: OpeningSilence.fromCold), "cold past the minute")
        XCTAssertEqual(reset.runs, 2)
        await close(sound)
        XCTAssertEqual(kept.outputs.count, 4)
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
        XCTAssertEqual(sound.lastOpening, .init(reset: false, silence: 0))
        _ = await open(sound, Self.dts)
        XCTAssertEqual(kept.outputs.count, 1)
        XCTAssertGreaterThanOrEqual(Self.seconds(sound.losesNothingFrom) ?? 0, OpeningSilence.afterAnotherFormat, "another format's opening")
        XCTAssertEqual(sound.lastOpening, .init(reset: false, silence: OpeningSilence.afterAnotherFormat))
        XCTAssertEqual(reset.runs, 1, "a stream that goes on never runs the reset")
        let counted = sound.counted
        await close(sound)
        XCTAssertGreaterThan(counted?.pieces ?? 0, 0)
        XCTAssertGreaterThanOrEqual(sound.counted?.pieces ?? 0, counted?.pieces ?? 0, "the closed stream's counters still read")
    }

    /// The host says the receiver went cold (our own decoded sound, the app away from the front): with
    /// no stream open the carrier is given back at once and the next opening runs the reset; said while
    /// a stream plays, its close gives the carrier back.
    func testTheReceiverGoingColdGivesTheCarrierBackAndTheNextOpeningIsCold() async {
        let sound = sound()
        _ = await open(sound, Self.dolbyPlus)
        await close(sound)
        XCTAssertTrue(carrier.isHeld, "kept after the close")
        sound.receiverWentCold()
        eventually("given back") { !carrier.isHeld }
        _ = await open(sound, Self.dolbyPlus)
        XCTAssertEqual(sound.lastOpening, .init(reset: true, silence: OpeningSilence.fromCold), "said with no stream open")
        sound.receiverWentCold()
        await close(sound)
        XCTAssertFalse(carrier.isHeld, "given back at the close")
        _ = await open(sound, Self.dolbyPlus)
        XCTAssertEqual(sound.lastOpening, .init(reset: true, silence: OpeningSilence.fromCold), "said while a stream played")
        XCTAssertEqual(reset.runs, 3)
        await close(sound)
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
            await sound.close()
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
        XCTAssertEqual(sound.lastOpening, .init(reset: false, silence: 0), "the second went on in the first's")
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
            let closing = Task { await sound.close() }
            let opening = Task { await sound.open(Self.dolbyPlus, source: ClipSource(), asked: asked) { _ in } }
            playOut(playing)
            _ = await (closing.value, opening.value)
            guard !kept.twoAtOnce else { return XCTFail("round \(round): two streams at once") }
            if sound.losesNothingFrom == nil { _ = await open(sound, Self.dolbyPlus) }
        }
        await close(sound)
    }

    /// Two opens at once make one stream, round after round.
    func testTwoOpensAtOnceMakeOneStream() async {
        for round in 0 ..< 100 {
            let made = Kept()
            let log = StepLog()
            let sound = ReceiverSound(carrier: CarrierHold(session: FakeCarrierSession()), reset: FakeReset(log),
                                      makeOutput: { made.make(log) }, makeTicks: { made.ticksForNewest() },
                                      now: { made.clock }, after: { _, work in made.schedule(work) })
            let asked = asked
            async let first = sound.open(Self.dolbyPlus, source: ClipSource(), asked: asked) { _ in }
            async let second = sound.open(Self.dolbyPlus, source: ClipSource(), asked: asked) { _ in }
            _ = await (first, second)
            guard made.outputs.count == 1 else {
                return XCTFail("round \(round): \(made.outputs.count) streams for two opens at once")
            }
            let closing = Task { await sound.close() }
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

    /// After a close the carrier is kept, so a title opened soon opens warm; once the keeping runs out
    /// it is given back, and the next opening is cold. A keeping that runs out after another stream
    /// opened lets nothing go.
    func testTheCarrierIsKeptAfterACloseThenGivenBack() async {
        let sound = sound()
        _ = await open(sound, Self.dolbyPlus)
        await close(sound)
        XCTAssertTrue(carrier.isHeld, "kept")
        _ = await open(sound, Self.dolbyPlus)
        kept.runScheduled()
        XCTAssertTrue(carrier.isHeld, "a stream opened since: nothing let go")
        await close(sound)
        kept.runScheduled()
        eventually("given back") { !carrier.isHeld }
        XCTAssertEqual(session.log.steps.last, Self.givenBack)
        _ = await open(sound, Self.dolbyPlus)
        XCTAssertEqual(sound.lastOpening, .init(reset: true, silence: OpeningSilence.fromCold), "cold after the carrier went")
        await close(sound)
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
        XCTAssertEqual(sound.lastOpening, .init(reset: true, silence: OpeningSilence.fromCold), "decoded sound came between")
        await close(sound)
    }

    /// An output whose clock has stopped never plays out what was handed: a close still ends, at once
    /// past its limit, so a load or the player's stop never waits on it.
    func testACloseEndsEvenWhenTheOutputsClockHasStopped() async {
        let sound = sound()
        _ = await open(sound, Self.dolbyPlus)
        let closing = Task { await sound.close() }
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
}
