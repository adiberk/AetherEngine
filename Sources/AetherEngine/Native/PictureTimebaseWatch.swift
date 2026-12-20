import AVFoundation
import CoreMedia

/// The picture's timebase, watched for a passed-through film: each change of its rate and each jump of
/// its time is read as one `PictureReading` (the timebase's own anchor against the host's clock, so the
/// film time and the host time are one pair), for the sound to run from or hold at.
@MainActor
final class PictureTimebaseWatch {
    private var itemWatch: NSKeyValueObservation?
    private var observers: [NSObjectProtocol] = []
    private var timebase: CMTimebase?

    /// Watches `item`'s timebase (it may come later than the item) and says every reading to `moved`.
    func watch(_ item: AVPlayerItem, soundClock: @escaping @MainActor () -> CMClock?,
               moved: @escaping @MainActor (PictureReading) -> Void) {
        stop()
        itemWatch = item.observe(\.timebase, options: [.initial, .new]) { [weak self] item, _ in
            let timebase = item.timebase
            Task { @MainActor in self?.follow(timebase, soundClock: soundClock, moved: moved) }
        }
    }

    /// Whether an item is watched.
    var isWatching: Bool { itemWatch != nil }

    func stop() {
        itemWatch = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        timebase = nil
    }

    /// The picture now, against `soundClock`; nil without a timebase.
    func reading(soundClock: CMClock?) -> PictureReading? {
        timebase.map { Self.reading(of: $0, soundClock: soundClock) }
    }

    private func follow(_ next: CMTimebase?, soundClock: @escaping @MainActor () -> CMClock?,
                        moved: @escaping @MainActor (PictureReading) -> Void) {
        guard next !== timebase else { return }
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        timebase = next
        guard let next else { return }
        for name in [kCMTimebaseNotification_EffectiveRateChanged, kCMTimebaseNotification_TimeJumped] {
            observers.append(NotificationCenter.default.addObserver(forName: Notification.Name(name as String), object: next,
                                                                    queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.timebase === next else { return }
                    moved(Self.reading(of: next, soundClock: soundClock()))
                }
            })
        }
    }

    private static func reading(of timebase: CMTimebase, soundClock: CMClock?) -> PictureReading {
        var hostRate: Float64 = 0
        var film = CMTime.zero
        var host = CMTime.zero
        CMSyncGetRelativeRateAndAnchorTime(timebase, relativeTo: CMClockGetHostTimeClock(), relativeRateOut: &hostRate,
                                           anchorTimeOut: &film, relativeToAnchorTimeOut: &host)
        return PictureReading(film: film, hostTime: host, rate: CMTimebaseGetRate(timebase),
                              rateAgainstSound: soundClock.map { CMSyncGetRelativeRate(timebase, relativeTo: $0) })
    }
}
