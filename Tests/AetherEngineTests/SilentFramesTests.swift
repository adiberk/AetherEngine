import XCTest
import AetherLibavcodec
@testable import AetherEngine

/// The silence a receiver is sent in place of a track (`SilentFrames`, `SilentTrueHD`): each frame is
/// silence to a decoder, its header says the layout it is filed under, it packs as one whole burst of
/// its format, TrueHD's loop sent round is FFmpeg's own silent stream, and a track's silence is chosen by
/// its parameters.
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
            XCTAssertEqual(SilentFrameHeader.layout(of: [UInt8](frame), format: format), layout, "\(format) \(layout): its header")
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
            var packer = IEC61937Packer(format: format, carrier: format.shapes[0])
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

    /// A track's silence by its parameters, as the verdict reads them: the committed clips (5.1, their
    /// headers say so too) get 5.1; two channels get stereo; every other layout gets 5.1, there being no
    /// frame of it (7.1 Dolby Digital Plus, mono); DTS has the one 5.1 core frame whatever its layout.
    func testATracksSilenceIsInItsLayoutOr51() throws {
        for (clip, format) in [("passthrough-ac3", PassthroughFormat.dolbyDigital), ("passthrough-eac3", .dolbyDigitalPlus),
                               ("passthrough-dts", .dts), ("passthrough-dtshd", .dtsHD), ("passthrough-truehd", .trueHD)] {
            let first = try XCTUnwrap(PassthroughClip.packets(PassthroughClip.url("\(clip).mka")).first)
            XCTAssertEqual(SilentFrameHeader.layout(of: [UInt8](first), format: format), .surround51, clip)
            let silence = try PassthroughClip.silence("\(clip).mka", as: format)
            XCTAssertEqual(silence.layout, .surround51, clip)
            XCTAssertEqual(silence.frame, SilentFrames.frame(format, .surround51), clip)
        }
        for format in [PassthroughFormat.dolbyDigital, .dolbyDigitalPlus, .trueHD] {
            XCTAssertEqual(SilentFrames.silence(for: format, sampleRate: 48_000, channels: 2, on: .twoChannel)?.frame, SilentFrames.frame(format, .stereo))
            for channels in [1, 3, 8] {
                XCTAssertEqual(SilentFrames.silence(for: format, sampleRate: 48_000, channels: channels, on: .twoChannel)?.frame,
                               SilentFrames.frame(format, .surround51), "\(format), \(channels) channels")
            }
        }
        XCTAssertEqual(SilentFrames.silence(for: .dts, sampleRate: 48_000, channels: 2, on: .twoChannel)?.layout, .surround51, "the one DTS frame")
        XCTAssertEqual(SilentFrames.silence(for: .dtsHD, sampleRate: 48_000, channels: 8, on: .twoChannel)?.frame, SilentFrames.dts51, "the core's silence")
    }

    /// A track at a rate there is no frame of gets no silence: silence at another rate was never heard,
    /// and TrueHD's units count their time in the track's samples. A DTS track at 96 kHz by its
    /// parameters carries a 48 kHz core, which its bursts are timed by, and gets the core's silence (a
    /// DTS track at a rate that doesn't pack never reaches the silence: the verdict asks `packs` first).
    func testATrackAtARateThereIsNoFrameOfGetsNoSilence() {
        for format in PassthroughFormat.allCases {
            XCTAssertNotNil(SilentFrames.silence(for: format, sampleRate: 48_000, channels: 6, on: .twoChannel), "\(format) at 48 kHz")
        }
        XCTAssertNil(SilentFrames.silence(for: .dolbyDigital, sampleRate: 44_100, channels: 6, on: .twoChannel))
        XCTAssertNil(SilentFrames.silence(for: .dolbyDigitalPlus, sampleRate: 24_000, channels: 6, on: .twoChannel))
        XCTAssertNil(SilentFrames.silence(for: .trueHD, sampleRate: 96_000, channels: 6, on: .eightChannel))
        XCTAssertNil(SilentFrames.silence(for: .trueHD, sampleRate: 44_100, channels: 6, on: .eightChannel))
        XCTAssertEqual(SilentFrames.silence(for: .dts, sampleRate: 96_000, channels: 6, on: .twoChannel)?.frame, SilentFrames.dts51)
        XCTAssertEqual(SilentFrames.silence(for: .dtsHD, sampleRate: 96_000, channels: 6, on: .twoChannel)?.frame, SilentFrames.dts51)
    }
}
