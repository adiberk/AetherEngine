import Foundation
import CoreMedia
import Testing
@testable import AetherEngine

/// A passed-through track's packets kept beside the picture's segments (`TrackPacketStore`): read by
/// time and by order, never longer than the cache keeps each segment (a seek back into cached segments
/// finds them; every way a segment leaves takes them), only near where the stream reads (further behind,
/// the segment goes with its sound, so a rewind there reads both again), and a newer producer's write
/// never mixed with an older one's.
@Suite("TrackPacketStore")
struct TrackPacketStoreTests {
    private static func film(_ ms: Int64) -> CMTime { CMTime(value: ms, timescale: 1000) }
    private static func bytes(_ tag: UInt8) -> Data { Data([tag]) }

    /// Packets every 32 ms from `fromMs` to before `toMs`, tagged by their time, into `segment`.
    private static func fill(_ store: TrackPacketStore, segment: Int, fromMs: Int64, toMs: Int64, epoch: UInt64 = 1) {
        var ms = fromMs
        while ms < toMs {
            store.add(bytes(UInt8(truncatingIfNeeded: ms / 32)), film: film(ms), segment: segment, epoch: epoch)
            ms += 32
        }
    }

    private static func staged(_ cache: SegmentCache) throws -> URL {
        let url = cache.sessionDir.appendingPathComponent("staging-\(UUID().uuidString).tmp")
        try Data(repeating: 0xAB, count: 10).write(to: url)
        return url
    }

    @Test("Read by time, then by order across a segment's end; two packets of one stamp both come, in order")
    func byTimeAndByOrder() throws {
        let store = TrackPacketStore()
        Self.fill(store, segment: 0, fromMs: 0, toMs: 4000)
        store.add(Self.bytes(0xF0), film: Self.film(4000), segment: 1, epoch: 1)
        store.add(Self.bytes(0xF1), film: Self.film(4000), segment: 1, epoch: 1)
        store.add(Self.bytes(0xF2), film: Self.film(4001), segment: 1, epoch: 1)

        let first = try #require(store.packet(from: Self.film(3950)))
        #expect(first.film == Self.film(3968))
        let crossed = try #require(store.packet(after: first))
        #expect(crossed.data == Self.bytes(0xF0))
        let twin = try #require(store.packet(after: crossed))
        #expect(twin.data == Self.bytes(0xF1))
        let last = try #require(store.packet(after: twin))
        #expect(last.data == Self.bytes(0xF2))
        #expect(store.packet(after: last) == nil)
        #expect(store.packet(from: Self.film(4002)) == nil)
    }

    @Test("A track that starts after the picture is found from the film's start; a segment not read yet is never jumped")
    func neverJumpsWhatIsNotRead() throws {
        let store = TrackPacketStore()
        Self.fill(store, segment: 0, fromMs: 256, toMs: 4000)
        Self.fill(store, segment: 3, fromMs: 12000, toMs: 16000)
        #expect(store.packet(from: .zero)?.film == Self.film(256))
        // Segments 1 and 2 are not read yet: from inside them, and after segment 0's last, nothing.
        #expect(store.packet(from: Self.film(6000)) == nil)
        let last = try #require(store.packet(from: Self.film(3968)))
        #expect(store.packet(after: last) == nil)
    }

    @Test("A late packet from an older producer than the one a segment holds is let go")
    func lateOldPacketsAreLetGo() throws {
        let store = TrackPacketStore()
        Self.fill(store, segment: 2, fromMs: 8000, toMs: 8100, epoch: 5)
        store.add(Self.bytes(0xEE), film: Self.film(8016), segment: 2, epoch: 4)
        var packet = try #require(store.packet(from: Self.film(8000)))
        var seen = [packet.data]
        while let next = store.packet(after: packet) { seen.append(next.data); packet = next }
        #expect(!seen.contains(Self.bytes(0xEE)))
        #expect(seen.count == 4)
    }

