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
        XCTAssertEqual(ring.capacity, 1920)
        XCTAssertTrue(ring.write(words(1000, 1), at: 0))
        XCTAssertTrue(ring.write(words(900, 2), at: 1000))
        XCTAssertEqual(render(ring, 1500, at: 0), words(1000, 1) + words(500, 2))
        // Across the ring's end: the frames still come out in the order written.
        XCTAssertTrue(ring.write(words(1000, 3), at: 1900))
        XCTAssertEqual(render(ring, 1400, at: 1), words(400, 2) + words(1000, 3))
        XCTAssertEqual(ring.framesMissing, 0)
        // Starved: zeros, counted, and the clock goes on.
        XCTAssertEqual(render(ring, 100, at: 2), words(100, 0))
        XCTAssertEqual(ring.framesMissing, 100)
        XCTAssertEqual(ring.playedFrame, 3000)
    }

    /// A piece the stream let go late leaves a gap: zeros, never the words of an earlier lap.
    func testAGapBetweenTwoPiecesPlaysAsZeros() {
        let ring = UnitRing(carrier: carrier, seconds: 0.01, latency: .zero)
        XCTAssertTrue(ring.write(words(1920, 7), at: 0))
        _ = render(ring, 1920, at: 0)
        XCTAssertTrue(ring.write(words(100, 4), at: 2020))
        XCTAssertEqual(render(ring, 200, at: 1), words(100, 0) + words(100, 4))
    }

    func testNothingIsTakenPastWhatTheRingHoldsAheadOfTheRender() {
        let ring = UnitRing(carrier: carrier, seconds: 0.01, latency: .zero)
        XCTAssertTrue(ring.write(words(1900, 1), at: 0))
        XCTAssertFalse(ring.write(words(100, 2), at: 1900), "past the capacity: refused whole")
        _ = render(ring, 100, at: 0)
        XCTAssertTrue(ring.write(words(100, 2), at: 1900), "room once the render has moved on")
    }

    /// No host time maps to a frame before the first render; after it, each render's host time and the
    /// latency place its first frame.
    func testTheClockIsTheRendersHostTimeAndTheLatency() throws {
        let ring = UnitRing(carrier: carrier, seconds: 0.01, latency: CMTime(seconds: 0.08, preferredTimescale: 1000))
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
}
