import XCTest
@testable import AetherEngine

/// The receiver's stream across every change of what it carries (HomeTV's
/// `docs/notes/sound-passthrough-2026-12.md`, "Transitions", and the plan's list), each run through the
/// real packer over the committed clips and read back by `BurstReader`, which knows nothing of the line:
/// no burst missing, every payload whole, only zeros between bursts, the track's own silence before its
/// first burst for at least the opening given, each piece starting where the last ended, and every burst
/// of the track at the stream frame its anchor gives it.
///
/// With `AETHER_STREAM_SPDIF` naming a folder, each test's stream is written there as `<test>.spdif`, to
/// play through a receiver as it is.
final class BurstLineTests: XCTestCase {

    // MARK: - The track

    /// A clip's packets sent round, the last four bytes of each its number, so each burst the reader
    /// finds says which packet it is. Nothing in a packet past its header is read by the packer.
    private struct Track {
        let format: PassthroughFormat
        let packets: [Data]
        /// A packet's burst payload, as the reader reads it, to its number.
        let numbers: [Data: Int]
        /// Carrier frames a packet lasts.
        let frames: Int64
        let silence: SilentFrames.Silence

        init(_ clip: String, as format: PassthroughFormat, numberedFrom first: Int = 0, times: Int = 24) throws {
            let source = try PassthroughClip.packets(PassthroughClip.url("\(clip).mka"))
            var packets: [Data] = []
            var numbers: [Data: Int] = [:]
            var frames: Int64 = 0
            for k in 0..<(source.count * times) {
                var packet = source[k % source.count]
                let number = UInt32(first + k).bigEndian
                withUnsafeBytes(of: number) { packet.replaceSubrange((packet.count - 4)..<packet.count, with: $0) }
                var packer = IEC61937Packer(format: format)
                let burst = try XCTUnwrap(packet.withUnsafeBytes { packer.pack($0).bursts.first }, "packet \(k) packs alone")
                let read = try XCTUnwrap(BurstReader(burst).bursts.first)
                numbers[read.payload] = first + k
                frames = Int64(read.period)
                packets.append(packet)
            }
            self.format = format
            self.packets = packets
            self.numbers = numbers
            self.frames = frames
            silence = try PassthroughClip.silence("\(clip).mka", as: format)
        }

        /// Packets from the `k`-th on, each placed on the film's clock by its number.
        func from(_ k: Int, count: Int? = nil) -> [(film: Int64, data: Data)] {
            let first = numbers.values.min()!
            let end = count.map { min(packets.count, k - first + $0) } ?? packets.count
            return (k - first..<end).map { (film(first + $0), packets[$0]) }
        }

        /// A source holding the packets from the `k`-th on.
        func source(from k: Int? = nil, count: Int? = nil) -> ClipSource {
            ClipSource(from(k ?? numbers.values.min()!, count: count))
        }

        func film(_ number: Int) -> Int64 {
            Int64(number) * frames
        }

    }

    private static let dolbyPlus = { try! Track("passthrough-eac3", as: .dolbyDigitalPlus) }()
    private static let formats: [(String, PassthroughFormat)] = [
        ("passthrough-ac3", .dolbyDigital), ("passthrough-eac3", .dolbyDigitalPlus),
        ("passthrough-dts", .dts), ("passthrough-dtshd", .dtsHD),
    ]

    // MARK: - The stream

    /// A line pulled piece by piece, as an output pulls it.
    private struct Stream {
        var line: BurstLine
        private(set) var carrier = Data()
        /// Where each piece handed out ended, in bytes: every place the stream can be closed.
        private(set) var ends: [Int] = []

        /// Pieces laid as silence for want of the track.
        private(set) var dry = 0
        /// Pieces where some of the track was left out because the carrier could not hold it on time.
        private(set) var overran = 0

        init(_ silence: SilentFrames.Silence, source: any TrackSource = ClipSource(), opening: TimeInterval = OpeningSilence.warm) {
            line = BurstLine(silence: silence, source: source, opening: opening)
        }

