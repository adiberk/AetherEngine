import XCTest
import CoreMedia
@testable import AetherEngine

/// What an output unit plays (`UnitRing`, `UnitOutput`'s frames): the words written, at their frames,
/// as one unbroken run; zeros only where nothing was written; no room past its capacity; and its clock
/// taken from each render's host time and the output's latency.
final class UnitRingTests: XCTestCase {
    private let carrier = Carrier.eightChannel

    private func words(_ frames: Int, _ value: UInt8) -> Data {
        Data(repeating: value, count: frames * carrier.bytesPerFrame)
    }

    private func render(_ ring: UnitRing, _ frames: Int, at seconds: Double) -> Data {
        var out = Data(count: frames * carrier.bytesPerFrame)
        out.withUnsafeMutableBytes { ring.render(into: $0.baseAddress!, frames: frames, at: CMTime(seconds: seconds, preferredTimescale: 192_000)) }
        return out
    }

    func testTheRenderPlaysTheWordsInOrderAcrossItsWrapAndZerosOnlyWhereNothingWasWritten() {
        let ring = UnitRing(carrier: carrier, seconds: 0.01, latency: .zero)
        ring.startTheClock()
        XCTAssertEqual(ring.write(words(1000, 1), at: 0), .taken)
        XCTAssertEqual(ring.write(words(900, 2), at: 1000), .taken)
        XCTAssertEqual(render(ring, 1500, at: 0), words(1000, 1) + words(500, 2))
        // Across the ring's end: the frames still come out in the order written.
        XCTAssertEqual(ring.write(words(1000, 3), at: 1900), .taken)
        XCTAssertEqual(render(ring, 1400, at: 1), words(400, 2) + words(1000, 3))
        XCTAssertEqual(ring.framesMissing, 0)
        // Starved: zeros, counted, and the clock goes on.
        XCTAssertEqual(render(ring, 100, at: 2), words(100, 0))
        XCTAssertEqual(ring.framesMissing, 100)
        XCTAssertEqual(ring.heardFrame(at: CMTime(seconds: 5, preferredTimescale: 1000)), 3000, "never past what the unit took")
    }

    /// A piece the stream let go late leaves a gap: zeros, never the words of an earlier lap.
    func testAGapBetweenTwoPiecesPlaysAsZeros() {
        let ring = UnitRing(carrier: carrier, seconds: 0.01, latency: .zero)
        ring.startTheClock()
        XCTAssertEqual(ring.write(words(1920, 7), at: 0), .taken)
        _ = render(ring, 1920, at: 0)
        XCTAssertEqual(ring.write(words(100, 4), at: 2020), .taken)
        XCTAssertEqual(render(ring, 200, at: 1), words(100, 0) + words(100, 4))
    }

    func testNothingIsTakenPastWhatTheRingHoldsAheadOfTheRender() {
        let ring = UnitRing(carrier: carrier, seconds: 0.01, latency: .zero)
        ring.startTheClock()
        XCTAssertEqual(ring.write(words(1900, 1), at: 0), .taken)
        XCTAssertEqual(ring.write(words(100, 2), at: 1900), .full, "past the capacity: refused whole")
        _ = render(ring, 100, at: 0)
        XCTAssertEqual(ring.write(words(100, 2), at: 1900), .taken, "room once the render has moved on")
    }

    /// No host time maps to a frame before the first render; after it, each render's host time and the
    /// latency place its first frame.
    func testTheClockIsTheRendersHostTimeAndTheLatency() throws {
        let ring = UnitRing(carrier: carrier, seconds: 0.01, latency: CMTime(seconds: 0.08, preferredTimescale: 1000))
        ring.startTheClock()
        XCTAssertNil(ring.hostTime(atFrame: 0))
        XCTAssertNil(ring.frame(atHostTime: .zero))
        _ = render(ring, 960, at: 10)
        _ = render(ring, 960, at: 10.005)
        let heard = try XCTUnwrap(ring.hostTime(atFrame: 960))
        XCTAssertEqual(CMTimeGetSeconds(heard), 10.085, accuracy: 1e-6)
        XCTAssertEqual(ring.frame(atHostTime: CMTime(seconds: 10.095, preferredTimescale: 192_000)), 960 + 1920)
    }

