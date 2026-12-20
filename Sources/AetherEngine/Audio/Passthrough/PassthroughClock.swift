import Foundation

/// Where each burst goes on the source's clock, in carrier frames. Bursts last exactly as long as
/// the audio in them, so they are laid end to end from the first packet's time; a gap in the source
/// (a damaged stretch the demuxer skipped) moves the line to where the source says it is.
struct PassthroughClock {
    /// How far the line may drift from the packets before it is moved: well past a burst held back
    /// (a DTS type IV burst lasts up to 43 ms) and short of anything heard as out of step.
    static let tolerance = Int64(Carrier.rate / 4)

    private var next: Int64?
    private var firstFed: Int64?
    private var lastFed: Int64?

    mutating func reset() {
        next = nil
        firstFed = nil
        lastFed = nil
    }

    /// A packet of the source was fed, at `frame` on the carrier's clock (nil when it had no stamp).
    mutating func fed(at frame: Int64?) {
        guard let frame else { return }
        if firstFed == nil { firstFed = frame }
        lastFed = frame
    }

    /// The carrier frame a burst of `frames` starts at, or nil before any stamped packet; `moved` when
    /// the line had drifted and was put back.
    mutating func place(frames: Int) -> (start: Int64, moved: Bool)? {
        var moved = false
        if next == nil {
            guard let firstFed else { return nil }
            next = firstFed
        } else if let lastFed, abs(next! + Int64(frames) - lastFed) > Self.tolerance {
            next = lastFed - Int64(frames)
            moved = true
        }
        let start = next!
        next = start + Int64(frames)
        return (start, moved)
    }
}
