import XCTest
import CoreMedia
import AetherLibavcodec
@testable import AetherEngine

/// A passed-through title's sound (`ReceiverSound`) as both hosts will talk to it, on a fake session and
/// recorders in place of the renderer: which opening it picks from what it last sent and when, the
/// receiver's reset in front of a cold one only (a fake, written in the session's log beside the
/// carrier's asks), the stream kept open from one title to the next, a refusal closing it before
/// decoded sound, and every cause that moves a playing title to decoded sound told the host.
final class ReceiverSoundTests: XCTestCase {
    /// What the sound made and told, kept from its queues.
    private final class Kept: @unchecked Sendable {
        private let lock = NSLock()
        private var made: [RecordingOutput] = []
        private var told: [ReceiverSoundHeard] = []
        var now = Date(timeIntervalSince1970: 0)

        func make() -> RecordingOutput {
            let output = RecordingOutput()
            lock.withLock { made.append(output) }
            return output
        }
        var outputs: [RecordingOutput] { lock.withLock { made } }
        func hear(_ event: ReceiverSoundHeard) { lock.withLock { told.append(event) } }
        var heard: [ReceiverSoundHeard] { lock.withLock { told } }
        func pass(_ seconds: TimeInterval) { lock.withLock { now += seconds } }
        var clock: Date { lock.withLock { now } }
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
    private lazy var reset = FakeReset(session.log)
    private let asked = AudioPassthrough(formats: Set(PassthroughFormat.allCases))
    private static let dolbyPlus = PassthroughTrack(codecID: AV_CODEC_ID_EAC3, sampleRate: 48_000, profile: 0, channels: 6)
    private static let dts = PassthroughTrack(codecID: AV_CODEC_ID_DTS, sampleRate: 48_000, profile: 0, channels: 6)

    /// Each output it makes is written "output" in the session's log: where the stream's first burst
    /// can go.
    private func sound() -> ReceiverSound {
        let (kept, log) = (kept, session.log)
        return ReceiverSound(carrier: PassthroughCarrier(session: session), reset: reset,
                             makeOutput: { log.add("output"); return kept.make() }, now: { kept.clock })
    }

    private func open(_ sound: ReceiverSound, _ track: PassthroughTrack, source: any TrackSource = ClipSource()) async -> StreamVerdict {
        let kept = kept
        return await sound.open(track, source: source, asked: asked) { kept.hear($0) }
    }

    /// Moves `output`'s clock to the end of what was handed, again and again, until it stops: what
    /// lets a close on a whole burst finish.
    private func playOut(_ output: RecordingOutput) {
        eventually("stopped") {
            output.play(to: output.end)
            return output.stopped
        }
    }

    /// Closes the newest stream, its output played out.
    private func close(_ sound: ReceiverSound) async {
        guard let output = kept.outputs.last else { return }
        let closing = Task { await sound.close() }
        playOut(output)
        if output.stopped { await closing.value }
    }

    /// Waits for what `done` says, the stream's own looks doing the work; fails at the deadline.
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

