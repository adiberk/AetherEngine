import XCTest
import AetherLibavcodec
@testable import AetherEngine

/// The passthrough packer against FFmpeg's `spdif` muxer, byte for byte, on the clips
/// `Scripts/make-passthrough-fixtures.sh` makes (skipped when they are absent), and the rules the
/// player leans on: TrueHD four times tighter on the carrier, DTS's core-only fallback, E-AC-3's
/// grouping, the carrier's verdict, the clock, and which formats go out.
final class IEC61937PackerTests: XCTestCase {

    private static func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Fixtures").appendingPathComponent(name)
    }

    /// Every audio packet of `url`, packed, as one byte run.
    private static func packed(_ url: URL, as format: PassthroughFormat, room: Int = MATFramer.roomOnTheCarrier) throws -> Data {
        let demuxer = Demuxer()
        try demuxer.open(url: url)
        defer { demuxer.close() }
        let audio = demuxer.firstAudioStreamIndexByType
        var packer = IEC61937Packer(format: format, trueHDRoom: room)
        var out = Data()
        while let packet = try demuxer.readPacket() {
            if packet.pointee.stream_index == audio, let data = packet.pointee.data {
                for burst in packer.pack(UnsafeRawBufferPointer(start: data, count: Int(packet.pointee.size))) { out.append(burst) }
            }
            var p: UnsafeMutablePointer<AVPacket>? = packet
            trackedPacketFree(&p)
        }
        return out
    }

    private func assertMatchesFFmpeg(_ ours: Data, _ reference: Data, file: StaticString = #filePath, line: UInt = #line) {
        guard ours != reference else { return }
        let first = zip(ours, reference).enumerated().first { $0.element.0 != $0.element.1 }?.offset ?? min(ours.count, reference.count)
        let near = { (d: Data) in d.subdata(in: max(0, first - 8)..<min(d.count, first + 24)).map { String(format: "%02x", $0) }.joined() }
        XCTFail("\(ours.count) bytes against FFmpeg's \(reference.count); first difference at byte \(first): ours \(near(ours)), FFmpeg's \(near(reference))", file: file, line: line)
    }

    private func clip(_ name: String) throws -> (source: URL, reference: Data) {
        let source = Self.fixture("\(name).mka")
        guard FileManager.default.fileExists(atPath: source.path),
              let reference = try? Data(contentsOf: Self.fixture("\(name).spdif")) else {
            throw XCTSkip("run Scripts/make-passthrough-fixtures.sh first")
        }
        return (source, reference)
    }

    // MARK: - Against FFmpeg

    func testDolbyDigitalPlusIsPackedAsFFmpegPacksIt() throws {
        let clip = try clip("passthrough-eac3")
        assertMatchesFFmpeg(try Self.packed(clip.source, as: .dolbyDigitalPlus), clip.reference)
    }

    func testDTSIsPackedAsFFmpegsTypeIVAt192kHz() throws {
        let clip = try clip("passthrough-dts")
        assertMatchesFFmpeg(try Self.packed(clip.source, as: .dts), clip.reference)
    }

    func testTrueHDAtTheStandardRoomIsPackedAsFFmpegPacksIt() throws {
        let clip = try clip("passthrough-truehd")
        assertMatchesFFmpeg(try Self.packed(clip.source, as: .trueHD, room: MATFramer.standardRoom), clip.reference)
    }

    /// Real films' tracks (never committed): every `.mka` in `AETHER_PASSTHROUGH_FILMS`, against
    /// Homebrew's FFmpeg run on the same file. TrueHD only at the standard room, which FFmpeg knows.
    func testFilmsArePackedAsFFmpegPacksThem() throws {
        guard let folder = ProcessInfo.processInfo.environment["AETHER_PASSTHROUGH_FILMS"] else {
            throw XCTSkip("set AETHER_PASSTHROUGH_FILMS to a folder of .mka clips")
        }
        let ffmpeg = "/opt/homebrew/bin/ffmpeg"
        let names = try FileManager.default.contentsOfDirectory(atPath: folder).filter { $0.hasSuffix(".mka") }.sorted()
        var compared = 0
        for name in names {
            let source = URL(fileURLWithPath: folder).appendingPathComponent(name)
            let demuxer = Demuxer()
            try demuxer.open(url: source)
            let codec = demuxer.stream(at: demuxer.firstAudioStreamIndexByType)?.pointee.codecpar.pointee.codec_id ?? AV_CODEC_ID_NONE
            demuxer.close()
            guard let format = PassthroughFormat.of(codecID: codec) else { continue }
            let reference = FileManager.default.temporaryDirectory.appendingPathComponent("\(name).spdif")
            let run = Process()
            run.executableURL = URL(fileURLWithPath: ffmpeg)
            run.arguments = ["-hide_banner", "-loglevel", "fatal", "-y", "-i", source.path, "-map", "0:a:0", "-c:a", "copy", "-f", "spdif"]
                + (format == .dts ? ["-dtshd_rate", "192000"] : []) + [reference.path]
            try run.run()
            run.waitUntilExit()
            XCTAssertEqual(run.terminationStatus, 0, name)
            let ours = try Self.packed(source, as: format, room: MATFramer.standardRoom)
            assertMatchesFFmpeg(ours, try Data(contentsOf: reference))
            try? FileManager.default.removeItem(at: reference)
            compared += 1
        }
        XCTAssertGreaterThan(compared, 0, "no clip of a passed-through format in \(folder)")
    }

    // MARK: - TrueHD on the carrier

    func testTrueHDOnTheCarrierHoldsFourTimesTheUnitsAFrame() throws {
        let clip = try clip("passthrough-truehd")
        let tight = try Self.packed(clip.source, as: .trueHD)
        // One second at 1/1200 s a unit: 1200 units, 96 to a frame on the carrier against 24.
        XCTAssertEqual(tight.count % MATFramer.burstBytes, 0)
        let frames = tight.count / MATFramer.burstBytes
        XCTAssertTrue((12...13).contains(frames), "\(frames) frames for a second")
        XCTAssertTrue((48...51).contains(clip.reference.count / MATFramer.burstBytes), "FFmpeg's standard frames: four times as many")
        for k in 0..<frames {
            let burst = tight.subdata(in: (k * MATFramer.burstBytes)..<((k + 1) * MATFramer.burstBytes))
            XCTAssertEqual(Array(burst.prefix(8)), [0x72, 0xF8, 0x1F, 0x4E, 0x16, 0x00, 0xF0, 0xEF], "burst \(k)'s preamble")
            // MAT's start code at the frame's head, word-swapped as the carrier carries it.
            XCTAssertEqual(Array(burst[8..<12]), [0x9E, 0x07, 0x03, 0x00], "burst \(k)'s start code")
        }
    }

    // MARK: - Rules no fixture shows

    /// A DTS core frame of 512 samples at 48 kHz: NBLKS 15, FSIZE `size` - 1, SFREQ 13.
    private static func dtsFrame(coreSize: Int, total: Int) -> [UInt8] {
        let fsize = coreSize - 1
        var frame = [UInt8](repeating: 0, count: total)
        frame[0...3] = [0x7F, 0xFE, 0x80, 0x01]
        let nblks = 15
        frame[4] = UInt8(0x80 | 0x7C | (nblks >> 6))          // FTYPE 1, SHORT 31, CPF 0, NBLKS's top bit
        frame[5] = UInt8((nblks & 0x3F) << 2 | (fsize >> 12))
        frame[6] = UInt8((fsize >> 4) & 0xFF)
        frame[7] = UInt8((fsize & 0x0F) << 4)
        frame[8] = UInt8(13 << 2)
        return frame
    }

    func testAnOverflowingDTSFrameSendsItsCoreForAMinute() {
        var packer = IEC61937Packer(format: .dts)
        let big = Self.dtsFrame(coreSize: 1006, total: 9000)   // past the 8,192-byte burst
        let bursts = big.withUnsafeBytes { packer.pack($0) }
        XCTAssertEqual(bursts.count, 1)
        XCTAssertEqual(bursts[0].count, 8192)
        // The inner length (after the ten-byte start code), word-swapped: the core's 1,006 bytes.
        XCTAssertEqual(Int(bursts[0][19]) << 8 | Int(bursts[0][18]), 1006)
        // A frame that would fit is still cut to its core while the minute runs.
        let fits = Self.dtsFrame(coreSize: 1006, total: 4000)
        let next = fits.withUnsafeBytes { packer.pack($0) }
        XCTAssertEqual(Int(next[0][19]) << 8 | Int(next[0][18]), 1006)
        packer.reset()
        let after = fits.withUnsafeBytes { packer.pack($0) }
        XCTAssertEqual(Int(after[0][19]) << 8 | Int(after[0][18]), 4000)
    }

    func testAnEAC3FrameOfOneBlockWaitsForFiveMore() {
        var packer = IEC61937Packer(format: .dolbyDigitalPlus)
        var frame = [UInt8](repeating: 0, count: 64)
        frame[0...1] = [0x0B, 0x77]
        frame[4] = 0x00              // fscod 0, numblkscod 0: one block
        frame[5] = 16 << 3           // bsid 16
        for k in 1...5 {
            XCTAssertTrue(frame.withUnsafeBytes { packer.pack($0) }.isEmpty, "frame \(k) waits")
        }
        let burst = frame.withUnsafeBytes { packer.pack($0) }
        XCTAssertEqual(burst.count, 1)
        XCTAssertEqual(burst[0].count, 6144 * 4)
        XCTAssertEqual(Int(burst[0][7]) << 8 | Int(burst[0][6]), 6 * 64, "the payload length in bytes")
    }

    func testAPayloadOfAnOddLengthEndsOnTheHighByteOfItsLastWord() throws {
        let payload: [UInt8] = [0x01, 0x02, 0x03]
        let burst = try XCTUnwrap(payload.withUnsafeBytes { IEC61937Packer.burst(dataType: 1, lengthCode: 24, payload: $0, period: 32) })
        XCTAssertEqual(Array(burst[8..<12]), [0x02, 0x01, 0x00, 0x03])
        XCTAssertEqual(burst.count, 32)
    }

    // MARK: - The carrier, the clock and the formats

    func testTheCarrierIsRefusedWhenEverythingGoesOutAsDolbyMAT() {
        XCTAssertEqual(PassthroughCarrier.verdict(grantedRate: 192_000, outputChannels: 2, ioBufferDuration: 0.0053), .held)
        XCTAssertEqual(PassthroughCarrier.verdict(grantedRate: 48_000, outputChannels: 32, ioBufferDuration: 0.0200), .refused(.outputWrapsInDolbyMAT))
        XCTAssertEqual(PassthroughCarrier.verdict(grantedRate: 96_000, outputChannels: 2, ioBufferDuration: 0.0107),
                       .refused(.outputRefused(sampleRate: 96_000, channels: 2)))
    }

    func testBurstsAreLaidEndToEndFromTheFirstPacketAndFollowAJump() {
        var clock = PassthroughClock()
        XCTAssertNil(clock.place(frames: 2048), "no time before a stamped packet")
        clock.fed(at: 192_000)
        XCTAssertEqual(clock.place(frames: 2048)?.start, 192_000)
        clock.fed(at: 194_048)
        XCTAssertEqual(clock.place(frames: 2048)?.start, 194_048)
        // The source skips two seconds: the line follows it.
        clock.fed(at: 580_000)
        let moved = clock.place(frames: 2048)
        XCTAssertEqual(moved?.moved, true)
        XCTAssertEqual(moved?.start, 580_000 - 2048)
    }

    func testOnlyConfirmedFormatsGoOutAndDolbyDigitalNever() {
        let choice = AudioPassthrough(formats: [.dts, .trueHD])
        XCTAssertEqual(choice.sends(codecID: AV_CODEC_ID_DTS), .dts)
        XCTAssertEqual(choice.sends(codecID: AV_CODEC_ID_TRUEHD), .trueHD)
        XCTAssertNil(choice.sends(codecID: AV_CODEC_ID_EAC3))
        XCTAssertNil(AudioPassthrough(formats: Set(PassthroughFormat.allCases)).sends(codecID: AV_CODEC_ID_AC3))
    }
}