        mutating func play(_ seconds: TimeInterval) {
            let end = line.position + Carrier.frames(seconds)
            while line.position < end {
                let piece = line.next()
                XCTAssertEqual(piece.start, Int64(carrier.count / Carrier.twoChannel.bytesPerFrame), "a piece starts where the last ended")
                XCTAssertGreaterThan(piece.bytes.count, 0)
                carrier += piece.bytes
                ends.append(carrier.count)
                if piece.dry { dry += 1 }
                if piece.overran { overran += 1 }
            }
        }

        /// An anchor `ahead` frames from where the line is, the film at `film`.
        func anchor(film: Int64, ahead: Int64) -> BurstLine.Anchor {
            BurstLine.Anchor(film: film, stream: line.position + ahead)
        }
    }

    /// What the reader found: each burst's start and, for the track's, its number. Fails the test on any
    /// break of the rules and on a burst that is neither the track's nor one of `silences`.
    private func read(_ stream: Stream, _ tracks: [Track], silences: [SilentFrames.Silence],
                      file: StaticString = #filePath, line: UInt = #line) -> [(start: Int64, number: Int?)] {
        keep(stream.carrier)
        let reader = BurstReader(stream.carrier)
        XCTAssertEqual(reader.faults, [], "the rules on the bytes", file: file, line: line)
        let silent = Set(silences.map { silence -> Data in
            var packer = IEC61937Packer(format: silence.format)
            return BurstReader(silence.frame.withUnsafeBytes { packer.pack($0).bursts.first! }).bursts[0].payload
        })
        return reader.bursts.map { burst in
            if let number = tracks.lazy.compactMap({ $0.numbers[burst.payload] }).first { return (Int64(burst.start), number) }
            XCTAssertTrue(silent.contains(burst.payload), "frame \(burst.start): neither the track nor its silence", file: file, line: line)
            return (Int64(burst.start), nil)
        }
    }