    /// From cold the first time, behind the reset, which runs before the carrier is asked and before
    /// any output is made; warm within a minute of the last stream in the same format, no reset; five
    /// seconds after another format's; cold again past the minute, the reset again.
    func testTheOpeningComesFromWhatWasLastSentAndWhen() async {
        let sound = sound()
        let cold = OpeningSilence.fromCold
        let verdict = await open(sound, Self.dolbyPlus)
        XCTAssertEqual(verdict, .sends(.dolbyDigitalPlus, SilentFrames.silence(for: .dolbyDigitalPlus, sampleRate: 48_000, channels: 6)!))
        XCTAssertEqual(session.log.steps, ["reset", "carrier 192000 2 true", "output"], "the reset, then the carrier, then the stream")
        XCTAssertEqual(Self.seconds(sound.trackMayStart), cold, "from cold")
        XCTAssertEqual(sound.lastOpening, .init(reset: true, silence: OpeningSilence.fromCold))
        await close(sound)
        kept.pass(30)
        _ = await open(sound, Self.dolbyPlus)
        XCTAssertEqual(Self.seconds(sound.trackMayStart), OpeningSilence.warm, "warm within a minute")
        XCTAssertEqual(sound.lastOpening, .init(reset: false, silence: OpeningSilence.warm))
        await close(sound)
        kept.pass(30)
        _ = await open(sound, Self.dts)
        XCTAssertEqual(Self.seconds(sound.trackMayStart), OpeningSilence.afterAnotherFormat, "after another format")
        XCTAssertEqual(sound.lastOpening, .init(reset: false, silence: OpeningSilence.afterAnotherFormat))
        XCTAssertEqual(reset.runs, 1, "no reset while warm")
        await close(sound)
        kept.pass(OpeningSilence.staysWarmFor + 1)
        _ = await open(sound, Self.dts)
        XCTAssertEqual(Self.seconds(sound.trackMayStart), cold, "cold past the minute")
        XCTAssertEqual(sound.lastOpening, .init(reset: true, silence: OpeningSilence.fromCold))
        XCTAssertEqual(reset.runs, 2)
        await close(sound)
        XCTAssertEqual(kept.outputs.count, 4)
    }

    /// A track that decodes anyway, by itself or because the sound doesn't leave by HDMI, never runs
    /// the reset nor writes the session.
    func testATrackThatDecodesNeverRunsTheReset() async {
        let sound = sound()
        let trueHD96 = PassthroughTrack(codecID: AV_CODEC_ID_TRUEHD, sampleRate: 96_000, profile: 0, channels: 6)
        let byItself = await open(sound, trueHD96)
        XCTAssertEqual(byItself, .decodes(.notThisStream(.trueHD)))
        session.leavesByHDMI = false
        let offHDMI = await open(sound, Self.dolbyPlus)
        XCTAssertEqual(offHDMI, .decodes(.notHDMI))
        XCTAssertEqual(reset.runs, 0)
        XCTAssertEqual(session.log.steps, [], "the session untouched")
        XCTAssertEqual(kept.outputs.count, 0)
    }

    /// The host says the receiver went cold (our own decoded sound, the app away from the front): the
    /// next opening from rest is cold, behind the reset, whether it was said with no stream open or
    /// while one played.
    func testTheReceiverGoingColdMakesTheNextOpeningCold() async {
        let sound = sound()
        _ = await open(sound, Self.dolbyPlus)
        await close(sound)
        kept.pass(10)
        sound.receiverWentCold()
        _ = await open(sound, Self.dolbyPlus)
        XCTAssertEqual(sound.lastOpening, .init(reset: true, silence: OpeningSilence.fromCold), "said with no stream open")
        sound.receiverWentCold()
        await close(sound)
        kept.pass(10)
        _ = await open(sound, Self.dolbyPlus)
        XCTAssertEqual(sound.lastOpening, .init(reset: true, silence: OpeningSilence.fromCold), "said while a stream played")
        XCTAssertEqual(reset.runs, 3)
        await close(sound)
    }

    /// The player goes while the reset runs: no stream opens behind it and the carrier is never asked;
    /// the next open from rest runs the reset again.
    func testACloseWhileTheResetRunsOpensNoStream() async {
        let sound = sound()
        let (asked, kept) = (asked, kept)
        reset.shutGate()
        let opening = Task { await sound.open(Self.dolbyPlus, source: ClipSource(), asked: asked) { kept.hear($0) } }
        eventually("the reset running") { reset.runs == 1 }
        await sound.close()
        reset.openGate()
        _ = await opening.value
        XCTAssertEqual(kept.outputs.count, 0, "no stream")
        XCTAssertNil(sound.trackMayStart)
        XCTAssertEqual(session.asks, 0, "the carrier never asked")
        _ = await open(sound, Self.dolbyPlus)
        XCTAssertEqual(reset.runs, 2)
        XCTAssertEqual(kept.outputs.count, 1)
        await close(sound)
    }