    /// The unit's hardware side plays the words untouched only at the carrier's own rate and channels.
    func testTheUnitPlaysTheWordsOnlyWhereItsHardwareSideIsTheCarriersShape() {
        var hardware = UnitOutput.format(carrier)
        XCTAssertTrue(UnitOutput.playsUntouched(hardware, carrier))
        hardware.mChannelsPerFrame = 2
        XCTAssertFalse(UnitOutput.playsUntouched(hardware, carrier))
        hardware = UnitOutput.format(carrier)
        hardware.mSampleRate = 48_000
        XCTAssertFalse(UnitOutput.playsUntouched(hardware, carrier))
        XCTAssertEqual(UnitOutput.format(carrier).mBytesPerFrame, 16)
    }

    /// A piece whose start the render has already passed is refused whole, as late: never copied from its
    /// middle, so no burst's tail plays after zeros.
    func testAPieceTheRenderHasPassedIsRefusedWholeAsLate() {
        let ring = UnitRing(carrier: carrier, seconds: 0.01, latency: .zero)
        ring.startTheClock()
        XCTAssertEqual(ring.write(words(100, 1), at: 0), .taken)
        _ = render(ring, 300, at: 0)
        XCTAssertEqual(ring.write(words(100, 2), at: 250), .late)
        XCTAssertEqual(render(ring, 100, at: 1), words(100, 0), "nothing of the late piece")
        XCTAssertEqual(ring.write(words(100, 3), at: 400), .taken)
        XCTAssertEqual(ring.write(words(100, 4), at: 450), .failed("a piece handed over frames already written, at frame 450"))
    }

    /// The frame counted as played is the one heard: the frames the unit has taken less the output's
    /// latency, never past what it took, never back, and still while no render comes.
    func testThePlayedFrameIsTheFrameHeard() {
        let ring = UnitRing(carrier: carrier, seconds: 0.01, latency: CMTime(seconds: 0.005, preferredTimescale: 1000))
        ring.startTheClock()
        XCTAssertEqual(ring.heardFrame(at: CMTime(seconds: 10, preferredTimescale: 1000)), 0)
        _ = render(ring, 1920, at: 10)
        XCTAssertEqual(ring.heardFrame(at: CMTime(seconds: 10.004, preferredTimescale: 1000)), 0, "inside the latency: nothing heard")
        XCTAssertEqual(ring.heardFrame(at: CMTime(seconds: 10.0075, preferredTimescale: 10000)), 480)
        XCTAssertEqual(ring.heardFrame(at: CMTime(seconds: 11, preferredTimescale: 1000)), 1920, "no render since: it stands at what was taken")
        XCTAssertEqual(ring.heardFrame(at: CMTime(seconds: 10.006, preferredTimescale: 1000)), 1920, "never back")
    }

    /// A render the unit gives no host time to goes on from the last render's place by the frames taken:
    /// the clock never steps back.
    func testARenderWithNoHostTimeGoesOnFromTheLastOnesPlace() throws {
        let ring = UnitRing(carrier: carrier, seconds: 0.01, latency: .zero)
        ring.startTheClock()
        _ = render(ring, 960, at: 10)
        var out = Data(count: 960 * carrier.bytesPerFrame)
        out.withUnsafeMutableBytes { ring.render(into: $0.baseAddress!, frames: 960, at: nil) }
        let heard = try XCTUnwrap(ring.hostTime(atFrame: 960))
        XCTAssertEqual(CMTimeGetSeconds(heard), 10.005, accuracy: 1e-9)
    }

    /// Before its clock starts (the output unit's first run, stopped about 60 ms in so its clock device
    /// can be set), a render plays zeros and takes nothing: no frame read, no clock, nothing counted
    /// missing, so the first burst is still whole, from its first frame, once the clock starts.
    func testBeforeTheClockStartsARenderPlaysZerosAndTakesNothing() {
        let ring = UnitRing(carrier: carrier, seconds: 0.05, latency: .zero)
        XCTAssertEqual(ring.write(words(3840, 5), at: 0), .taken)
        XCTAssertEqual(render(ring, 1000, at: 0), words(1000, 0))
        XCTAssertEqual(render(ring, 1000, at: 0.005), words(1000, 0))
        XCTAssertNil(ring.frame(atHostTime: CMTime(seconds: 1, preferredTimescale: 1000)))
        XCTAssertEqual(ring.heardFrame(at: CMTime(seconds: 1, preferredTimescale: 1000)), 0)
        XCTAssertEqual(ring.framesMissing, 0)
        XCTAssertEqual(ring.write(words(3840, 6), at: 3840), .taken, "nothing late: the clock hasn't moved")
        ring.startTheClock()
        XCTAssertEqual(render(ring, 3840, at: 1), words(3840, 5), "the first burst whole")
        XCTAssertEqual(ring.frame(atHostTime: CMTime(seconds: 1, preferredTimescale: 1000)), 0)
    }
}
