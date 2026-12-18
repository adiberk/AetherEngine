import XCTest
import AetherLibavcodec
@testable import AetherEngine

/// The silence a receiver is sent in place of a track (`SilentFrames`, `SilentTrueHD`): each frame is
/// silence to a decoder, its header says the layout it is filed under, it packs as one whole burst of
/// its format, TrueHD's loop sent round is FFmpeg's own silent stream, and a track's layout is read from
/// its first frame.
final class SilentFramesTests: XCTestCase {
    private static let filed: [(PassthroughFormat, SilentFrames.Layout)] = [
        (.dolbyDigital, .surround51), (.dolbyDigital, .stereo),
        (.dolbyDigitalPlus, .surround51), (.dolbyDigitalPlus, .stereo),
        (.dts, .surround51),
        (.trueHD, .surround51), (.trueHD, .stereo),
    ]

    /// -90 dBFS.
    private static let silent: Float = 3.2e-5

    func testEveryFrameIsSilenceInTheLayoutItIsFiledUnder() throws {
        for (format, layout) in Self.filed {
            let frame = SilentFrames.frame(format, layout)
            XCTAssertEqual(SilentFrames.layout(of: [UInt8](frame), format: format), layout, "\(format) \(layout): its header")
            let packets: [Data]
            if format == .trueHD {
                var units = SilentTrueHD(loop: frame, timing: 0)
                packets = (0..<1200).map { _ in units.nextUnit() }
            } else {
                packets = Array(repeating: frame, count: 8)
            }
            let decoded = try DecodedSound(format, packets)
            XCTAssertEqual(decoded.channels, layout == .stereo ? 2 : 6, "\(format) \(layout): channels")
            XCTAssertGreaterThan(decoded.samples, 0, "\(format) \(layout): decoded")
            if format == .dts || format == .trueHD {
                XCTAssertEqual(decoded.loudest, 0, "\(format) \(layout): exact zeros")
            } else {
                XCTAssertLessThan(decoded.loudest, Self.silent, "\(format) \(layout): below -90 dBFS")
            }
        }
    }

    func testEveryFramePacksAsOneWholeBurstOfItsFormat() {
        let types: [PassthroughFormat: UInt8] = [.dolbyDigital: 1, .dolbyDigitalPlus: 21, .dts: 17]
        for (format, layout) in Self.filed where format != .trueHD {
            let frame = SilentFrames.frame(format, layout)
            var packer = IEC61937Packer(format: format)
            let bursts = frame.withUnsafeBytes { packer.pack($0).bursts }
            XCTAssertEqual(bursts.count, 1, "\(format) \(layout): one frame, one burst")
            guard let burst = bursts.first else { continue }
            XCTAssertEqual(Array(burst.prefix(5)), [0x72, 0xF8, 0x1F, 0x4E, types[format]!], "\(format) \(layout): its preamble")
            XCTAssertGreaterThan(burst.count, frame.count + 8, "\(format) \(layout): the payload whole inside its period")
        }
    }

    func testTrueHDsLoopSentRoundIsFFmpegsSilentStreamByteForByte() throws {
        for (layout, name) in [(SilentFrames.Layout.surround51, "silence-truehd-51.thd"), (.stereo, "silence-truehd-stereo.thd")] {
            let ffmpegs = PassthroughClip.units(try Data(contentsOf: PassthroughClip.url(name)))
            XCTAssertEqual(ffmpegs.count, 1200, name)
            // The loop is FFmpeg's units 32 to 47; from unit 48 on, sent round, it is FFmpeg's stream.
            let first = Int(ffmpegs[48][ffmpegs[48].startIndex + 2]) << 8 | Int(ffmpegs[48][ffmpegs[48].startIndex + 3])
            var units = SilentTrueHD(loop: SilentFrames.frame(.trueHD, layout), timing: first)
            let differing = ffmpegs[48...].filter { $0 != units.nextUnit() }.count
            XCTAssertEqual(differing, 0, "\(name): units not FFmpeg's, of \(ffmpegs.count - 48)")
        }
    }

    func testATracksLayoutIsReadFromItsFirstFrame() throws {
        for (clip, format) in [("passthrough-ac3", PassthroughFormat.dolbyDigital), ("passthrough-eac3", .dolbyDigitalPlus),
                               ("passthrough-dts", .dts), ("passthrough-dtshd", .dts), ("passthrough-truehd", .trueHD)] {
            let first = try XCTUnwrap(PassthroughClip.packets(PassthroughClip.url("\(clip).mka")).first)
            let silence = SilentFrames.silence(for: format, like: first)
            XCTAssertEqual(silence.layout, .surround51, clip)
            XCTAssertTrue(silence.isTracksOwnLayout, clip)
            XCTAssertEqual(silence.frame, SilentFrames.frame(format, .surround51), clip)
        }
        let stereo = SilentFrames.silence(for: .dolbyDigitalPlus, like: SilentFrames.dolbyDigitalPlusStereo)
        XCTAssertEqual(stereo.frame, SilentFrames.dolbyDigitalPlusStereo)
        XCTAssertTrue(stereo.isTracksOwnLayout)

        // A 7.1 Dolby Digital Plus packet: an independent 5.1 frame and a dependent frame (strmtyp 1)
        // after it with the other two channels. There is no 7.1 frame: 5.1 stands in, said so.
        var dependent = [UInt8](SilentFrames.dolbyDigitalPlusStereo)
        dependent[2] = dependent[2] & 0x3F | 0x40
        let sevenOne = SilentFrames.silence(for: .dolbyDigitalPlus, like: SilentFrames.dolbyDigitalPlus51 + Data(dependent))
        XCTAssertEqual(sevenOne.frame, SilentFrames.dolbyDigitalPlus51)
        XCTAssertFalse(sevenOne.isTracksOwnLayout, "a dependent frame carries more channels than 5.1")

        // A stereo DTS core (AMODE 2): only the 5.1 frame exists.
        var dtsStereo = [UInt8](SilentFrames.dts51)
        dtsStereo[7] = dtsStereo[7] & 0xF0
        dtsStereo[8] = dtsStereo[8] & 0x3F | 0x80
        XCTAssertFalse(SilentFrames.silence(for: .dts, like: Data(dtsStereo)).isTracksOwnLayout)
    }
}
