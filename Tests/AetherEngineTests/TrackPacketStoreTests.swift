import Foundation
import CoreMedia
import Testing
@testable import AetherEngine

/// A passed-through track's packets kept beside the picture's segments (`TrackPacketStore`): read by
/// time and by order, kept exactly as long as the cache keeps each segment (a seek back into cached
/// segments finds them; every way a segment leaves takes them), and a newer producer's write never
/// mixed with an older one's.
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
}