    /// The stream written to the folder `AETHER_STREAM_SPDIF` names, if it names one.
    private func keep(_ carrier: Data) {
        guard let folder = ProcessInfo.processInfo.environment["AETHER_STREAM_SPDIF"] else { return }
        let test = name.split(separator: " ").last.map { String($0.dropLast()) } ?? "stream"
        XCTAssertNoThrow(try carrier.write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(test).spdif")))
    }

    /// The track's bursts from `first` on are consecutive and each where `anchor` places it.
    private func assertPlaced(_ bursts: [(start: Int64, number: Int?)], from first: Int, count: Int? = nil, by anchor: BurstLine.Anchor,
                              _ track: Track, after: Int64 = 0, file: StaticString = #filePath, line: UInt = #line) {
        let found = bursts.filter { $0.start >= after && ($0.number ?? -1) >= first }.prefix(count ?? .max)
        XCTAssertFalse(found.isEmpty, "the track from \(first)", file: file, line: line)
        for (k, burst) in found.enumerated() {
            XCTAssertEqual(burst.number, first + k, "no burst of the track missing or repeated", file: file, line: line)
            XCTAssertEqual(burst.start, anchor.place(track.film(first + k)), "burst \(first + k) on its anchor", file: file, line: line)
        }
    }

    private func silenceBefore(_ bursts: [(start: Int64, number: Int?)], from: Int64) -> Int64? {
        bursts.first { $0.number != nil && $0.start >= from }.map { $0.start - from }
    }

    // MARK: - The transitions

    /// A join of zeros shorter than a silent burst's preamble and payload, after a whole burst, keeps
    /// the next burst within a period and a half of the last only while a silent burst fills at most
    /// half its period; every frame of silence the line cuts is held to it, as the packer packs it and
    /// as the reader reads it.
    func testEverySilentBurstFillsAtMostHalfItsPeriod() {
        for format in [PassthroughFormat.dolbyDigital, .dolbyDigitalPlus, .dts, .dtsHD] {
            for layout in [SilentFrames.Layout.stereo, .surround51] {
                var packer = IEC61937Packer(format: format)
                let burst = SilentFrames.frame(format, layout).withUnsafeBytes { packer.pack($0).bursts[0] }
                let filled = IEC61937Packer.filledBytes(burst)
                XCTAssertLessThanOrEqual(filled * 2, burst.count, "\(format) \(layout)")
                let read = BurstReader(burst).bursts[0]
                XCTAssertLessThanOrEqual(IEC61937Packer.preambleBytes + read.payload.count, filled, "\(format) \(layout): the payload inside what the packer says")
            }
        }
    }

    /// A load: the stream opens with the track's silence, and the track starts on its anchor, wherever
    /// that falls in a silent burst (cut short after its payload, or zeros where there's less room).
    func testALoadOpensWithTheTracksSilenceAndTheTrackStartsOnItsAnchor() throws {
        for (clip, format) in Self.formats {
            let track = try Track(clip, as: format, times: 6)
            let period = Int64(BurstReader(track.silence.frame.withUnsafeBytes { bytes -> Data in
                var packer = IEC61937Packer(format: format)
                return packer.pack(bytes).bursts[0]
            }).bursts[0].period)
            for into in [0, 37, period / 3, period - 5] {
                var stream = Stream(track.silence, source: track.source())
                let start = (stream.line.trackMayStart / period + 1) * period + into
                let anchor = BurstLine.Anchor(film: 0, stream: start)
                stream.line.run(from: anchor)
                stream.play(4)
                let bursts = read(stream, [track], silences: [track.silence])
                XCTAssertGreaterThanOrEqual(silenceBefore(bursts, from: 0) ?? 0, Carrier.frames(OpeningSilence.warm), "\(clip) \(into): the opening")
                assertPlaced(bursts, from: 0, by: anchor, track)
            }
        }
        // A host that anchors the track before the opening has run: the opening still runs whole, and
        // the track joins in step with the picture where it ends.
        let track = Self.dolbyPlus
        var stream = Stream(track.silence, source: track.source())
        let early = BurstLine.Anchor(film: 0, stream: 1_000)
        stream.line.run(from: early)
        stream.play(OpeningSilence.warm + 2)
        let bursts = read(stream, [track], silences: [track.silence])
        XCTAssertGreaterThanOrEqual(silenceBefore(bursts, from: 0) ?? 0, Carrier.frames(OpeningSilence.warm), "the opening")
        guard let joined = bursts.compactMap(\.number).first else { return XCTFail("the track after the opening") }
        assertPlaced(bursts, from: joined, by: early, track)
    }

    /// From cold: the track's silence from the stream's first burst for the cold opening, no pause
    /// burst anywhere (the reader faults one), then the track on its anchor. For TrueHD the same
    /// opening, its MAT frames from the first, decoded whole.
    func testAColdOpeningIsTheTracksSilenceFromItsFirstBurst() throws {
        let track = Self.dolbyPlus
        var stream = Stream(track.silence, source: track.source(), opening: OpeningSilence.fromCold)
        XCTAssertEqual(stream.line.trackMayStart, Carrier.frames(OpeningSilence.fromCold))
        let anchor = stream.anchor(film: 0, ahead: stream.line.trackMayStart + 500)
        stream.line.run(from: anchor)
        stream.play(OpeningSilence.fromCold + 1)
        XCTAssertEqual(BurstReader(stream.carrier).bursts.first?.start, 0, "the silence from the first frame")
        let bursts = read(stream, [track], silences: [track.silence])
        XCTAssertGreaterThanOrEqual(silenceBefore(bursts, from: 0) ?? 0, Carrier.frames(OpeningSilence.fromCold))
        assertPlaced(bursts, from: 0, by: anchor, track)

        var trueHD = Stream(try PassthroughClip.silence("passthrough-truehd.mka", as: .trueHD), opening: OpeningSilence.fromCold)
        trueHD.play(1)
        let mat = BurstReader(trueHD.carrier)
        XCTAssertEqual(mat.faults, [])
        XCTAssertEqual(mat.bursts.first?.start, 0, "TrueHD: the MAT frames from the first frame")
        XCTAssertTrue(mat.bursts.allSatisfy { $0.dataType == 22 })
        let decoded = try DecodedSound(.trueHD, mat.units)
        XCTAssertEqual(decoded.samples, mat.units.count * SilentTrueHD.samplesPerUnit, "TrueHD's silence decoded whole")
    }

    /// Pause, then play: silence from the next burst, and play goes on from where the sound stopped,
    /// placed to meet the picture, which stopped a moment behind it (the output's lead).
    func testPauseThenPlayGoesOnFromWhereTheSoundStoppedWithNothingRepeated() {
        let track = Self.dolbyPlus
        var stream = Stream(track.silence, source: track.source())
        let first = stream.anchor(film: 0, ahead: stream.line.trackMayStart)
        stream.line.run(from: first)
        stream.play(5)
        stream.line.hold()
        stream.play(2)
        let played = read(stream, [track], silences: [track.silence]).compactMap(\.number).max()!
        let lead = Carrier.frames(0.2)
        let resume = stream.anchor(film: track.film(played + 1) - lead, ahead: 5_000)
        stream.line.run(from: resume)
        stream.play(2)
        let bursts = read(stream, [track], silences: [track.silence])
        assertPlaced(bursts, from: 0, count: played + 1, by: first, track)
        assertPlaced(bursts, from: played + 1, by: resume, track)
    }

    /// A skip, a scan, a scrub or a pick in the chapters' row on the Apple TV: the film held, the seek
    /// run, the film played on at the new place.
    func testAHeldSkipLandsTheTrackAtItsNewPlace() {
        let track = Self.dolbyPlus
        var stream = Stream(track.silence, source: track.source())
        let first = stream.anchor(film: 0, ahead: stream.line.trackMayStart)
        stream.line.run(from: first)
        stream.play(4)
        stream.line.hold()
        stream.play(0.7)
        let landed = stream.anchor(film: track.film(200), ahead: 777)
        stream.line.run(from: landed)
        stream.play(2)
        assertPlaced(read(stream, [track], silences: [track.silence]), from: 200, by: landed, track)
    }

    /// ⏮ and a finger's skip back: a seek while playing, held only as long as the picture takes to
    /// land, and nothing of what was read ahead of the old place plays.
    func testASkipBackWhilePlayingLandsTheTrackAtTheEarlierPlace() {
        let track = Self.dolbyPlus
        var stream = Stream(track.silence, source: track.source())
        stream.line.run(from: stream.anchor(film: 0, ahead: stream.line.trackMayStart))
        stream.play(OpeningSilence.warm + 1.5)
        let skipped = stream.line.position
        stream.line.hold()
        let landed = stream.anchor(film: track.film(5), ahead: Carrier.frames(0.2))
        stream.line.run(from: landed)
        stream.play(2)
        assertPlaced(read(stream, [track], silences: [track.silence]), from: 5, by: landed, track, after: skipped)
    }

    /// A skip back with the old place's packets still in the source (a store keeps what it read until
    /// its segment goes; when the track was pushed, one of them landing after the seek held the new
    /// place back behind silence): the track starts on the new anchor, from the new place, and nothing of
    /// the old place plays.
    func testAPacketOfTheOldPlaceLandingLateDoesNotHoldTheNewPlaceBack() {
        let track = Self.dolbyPlus
        let old = track.packets.count - 1
        var stream = Stream(track.silence, source: track.source())
        stream.line.run(from: stream.anchor(film: 0, ahead: stream.line.trackMayStart))
        stream.play(OpeningSilence.warm + 1.5)
        let skipped = stream.line.position
        stream.line.hold()
        let landed = stream.anchor(film: track.film(5), ahead: Carrier.frames(0.2))
        stream.line.run(from: landed)
        stream.play(2)
        let bursts = read(stream, [track], silences: [track.silence])
        XCTAssertFalse(bursts.contains { $0.start >= skipped && $0.number == old }, "the old place's packet")
        assertPlaced(bursts, from: 5, count: 40, by: landed, track, after: skipped)
    }

    /// A seek while paused: the new place's packets come while silence plays, and play starts there.
    func testASeekWhilePausedGoesOnFromTheNewPlace() {
        let track = Self.dolbyPlus
        var stream = Stream(track.silence, source: track.source())
        stream.line.run(from: stream.anchor(film: 0, ahead: stream.line.trackMayStart))
        stream.play(4)
        stream.line.hold()
        stream.play(3)
        let played = stream.anchor(film: track.film(60), ahead: 4_321)
        stream.line.run(from: played)
        stream.play(2)
        assertPlaced(read(stream, [track], silences: [track.silence]), from: 60, by: played, track)
    }

    /// Another sound track in the same format and layout: the stream stays in that silence through the
    /// reload, and the new track starts on its anchor.
    func testAnotherTrackInTheSameFormatGoesOnInTheSameSilence() throws {
        let track = Self.dolbyPlus
        let other = try Track("passthrough-eac3", as: .dolbyDigitalPlus, numberedFrom: 100_000, times: 4)
        var stream = Stream(track.silence, source: track.source())
        stream.line.run(from: stream.anchor(film: 0, ahead: stream.line.trackMayStart))
        stream.play(4)
        stream.line.hold()
        stream.line.read(from: other.source())
        stream.play(3)
        let started = stream.anchor(film: other.film(100_010), ahead: 999)
        stream.line.run(from: started)
        stream.play(2)
        assertPlaced(read(stream, [track, other], silences: [track.silence]), from: 100_010, by: started, other)
    }

    /// Another sound track in another format, and Next Episode in another format: the old format's last
    /// burst whole, then the new format's silence for its opening, then the new track on its anchor.
    func testAnotherFormatOpensWithItsOwnSilenceAfterTheLastWholeBurst() throws {
        let track = Self.dolbyPlus
        let dts = try Track("passthrough-dtshd", as: .dtsHD, numberedFrom: 100_000, times: 40)
        var stream = Stream(track.silence, source: track.source())
        stream.line.run(from: stream.anchor(film: 0, ahead: stream.line.trackMayStart))
        stream.play(4)
        let changed = stream.line.position
        stream.line.change(to: dts.silence, source: dts.source(), opening: OpeningSilence.afterAnotherFormat)
        let started = BurstLine.Anchor(film: dts.film(100_000), stream: stream.line.trackMayStart + 11)
        stream.line.run(from: started)
        stream.play(OpeningSilence.afterAnotherFormat + 2)
        let bursts = read(stream, [track, dts], silences: [track.silence, dts.silence])
        XCTAssertGreaterThanOrEqual(silenceBefore(bursts, from: changed) ?? 0, Carrier.frames(OpeningSilence.afterAnotherFormat))
        XCTAssertTrue(BurstReader(stream.carrier).bursts.filter { $0.start >= changed }.allSatisfy { $0.dataType == 17 }, "DTS from the change on")
        assertPlaced(bursts, from: 100_000, by: started, dts)
    }

    /// Next Episode in the same format: the last title's track runs out into its silence, the next one's
    /// packets come, and it starts on its anchor.
    func testNextEpisodeInTheSameFormatStartsFromTheLastOnesSilence() throws {
        let track = Self.dolbyPlus
        let next = try Track("passthrough-eac3", as: .dolbyDigitalPlus, numberedFrom: 100_000, times: 4)
        var stream = Stream(track.silence, source: track.source(count: 64))
        let first = stream.anchor(film: 0, ahead: stream.line.trackMayStart)
        stream.line.run(from: first)
        stream.play(6)
        stream.line.hold()
        stream.line.read(from: next.source())
        stream.play(2)
        let started = stream.anchor(film: next.film(100_000), ahead: 2_048)
        stream.line.run(from: started)
        stream.play(2)
        let bursts = read(stream, [track, next], silences: [track.silence])
        assertPlaced(bursts, from: 0, count: 64, by: first, track)
        assertPlaced(bursts, from: 100_000, by: started, next)
    }

    /// A stall: the track's packets run out mid-play and silence goes on, counted dry; the host holds
    /// the picture and plays again as the packets come back.
    func testAStallIsSilenceUntilTheTrackComesBack() {
        let track = Self.dolbyPlus
        let source = track.source(count: 100)
        var stream = Stream(track.silence, source: source)
        let first = stream.anchor(film: 0, ahead: stream.line.trackMayStart)
        stream.line.run(from: first)
        stream.play(OpeningSilence.warm + 4)
        XCTAssertGreaterThan(stream.dry, 0, "the silence where the track ran out")
        stream.line.hold()
        source.add(track.from(100))
        stream.play(0.5)
        let again = stream.anchor(film: track.film(100), ahead: 1_234)
        stream.line.run(from: again)
        stream.play(2)
        let bursts = read(stream, [track], silences: [track.silence])
        assertPlaced(bursts, from: 0, count: 100, by: first, track)
        assertPlaced(bursts, from: 100, by: again, track)
    }

    /// Mute: the track's silence in its place while the film's time goes on, and the track again on the
    /// same anchor after.
    func testMuteIsTheTracksSilenceWhileTheFilmGoesOn() {
        let track = Self.dolbyPlus
        var stream = Stream(track.silence, source: track.source())
        let first = stream.anchor(film: 0, ahead: stream.line.trackMayStart)
        stream.line.run(from: first)
        stream.play(OpeningSilence.warm + 2)
        let muted = stream.line.position
        stream.line.mute(true)
        stream.play(2)
        let unmuted = stream.line.position
        stream.line.mute(false)
        stream.play(2)
        let bursts = read(stream, [track], silences: [track.silence])
        XCTAssertTrue(bursts.filter { $0.start >= muted && $0.start < unmuted }.allSatisfy { $0.number == nil }, "silence while muted")
        let after = bursts.filter { $0.start >= unmuted }.compactMap(\.number)
        guard let back = after.first else { return XCTFail("the track after the mute") }
        assertPlaced(bursts, from: back, by: first, track)
        XCTAssertLessThan(first.place(track.film(back)) - unmuted, Int64(track.frames), "back with the first burst whose place is still to come")
    }

    /// The stream closed wherever it is (to a decoded track, a live channel, the app leaving, the Apple
    /// TV sleeping, the sound off HDMI, Passthrough switched off, an interruption, the end of a title):
    /// what was handed out ends on a whole burst.
    func testTheStreamEndsOnAWholeBurstWhereverItIsClosed() {
        let track = Self.dolbyPlus
        // An opening this short keeps the stream small enough to read at every end; the join it reaches
        // is the same: a silent burst cut after its payload (4941 frames in), or zeros (37).
        for into: Int64 in [37, 4941] {
            var stream = Stream(track.silence, source: track.source(), opening: 0.1)
            stream.line.run(from: BurstLine.Anchor(film: 0, stream: 3 * track.frames + into))
            stream.play(0.3)
            for end in stream.ends {
                XCTAssertEqual(BurstReader(stream.carrier.prefix(end)).faults, [], "\(into): closed at byte \(end)")
            }
        }
    }

    /// TrueHD: one run of access units, Dolby Digital Plus giving way to TrueHD's own silence for its
    /// opening, the track from its anchor, a pause, and play again from the next major sync; read back,
    /// the units are silence then the track's in order, and FFmpeg's decoder takes them as one stream.
    /// Each unit is stamped as a Matroska file stamps it, to the millisecond (one truncated rather than
    /// rounded, a whole unit early): the anchor places the join, and inside the track every unit follows
    /// the last, none let go.
    func testTrueHDIsOneRunOfUnitsFromItsSilenceToItsTrackAndBack() throws {
        let track = Self.dolbyPlus
        let units = try PassthroughClip.packets(PassthroughClip.url("passthrough-truehd.mka")).flatMap(PassthroughClip.units).map { Data($0) }
        func isMajorSync(_ unit: Data) -> Bool {
            unit.count > 8 && unit[unit.startIndex + 4] == 0xF8 && unit[unit.startIndex + 5] == 0x72
        }
        let sync = try XCTUnwrap(units.firstIndex(where: isMajorSync))
        let trueHD = Array(units[sync...])
        let silence = try PassthroughClip.silence("passthrough-truehd.mka", as: .trueHD)
        XCTAssertEqual(silence.layout, .surround51)

        var stream = Stream(track.silence, source: track.source())
        stream.line.run(from: stream.anchor(film: 0, ahead: stream.line.trackMayStart))
        stream.play(OpeningSilence.warm + 1)
        let changed = stream.line.position
        let unit = TrueHDUnitLaying.unitFrames
        let millisecond = Int64(Carrier.rate / 1000)
        let joined = try XCTUnwrap((240..<trueHD.count).first { isMajorSync(trueHD[$0]) })
        let truncated = try XCTUnwrap((joined + 1..<trueHD.count).first { Int64($0) * unit % millisecond == unit })
        var stamped: [(film: Int64, data: Data)] = []
        for (k, data) in trueHD.enumerated() {
            let exact = Int64(k) * unit
            let stamp = k == truncated ? exact / millisecond : (exact + millisecond / 2) / millisecond
            stamped.append((stamp * millisecond, data))
        }
        stream.line.change(to: silence, source: ClipSource(stamped), opening: OpeningSilence.afterAnotherFormat)
        // Anchored a fifth of a second before the opening ends: what falls inside it is let go, and the
        // track starts at its first major sync after.
        stream.line.run(from: BurstLine.Anchor(film: 0, stream: stream.line.trackMayStart - Carrier.frames(0.2)))
        stream.play(OpeningSilence.afterAnotherFormat + 0.15)
        stream.line.hold()
        stream.play(0.5)
        let resumed = try XCTUnwrap((trueHD.count * 3 / 4..<trueHD.count).first { !isMajorSync(trueHD[$0]) })
        stream.line.run(from: stream.anchor(film: Int64(resumed) * unit, ahead: 0))
        stream.play(1)

        keep(stream.carrier)
        let reader = BurstReader(stream.carrier)
        XCTAssertEqual(reader.faults, [])
        let mat = reader.bursts.filter { $0.start >= changed }
        XCTAssertTrue(mat.allSatisfy { $0.dataType == 22 }, "MAT bursts only after the change")
        let read = reader.units
        let fed = Set(trueHD)
        let firstTrack = try XCTUnwrap(read.firstIndex { fed.contains($0) })
        XCTAssertGreaterThanOrEqual(firstTrack, Int(OpeningSilence.afterAnotherFormat * 1200) - 1, "the opening, in units")
        // The track's units come out in the order fed, the resume from a major sync on.
        for (k, unit) in read.enumerated() where k > 0 && fed.contains(unit) && !fed.contains(read[k - 1]) {
            XCTAssertTrue(isMajorSync(unit), "unit \(k): the track goes on from silence at one of its major syncs")
        }
        let order = read.compactMap { trueHD.firstIndex(of: $0) }
        XCTAssertEqual(order, order.sorted(), "the track's units in order")
        let runs = order.indices.dropFirst().filter { order[$0] != order[$0 - 1] + 1 }
        XCTAssertEqual(runs.count, 1, "two runs of the track, one before the pause and one after, none let go: \(runs.map { (order[$0 - 1], order[$0]) })")
        XCTAssertLessThan(order.first ?? .max, truncated, "the truncated unit inside the first run")
        XCTAssertTrue(order.contains { $0 < resumed } && order.contains { $0 >= resumed }, "the track before the pause and after")
        let decoded = try DecodedSound(.trueHD, read)
        XCTAssertEqual(decoded.samples, read.count * SilentTrueHD.samplesPerUnit, "every unit decoded")
    }

    /// TrueHD richer than the two-channel carrier holds (units of 1,200 bytes, about 11.5 Mbit/s, against
    /// 640 bytes of room a unit): every unit of the track laid is laid within half a MAT frame of its
    /// own place, never drifting later; what does not fit is left out and counted, and the track goes
    /// on from its major syncs.
    func testTrueHDRicherThanTheCarrierNeverDriftsOffItsPlaces() throws {
        let silence = try PassthroughClip.silence("passthrough-truehd.mka", as: .trueHD)
        let unit = TrueHDUnitLaying.unitFrames
        let fed = 1200 * 4
        let units = (0..<fed).map { (Int64($0) * unit, Self.richUnit($0)) }
        var stream = Stream(silence, source: ClipSource(units), opening: OpeningSilence.warm)
        let anchor = stream.anchor(film: 0, ahead: stream.line.trackMayStart)
        stream.line.run(from: anchor)
        stream.play(OpeningSilence.warm + 3)
        let reader = BurstReader(stream.carrier)
        XCTAssertEqual(reader.faults, [])
        let firstMAT = try XCTUnwrap(reader.bursts.first { $0.dataType == 22 })
        // A MAT frame's payload less its three codes spans one burst's frames.
        let payload = Int64(MATFramer.frameBytes - 48)
        var laid = 0
        for (read, place) in zip(reader.units, reader.unitPlaces) {
            guard let index = Self.richIndex(read) else { continue }
            laid += 1
            let frame = Int64(firstMAT.start) + Int64(place) / payload * TrueHDUnitLaying.overrunLimit * 2
                + Int64(place) % payload * TrueHDUnitLaying.overrunLimit * 2 / payload
            XCTAssertLessThanOrEqual(abs(frame - anchor.place(Int64(index) * unit)), TrueHDUnitLaying.overrunLimit + 2 * unit,
                                     "unit \(index) laid \(frame - anchor.place(Int64(index) * unit)) frames off its place")
        }
        XCTAssertGreaterThan(laid, 1200, "the track laid")
        XCTAssertLessThan(laid, 3 * 1200, "not all of three seconds fit")
        XCTAssertGreaterThan(stream.overran, 0, "and that is counted")
    }

    /// A TrueHD access unit of 1,200 bytes, 40 samples, its timing field counting on; a major sync every
    /// 24 units; its index written in its body to be found again.
    private static func richUnit(_ index: Int) -> Data {
        var unit = [UInt8](repeating: 0, count: 1200)
        unit[0] = UInt8(600 >> 8)
        unit[1] = UInt8(600 & 0xFF)
        let timing = (index * 40) & 0xFFFF
        unit[2] = UInt8(timing >> 8)
        unit[3] = UInt8(timing & 0xFF)
        if index % 24 == 0 { unit.replaceSubrange(4..<8, with: [0xF8, 0x72, 0x6F, 0xBA]) }
        unit.replaceSubrange(16..<24, with: [0x52, 0x49, 0x43, 0x48, UInt8(index >> 24 & 0xFF), UInt8(index >> 16 & 0xFF),
                                              UInt8(index >> 8 & 0xFF), UInt8(index & 0xFF)])
        return Data(unit)
    }

    private static func richIndex(_ unit: Data) -> Int? {
        let u = [UInt8](unit)
        guard u.count == 1200, u[16..<20] == [0x52, 0x49, 0x43, 0x48] else { return nil }
        return Int(u[20]) << 24 | Int(u[21]) << 16 | Int(u[22]) << 8 | Int(u[23])
    }
}
