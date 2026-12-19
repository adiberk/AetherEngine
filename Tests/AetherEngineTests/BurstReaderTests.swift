import XCTest
@testable import AetherEngine

/// `BurstReader` judges every stream the line makes, so it is held to each rule it reads: carriers made
/// by hand around one real burst (Dolby Digital Plus silence, 6,144 frames), each breaking one rule and
/// read back with that one fault. Pause bursts are taken only as a cold opening: an even run before the
/// stream's first burst.
final class BurstReaderTests: XCTestCase {
    private static let burst: Data = {
        var packer = IEC61937Packer(format: .dolbyDigitalPlus)
        return SilentFrames.dolbyDigitalPlus51.withUnsafeBytes { packer.pack($0).bursts[0] }
    }()
    /// The preamble and a third of the payload, ending on a frame.
    private static let cut = burst.prefix(IEC61937Packer.preambleBytes + 1024)

    /// Pause bursts as a cold opening sends them, one every `BurstLine.pauseBurstFrames`.
    private static func pauses(count: Int) -> Data {
        Data((0..<count).flatMap { _ in IEC61937Packer.pauseBurst(periodFrames: BurstLine.pauseBurstFrames) })
    }

    func testEachBrokenRuleIsReadAsItsFault() {
        let burst = Self.burst
        let pauseBytes = BurstLine.pauseBurstFrames * IEC61937Packer.bytesPerFrame
        // A pause burst (data type 3, no payload) in the zeros after a whole burst's payload.
        var paused = burst
        paused.replaceSubrange(4096..<4104, with: [0x72, 0xF8, 0x1F, 0x4E, 0x03, 0x00, 0x00, 0x00])
        var spoken = burst
        spoken[burst.count - 2] = 0x01

        let cases: [(String, Data, String?)] = [
            ("two whole bursts", burst + burst, nil),
            ("a burst missing", burst + Data(count: burst.count) + burst, "frames after the last burst's start"),
            ("a payload cut by the next burst's preamble", burst + Self.cut + burst, "cut by a preamble"),
            ("a pause burst after a burst", paused + burst, "a pause burst"),
            ("pause bursts opening a stream", Self.pauses(count: 8) + burst + burst, nil),
            ("a gap in the opening's pause bursts", Self.pauses(count: 4) + Data(count: 4 * pauseBytes) + Self.pauses(count: 4) + burst,
             "a gap in the opening's pause bursts"),
            ("a gap after the opening's pause bursts", Self.pauses(count: 8) + Data(count: 4 * pauseBytes) + burst,
             "a gap in the opening's pause bursts"),
            ("words between bursts that aren't zeros", spoken + burst, "aren't zeros"),
            ("a carrier that doesn't start on a preamble", Data(count: IEC61937Packer.bytesPerFrame) + burst, "doesn't start on a preamble"),
            ("a stream closed inside a payload", burst + Self.cut, "cut short at the end"),
        ]
        for (name, carrier, fault) in cases {
            let faults = BurstReader(carrier).faults
            if let fault {
                XCTAssertEqual(faults.count, 1, "\(name): \(faults)")
                XCTAssertTrue(faults.first?.contains(fault) ?? false, "\(name): \(faults)")
            } else {
                XCTAssertEqual(faults, [], name)
            }
        }
    }

    /// A cut payload's burst isn't listed, and the burst that cut it is read from its own preamble, so
    /// what follows is judged too.
    func testTheBurstThatCutAPayloadIsReadFromItsPreamble() {
        let period = Self.burst.count / IEC61937Packer.bytesPerFrame
        let reader = BurstReader(Self.burst + Self.cut + Self.burst)
        XCTAssertEqual(reader.bursts.map(\.start), [0, period + Self.cut.count / IEC61937Packer.bytesPerFrame])
    }
}
