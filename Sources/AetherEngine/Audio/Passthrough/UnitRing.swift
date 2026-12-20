import Foundation
import CoreMedia
import os

/// The frames an output unit plays (`UnitOutput`), kept by their frame on the stream's clock: the
/// stream writes each piece at the frame it hands it for, and the unit's render callback takes the
/// next frames from where it last stopped, zeros past what was written, so the frames played are one
/// unbroken run, as the stream laid them. Each render says when its first frame is heard, which is
/// the stream's clock: a frame maps to host time and back from the last render, at the carrier's rate,
/// and the frame heard now (`heardFrame(at:)`) is what the stream counts as played, so a close ends
/// only once its last burst has been heard, the unit's buffer and the output's latency included.
///
/// One writer (the stream's queue) and the render thread. A piece is taken whole or not at all: one
/// that starts where the render has already been is refused as late, so the receiver never hears a
/// burst's tail with no preamble. The writer copies outside the lock, into frames past what the render
/// may read, and only publishes them under it, so a render never waits on a copy; nothing in a render
/// allocates. Until its clock starts (`startTheClock()`) a render plays zeros and takes nothing.
/// Platform independent, so the Mac's tests hold it.
final class UnitRing: @unchecked Sendable {
    /// When a render's first frame is heard, after the host time its callback is given: the session's
    /// output latency, read once as the output is made.
    private let latency: CMTime
    /// The frames it holds ahead of the render.
    private let capacity: Int64
    private let bytesPerFrame: Int
    private let storage: UnsafeMutableRawPointer
    private let lock: UnsafeMutablePointer<os_unfair_lock>
    // Guarded by `lock`.
    private var read: Int64 = 0
    private var written: Int64 = 0
    private var anchor: (frame: Int64, heard: CMTime)?
    private var missing: Int64 = 0
    private var heard: Int64 = 0
    private var clockRuns = false

    /// A ring of `seconds` of `carrier`'s frames, heard `latency` after its renders' host times.
    init(carrier: Carrier, seconds: TimeInterval, latency: CMTime) {
        self.latency = latency
        capacity = Carrier.frames(seconds)
        bytesPerFrame = carrier.bytesPerFrame
        storage = UnsafeMutableRawPointer.allocate(byteCount: Int(capacity) * bytesPerFrame, alignment: 16)
        storage.initializeMemory(as: UInt8.self, repeating: 0, count: Int(capacity) * bytesPerFrame)
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
    }

    deinit {
        storage.deallocate()
        lock.deallocate()
    }

    private func locked<T>(_ work: () -> T) -> T {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        return work()
    }

    /// The frame heard at `now`: from the last render's place, never past what the unit has taken and
    /// never back from what was heard before. It stands still while no render comes (an interruption).
    func heardFrame(at now: CMTime) -> Int64 {
        locked {
            guard let anchor else { return heard }
            heard = max(heard, min(read, anchor.frame + Carrier.frames(CMTimeSubtract(now, anchor.heard))))
            return heard
        }
    }

    /// The stream's clock starts: from here a render takes frames from frame 0 and says when they are
    /// heard. Before it (the unit's first run, stopped about 60 ms in so its clock device can be set:
    /// `UnitOutput.start(_:timedBy:wait:clockStarts:)`), a render plays zeros and takes nothing, so no
    /// burst is eaten or cut by a run that stops wherever it stops.
    func startTheClock() {
        locked { clockRuns = true }
    }

    /// Frames played as zeros because nothing had been written for them yet.
    var framesMissing: Int64 { locked { missing } }

    /// The frame heard at `hostTime`; nil before the first render.
    func frame(atHostTime hostTime: CMTime) -> Int64? {
        locked { anchor.map { $0.frame + Carrier.frames(CMTimeSubtract(hostTime, $0.heard)) } }
    }

    /// The host time `frame` is heard at; nil before the first render.
    func hostTime(atFrame frame: Int64) -> CMTime? {
        locked { anchor.map { CMTimeAdd($0.heard, Carrier.time(frame - $0.frame)) } }
    }

    /// Takes `words` to play from `frame` on, whole: late, taking nothing, when the render has passed
    /// `frame` (before the copy, or during it); full, taking nothing, while the ring has no room for them
    /// ahead of the render; failed over frames already written (the stream hands each piece at or after
    /// the last one's end). A gap after what was written plays as zeros.
    func write(_ words: Data, at frame: Int64) -> ReceiverOutputAnswer {
        let frames = Int64(words.count / bytesPerFrame)
        let end = frame + frames
        let (refused, from) = locked { () -> (ReceiverOutputAnswer?, Int64) in
            if frame < read { return (.late, 0) }
            if frame < written { return (.failed("a piece handed over frames already written, at frame \(frame)"), 0) }
            return (end - read <= capacity ? nil : .full, written)
        }
        if let refused { return refused }
        // Frames from `from` on are past what a render may read until `written` moves, and stay within
        // one lap ahead of `read`, which only grows: written here with no lock held.
        zero(from: from, to: frame)
        words.withUnsafeBytes { raw in copy(raw.baseAddress!, at: frame, frames: frames) }
        return locked {
            // A render that passed the piece's start during the copy played zeros there: the rest of it
            // is never published, so no tail of a burst follows them.
            guard read <= frame else { return .late }
            written = end
            return .taken
        }
    }

    /// The unit's render: `frames` frames into `buffer`, whose first frame plays at `hostTime` (the
    /// callback's own, or nil when the unit gave none: then the last render's place moves on by the
    /// frames it took, so the clock never steps back) and is heard `latency` later.
    func render(into buffer: UnsafeMutableRawPointer, frames: Int, at hostTime: CMTime?) {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        guard clockRuns else {
            buffer.initializeMemory(as: UInt8.self, repeating: 0, count: frames * bytesPerFrame)
            return
        }
        if let hostTime {
            anchor = (read, CMTimeAdd(hostTime, latency))
        } else if let last = anchor {
            anchor = (read, CMTimeAdd(last.heard, Carrier.time(read - last.frame)))
        }
        var done: Int64 = 0
        let total = Int64(frames)
        while done < total {
            let at = read + done
            let destination = buffer + Int(done) * bytesPerFrame
            if at < written {
                let slot = at % capacity
                let run = min(total - done, written - at, capacity - slot)
                destination.copyMemory(from: storage + Int(slot) * bytesPerFrame, byteCount: Int(run) * bytesPerFrame)
                done += run
            } else {
                let run = total - done
                destination.initializeMemory(as: UInt8.self, repeating: 0, count: Int(run) * bytesPerFrame)
                missing += run
                done += run
            }
        }
        read += total
        written = max(written, read)
    }

    private func copy(_ source: UnsafeRawPointer, at start: Int64, frames: Int64) {
        var done: Int64 = 0
        while done < frames {
            let slot = (start + done) % capacity
            let run = min(frames - done, capacity - slot)
            (storage + Int(slot) * bytesPerFrame).copyMemory(from: source + Int(done) * bytesPerFrame, byteCount: Int(run) * bytesPerFrame)
            done += run
        }
    }

    private func zero(from start: Int64, to end: Int64) {
        var at = start
        while at < end {
            let slot = at % capacity
            let run = min(end - at, capacity - slot)
            (storage + Int(slot) * bytesPerFrame).initializeMemory(as: UInt8.self, repeating: 0, count: Int(run) * bytesPerFrame)
            at += run
        }
    }
}
