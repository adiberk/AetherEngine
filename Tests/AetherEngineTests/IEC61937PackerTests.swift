import XCTest
import CryptoKit
import AetherLibavcodec
@testable import AetherEngine

/// The passthrough packer against FFmpeg's `spdif` muxer, byte for byte, on the clips committed in
/// `PassthroughClips/` (made by `Scripts/make-passthrough-fixtures.sh`, which keeps FFmpeg's output as
/// its SHA-256 and size), and the rules the player leans on: TrueHD four times tighter on the carrier,
/// Dolby Digital at four times its period, DTS's core-only fallback, E-AC-3's grouping, what may be
/// sent (the track's verdict), and the clock the line lays whole bursts by.
final class IEC61937PackerTests: XCTestCase {

    /// A committed clip and FFmpeg's packing of it, as its SHA-256 and size. Missing is a failure.
    private func clip(_ name: String, file: StaticString = #filePath, line: UInt = #line) throws -> (source: URL, sha256: String, size: Int) {
        let source = PassthroughClip.url("\(name).mka")
        let sums = try String(contentsOf: PassthroughClip.url("spdif.sha256"), encoding: .utf8)
        let entry = try XCTUnwrap(sums.split(separator: "\n").map { $0.split(separator: " ") }.first { $0.count == 3 && $0[2] == name },
                                  "\(name) is missing from spdif.sha256", file: file, line: line)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path), "\(name).mka is missing", file: file, line: line)
        return (source, String(entry[0]), try XCTUnwrap(Int(entry[1])))
    }

    private static func pack(_ packets: [Data], as format: PassthroughFormat, room: Int = MATFramer.roomOnTheCarrier) -> [Data] {
        var packer = IEC61937Packer(format: format, trueHDRoom: room)
        return packets.flatMap { packet in packet.withUnsafeBytes { packer.pack($0).bursts } }
    }

    private func assertIsFFmpegs(_ ours: Data, _ clip: (source: URL, sha256: String, size: Int), file: StaticString = #filePath, line: UInt = #line) {
        let digest = SHA256.hash(data: ours).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(ours.count, clip.size, "bytes against FFmpeg's", file: file, line: line)
        XCTAssertEqual(digest, clip.sha256, "not FFmpeg's bytes: run Scripts/make-passthrough-fixtures.sh's ffmpeg line by hand to see where they part", file: file, line: line)
    }

    // MARK: - Against FFmpeg

    func testDolbyDigitalIsFFmpegsBurstInFourTimesItsPeriod() throws {
        let clip = try clip("passthrough-ac3")
        let bursts = Self.pack(try PassthroughClip.packets(clip.source), as: .dolbyDigital)
        XCTAssertFalse(bursts.isEmpty)
        let standard = IEC61937Packer.ac3Period / 4
        var asFFmpegPacks = Data()
        for (k, burst) in bursts.enumerated() {
            XCTAssertEqual(burst.count, IEC61937Packer.ac3Period, "burst \(k): an AC-3 frame's 32 ms at 192 kHz")
            XCTAssertTrue(burst[standard...].allSatisfy { $0 == 0 }, "burst \(k): zeros after the standard period")
            asFFmpegPacks.append(burst.prefix(standard))
        }
        assertIsFFmpegs(asFFmpegPacks, clip)
    }

    func testDolbyDigitalPlusIsPackedAsFFmpegPacksIt() throws {
        let clip = try clip("passthrough-eac3")
        assertIsFFmpegs(Self.pack(try PassthroughClip.packets(clip.source), as: .dolbyDigitalPlus).reduce(Data(), +), clip)
    }

    func testDTSIsPackedAsFFmpegsTypeIVAt192kHz() throws {
        let clip = try clip("passthrough-dts")
        assertIsFFmpegs(Self.pack(try PassthroughClip.packets(clip.source), as: .dts).reduce(Data(), +), clip)
    }

    func testDTSHDGoesWholeInEachBurstAsFFmpegSendsIt() throws {
        let clip = try clip("passthrough-dtshd")
        let packets = try PassthroughClip.packets(clip.source)
        XCTAssertTrue(packets.allSatisfy { $0.count > 2048 && $0.range(of: Data([0x64, 0x58, 0x20, 0x25])) != nil },
                      "each packet carries its extension substream")
        let bursts = Self.pack(packets, as: .dtsHD)
        // The inner length (after the ten-byte start code), word-swapped: the whole HD frame.
        XCTAssertEqual(Int(bursts[0][19]) << 8 | Int(bursts[0][18]), packets[0].count)
        assertIsFFmpegs(bursts.reduce(Data(), +), clip)
    }

    func testTrueHDAtTheStandardRoomIsPackedAsFFmpegPacksIt() throws {
        let clip = try clip("passthrough-truehd")
        assertIsFFmpegs(Self.pack(try PassthroughClip.packets(clip.source), as: .trueHD, room: MATFramer.standardRoom).reduce(Data(), +), clip)
    }

    /// Real films' tracks (never committed): every `.mka` in `AETHER_PASSTHROUGH_FILMS`, against
    /// Homebrew's FFmpeg run on the same file. TrueHD only at the standard room, which FFmpeg knows;
    /// Dolby Digital by each burst's first quarter, its period being ours alone. The committed clips
    /// are what always runs.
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
            let par = demuxer.stream(at: demuxer.firstAudioStreamIndexByType)?.pointee.codecpar.pointee
            demuxer.close()
            guard let par, let format = PassthroughFormat.of(codecID: par.codec_id, profile: par.profile) else { continue }
            let reference = FileManager.default.temporaryDirectory.appendingPathComponent("\(name).spdif")
            let run = Process()
            run.executableURL = URL(fileURLWithPath: ffmpeg)
            run.arguments = ["-hide_banner", "-loglevel", "fatal", "-y", "-i", source.path, "-map", "0:a:0", "-c:a", "copy", "-f", "spdif"]
                + (format.isDTS ? ["-dtshd_rate", "192000"] : []) + [reference.path]
            try run.run()
            run.waitUntilExit()
            XCTAssertEqual(run.terminationStatus, 0, name)
            let bursts = Self.pack(try PassthroughClip.packets(source), as: format, room: MATFramer.standardRoom)
            let ours = format == .dolbyDigital ? bursts.map { $0.prefix(IEC61937Packer.ac3Period / 4) }.reduce(Data(), +) : bursts.reduce(Data(), +)
            XCTAssertEqual(ours, try Data(contentsOf: reference), name)
            try? FileManager.default.removeItem(at: reference)
            compared += 1
        }
        XCTAssertGreaterThan(compared, 0, "no clip of a passed-through format in \(folder)")
    }

    // MARK: - TrueHD on the carrier

    /// A burst's payload with its words put back in the source's byte order.
    private static func matFrame(_ burst: Data) -> [UInt8] {
        var frame = [UInt8](repeating: 0, count: MATFramer.frameBytes)
        for i in stride(from: 0, to: MATFramer.frameBytes, by: 2) {
            frame[i] = burst[8 + i + 1]
            frame[i + 1] = burst[8 + i]
        }
        return frame
    }

    func testTrueHDOnTheCarrierHoldsFourTimesTheUnitsInOrderWithTheCodesInPlace() throws {
        let clip = try clip("passthrough-truehd")
        let packets = try PassthroughClip.packets(clip.source)
        let tight = Self.pack(packets, as: .trueHD)
        // Half a second at 1/1200 s a unit: 600 units, 96 to a frame on the carrier against FFmpeg's 24.
        XCTAssertTrue((6...7).contains(tight.count), "\(tight.count) frames for half a second")
        XCTAssertTrue((24...26).contains(clip.size / MATFramer.burstBytes), "FFmpeg's standard frames: four times as many")
        let start: [UInt8] = [0x07, 0x9E, 0x00, 0x03]
        let middle: [UInt8] = [0xC3, 0xC1, 0x42, 0x49]
        let end: [UInt8] = [0xC3, 0xC2, 0xC0, 0xC4]
        var stream: [UInt8] = []
        for (k, burst) in tight.enumerated() {
            XCTAssertEqual(burst.count, MATFramer.burstBytes)
            XCTAssertEqual(Array(burst.prefix(8)), [0x72, 0xF8, 0x1F, 0x4E, 0x16, 0x00, 0xF0, 0xEF], "burst \(k)'s preamble")
            let frame = Self.matFrame(burst)
            XCTAssertEqual(Array(frame[0..<4]), start, "frame \(k)'s start code at 0")
            XCTAssertEqual(Array(frame[30_708..<30_712]), middle, "frame \(k)'s middle code at 30,708")
            XCTAssertEqual(Array(frame[61_408..<61_412]), end, "frame \(k)'s end code at 61,408")
            stream += frame[20..<30_708] + frame[30_720..<61_408]
        }
        // Every unit of the source, in order, with nothing but padding between, until the last frame
        // closed (the units after it are still gathering).
        var cursor = 0
        var found = 0
        for unit in packets.flatMap(PassthroughClip.units) {
            guard let at = stream[cursor...].firstRange(of: Array(unit))?.lowerBound else { break }
            XCTAssertTrue(stream[cursor..<at].allSatisfy { $0 == 0 }, "unit \(found): only padding before it")
            cursor = at + unit.count
            found += 1
        }
        XCTAssertGreaterThan(found, 96 * (tight.count - 1), "the units of every closed frame, in order")
    }

    func testAJumpInTrueHDsTimingIsLaidOnWithoutPadding() throws {
        let clip = try clip("passthrough-truehd")
        let units = try PassthroughClip.packets(clip.source).flatMap(PassthroughClip.units)
        // From unit 300 on, the units say they play 3,000 samples later (a damaged stretch skipped):
        // at the standard room that would be 192,000 bytes of padding, three frames of silence.
        let jumped = units.enumerated().map { k, unit -> Data in
            guard k >= 300 else { return unit }
            var unit = unit
            let timing = (Int(unit[unit.startIndex + 2]) << 8 | Int(unit[unit.startIndex + 3]) + 3000) & 0xFFFF
            unit[unit.startIndex + 2] = UInt8(timing >> 8)
            unit[unit.startIndex + 3] = UInt8(timing & 0xFF)
            return unit
        }
        let steady = Self.pack(units, as: .trueHD, room: MATFramer.standardRoom).count
        let after = Self.pack(jumped, as: .trueHD, room: MATFramer.standardRoom).count
        XCTAssertLessThanOrEqual(abs(after - steady), 1, "no frames of padding for the jump (\(after) against \(steady))")
    }

    func testTrueHDBeforeItsFirstMajorSyncIsNotTakenSoItsTimeNeverPlacesABurst() throws {
        let clip = try clip("passthrough-truehd")
        let units = try PassthroughClip.packets(clip.source).flatMap(PassthroughClip.units)
        let firstSync = try XCTUnwrap(units.firstIndex { $0.count > 6 && $0[$0.startIndex + 4] == 0xF8 && $0[$0.startIndex + 5] == 0x72 })
        let nextSync = try XCTUnwrap(units[(firstSync + 1)...].firstIndex { $0.count > 6 && $0[$0.startIndex + 4] == 0xF8 && $0[$0.startIndex + 5] == 0x72 })
        // A seek lands between two major syncs: the packer starts afresh, as `startSegment` does.
        var packer = IEC61937Packer(format: .trueHD)
        for unit in units[(firstSync + 1)..<nextSync] {
            XCTAssertFalse(unit.withUnsafeBytes { packer.pack($0) }.took, "a unit before the major sync is dropped")
        }
        XCTAssertTrue(units[nextSync].withUnsafeBytes { packer.pack($0) }.took)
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

    /// DTS's core alone: the DTS-HD clip (the DTS clip's core frames, each with an extension substream
    /// after it) sent as `.dts` is FFmpeg's bursts of the core clip, byte for byte, so nothing past a
    /// frame's core ever reaches a receiver confirmed for DTS alone.
    func testDTSSendsTheCoreAloneWhateverAFrameCarries() throws {
        let packets = try PassthroughClip.packets(try clip("passthrough-dtshd").source)
        assertIsFFmpegs(Self.pack(packets, as: .dts).reduce(Data(), +), try clip("passthrough-dts"))
    }

    func testAnOverflowingDTSHDFrameSendsItsCoreForAMinute() {
        var packer = IEC61937Packer(format: .dtsHD)
        let big = Self.dtsFrame(coreSize: 1006, total: 9000)   // past the 8,192-byte burst
        let bursts = big.withUnsafeBytes { packer.pack($0) }.bursts
        XCTAssertEqual(bursts.count, 1)
        XCTAssertEqual(bursts[0].count, 8192)
        // The inner length (after the ten-byte start code), word-swapped: the core's 1,006 bytes.
        XCTAssertEqual(Int(bursts[0][19]) << 8 | Int(bursts[0][18]), 1006)
        // A frame that would fit is still cut to its core while the minute runs.
        let fits = Self.dtsFrame(coreSize: 1006, total: 4000)
        let next = fits.withUnsafeBytes { packer.pack($0) }.bursts
        XCTAssertEqual(Int(next[0][19]) << 8 | Int(next[0][18]), 1006)
        packer.reset()
        let after = fits.withUnsafeBytes { packer.pack($0) }.bursts
        XCTAssertEqual(Int(after[0][19]) << 8 | Int(after[0][18]), 4000)
    }

    func testADTSFrameWithNoCoreItReadsIsNotTaken() {
        var packer = IEC61937Packer(format: .dts)
        // A DTS Express (substream only) frame, and a 14-bit core.
        for frame: [UInt8] in [[0x64, 0x58, 0x20, 0x25] + [UInt8](repeating: 0, count: 60), [0x1F, 0xFF, 0xE8, 0x00] + [UInt8](repeating: 0, count: 60)] {
            let packed = frame.withUnsafeBytes { packer.pack($0) }
            XCTAssertFalse(packed.took)
            XCTAssertTrue(packed.bursts.isEmpty)
        }
    }

    func testAnEAC3FrameOfOneBlockWaitsForFiveMore() {
        var packer = IEC61937Packer(format: .dolbyDigitalPlus)
        var frame = [UInt8](repeating: 0, count: 64)
        frame[0...1] = [0x0B, 0x77]
        frame[4] = 0x00              // fscod 0, numblkscod 0: one block
        frame[5] = 16 << 3           // bsid 16
        for k in 1...5 {
            let packed = frame.withUnsafeBytes { packer.pack($0) }
            XCTAssertTrue(packed.bursts.isEmpty, "frame \(k) waits")
            XCTAssertTrue(packed.took, "frame \(k) is held, so its time counts")
        }
        let burst = frame.withUnsafeBytes { packer.pack($0) }.bursts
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

    // MARK: - What is sent

    func testOnlyConfirmedFormatsGoOutEachAtARateThatPacks() {
        let asked = AudioPassthrough(formats: Set(PassthroughFormat.allCases))
        func verdict(_ codec: AVCodecID, _ rate: Int32, _ profile: Int32 = 0,
                     of passthrough: AudioPassthrough? = nil) -> StreamVerdict {
            (passthrough ?? asked).trackVerdict(for: PassthroughTrack(codecID: codec, sampleRate: rate, profile: profile, channels: 2))
        }
        func sent(_ verdict: StreamVerdict) -> PassthroughFormat? {
            if case .sends(let format, _) = verdict { return format }
            return nil
        }
        XCTAssertEqual(sent(verdict(AV_CODEC_ID_AC3, 48_000)), .dolbyDigital)
        XCTAssertEqual(sent(verdict(AV_CODEC_ID_DTS, 48_000, AV_PROFILE_DTS)), .dts)
        XCTAssertEqual(sent(verdict(AV_CODEC_ID_DTS, 48_000, AV_PROFILE_DTS_HD_MA)), .dtsHD)
        XCTAssertEqual(sent(verdict(AV_CODEC_ID_DTS, 96_000, AV_PROFILE_DTS_HD_MA)), .dtsHD)
        XCTAssertEqual(sent(verdict(AV_CODEC_ID_TRUEHD, 48_000)), .trueHD)
        XCTAssertEqual(verdict(AV_CODEC_ID_EAC3, 48_000, of: AudioPassthrough(formats: [.dolbyDigital])),
                       .decodes(.notConfirmed(.dolbyDigitalPlus)))
        XCTAssertEqual(verdict(AV_CODEC_ID_AAC, 48_000), .notAFormat)
        // No whole period on the carrier, no core to pack, or no silence of its own: decoded, never silent.
        XCTAssertEqual(verdict(AV_CODEC_ID_AC3, 44_100), .decodes(.notThisStream(.dolbyDigital)))
        XCTAssertEqual(verdict(AV_CODEC_ID_EAC3, 32_000), .decodes(.notThisStream(.dolbyDigitalPlus)))
        XCTAssertEqual(verdict(AV_CODEC_ID_DTS, 48_000, AV_PROFILE_DTS_EXPRESS), .decodes(.notThisStream(.dtsHD)))
        XCTAssertEqual(verdict(AV_CODEC_ID_DTS, 44_100, AV_PROFILE_DTS), .decodes(.notThisStream(.dts)))
        XCTAssertEqual(verdict(AV_CODEC_ID_TRUEHD, 96_000), .decodes(.notThisStream(.trueHD)))
    }

    // MARK: - The clock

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
}