    /// A second open crossing the reset (a rebuild and a load) waits on the same reset and goes on in
    /// the stream the first opens: one reset, one stream.
    func testASecondOpenCrossingTheResetMakesOneStreamBehindOneReset() async {
        let session = RouteCountingSession()
        let made = Kept()
        let fake = FakeReset(StepLog())
        let sound = ReceiverSound(carrier: PassthroughCarrier(session: session), reset: fake, makeOutput: { made.make() }, now: { made.clock })
        let asked = asked
        fake.shutGate()
        let first = Task { await sound.open(Self.dolbyPlus, source: ClipSource(), asked: asked) { _ in } }
        eventually("the reset running") { fake.runs == 1 }
        let second = Task { await sound.open(Self.dolbyPlus, source: ClipSource(), asked: asked) { _ in } }
        eventually("the second open at the reset") { session.routeReads == 2 }
        fake.openGate()
        _ = await (first.value, second.value)
        XCTAssertEqual(fake.runs, 1, "one reset")
        XCTAssertEqual(made.outputs.count, 1, "one stream")
        XCTAssertEqual(sound.lastOpening, .init(reset: false, silence: 0), "the second went on in the first's")
        let closing = Task { await sound.close() }
        playOut(made.outputs[0])
        await closing.value
    }

    /// Grants the carrier and counts the route's reads, the first thing an open does past the track's
    /// own verdict.
    private final class RouteCountingSession: CarrierSession, @unchecked Sendable {
        var preferredSampleRate = 48_000.0
        var preferredOutputNumberOfChannels = 2
        var supportsMultichannelContent = false
        var sampleRate = 48_000.0
        var outputNumberOfChannels = 2
        let maximumOutputNumberOfChannels = 8
        let ioBufferDuration = 0.0213
        private let lock = NSLock()
        private var reads = 0

        var routeReads: Int { lock.withLock { reads } }
        var leavesByHDMI: Bool {
            lock.withLock { reads += 1 }
            return true
        }

        func ask(multichannel: Bool, sampleRate: Double, channels: Int?, activate: Bool) throws {
            lock.withLock {
                supportsMultichannelContent = multichannel
                (preferredSampleRate, self.sampleRate) = (sampleRate, sampleRate)
                if let channels { (preferredOutputNumberOfChannels, outputNumberOfChannels) = (channels, channels) }
            }
        }

        func activate(multichannel: Bool) throws {}
        func preferChannels(_ count: Int) throws {}
    }

    /// Next episode: the stream stays open in silence between the titles; another format changes its
    /// silence on the same stream, the opening counted from the change.
    func testTheStreamStaysOpenFromOneTitleToTheNext() async {
        let sound = sound()
        _ = await open(sound, Self.dolbyPlus)
        let first = Self.seconds(sound.trackMayStart)
        sound.hold()
        _ = await open(sound, Self.dolbyPlus, source: ClipSource())
        XCTAssertEqual(kept.outputs.count, 1, "the same stream")
        XCTAssertEqual(Self.seconds(sound.trackMayStart), first, "no new opening in the same silence")
        XCTAssertEqual(sound.lastOpening, .init(reset: false, silence: 0))
        _ = await open(sound, Self.dts)
        XCTAssertEqual(kept.outputs.count, 1)
        XCTAssertGreaterThanOrEqual(Self.seconds(sound.trackMayStart) ?? 0, OpeningSilence.afterAnotherFormat, "another format's opening")
        XCTAssertEqual(sound.lastOpening, .init(reset: false, silence: OpeningSilence.afterAnotherFormat))
        XCTAssertEqual(reset.runs, 1, "a stream that goes on never runs the reset")
        let counted = sound.counted
        await close(sound)
        XCTAssertGreaterThan(counted?.pieces ?? 0, 0)
        XCTAssertGreaterThanOrEqual(sound.counted?.pieces ?? 0, counted?.pieces ?? 0, "the closed stream's counters still read")
    }

