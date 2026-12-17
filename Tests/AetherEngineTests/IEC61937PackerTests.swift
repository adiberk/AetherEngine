import XCTest
import CryptoKit
import AetherLibavcodec
@testable import AetherEngine

/// The passthrough packer against FFmpeg's `spdif` muxer, byte for byte, on the clips committed in
/// `PassthroughClips/` (made by `Scripts/make-passthrough-fixtures.sh`, which keeps FFmpeg's output as
/// its SHA-256 and size), and the rules the player leans on: TrueHD four times tighter on the carrier,
/// Dolby Digital at four times its period, DTS's core-only fallback, E-AC-3's grouping, what may be
/// sent, the clock fed only by what was packed, the carrier held until the host gives it back, and
/// and the lead-in of quiet bursts it plays around a passed-through title.
final class IEC61937PackerTests: XCTestCase {

    private static let clips = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("PassthroughClips")

    /// A committed clip and FFmpeg's packing of it, as its SHA-256 and size. Missing is a failure.
    private func clip(_ name: String, file: StaticString = #filePath, line: UInt = #line) throws -> (source: URL, sha256: String, size: Int) {
        let source = Self.clips.appendingPathComponent("\(name).mka")
        let sums = try String(contentsOf: Self.clips.appendingPathComponent("spdif.sha256"), encoding: .utf8)
        let entry = try XCTUnwrap(sums.split(separator: "\n").map { $0.split(separator: " ") }.first { $0.count == 3 && $0[2] == name },
                                  "\(name) is missing from spdif.sha256", file: file, line: line)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path), "\(name).mka is missing", file: file, line: line)
        return (source, String(entry[0]), try XCTUnwrap(Int(entry[1])))
    }

    /// Every audio packet of `url`.
    private static func packets(_ url: URL) throws -> [Data] {
        let demuxer = Demuxer()
        try demuxer.open(url: url)
        defer { demuxer.close() }
        let audio = demuxer.firstAudioStreamIndexByType
        var out: [Data] = []
        while let packet = try demuxer.readPacket() {
            if packet.pointee.stream_index == audio, let data = packet.pointee.data {
                out.append(Data(bytes: data, count: Int(packet.pointee.size)))
            }
            var p: UnsafeMutablePointer<AVPacket>? = packet
            trackedPacketFree(&p)
        }
        return out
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
        let bursts = Self.pack(try Self.packets(clip.source), as: .dolbyDigital)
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
        assertIsFFmpegs(Self.pack(try Self.packets(clip.source), as: .dolbyDigitalPlus).reduce(Data(), +), clip)
    }

    func testDTSIsPackedAsFFmpegsTypeIVAt192kHz() throws {
        let clip = try clip("passthrough-dts")
        assertIsFFmpegs(Self.pack(try Self.packets(clip.source), as: .dts).reduce(Data(), +), clip)
    }

    func testDTSHDGoesWholeInEachBurstAsFFmpegSendsIt() throws {
        let clip = try clip("passthrough-dtshd")
        let packets = try Self.packets(clip.source)
        XCTAssertTrue(packets.allSatisfy { $0.count > 2048 && $0.range(of: Data([0x64, 0x58, 0x20, 0x25])) != nil },
                      "each packet carries its extension substream")
        let bursts = Self.pack(packets, as: .dts)
        // The inner length (after the ten-byte start code), word-swapped: the whole HD frame.
        XCTAssertEqual(Int(bursts[0][19]) << 8 | Int(bursts[0][18]), packets[0].count)
        assertIsFFmpegs(bursts.reduce(Data(), +), clip)
    }

    func testTrueHDAtTheStandardRoomIsPackedAsFFmpegPacksIt() throws {
        let clip = try clip("passthrough-truehd")
        assertIsFFmpegs(Self.pack(try Self.packets(clip.source), as: .trueHD, room: MATFramer.standardRoom).reduce(Data(), +), clip)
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
            let bursts = Self.pack(try Self.packets(source), as: format, room: MATFramer.standardRoom)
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

    /// The access units of TrueHD packets, each by its own length field.
    private static func units(_ packets: [Data]) -> [Data] {
        packets.flatMap { packet -> [Data] in
            var at = packet.startIndex
            var out: [Data] = []
            while at + 4 <= packet.endIndex {
                let size = ((Int(packet[at]) << 8 | Int(packet[at + 1])) & 0x0FFF) * 2
                out.append(packet[at..<(at + size)])
                at += size
            }
            return out
        }
    }

    func testTrueHDOnTheCarrierHoldsFourTimesTheUnitsInOrderWithTheCodesInPlace() throws {
        let clip = try clip("passthrough-truehd")
        let packets = try Self.packets(clip.source)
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
        for unit in Self.units(packets) {
            guard let at = stream[cursor...].firstRange(of: Array(unit))?.lowerBound else { break }
            XCTAssertTrue(stream[cursor..<at].allSatisfy { $0 == 0 }, "unit \(found): only padding before it")
            cursor = at + unit.count
            found += 1
        }
        XCTAssertGreaterThan(found, 96 * (tight.count - 1), "the units of every closed frame, in order")
    }

    func testAJumpInTrueHDsTimingIsLaidOnWithoutPadding() throws {
        let clip = try clip("passthrough-truehd")
        let units = Self.units(try Self.packets(clip.source))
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
        let units = Self.units(try Self.packets(clip.source))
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

    func testAnOverflowingDTSFrameSendsItsCoreForAMinute() {
        var packer = IEC61937Packer(format: .dts)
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
        let choice = AudioPassthrough(formats: [.dolbyDigital, .dts, .trueHD])
        XCTAssertEqual(choice.choice(codecID: AV_CODEC_ID_AC3, sampleRate: 48_000, profile: 0), .sends(.dolbyDigital))
        XCTAssertEqual(choice.choice(codecID: AV_CODEC_ID_DTS, sampleRate: 48_000, profile: AV_PROFILE_DTS_HD_MA), .sends(.dts))
        XCTAssertEqual(choice.choice(codecID: AV_CODEC_ID_DTS, sampleRate: 96_000, profile: AV_PROFILE_DTS_HD_MA), .sends(.dts))
        XCTAssertEqual(choice.choice(codecID: AV_CODEC_ID_TRUEHD, sampleRate: 48_000, profile: 0), .sends(.trueHD))
        XCTAssertEqual(choice.choice(codecID: AV_CODEC_ID_EAC3, sampleRate: 48_000, profile: 0), .decodes(.notConfirmed(.dolbyDigitalPlus)))
        XCTAssertEqual(choice.choice(codecID: AV_CODEC_ID_AAC, sampleRate: 48_000, profile: 0), .notAFormat)
        // No whole period on the carrier, or no core to pack: decoded, never silent.
        XCTAssertEqual(choice.choice(codecID: AV_CODEC_ID_AC3, sampleRate: 44_100, profile: 0), .decodes(.notThisStream(.dolbyDigital)))
        XCTAssertEqual(AudioPassthrough(formats: [.dolbyDigitalPlus]).choice(codecID: AV_CODEC_ID_EAC3, sampleRate: 32_000, profile: 0),
                       .decodes(.notThisStream(.dolbyDigitalPlus)))
        XCTAssertEqual(choice.choice(codecID: AV_CODEC_ID_DTS, sampleRate: 48_000, profile: AV_PROFILE_DTS_EXPRESS), .decodes(.notThisStream(.dts)))
        XCTAssertEqual(choice.choice(codecID: AV_CODEC_ID_DTS, sampleRate: 44_100, profile: AV_PROFILE_DTS), .decodes(.notThisStream(.dts)))
    }

    // MARK: - The carrier and the clock

    func testTheCarrierIsRefusedWhenEverythingGoesOutAsDolbyMAT() {
        XCTAssertEqual(PassthroughCarrier.verdict(grantedRate: 192_000, outputChannels: 2, ioBufferDuration: 0.0053), .held)
        XCTAssertEqual(PassthroughCarrier.verdict(grantedRate: 48_000, outputChannels: 32, ioBufferDuration: 0.0200), .refused(.outputWrapsInDolbyMAT))
        XCTAssertEqual(PassthroughCarrier.verdict(grantedRate: 96_000, outputChannels: 2, ioBufferDuration: 0.0107),
                       .refused(.outputRefused(sampleRate: 96_000, channels: 2)))
    }

    /// An audio session that grants what it's asked, or stays as Continuous Audio Connection keeps it.
    private final class FakeSession: CarrierSession {
        var preferredSampleRate = 48_000.0
        var preferredOutputNumberOfChannels = 6
        var supportsMultichannelContent = true
        var sampleRate = 48_000.0
        var outputNumberOfChannels = 6
        var maximumOutputNumberOfChannels = 8
        var ioBufferDuration = 0.0213
        var wrapsInMAT = false
        var asks = 0
        var leavesByHDMI = true

        func ask(multichannel: Bool, sampleRate: Double, channels: Int?, activate: Bool) throws {
            asks += 1
            supportsMultichannelContent = multichannel
            preferredSampleRate = sampleRate
            if let channels { preferredOutputNumberOfChannels = channels }
            if wrapsInMAT {
                (self.sampleRate, outputNumberOfChannels, ioBufferDuration) = (48_000, 32, 0.0200)
            } else {
                self.sampleRate = sampleRate
                outputNumberOfChannels = min(channels ?? outputNumberOfChannels, maximumOutputNumberOfChannels)
            }
        }
    }

    func testTheCarrierIsHeldUntilItIsGivenBackAndAskingAgainChangesNothing() {
        let session = FakeSession()
        let carrier = PassthroughCarrier(session: session)
        XCTAssertEqual(carrier.hold(), .held)
        XCTAssertTrue(carrier.isHeld)
        XCTAssertEqual(session.sampleRate, 192_000)
        XCTAssertEqual(session.outputNumberOfChannels, 2)
        XCTAssertFalse(session.supportsMultichannelContent)
        // A second title, a seek or a restart asks again: the same rate, still held.
        XCTAssertEqual(carrier.hold(), .held)
        XCTAssertEqual(session.sampleRate, 192_000)
        XCTAssertTrue(carrier.isHeld)
        carrier.release()
        XCTAssertFalse(carrier.isHeld)
        XCTAssertEqual(session.preferredSampleRate, 48_000, "the rate from before the first hold")
        XCTAssertEqual(session.preferredOutputNumberOfChannels, 6)
        XCTAssertTrue(session.supportsMultichannelContent)
        let asks = session.asks
        carrier.release()
        XCTAssertEqual(session.asks, asks, "nothing to give back twice")
    }

    func testARefusedCarrierLeavesNothingChanged() {
        let session = FakeSession()
        session.wrapsInMAT = true
        let carrier = PassthroughCarrier(session: session)
        XCTAssertEqual(carrier.hold(), .refused(.outputWrapsInDolbyMAT))
        XCTAssertFalse(carrier.isHeld)
        XCTAssertEqual(session.preferredSampleRate, 48_000)
        XCTAssertTrue(session.supportsMultichannelContent)
        XCTAssertEqual(PassthroughCarrier(session: nil).hold(), .refused(.noAudioSession))
    }

    // MARK: - The quiet bursts

    func testAPauseBurstIsTheStandardsAtThePeriodOfTheStreamItStandsIn() {
        // Pa, Pb, data type 3, length 32 bits, a gap of 0 and a zero word, as 16-bit little-endian words.
        let words: [UInt8] = [0x72, 0xF8, 0x1F, 0x4E, 0x03, 0x00, 0x20, 0x00, 0x00, 0x00, 0x00, 0x00]
        for (format, period) in [(PassthroughFormat.dolbyDigital, 4), (.dolbyDigitalPlus, 4), (.trueHD, 4), (.dts, 3)] {
            let burst = words + [UInt8](repeating: 0, count: period * 4 - words.count)
            let loop = QuietBursts.loop(.pauseBursts, for: format)
            XCTAssertEqual(loop.count, 1920 * IEC61937Packer.bytesPerFrame, "10 ms of carrier")
            for start in stride(from: 0, to: loop.count, by: burst.count) {
                XCTAssertEqual([UInt8](loop[start..<start + burst.count]), burst, "\(format) burst at \(start)")
            }
        }
    }

    func testEncodedSilenceIsAValidSilentDolbyDigitalPlusFrameInItsStandardBurst() throws {
        let frame = [UInt8](QuietBursts.silentDolbyDigitalPlusFrame)
        XCTAssertEqual(frame.count, 384)
        XCTAssertEqual(Array(frame[0..<2]), [0x0B, 0x77], "sync word")
        XCTAssertEqual((((Int(frame[2]) & 7) << 8 | Int(frame[3])) + 1) * 2, frame.count, "frmsiz")
        XCTAssertEqual(frame[4] >> 6, 0, "48 kHz")
        XCTAssertEqual(frame[4] >> 4 & 3, 3, "six audio blocks")
        XCTAssertEqual(frame[5] >> 3, 16, "E-AC-3")

        let burst = [UInt8](QuietBursts.loop(.encodedSilence, for: .dolbyDigitalPlus))
        XCTAssertEqual(burst.count, 6144 * IEC61937Packer.bytesPerFrame, "one burst at its standard period")
        XCTAssertEqual(Array(burst[0..<8]), [0x72, 0xF8, 0x1F, 0x4E, 0x15, 0x00, 0x80, 0x01], "type 21, 384 bytes")
        for i in stride(from: 0, to: frame.count, by: 2) {
            XCTAssertEqual(burst[8 + i], frame[i + 1])
            XCTAssertEqual(burst[8 + i + 1], frame[i])
        }
        XCTAssertTrue(burst[(8 + frame.count)...].allSatisfy { $0 == 0 })

        // FFmpeg's own decoder gives the frame back as six channels of 1,536 samples of silence.
        let codec = try XCTUnwrap(avcodec_find_decoder(AV_CODEC_ID_EAC3))
        var context = avcodec_alloc_context3(codec)
        defer { avcodec_free_context(&context) }
        XCTAssertEqual(avcodec_open2(context, codec, nil), 0)
        var packet = av_packet_alloc()
        defer { av_packet_free(&packet) }
        XCTAssertEqual(av_new_packet(packet, Int32(frame.count)), 0)
        packet!.pointee.data.update(from: frame, count: frame.count)
        XCTAssertEqual(avcodec_send_packet(context, packet), 0)
        var decoded = av_frame_alloc()
        defer { av_frame_free(&decoded) }
        XCTAssertEqual(avcodec_receive_frame(context, decoded), 0)
        let out = try XCTUnwrap(decoded)
        XCTAssertEqual(out.pointee.nb_samples, 1536)
        XCTAssertEqual(out.pointee.ch_layout.nb_channels, 6)
        XCTAssertEqual(AVSampleFormat(rawValue: out.pointee.format), AV_SAMPLE_FMT_FLTP)
        var loudest: Float = 0
        for channel in 0..<6 {
            let samples = UnsafeRawPointer(out.pointee.extended_data[channel]!).assumingMemoryBound(to: Float.self)
            for i in 0..<Int(out.pointee.nb_samples) { loudest = max(loudest, abs(samples[i])) }
        }
        XCTAssertLessThan(loudest, 1e-4, "below -80 dBFS: the decoder's dither at most")
    }

    func testEncodedSilenceBeforeDTSIsAValidSilentDTSCoreFrameInItsTypeIVBurst() throws {
        let frame = [UInt8](QuietBursts.silentDTSFrame)
        XCTAssertEqual(frame.count, 1024)
        XCTAssertEqual(Array(frame[0..<4]), [0x7F, 0xFE, 0x80, 0x01], "a big-endian core's sync word")
        XCTAssertEqual((Int(frame[4]) << 8 | Int(frame[5])) >> 2 & 0x7F, 15, "16 blocks: 512 samples")
        XCTAssertEqual(((Int(frame[5]) << 16 | Int(frame[6]) << 8 | Int(frame[7])) >> 4 & 0x3FFF) + 1, 1024, "FSIZE")
        XCTAssertEqual(Int(frame[8] >> 2) & 0x0F, 13, "48 kHz")

        let burst = [UInt8](QuietBursts.loop(.encodedSilence, for: .dts))
        XCTAssertEqual(burst.count, 2048 * IEC61937Packer.bytesPerFrame, "type IV's period for 512 samples on the carrier")
        // Type 17, subtype 2 (2,048 frames); the length rounded so its low nibble reads 8.
        XCTAssertEqual(Array(burst[0..<8]), [0x72, 0xF8, 0x1F, 0x4E, 0x11, 0x02, 0x18, 0x04])
        let payload: [UInt8] = [0x01, 0, 0, 0, 0, 0, 0, 0, 0xFE, 0xFE, 0x04, 0x00] + frame
        for i in stride(from: 0, to: payload.count, by: 2) {
            XCTAssertEqual(burst[8 + i], payload[i + 1])
            XCTAssertEqual(burst[8 + i + 1], payload[i])
        }
        XCTAssertTrue(burst[(8 + payload.count)...].allSatisfy { $0 == 0 })

        // FFmpeg's own decoder gives it back as exact silence.
        let codec = try XCTUnwrap(avcodec_find_decoder(AV_CODEC_ID_DTS))
        var context = avcodec_alloc_context3(codec)
        defer { avcodec_free_context(&context) }
        XCTAssertEqual(avcodec_open2(context, codec, nil), 0)
        var packet = av_packet_alloc()
        defer { av_packet_free(&packet) }
        XCTAssertEqual(av_new_packet(packet, Int32(frame.count)), 0)
        packet!.pointee.data.update(from: frame, count: frame.count)
        XCTAssertEqual(avcodec_send_packet(context, packet), 0)
        var decoded = av_frame_alloc()
        defer { av_frame_free(&decoded) }
        XCTAssertEqual(avcodec_receive_frame(context, decoded), 0)
        let out = try XCTUnwrap(decoded)
        XCTAssertEqual(out.pointee.nb_samples, 512)
        XCTAssertEqual(out.pointee.ch_layout.nb_channels, 6)
        var loudest: Float = 0
        for channel in 0..<6 {
            let samples = UnsafeRawPointer(out.pointee.extended_data[channel]!).assumingMemoryBound(to: Float.self)
            for i in 0..<Int(out.pointee.nb_samples) { loudest = max(loudest, abs(samples[i])) }
        }
        XCTAssertEqual(loudest, 0)
    }

    /// An output that says what it was asked to play, and plays out a finish only when told
    /// (`playedOut()`), as the real one does once its last words have left the output.
    private final class FakeQuietOutput: QuietOutput, @unchecked Sendable {
        var played: [Data] = []
        var isPlaying = false
        var finishes = 0
        var stops = 0
        private var playingOut: (@Sendable () -> Void)?
        func play(_ loop: Data) -> Bool {
            played.append(loop)
            isPlaying = true
            return true
        }
        func stop() {
            stops += 1
            isPlaying = false
            playingOut = nil
        }
        func finish(_ done: @escaping @Sendable () -> Void) {
            finishes += 1
            playingOut = done
        }
        /// The last whole burst has left the output.
        func playedOut() {
            guard playingOut != nil else { return }
            isPlaying = false
            let done = playingOut
            playingOut = nil
            done?()
        }
    }

    /// A clock the test moves.
    private final class TestClock: @unchecked Sendable {
        var now = Date(timeIntervalSinceReferenceDate: 0)
    }

    func testAHandOverWaitsForTheLeadInsMinimumThenEndsOnItsLastWholeBurstAndWaitsForItToLeave() async {
        let output = FakeQuietOutput()
        let clock = TestClock()
        let carrier = PassthroughCarrier(session: FakeSession(), quietOutput: output, now: { clock.now })
        carrier.handOverWay = .drained
        carrier.leadInBursts = .pauseBursts
        carrier.leadInMinimum = 1.5
        XCTAssertEqual(carrier.hold(), .held)
        XCTAssertNil(carrier.minimumRemaining(.load), "no lead-in, nothing to wait for")
        XCTAssertTrue(carrier.startLeadIn(.load, format: .dolbyDigitalPlus))
        clock.now += 0.5
        XCTAssertEqual(carrier.minimumRemaining(.load) ?? -1, 1.0, accuracy: 0.001, "counted from when it began")
        XCTAssertNil(carrier.minimumRemaining(.paused), "only its own cause's")
        clock.now += 2
        XCTAssertEqual(carrier.minimumRemaining(.load), 0, "a load that took longer waits no more")

        let handedOver = Task { await carrier.handOver(to: "the film", endingOnly: .load) }
        for _ in 0..<100 where output.finishes == 0 { await Task.yield() }
        XCTAssertEqual(output.finishes, 1, "played out to the end of its last whole burst, never cut")
        XCTAssertEqual(output.stops, 0)
        XCTAssertTrue(output.isPlaying, "its last words still coming out of the output")
        XCTAssertNil(carrier.leadInPlaying, "ended: nothing more of it is queued")
        output.playedOut()
        await handedOver.value
        XCTAssertNil(carrier.leadInPlaying)
        XCTAssertTrue(carrier.startLeadIn(.paused), "a pause's lead-in after it, as before")
        await carrier.handOver(to: "the film", endingOnly: .load)
        XCTAssertEqual(output.finishes, 1, "a load's hand-over leaves a pause's alone")
    }

    func testALeadInStopsAtOnceWhenTheOutputIsTakenOrLeavesHDMIAndTheNextPlayOwesOne() {
        let session = FakeSession()
        let output = FakeQuietOutput()
        let carrier = PassthroughCarrier(session: session, quietOutput: output)
        carrier.leadInBursts = .pauseBursts
        XCTAssertEqual(carrier.hold(), .held)
        XCTAssertFalse(carrier.takeOwedLeadIn(), "nothing disturbed yet")
        XCTAssertTrue(carrier.startLeadIn(.load, format: .dolbyDigitalPlus))
        carrier.setAside("an interruption began")
        XCTAssertEqual(output.stops, 1, "the output is someone else's now: stopped where it is")
        XCTAssertNil(carrier.leadInPlaying)
        XCTAssertTrue(carrier.takeOwedLeadIn(), "the receiver heard something else: the next play leads in again")
        XCTAssertFalse(carrier.takeOwedLeadIn(), "once")
        session.leavesByHDMI = false
        carrier.routeChanged()
        XCTAssertFalse(carrier.startLeadIn(.paused), "bursts never go to headphones or AirPlay")
        XCTAssertTrue(carrier.takeOwedLeadIn())
        session.leavesByHDMI = true
        XCTAssertTrue(carrier.startLeadIn(.paused), "back on HDMI, the title's format kept")
        XCTAssertEqual(output.played.last, QuietBursts.loop(.pauseBursts, for: .dolbyDigitalPlus))
    }

    func testByDefaultALoadsLeadInPlaysOnUntilTheTracksSoundAndAPausesIsPlayedOutFirst() async {
        let output = FakeQuietOutput()
        let clock = TestClock()
        let carrier = PassthroughCarrier(session: FakeSession(), quietOutput: output, now: { clock.now })
        let film = ObjectIdentifier(output)
        XCTAssertEqual(carrier.handOverWay, .byCause, "each as heard clean on the owner's bar (2026-12-17)")
        carrier.leadInBursts = .pauseBursts
        XCTAssertEqual(carrier.hold(), .held)

        // A load's: no silent stretch before the track (drained, every load started with static).
        XCTAssertTrue(carrier.startLeadIn(.load, format: .dolbyDigitalPlus))
        await carrier.handOver(to: "the track's start", endingOnly: .load)
        XCTAssertEqual(output.finishes, 0, "never played out ahead of the track")
        XCTAssertNotNil(carrier.leadInPlaying, "still playing as the host starts")
        carrier.rendering(film, true, what: "the film's sound")
        XCTAssertEqual(output.stops, 1, "stopped at once, no tail")
        XCTAssertNil(carrier.leadInPlaying)
        XCTAssertLessThanOrEqual(carrier.lastGap ?? 1, 0, "both at once, if anything: never a gap")
        carrier.rendering(film, false, what: "the film's sound")

        // A pause's (a skip holds the film paused): played out first (at the track's sound, a skip started
        // with static), a gap after it, which the bar holds through once it has decoded the track.
        XCTAssertTrue(carrier.startLeadIn(.paused))
        await handOver(carrier, output, to: "play", endingOnly: .paused)
        XCTAssertEqual(output.finishes, 1)
        clock.now += 0.2
        carrier.rendering(film, true, what: "the film's sound")
        XCTAssertEqual(carrier.lastGap ?? 0, 0.2, accuracy: 0.001, "the silent stretch between, signed")
        carrier.rendering(film, false, what: "the film's sound")

        // Forced for a launch: one way for both.
        carrier.handOverWay = .atTrackSound
        XCTAssertTrue(carrier.startLeadIn(.paused))
        await carrier.handOver(to: "play", endingOnly: .paused)
        XCTAssertEqual(output.finishes, 1, "a pause's too plays on until the track's sound")
        carrier.rendering(film, true, what: "the film's sound")
        XCTAssertEqual(output.stops, 2)
        carrier.rendering(film, false, what: "the film's sound")
        carrier.handOverWay = .drained
        XCTAssertTrue(carrier.startLeadIn(.load, format: .dolbyDigitalPlus))
        await handOver(carrier, output, to: "the track's start", endingOnly: .load)
        XCTAssertEqual(output.finishes, 2, "a load's too played out first")
    }

    func testAHandOverThatNeverHearsItsEndGoesOnAfterItsLimit() async {
        let output = FakeQuietOutput()
        let carrier = PassthroughCarrier(session: FakeSession(), quietOutput: output)
        carrier.handOverWay = .drained
        carrier.leadInBursts = .pauseBursts
        carrier.playOutLimit = 0.05
        XCTAssertEqual(carrier.hold(), .held)
        XCTAssertTrue(carrier.startLeadIn(.paused, format: .dts))
        await carrier.handOver(to: "play", endingOnly: .paused)
        XCTAssertEqual(output.stops, 1, "stopped once its limit passed: an output the system stopped says nothing")
        XCTAssertNil(carrier.leadInPlaying)
    }

    func testAPassedThroughStartWaitsForTheMinimumAndTheItemUpToItsLimit() {
        XCTAssertTrue(AetherEngine.leadInHoldsStart(minimumRemaining: 0.4, isReady: true, waited: 0, limit: 4))
        XCTAssertTrue(AetherEngine.leadInHoldsStart(minimumRemaining: 0, isReady: false, waited: 1, limit: 4), "the item not ready: no sound to start yet")
        XCTAssertFalse(AetherEngine.leadInHoldsStart(minimumRemaining: 0, isReady: true, waited: 1, limit: 4))
        XCTAssertFalse(AetherEngine.leadInHoldsStart(minimumRemaining: 0, isReady: false, waited: 4, limit: 4), "past its limit the start goes on (the engine's own readiness gate plays to get ready)")
        XCTAssertFalse(AetherEngine.leadInHoldsStart(minimumRemaining: nil, isReady: false, waited: 0, limit: 4), "no lead-in, no hold")
    }

    func testTheQuietQueueHoldsWholeLoopsAndEndsOnZeros() {
        for format in PassthroughFormat.allCases {
            for quiet in PassthroughQuiet.allCases {
                let loop = QuietBursts.loop(quiet, for: format)
                let chunk = QuietBursts.chunk(of: loop)
                XCTAssertEqual(chunk.count % loop.count, 0, "whole loops, so it ends on a burst's edge")
                XCTAssertEqual(chunk.prefix(loop.count), loop)
                XCTAssertGreaterThanOrEqual(chunk.count / IEC61937Packer.bytesPerFrame, QuietBursts.chunkFrames)
            }
        }
        XCTAssertTrue(QuietBursts.tail.allSatisfy { $0 == 0 }, "what the output plays after the last burst: nothing")
    }

    func testALeadInPlaysOnlyWhenChosenOnAHeldCarrierWithNothingRendering() {
        let session = FakeSession()
        let output = FakeQuietOutput()
        let carrier = PassthroughCarrier(session: session, quietOutput: output)
        let film = ObjectIdentifier(output)
        carrier.leadInBursts = .pauseBursts
        XCTAssertFalse(carrier.startLeadIn(.load, format: .dolbyDigitalPlus), "never on a carrier not held")
        XCTAssertEqual(carrier.hold(), .held)
        carrier.leadInBursts = nil
        XCTAssertFalse(carrier.startLeadIn(.load, format: .dolbyDigitalPlus), "none chosen: none plays")
        XCTAssertTrue(output.played.isEmpty)
        carrier.leadInBursts = .pauseBursts
        carrier.rendering(film, true, what: "a film")
        XCTAssertFalse(carrier.startLeadIn(.paused), "never while the engine's sound renders")
        carrier.rendering(film, false, what: "a film")
        XCTAssertTrue(carrier.startLeadIn(.load, format: .dolbyDigitalPlus))
        XCTAssertEqual(output.played, [QuietBursts.loop(.pauseBursts, for: .dolbyDigitalPlus)])
        XCTAssertTrue(carrier.startLeadIn(.paused))
        XCTAssertEqual(output.played.count, 1, "one already playing carries on untouched")
        XCTAssertEqual(carrier.leadInPlaying?.cause, .paused, "and takes the new cause")
    }

    func testALoadsLeadInGivesWayOnlyToItsLoadsStartAndAPausesOnlyAsItPlaysOn() async {
        let session = FakeSession()
        let output = FakeQuietOutput()
        let carrier = PassthroughCarrier(session: session, quietOutput: output)
        carrier.handOverWay = .drained
        carrier.leadInBursts = .encodedSilence
        XCTAssertEqual(carrier.hold(), .held)

        XCTAssertTrue(carrier.startLeadIn(.load, format: .dolbyDigitalPlus))
        XCTAssertEqual(output.played.last, QuietBursts.loop(.encodedSilence, for: .dolbyDigitalPlus))
        await handOver(carrier, output, to: "play", endingOnly: .paused)
        XCTAssertTrue(output.isPlaying, "a play doesn't end a load's: its start does")
        await handOver(carrier, output, to: "the film", endingOnly: .load)
        XCTAssertFalse(output.isPlaying)
        XCTAssertNil(carrier.leadInPlaying)

        XCTAssertTrue(carrier.startLeadIn(.paused))
        await handOver(carrier, output, to: "the film", endingOnly: .load)
        XCTAssertTrue(output.isPlaying, "a paused title's start is behind it: only playing on ends it")
        await handOver(carrier, output, to: "play", endingOnly: .paused)
        XCTAssertFalse(output.isPlaying)

        // Sound starting by any way at all stops it; so do a stop and the carrier going.
        XCTAssertTrue(carrier.startLeadIn(.paused))
        carrier.rendering(ObjectIdentifier(session), true, what: "Control Center's play")
        XCTAssertFalse(output.isPlaying)
        carrier.rendering(ObjectIdentifier(session), false, what: "Control Center's play")
        XCTAssertTrue(carrier.startLeadIn(.load, format: .dolbyDigitalPlus))
        let finishes = output.finishes
        carrier.endLeadIn("the title stopped")
        XCTAssertNil(carrier.leadInPlaying)
        XCTAssertEqual(output.finishes, finishes + 1, "a stop plays it out to its last whole burst too")
        output.playedOut()
        XCTAssertFalse(carrier.startLeadIn(.paused), "a stopped title has no track to lead into")
        XCTAssertTrue(carrier.startLeadIn(.load, format: .dolbyDigitalPlus))
        carrier.release()
        XCTAssertFalse(output.isPlaying, "given back, the carrier plays nothing")
        XCTAssertNil(carrier.leadInPlaying)
    }

    func testADTSTitlesLeadInIsMadeForDTSAtItsLoadAndItsPauses() async {
        let output = FakeQuietOutput()
        let carrier = PassthroughCarrier(session: FakeSession(), quietOutput: output)
        carrier.handOverWay = .drained
        carrier.leadInBursts = .encodedSilence
        XCTAssertEqual(carrier.hold(), .held)
        XCTAssertTrue(carrier.startLeadIn(.load, format: .dts))
        XCTAssertEqual(output.played.last, QuietBursts.loop(.encodedSilence, for: .dts))
        await handOver(carrier, output, to: "the film", endingOnly: .load)
        XCTAssertTrue(carrier.startLeadIn(.paused))
        XCTAssertEqual(output.played.last, QuietBursts.loop(.encodedSilence, for: .dts), "a pause's is the load's format's")
        carrier.endLeadIn("the title stopped")
        carrier.leadInBursts = .pauseBursts
        XCTAssertTrue(carrier.startLeadIn(.load, format: .dts))
        XCTAssertEqual(output.played.last, QuietBursts.loop(.pauseBursts, for: .dts), "pause bursts at DTS's period")
    }

    func testACarrierRefusedOnAskingAgainStopsTheLeadIn() {
        let session = FakeSession()
        let output = FakeQuietOutput()
        let carrier = PassthroughCarrier(session: session, quietOutput: output)
        carrier.leadInBursts = .pauseBursts
        XCTAssertEqual(carrier.hold(), .held)
        XCTAssertTrue(carrier.startLeadIn(.load, format: .dts))
        session.wrapsInMAT = true
        XCTAssertEqual(carrier.hold(), .refused(.outputWrapsInDolbyMAT))
        XCTAssertFalse(output.isPlaying, "bursts on an output that wraps everything in MAT are noise")
    }

    /// Hands over, playing the output out as soon as it is asked to finish.
    private func handOver(_ carrier: PassthroughCarrier, _ output: FakeQuietOutput, to what: String, endingOnly cause: PassthroughCarrier.LeadInCause) async {
        let finishes = output.finishes
        let task = Task { await carrier.handOver(to: what, endingOnly: cause) }
        for _ in 0..<100 where output.finishes == finishes { await Task.yield() }
        output.playedOut()
        await task.value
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
}