    @Test("A segment written again waits beside the one the cache serves until the cache adopts it")
    func rewriteShownAtAdoption() throws {
        let cache = SegmentCache(forwardWindow: 5, backwardWindow: 5)
        defer { cache.close() }
        let store = TrackPacketStore()
        cache.keepTrackPackets(in: store)
        store.add(Self.bytes(0x01), film: Self.film(0), segment: 0, epoch: 1)
        cache.adopt(index: 0, stagingPath: try Self.staged(cache), byteCount: 10)

        store.add(Self.bytes(0x02), film: Self.film(0), segment: 0, epoch: 2)
        #expect(store.packet(from: .zero)?.data == Self.bytes(0x01))
        cache.adopt(index: 0, stagingPath: try Self.staged(cache), byteCount: 10)
        #expect(store.packet(from: .zero)?.data == Self.bytes(0x02))
    }

    @Test("A seek back into cached segments finds their sound; the window moving on takes it with the segment")
    func livesAsLongAsTheSegment() throws {
        let cache = SegmentCache(forwardWindow: 2, backwardWindow: 1)
        defer { cache.close() }
        let store = TrackPacketStore()
        cache.keepTrackPackets(in: store)
        for index in 0..<4 {
            Self.fill(store, segment: index, fromMs: Int64(index) * 4000, toMs: Int64(index + 1) * 4000)
            cache.adopt(index: index, stagingPath: try Self.staged(cache), byteCount: 10)
        }
        cache.declareTarget(1)
        #expect(store.packet(from: Self.film(100))?.film == Self.film(128))

        cache.declareTarget(3)
        #expect(cache.peekURL(index: 0) == nil)
        #expect(cache.peekURL(index: 1) == nil)
        #expect(store.packet(from: Self.film(100)) == nil)
        #expect(store.packet(from: Self.film(7990))?.film == Self.film(8000))
    }

    @Test("Evicted below a cutoff, a segment's sound and its video reach go with it")
    func evictBelowForgetsEverything() throws {
        let cache = SegmentCache(forwardWindow: 10, backwardWindow: 10)
        defer { cache.close() }
        let store = TrackPacketStore()
        cache.keepTrackPackets(in: store)
        for index in 0..<3 {
            Self.fill(store, segment: index, fromMs: Int64(index) * 4000, toMs: Int64(index + 1) * 4000)
            cache.adopt(index: index, stagingPath: try Self.staged(cache), byteCount: 10,
                        videoReach: .syncAt(offsetSeconds: 0))
        }
        cache.evictBelow(2)
        #expect(cache.videoReach(0) == nil)
        #expect(cache.videoReach(1) == nil)
        #expect(cache.videoReach(2) != nil)
        #expect(store.packet(from: Self.film(100)) == nil)
        #expect(store.packet(from: Self.film(4100)) == nil)
        #expect(store.packet(from: Self.film(7990))?.film == Self.film(8000))
    }

    @Test("A write given up before the cache took it leaves nothing; one the cache holds keeps its sound")
    func abandonedWrites() throws {
        let cache = SegmentCache(forwardWindow: 10, backwardWindow: 10)
        defer { cache.close() }
        let store = TrackPacketStore()
        cache.keepTrackPackets(in: store)
        Self.fill(store, segment: 0, fromMs: 0, toMs: 4000)
        cache.adopt(index: 0, stagingPath: try Self.staged(cache), byteCount: 10)
        Self.fill(store, segment: 0, fromMs: 0, toMs: 2000, epoch: 2)
        cache.abandonInProgress(index: 0, epoch: 2)
        #expect(store.packet(from: Self.film(3000))?.film == Self.film(3008))

        Self.fill(store, segment: 1, fromMs: 4000, toMs: 6000)
        cache.abandonInProgress(index: 1, epoch: 1)
        #expect(store.packet(from: Self.film(4000)) == nil)
    }

    @Test("An older producer giving up a segment leaves a newer producer's run of it")
    func anOlderAbandonLeavesTheNewerRun() throws {
        let cache = SegmentCache(forwardWindow: 10, backwardWindow: 10)
        defer { cache.close() }
        let store = TrackPacketStore()
        cache.keepTrackPackets(in: store)
        Self.fill(store, segment: 0, fromMs: 0, toMs: 2000)
        cache.adopt(index: 0, stagingPath: try Self.staged(cache), byteCount: 10)
        Self.fill(store, segment: 0, fromMs: 0, toMs: 4000, epoch: 2)
        cache.abandonInProgress(index: 0, epoch: 1)
        cache.adopt(index: 0, stagingPath: try Self.staged(cache), byteCount: 10)
        #expect(store.packet(from: Self.film(3000))?.film == Self.film(3008), "the newer run was wiped by the older's abandon")
    }

