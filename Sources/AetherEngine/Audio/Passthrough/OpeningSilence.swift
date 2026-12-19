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
    /// The receiver is back in plain sound: six seconds of silence from cold was 0.8 s short (the
    /// count came in at "2", after a moment of static); one try. It follows `coldPauses`.
    static let fromCold: TimeInterval = 8
    /// From cold, pause bursts come before the silence (one every `BurstLine.pauseBurstFrames`): two
    /// seconds of them, then eight of Dolby Digital silence, and the count was heard from 1 with no
    /// static (2026-12-18), where the same silence without them was static, then quiet, then the count
    /// from 2. Warm, pause bursts were heard to cost seconds, so nothing else in a stream has them.
    static let coldPauses: TimeInterval = 2
    /// How long since the last burst a receiver still counts as warm: the longest hold heard to come
    /// back as silence, never static (a minute of zeros).
    static let staysWarmFor: TimeInterval = 60
}
