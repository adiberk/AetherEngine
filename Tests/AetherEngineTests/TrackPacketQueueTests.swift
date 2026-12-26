import Foundation
import CoreMedia
import Testing
@testable import AetherEngine

/// The software path's passed-through packets (`TrackPacketQueue`): read by time and in order, kept until
/// the stream has read past them, and nothing read for an old place outlives a seek.
@Suite("TrackPacketQueue")
struct TrackPacketQueueTests {
    private static func film(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: 1000) }

    /// A queue of one packet every 32 ms from `start` for `seconds`, each packet's bytes its place.
    private static func filled(from start: Double = 0, seconds: Double) -> TrackPacketQueue {
        let queue = TrackPacketQueue()
        for step in 0..<Int(seconds / 0.032) {
            queue.add(Data([UInt8(step % 256)]), film: film(start + Double(step) * 0.032), epoch: queue.epoch)
        }
        return queue
    }

    @Test("Read from a time, then packet after packet in the order they were read")
    func readsByTimeThenInOrder() throws {
        let queue = Self.filled(seconds: 1)
        var packet = try #require(queue.packet(from: Self.film(0.1)))
        #expect(packet.data == Data([4]))
        var places = [4]
        while let next = queue.packet(after: packet) { places.append(Int(next.data[0])); packet = next }
        #expect(places == Array(4..<31))
    }

    @Test("A seek's clear lets go of everything, and a packet read before it is not kept")
    func aClearLetsGoOfTheOldPlace() throws {
        let queue = Self.filled(seconds: 1)
        let before = queue.epoch
        queue.clear()
        queue.add(Data([99]), film: Self.film(0.5), epoch: before)
        #expect(queue.packet(from: .zero) == nil, "a packet read for the old place stood in front of the new one")
        queue.add(Data([7]), film: Self.film(6), epoch: queue.epoch)
        #expect(queue.packet(from: Self.film(5.9))?.data == Data([7]))
    }

    @Test("A packet is kept until the stream has read past it by keptBehind, so a resume reads it again")
    func keptBehindWhatWasRead() throws {
        let queue = Self.filled(seconds: 4)
        var packet = try #require(queue.packet(from: .zero))
        while CMTimeGetSeconds(packet.film) < 3, let next = queue.packet(after: packet) { packet = next }
        let kept = try #require(queue.packet(from: .zero))
        #expect(abs(CMTimeGetSeconds(kept.film) - (CMTimeGetSeconds(packet.film) - 2)) < 0.04,
                "kept from \(CMTimeGetSeconds(kept.film)) s with the read at \(CMTimeGetSeconds(packet.film)) s")
        #expect(queue.packet(after: kept) != nil, "the chain still runs from what is kept")
    }

    @Test("The track's end is its last packet once the file is read through; it stands across a seek, and a packet past it puts it off")
    func theTracksEnd() {
        let queue = Self.filled(seconds: 1)
        #expect(queue.end == nil, "nothing more yet is not the end")
        let before = queue.epoch
        queue.fileEnded(epoch: before)
        #expect(queue.end == Self.film(30 * 0.032))
        queue.clear()
        queue.fileEnded(epoch: queue.epoch)
        #expect(queue.end == Self.film(30 * 0.032), "a read past the track's end, with no packet of it, moves nothing")
        queue.add(Data([1]), film: Self.film(2), epoch: queue.epoch)
        #expect(queue.end == nil)
        queue.fileEnded(epoch: before)
        #expect(queue.end == nil, "an end read before the seek is let go")
    }

    @Test("A track nobody reads (muted while the film plays) is kept no further back than keptSpan, and reads on from its place")
    func anUnreadTrackIsBounded() throws {
        let queue = Self.filled(seconds: 120)
        let oldest = try #require(queue.packet(from: .zero))
        #expect(CMTimeGetSeconds(oldest.film) >= 120 - 0.032 - CMTimeGetSeconds(TrackPacketQueue.keptSpan) - 0.001,
                "kept from \(CMTimeGetSeconds(oldest.film)) s after two minutes unread")
        let unmuted = try #require(queue.packet(from: Self.film(116)))
        #expect(queue.packet(after: unmuted) != nil)
    }
}

/// A passed-through title's clock on the software path (`AudioOutput.SoundTie`): every start is scheduled
/// where the sound loses nothing, and every write is said to the sound as the picture's reading.
@Suite("The software clock tied to the sound")
struct SoundTieTests {
    private final class Heard: @unchecked Sendable {
        private let lock = NSLock()
        private var _readings: [PictureReading] = []
        var readings: [PictureReading] { lock.withLock { _readings } }
        func add(_ reading: PictureReading) { lock.withLock { _readings.append(reading) } }
    }

    @Test("A start is scheduled no sooner than the sound loses nothing from, and every write is a reading")
    func startsWhereTheSoundLosesNothing() {
        let output = AudioOutput(outputLatency: { 0 })
        let heard = Heard()
        let soonest = CMTimeAdd(CMClockGetTime(CMClockGetHostTimeClock()), CMTime(value: 1, timescale: 1))
        output.soundTie = AudioOutput.SoundTie(soundLosesNothingFrom: { soonest }, moved: heard.add)

        output.seekClock(to: CMTime(seconds: 5, preferredTimescale: 90_000), rate: 1)
        output.pause()

        let readings = heard.readings
        #expect(readings.count == 2)
        guard readings.count == 2 else { return }
        #expect(readings[0].rate == 1)
        #expect(abs(CMTimeGetSeconds(readings[0].film) - 5) < 0.001)
        #expect(CMTimeCompare(readings[0].hostTime, soonest) >= 0, "a start the sound would lose some of")
        #expect(readings[1].rate == 0)
        output.stop()
    }

    @Test("A start asked later than the sound needs keeps its own time; with no stream it is as asked")
    func aLaterStartKeepsItsTime() {
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        let later = CMTimeAdd(now, CMTime(value: 2, timescale: 1))
        #expect(AudioOutput.SoundTie.start(asked: later, soundLosesNothingFrom: now) == later)
        #expect(AudioOutput.SoundTie.start(asked: now, soundLosesNothingFrom: nil) == now)
    }

    @Test("A start bound by the sound leaves it the time the start takes to reach it")
    func aBoundStartLeavesTheSoundItsReach() {
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        let floor = CMTimeAdd(now, CMTime(value: 2, timescale: 10))
        #expect(AudioOutput.SoundTie.start(asked: now, soundLosesNothingFrom: floor)
                == CMTimeAdd(floor, AudioOutput.SoundTie.reachesTheSoundWithin))
    }

    @Test("The sound's floor is read outside the output's lock: the sound takes its own locks to answer")
    func theFloorIsReadOutsideTheLock() {
        let output = AudioOutput(outputLatency: { 0 })
        let underTheLock = Heard()
        output.soundTie = AudioOutput.SoundTie(soundLosesNothingFrom: {
            // Under the output's lock, a read of the tie from another thread waits until it is let go.
            let read = DispatchSemaphore(value: 0)
            DispatchQueue.global().async { _ = output.soundTie; read.signal() }
            if read.wait(timeout: .now() + 0.5) == .timedOut { underTheLock.add(PictureReading(film: .zero, hostTime: .zero, rate: 0, rateAgainstSound: nil)) }
            return nil
        }, moved: { _ in })
        output.seekClock(to: CMTime(seconds: 5, preferredTimescale: 90_000), rate: 1)
        output.setRate(1)
        output.pause()
        output.setRate(1)
        #expect(underTheLock.readings.isEmpty, "read under the output's lock \(underTheLock.readings.count) time(s)")
        output.stop()
    }
}
