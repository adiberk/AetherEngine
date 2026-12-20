import Foundation
import AVFoundation

/// What runs the receiver's reset: `ReceiverReset` on a device, a fake in the tests.
protocol ReceiverResetting: Sendable {
    /// Runs the reset for `carrier` to its end, the carrier's rate asked inside it; or, when the task
    /// running it is cancelled (its player closed), at once to an end in order: the waits wake, the clip
    /// is stopped and let go, and the rate is not asked.
    func run(for carrier: Carrier) async
}

/// The receiver's reset: what brings an HDMI output whose bursts play as static back to decoding them.
/// Heard on a soundbar fed by an Apple TV (HomeTV's `docs/notes/sound-passthrough-2026-12.md`, "What
/// clears it, heard", 2026-12-19) after both causes known to leave every burst static: another app's
/// plain multichannel sound (a DTS-HD film in Infuse decoded to six channels), and the session's rate
/// asked away from 192 kHz and back (what closing and reopening an app that passes sound through does).
///
/// For two channels it is upstream AetherEngine's stereo reset (`BitstreamOutput.prepare`, main 61750bd3), step for step
/// as the probe played it while the owner listened: multichannel content off and the session active
/// with no channel preference (two asked first when the session reads another count, as upstream's
/// `settleOnTransportChannels` does), the silent Dolby Atmos clip the engine ships
/// (`Resources/silent-atmos.mp4`) looped for `atmos` seconds and let go, the carrier's rate asked, then
/// `settle` seconds. The stream opens behind it, its shape's channels asked with the carrier's hold.
///
/// For the eight-channel shape it is upstream's eight-channel `prepare`: multichannel content on, the
/// session active, eight asked and cleared (never past what the route offers), no silent Atmos
/// (`Carrier.atmosBeforeRate`: the one receiver that decoded eight channels did so with no such
/// detour), the rate, the settle. Never heard here.
///
/// Every write to the session goes through the carrier (`CarrierHold.readyForReset(_:)`,
/// `askRate(_:)`), so the session's rate has one writer, and a release puts back what the session had
/// before the reset. `ReceiverSound` runs it when a stream opens from rest, and cuts it short when the
/// player it runs for closes; nothing else does.
final class ReceiverReset: ReceiverResetting {
    /// How long the silent Atmos clip plays: upstream's `resetSeconds`, as heard. The clip is 2.016 s,
    /// so this is two passes of it.
    static let atmos: TimeInterval = 4
    /// How long after the carrier's rate is asked before the stream opens: upstream's `settleSeconds`,
    /// as heard.
    static let settle: TimeInterval = 2

    private let carrier: CarrierHold
    private let clip: any SilentAtmosPlaying
    private let wait: @Sendable (TimeInterval) async -> Void

    init(carrier: CarrierHold, clip: any SilentAtmosPlaying = SilentAtmosLoop(),
         wait: @escaping @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) }) {
        self.carrier = carrier
        self.clip = clip
        self.wait = wait
    }

    func run(for shape: Carrier) async {
        EngineLog.emit("[Passthrough] receiver reset for \(shape.channels) channels: begins ("
                       + (shape.atmosBeforeRate ? "silent Atmos \(Self.atmos) s, " : "")
                       + "the carrier's rate, \(Self.settle) s to settle)", category: .engine)
        carrier.readyForReset(shape)
        guard !Task.isCancelled else { return cutShort() }
        if shape.atmosBeforeRate {
            await clip.start()
            EngineLog.emit("[Passthrough] receiver reset: silent Atmos playing", category: .engine)
            await wait(Self.atmos)
            await clip.stop()
            guard !Task.isCancelled else { return cutShort() }
            EngineLog.emit("[Passthrough] receiver reset: silent Atmos stopped after \(Self.atmos) s", category: .engine)
        }
        carrier.askRate(shape)
        await wait(Self.settle)
        EngineLog.emit("[Passthrough] receiver reset: settled \(Self.settle) s, done", category: .engine)
    }

    private func cutShort() {
        EngineLog.emit("[Passthrough] receiver reset: cut short, its player closed (the clip stopped, the rate not asked)",
                       category: .engine)
    }
}

/// The reset's one sound: `SilentAtmosLoop` on a device, a fake in the tests.
protocol SilentAtmosPlaying: Sendable {
    @MainActor func start()
    @MainActor func stop()
}

/// The silent Dolby Atmos clip the Atmos activator plays (`AtmosOutputActivator.silentAtmosStream`),
/// looped through a player of its own, played the ordinary way (tvOS sends it to the receiver as Dolby
/// Atmos), and let go once stopped, so nothing of it competes with the stream that follows.
@MainActor
final class SilentAtmosLoop: SilentAtmosPlaying {
    private var playing: (player: AVQueuePlayer, looper: AVPlayerLooper)?

    nonisolated init() {}

    func start() {
        guard playing == nil else { return }
        let player = AVQueuePlayer()
        let looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: AtmosOutputActivator.silentAtmosStream))
        player.play()
        playing = (player, looper)
    }

    func stop() {
        guard let playing else { return }
        playing.player.pause()
        playing.looper.disableLooping()
        playing.player.removeAllItems()
        self.playing = nil
    }
}