    /// Two opens at once (a host's words crossing: a rebuild and a load) make one stream, never two
    /// summed on the output, the reset between them: the second goes on in the first's. A session that
    /// holds the two opens at each read of the route (before the reset, and the carrier's first step)
    /// lets them go together, round after round.
    func testTwoOpensAtOnceMakeOneStream() async {
        for round in 0 ..< 1000 {
            let made = Kept()
            let carrier = PassthroughCarrier(session: MeetingSession())
            let sound = ReceiverSound(carrier: carrier, reset: FakeReset(StepLog()), makeOutput: { made.make() }, now: { made.clock })
            let asked = asked
            async let first = sound.open(Self.dolbyPlus, source: ClipSource(), asked: asked) { _ in }
            async let second = sound.open(Self.dolbyPlus, source: ClipSource(), asked: asked) { _ in }
            _ = await (first, second)
            guard made.outputs.count == 1 else {
                return XCTFail("round \(round): \(made.outputs.count) streams for two opens at once")
            }
            let closing = Task { await sound.close() }
            playOut(made.outputs[0])
            await closing.value
        }
    }

    /// Grants the carrier, and holds each reader of the route until a second has come (or a second has
    /// passed), two by two, so two opens reach the reset and the carrier together.
    private final class MeetingSession: CarrierSession, @unchecked Sendable {
        var preferredSampleRate = 48_000.0
        var preferredOutputNumberOfChannels = 2
        var supportsMultichannelContent = false
        var sampleRate = 48_000.0
        var outputNumberOfChannels = 2
        let maximumOutputNumberOfChannels = 8
        let ioBufferDuration = 0.0213
        private let met = NSCondition()
        private var readers = 0

        var leavesByHDMI: Bool {
            met.lock()
            let pair = readers / 2
            readers += 1
            met.broadcast()
            let until = Date().addingTimeInterval(1)
            while readers < (pair + 1) * 2, met.wait(until: until) {}
            met.unlock()
            return true
        }

        func ask(multichannel: Bool, sampleRate: Double, channels: Int?, activate: Bool) throws {
            supportsMultichannelContent = multichannel
            (preferredSampleRate, self.sampleRate) = (sampleRate, sampleRate)
            if let channels { (preferredOutputNumberOfChannels, outputNumberOfChannels) = (channels, channels) }
        }

        func activate(multichannel: Bool) throws { supportsMultichannelContent = multichannel }

        func preferChannels(_ count: Int) throws {
            preferredOutputNumberOfChannels = count
            if count > 0 { outputNumberOfChannels = count }
        }
    }

    /// The next load decides to decode: the stream kept open ends on a whole burst before the verdict
    /// comes back, so decoded sound never meets bursts, and the next opening is cold.
    func testARefusalAtTheNextLoadClosesTheKeptStreamFirst() async {
        let sound = sound()
        _ = await open(sound, Self.dolbyPlus)
        let output = kept.outputs[0]
        let trueHD96 = PassthroughTrack(codecID: AV_CODEC_ID_TRUEHD, sampleRate: 96_000, profile: 0, channels: 6)
        let (asked, kept) = (asked, kept)
        let refused = Task { () -> (StreamVerdict, Bool) in
            let verdict = await sound.open(trueHD96, source: ClipSource(), asked: asked) { kept.hear($0) }
            return (verdict, output.stopped)
        }
        playOut(output)
        guard output.stopped else { return }
        let (verdict, stoppedFirst) = await refused.value
        XCTAssertEqual(verdict, .decodes(.notThisStream(.trueHD)))
        XCTAssertTrue(stoppedFirst, "closed before the verdict came back")
        _ = await open(sound, Self.dolbyPlus)
        XCTAssertEqual(Self.seconds(sound.trackMayStart), OpeningSilence.fromCold, "decoded sound came between")
        XCTAssertEqual(sound.lastOpening, .init(reset: true, silence: OpeningSilence.fromCold))
        await close(sound)
    }