    @Test("A packet the stream is in the middle of, its segment written again and adopted, goes on in the new run")
    func readingGoesOnAcrossARewrite() throws {
        let cache = SegmentCache(forwardWindow: 10, backwardWindow: 10)
        defer { cache.close() }
        let store = TrackPacketStore()
        cache.keepTrackPackets(in: store)
        Self.fill(store, segment: 0, fromMs: 0, toMs: 4000)
        cache.adopt(index: 0, stagingPath: try Self.staged(cache), byteCount: 10)
        let reading = try #require(store.packet(from: Self.film(1000)))
        Self.fill(store, segment: 0, fromMs: 0, toMs: 4000, epoch: 2)
        cache.adopt(index: 0, stagingPath: try Self.staged(cache), byteCount: 10)
        #expect(store.packet(after: reading)?.film == CMTimeAdd(reading.film, Self.film(32)))
    }

    @Test("Closed, the cache keeps nothing")
    func closeForgetsAll() {
        let cache = SegmentCache(forwardWindow: 10, backwardWindow: 10)
        let store = TrackPacketStore()
        cache.keepTrackPackets(in: store)
        Self.fill(store, segment: 0, fromMs: 0, toMs: 4000)
        cache.close()
        #expect(store.packet(from: .zero) == nil)
    }

    // MARK: - Only near where the film is read

    /// A film played through the provider as AVPlayer and the producer play it: four-second segments,
    /// the producer ten segments past AVPlayer's fetch, the stream reading the track up to the picture,
    /// a TrueHD track's 1,200 packets a second, and a cache whose budget forgets nothing.
    private final class Film: @unchecked Sendable {
        static let perSecond: Int64 = 1200
        static let segmentSeconds: Int64 = 4
        static let packetBytes = 40
        static let segments = 200

        let cache = SegmentCache(forwardWindow: 10, backwardWindow: 20, retentionBudgetBytes: 1 << 40)
        let store = TrackPacketStore()
        private let lock = NSLock()
        private var _restarts: [Int] = []
        var restarts: [Int] { lock.withLock { _restarts } }
        lazy var provider = VideoSegmentProvider(
            cache: cache,
            segments: (0..<Self.segments).map { i in
                HLSVideoEngine.Segment(startPts: Int64(i) * 4000, endPts: Int64(i + 1) * 4000,
                                       startSeconds: Double(i) * 4, durationSeconds: 4)
            },
            codecsString: "hvc1.2.4.L120.B0", supplementalCodecs: nil, resolution: (1920, 1080),
            videoRange: .sdr, frameRate: 24, hdcpLevel: nil, sourceBitrate: 8_000_000,
            restartHandler: { [weak self] index in
                // The producer re-anchored at `index`: a newer producer reads that segment again.
                guard let self else { return }
                self.lock.withLock { self._restarts.append(index) }
                self.write(index, epoch: 2)
            })
        /// The last segment the producer wrote.
        private(set) var front = -1
        /// The last packet the stream read.
        private(set) var read: TrackPacket?

        init() { cache.keepTrackPackets(in: store) }
        deinit { cache.close() }

        static func film(_ order: Int64) -> CMTime { CMTime(value: order, timescale: Int32(perSecond)) }
        static func at(_ seconds: Int64) -> CMTime { CMTime(value: seconds, timescale: 1) }

        /// The producer of `epoch` reads segment `index`'s packets and the cache takes the segment.
        func write(_ index: Int, epoch: UInt64 = 1) {
            let first = Int64(index) * Self.segmentSeconds * Self.perSecond
            for order in first..<(first + Self.segmentSeconds * Self.perSecond) {
                store.add(Data(repeating: UInt8(epoch), count: Self.packetBytes), film: Self.film(order),
                          segment: index, epoch: epoch)
            }
            cache.store(index: index, data: Data(repeating: 0xAB, count: 10))
        }

        /// The picture plays through segment `last`: AVPlayer fetches a segment past it, the producer
        /// stays ten past that, and the stream reads (unless `reading` is false) up to the picture.
        func play(through last: Int, reading: Bool = true) {
            for playing in 0...last {
                while front < min(playing + 11, Self.segments - 1) {
                    front += 1
                    write(front)
                }
                _ = provider.mediaSegment(at: playing + 1)
                if reading { readTo(Self.at(Int64(playing + 1) * Self.segmentSeconds)) }
            }
        }

