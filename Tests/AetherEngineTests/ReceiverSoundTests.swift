import XCTest
import CoreMedia
import AetherLibavcodec
@testable import AetherEngine

/// A passed-through title's sound (`ReceiverSound`) as both hosts will talk to it, on a fake session and
/// recorders in place of the renderer: which opening it picks from what it last sent and when, the
/// stream kept open from one title to the next, a refusal closing it before decoded sound, and every
/// cause that moves a playing title to decoded sound told the host.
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

    private let kept = Kept()
    private let session = FakeCarrierSession()
    private let asked = AudioPassthrough(formats: Set(PassthroughFormat.allCases))
    private static let dolbyPlus = PassthroughTrack(codecID: AV_CODEC_ID_EAC3, sampleRate: 48_000, profile: 0, channels: 6)
    private static let dts = PassthroughTrack(codecID: AV_CODEC_ID_DTS, sampleRate: 48_000, profile: 0, channels: 6)

    private func sound() -> ReceiverSound {
        let kept = kept
        return ReceiverSound(carrier: PassthroughCarrier(session: session), makeOutput: { kept.make() }, now: { kept.clock })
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

    /// From cold the first time; warm within a minute of the last stream in the same format; five
    /// seconds after another format's; cold again past the minute.
    func testTheOpeningComesFromWhatWasLastSentAndWhen() async {
        let sound = sound()
        let cold = OpeningSilence.fromCold
        let verdict = await open(sound, Self.dolbyPlus)
        XCTAssertEqual(verdict, .sends(.dolbyDigitalPlus, SilentFrames.silence(for: .dolbyDigitalPlus, sampleRate: 48_000, channels: 6)!))
        XCTAssertEqual(Self.seconds(sound.trackMayStart), cold, "from cold")
        XCTAssertEqual(sound.lastOpening, .init(silence: OpeningSilence.fromCold))
        await close(sound)
        kept.pass(30)
        _ = await open(sound, Self.dolbyPlus)
        XCTAssertEqual(Self.seconds(sound.trackMayStart), OpeningSilence.warm, "warm within a minute")
        XCTAssertEqual(sound.lastOpening, .init(silence: OpeningSilence.warm))
        await close(sound)
        kept.pass(30)
        _ = await open(sound, Self.dts)
        XCTAssertEqual(Self.seconds(sound.trackMayStart), OpeningSilence.afterAnotherFormat, "after another format")
        XCTAssertEqual(sound.lastOpening, .init(silence: OpeningSilence.afterAnotherFormat))
        await close(sound)
        kept.pass(OpeningSilence.staysWarmFor + 1)
        _ = await open(sound, Self.dts)
        XCTAssertEqual(Self.seconds(sound.trackMayStart), cold, "cold past the minute")
        XCTAssertEqual(sound.lastOpening, .init(silence: OpeningSilence.fromCold))
        await close(sound)
        XCTAssertEqual(kept.outputs.count, 4)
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
        XCTAssertEqual(sound.lastOpening, .init(silence: 0))
        _ = await open(sound, Self.dts)
        XCTAssertEqual(kept.outputs.count, 1)
        XCTAssertGreaterThanOrEqual(Self.seconds(sound.trackMayStart) ?? 0, OpeningSilence.afterAnotherFormat, "another format's opening")
        XCTAssertEqual(sound.lastOpening, .init(silence: OpeningSilence.afterAnotherFormat))
        let counted = sound.counted
        await close(sound)
        XCTAssertGreaterThan(counted?.pieces ?? 0, 0)
        XCTAssertGreaterThanOrEqual(sound.counted?.pieces ?? 0, counted?.pieces ?? 0, "the closed stream's counters still read")
    }

    /// Two opens at once (a host's words crossing: a rebuild and a load) make one stream, never two
    /// summed on the output: the second goes on in the first's. A session that holds both opens at the
    /// route's read, the carrier's first step, lets them go together, round after round.
    func testTwoOpensAtOnceMakeOneStream() async {
        for round in 0 ..< 1000 {
            let made = Kept()
            let carrier = PassthroughCarrier(session: MeetingSession())
            let sound = ReceiverSound(carrier: carrier, makeOutput: { made.make() }, now: { made.clock })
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
    /// passed), so two verdicts end together.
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
            readers += 1
            met.broadcast()
            let until = Date().addingTimeInterval(1)
            while readers < 2, met.wait(until: until) {}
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