    /// An output whose clock has stopped never plays out what was handed: a close still ends, at once
    /// past its limit, so a load or the player's stop never waits on it.
    func testACloseEndsEvenWhenTheOutputsClockHasStopped() async {
        let sound = sound()
        _ = await open(sound, Self.dolbyPlus)
        let closing = Task { await sound.close() }
        eventually("closed", within: ReceiverSound.closeWithin + 3) { kept.outputs[0].stopped }
        if kept.outputs[0].stopped { await closing.value }
    }

    /// The sound off HDMI while a title plays: the carrier asked again refuses, the stream closes at
    /// once, and the host hears that the title goes to decoded sound, and why.
    func testTheSoundLeavingHDMIMovesTheTitleToDecodedSound() async {
        let sound = sound()
        _ = await open(sound, Self.dolbyPlus)
        session.leavesByHDMI = false
        sound.outputChanged()
        eventually("told") { kept.heard.contains(.decodes(.notHDMI)) }
        XCTAssertTrue(kept.outputs[0].stopped)
        XCTAssertNil(sound.trackMayStart, "nothing open")
    }

    /// The output failing mid-title is the same move, told once.
    func testAFailedStreamMovesTheTitleToDecodedSound() async {
        let sound = sound()
        _ = await open(sound, Self.dolbyPlus)
        kept.outputs[0].answer = .failed("gone")
        kept.outputs[0].play(to: 50_000)
        eventually("told") { kept.heard.contains(.decodes(.streamFailed("gone"))) }
        XCTAssertEqual(kept.heard.filter { if case .decodes = $0 { return true } else { return false } }.count, 1)
        XCTAssertNil(sound.trackMayStart)
    }

    /// The lip-sync offset is added to every anchor: the track's first burst plays that much later
    /// than the picture's host time; and the opening's end is told once.
    func testTheLipSyncOffsetMovesTheAnchorAndTheOpeningsEndIsTold() async throws {
        let sound = sound()
        let packets = try PassthroughClip.packets(PassthroughClip.url("passthrough-eac3.mka"))
        let source = ClipSource(packets.enumerated().map { (Int64($0.offset) * 6144, $0.element) })
        _ = await open(sound, Self.dolbyPlus, source: source)
        let start = try XCTUnwrap(sound.trackMayStart)
        let offset = CMTime(seconds: 0.1, preferredTimescale: CMTimeScale(Carrier.rate))
        sound.setLipSync(offset)
        sound.run(film: .zero, atHostTime: start)
        let output = kept.outputs[0]
        let lead = Carrier.frames(ReceiverStream.lead)
        for clock in stride(from: Int64(0), through: Carrier.frames(start) + Carrier.frames(1.0), by: 9_000) {
            output.play(to: clock)
            eventually("fed at \(clock)") { output.end >= clock + lead }
        }
        eventually("the opening's end told") { kept.heard.contains(.openingOver) }
        XCTAssertEqual(kept.heard.filter { $0 == .openingOver }.count, 1)
        let reader = BurstReader(output.carrier)
        XCTAssertEqual(reader.faults, [])
        let silent = try XCTUnwrap(reader.bursts.last { $0.start < Int(Carrier.frames(start)) }?.payload)
        let first = try XCTUnwrap(reader.bursts.first { $0.payload != silent && $0.start >= Int(Carrier.frames(start)) - 1 })
        XCTAssertEqual(Int64(first.start), Carrier.frames(CMTimeAdd(start, offset)))
        await close(sound)
    }
}
