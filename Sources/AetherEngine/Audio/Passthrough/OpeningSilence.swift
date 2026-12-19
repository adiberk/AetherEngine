import Foundation

/// How long a receiver's stream is the track's silence before the track's first burst, by the state the
/// receiver is in; `ReceiverSound` picks one, from what it last sent and when, and nothing else reads
/// these. Each heard on a soundbar with counting
/// clips (2026-12-17, HomeTV's `docs/notes/sound-passthrough-2026-12.md`).
enum OpeningSilence {
    /// The receiver was sent bursts a short while ago (`staysWarmFor`) and is still in its decoder: two
    /// seconds of silence were enough there, one at a stream's start was not; three is the safe figure.
    static let warm: TimeInterval = 3
    /// The last bursts were another format's: three seconds of Dolby silence after DTS lost 1.6 s of
    /// the Dolby count behind them.
    static let afterAnotherFormat: TimeInterval = 5
    /// The receiver may be in plain sound, or stuck by another app's sound or a rate asked away and back:
    /// the stream opens behind the receiver's reset (`ReceiverReset`), and this much silence follows
    /// it. Heard 2026-12-19, the output stuck first both times, no static and no pause bursts: after a
    /// DTS-HD film in Infuse, the reset, six seconds of Dolby Digital Plus silence and the count, "from
    /// 1 just fine" (14:14); after the rate asked away and back, the reset, five seconds and the count,
    /// "1-5 again" (14:15). Less than five has not been tried behind it.
    static let fromCold: TimeInterval = 5
    /// How long since the last burst a receiver still counts as warm: the longest hold heard to come
    /// back as silence, never static (a minute of zeros).
    static let staysWarmFor: TimeInterval = 60
}
