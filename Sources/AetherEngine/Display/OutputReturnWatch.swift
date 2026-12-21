import Foundation

/// After the output has left (the HDMI link gone, the route empty), whether the route and the display
/// are back for a passed-through title's stream to open from rest again, judged on readings taken in
/// turn: both read back, and have read back without a break for `heldForMs`. Past `longestMs` it gives
/// up and names what is still away. Whatever the title's range: an SDR title's return waits as an HDR
/// one's does.
struct OutputReturnWatch: Equatable, Sendable {
    enum Verdict: Equatable, Sendable {
        /// Not yet: keep reading.
        case waiting
        /// Both back and held, `afterMs` from the first reading.
        case back(afterMs: Int)
        /// Given up: the sound does not leave by HDMI.
        case outputAway
        /// Given up: the route is back, the display is not.
        case displayAway
    }

    /// How long the route and the display must both have read back, without a break, before the title
    /// is reloaded. Heard on the owner's bar (2026-12-21, 11:20): the route came back at 17.993, the
    /// panel still read Match Content off (the display away) at 18.265 and on at 19.770; the reload had
    /// started at the route's return and written the panel's default mode into the absent display (no
    /// switch seen), and its stream was static. The return heard clean that morning opened its reload
    /// 5.5 s after the route came back, the display long back. Two seconds of both reading back is a
    /// margin over the 1.8 s the display trailed the route, not a measured threshold.
    static let heldForMs = 2_000

    /// How long a return waits for both, from its first reading, before it gives up: a TV switched off
    /// or set to another input is gone for minutes, and the losses heard on 2026-12-21 (3.7 s and 3.1 s
    /// of an empty route) and the 1.8 s the display trailed the route fit in it with room.
    static let longestMs = 10_000

    /// The first reading's time, and the time both last started reading back (nil while one is away).
    private var firstMs: Int?
    private var backSinceMs: Int?

    /// One reading at `atMs` (any monotonic milliseconds): whether the sound leaves by HDMI, whether the
    /// display is back (`DisplayCriteriaController.displayIsBack`).
    mutating func read(atMs now: Int, outputBack: Bool, displayBack: Bool) -> Verdict {
        let first = firstMs ?? now
        firstMs = first
        if outputBack && displayBack {
            let since = backSinceMs ?? now
            backSinceMs = since
            // Both back at the limit: the hold is let finish.
            return now - since >= Self.heldForMs ? .back(afterMs: now - first) : .waiting
        }
        backSinceMs = nil
        guard now - first >= Self.longestMs else { return .waiting }
        return outputBack ? .displayAway : .outputAway
    }
}