        /// The stream reads on to `end`, from `start` if it has read nothing yet.
        func readTo(_ end: CMTime, from start: CMTime = .zero) {
            var packet = read.map(store.packet(after:)) ?? store.packet(from: start)
            while let next = packet, CMTimeCompare(next.film, end) < 0 {
                read = next
                packet = store.packet(after: next)
            }
        }

        /// A seek: the stream reads anew from `place`.
        func seek(to place: CMTime) {
            read = nil
            readTo(CMTimeAdd(place, Self.at(1)), from: place)
        }
    }

    /// Ten minutes of the film: the kept stretch behind the stream (`keptBehind`, plus the segment it
    /// starts in), and what the producer read ahead: its ten segments past AVPlayer's fetch, which is a
    /// segment past the picture.
    private static let mostHeld = Int((CMTimeGetSeconds(TrackPacketStore.keptBehind) + 4 + 12 * 4)) * 1200

    @Test("Ten minutes of a TrueHD track, the cache forgetting nothing: the store holds the kept stretch and what is ahead")
    func holdsOnlyNearTheReading() throws {
        let film = Film()
        film.play(through: 149)
        let held = film.store.held
        #expect(held.packets <= Self.mostHeld, "held \(held.packets) packets")
        #expect(held.packets >= Int(CMTimeGetSeconds(TrackPacketStore.keptBehind)) * 1200)
        #expect(held.bytes == held.packets * Film.packetBytes)
        // What is let go goes with its picture, so a seek there is a place never read.
        #expect(film.cache.peekURL(index: 0) == nil)
        #expect(film.cache.peekURL(index: 100) == nil)
        #expect(film.store.packet(from: Film.at(300)) == nil)
    }

    @Test("A skip back inside the kept stretch is served from the store and the cache, and plays on, with no restart")
    func aSkipBackInsideIsServed() throws {
        let film = Film()
        film.play(through: 149)
        #expect(film.provider.mediaSegment(at: 135) != nil)
        #expect(film.restarts.isEmpty)
        film.seek(to: Film.at(540))
        #expect(film.read.map { $0.film >= Film.at(540) && CMTimeCompare($0.film, Film.at(541)) < 0 } == true)
        // Read on to the picture, every packet in turn.
        var packet = try #require(film.read)
        while let next = film.store.packet(after: packet), CMTimeCompare(next.film, Film.at(600)) < 0 {
            #expect(next.order == packet.order + 1)
            packet = next
        }
        #expect(packet.film == Film.film(600 * 1200 - 1))
    }

    @Test("A rewind behind the kept stretch is a place never read: the producer reads it again and it plays on")
    func aRewindBehindReadsAgain() throws {
        let film = Film()
        film.play(through: 149)
        #expect(film.provider.mediaSegment(at: 75) != nil)
        #expect(film.restarts == [75])
        // The new producer's run is kept, though the stream has not read there yet.
        film.write(76, epoch: 2)
        film.seek(to: Film.at(300))
        let first = try #require(film.read)
        #expect(first.data.first == 2)
        film.readTo(Film.at(308))
        #expect(film.read?.film == Film.film(308 * 1200 - 1))
    }

    @Test("A producer restart over a stretch still kept waits beside the run served until the cache adopts it")
    func aRestartInsideKeepsShownAndStaged() throws {
        let film = Film()
        film.play(through: 149)
        let rewritten = 145
        let first = Int64(rewritten) * Film.segmentSeconds * Film.perSecond
        for order in first..<(first + 100) {
            film.store.add(Data(repeating: 2, count: Film.packetBytes), film: Film.film(order), segment: rewritten, epoch: 2)
        }
        #expect(film.store.packet(from: Film.at(580))?.data.first == 1)
        film.cache.store(index: rewritten, data: Data(repeating: 0xAB, count: 10))
        #expect(film.store.packet(from: Film.at(580))?.data.first == 2)
    }

    @Test("A track the stream does not read while the film plays never grows with it")
    func unreadDoesNotGrow() throws {
        let film = Film()
        film.play(through: 149, reading: false)
        #expect(film.store.held.packets <= Int(CMTimeGetSeconds(TrackPacketStore.keptSpan) + 4) * 1200)
        #expect(film.cache.peekURL(index: 0) == nil)
    }
}
