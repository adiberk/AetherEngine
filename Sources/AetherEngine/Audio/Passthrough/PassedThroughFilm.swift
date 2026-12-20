import Foundation
import CoreMedia

/// Where the picture is, as its timebase says it in one reading: at `hostTime` it shows `film`, moving at
/// `rate` (against its own clock: 1 playing, 0 stopped), and `rateAgainstSound` is its rate against the
/// sound's clock, which reads 1 while the picture truly follows the sound.
struct PictureReading: Equatable, Sendable {
    let film: CMTime
    let hostTime: CMTime
    let rate: Double
    let rateAgainstSound: Double?
}

/// A passed-through film's sound as the host that plays its picture drives it: the AVPlayer host
/// (`NativeAVPlayerHost`, its item's timebase read by `PictureTimebaseWatch`) and the engine's own
/// picture path (`SoftwarePlaybackHost`, its clock's writes read by `AudioOutput.SoundTie`) alike. The
/// host reports what its picture does (a load, a play asked, the picture moving or stopping, a pause, a
/// seek, a stall, the end, mute, a speed, the next title, the route, the player going); this says to the
/// sound (`PassedThroughSound`) what each means, hears what the sound says back, and tells the host the
/// only things the host must do about it: play now (a play that waited for the opening, or for the last
/// stream to end), or move the title to decoded sound at its place (or back). It knows no host, so every
/// rule here is a test.
///
/// The picture starts and the sound joins it: every run is placed at the picture's own start, and the
/// sound loses what it cannot lay by then (logged by the stream, run by run). The software path's starts
/// are scheduled where the sound loses nothing.
@MainActor
final class PassedThroughFilm {
    /// What only the host can do.
    enum Order: Equatable, Sendable {
        /// Play the picture now: the play asked earlier waited for the opening's silence, or for the
        /// last title's stream to end before its decoded sound.
        case play
        /// Move the title to decoded sound at its place, playing or paused as it was, and say why.
        case decode(AudioPassthroughRefusal)
        /// Move a title that went to decoded sound when its sound left HDMI back to passthrough at its
        /// place: the sound leaves by HDMI again.
        case passThroughAgain
        /// Put the picture on the sound's clock (`pictureClock`) now: a stream opened under a picture
        /// already moving (back from an interruption or from off the front).
        case followSoundClock
    }

    /// How often, while the film plays, the log says how far the picture is from the sound.
    static let driftEvery = CMTime(value: 10, timescale: 1)

    private enum Phase: Equatable {
        /// Nothing passed through for this title.
        case none
        /// The stream is asked for this title; its verdict has not come back.
        case opening
        /// The stream carries this title.
        case open
        /// The title is going to decoded sound.
        case decoding
        /// The last stream is ending before this title's decoded sound.
        case closing
        /// The output is not ours for a while (the app off the front, an interruption): the stream has
        /// ended and the title waits to open again from rest.
        case away
    }

    private let sound: any PassedThroughSound
    private let soundLeavesByHDMI: @MainActor () -> Bool
    private let picture: @MainActor () -> PictureReading?
    private let order: @MainActor (Order) -> Void

    private var phase = Phase.none
    /// Counts the titles, so a late answer for an earlier one is let go.
    private var title = 0
    private var openingOver = false
    private var playWaits = false
    /// The host was asked to play and not to pause since. No road runs the track without it, so a picture
    /// whose rate still reads 1 a moment after a pause (both hosts' clocks read back late) never plays the
    /// track through the pause.
    private var playIntended = false
    /// A seek is under way: no reading taken before it lands runs the track.
    private var seeking = false
    private var running = false
    private var lastDrift: CMTime?
    /// The title passed through now, and what was asked: opened again when the output comes back.
    private var current: (track: PassedThroughTrack, asked: AudioPassthrough)?
    /// The title went to decoded sound because its sound left HDMI: back on HDMI, it is passed through again.
    private var decodedForTheRoute = false

    /// `soundLeavesByHDMI` says whether the sound leaves by HDMI now; `picture` reads the picture now
    /// (nil without one); `order` is the host carrying out what only it can do.
    init(sound: any PassedThroughSound,
         soundLeavesByHDMI: @escaping @MainActor () -> Bool,
         picture: @escaping @MainActor () -> PictureReading?,
         order: @escaping @MainActor (Order) -> Void) {
        self.sound = sound
        self.soundLeavesByHDMI = soundLeavesByHDMI
        self.picture = picture
        self.order = order
    }

    /// The clock the picture follows (`AVPlayer.sourceClock`) while a stream carries the title.
    var pictureClock: CMClock? { phase == .open ? sound.pictureClock : nil }

    /// The earliest host time a run loses nothing of the track from (the software path schedules its
    /// starts no sooner); nil with no stream open. Read on any thread.
    nonisolated var soundLosesNothingFrom: CMTime? { sound.losesNothingFrom }

    /// Whether a title passed through now would open its stream from rest, behind the receiver's reset,
    /// rather than go on in the stream open (`PassedThroughSound.opensFromRest`).
    var opensFromRest: Bool { sound.opensFromRest }

    // MARK: - What the host reports

    /// A title whose track is passed through (`asked` the formats the host confirmed) is loading: the
    /// stream is asked for it beside the load (from rest, behind the receiver's reset), never in front.
    func load(_ track: PassedThroughTrack, asked: AudioPassthrough) {
        title += 1
        let this = title
        phase = .opening
        openingOver = false
        running = false
        seeking = false
        current = (track, asked)
        decodedForTheRoute = false
        let format = track.format
        sound.open(track.track, source: track.packets, asked: asked, heard: { [weak self] heard in
            Task { @MainActor in self?.heard(heard, title: this) }
        }, answer: { [weak self] verdict in
            Task { @MainActor in self?.opened(verdict, format: format, title: this) }
        })
    }

    /// A title with nothing passed through is loading: a stream still open from the last one ends on a
    /// whole burst before this title's decoded sound plays.
    func loadDecoded() {
        title += 1
        let this = title
        running = false
        phase = .closing
        current = nil
        let closed = sound.close()
        Task { @MainActor in
            await closed.value
            guard self.title == this, self.phase == .closing else { return }
            self.phase = .none
            self.playWanted()
        }
    }

    /// The host is asked to play: true to play now; false while the opening's silence runs or the last
    /// stream ends, and `Order.play` follows when it may.
    func playAsked() -> Bool {
        playIntended = true
        switch phase {
        case .opening, .closing, .away:
            playWaits = true
            return false
        case .open where !openingOver:
            playWaits = true
            return false
        case .none, .open, .decoding:
            playWaits = false
            return true
        }
    }

    /// The picture changed rate or jumped (`road` says who saw it: the AVPlayer item's timebase, the
    /// software clock's write): moving at 1, the track runs from its place; otherwise it holds.
    func pictureMoved(_ reading: PictureReading, road: String) {
        guard phase == .open else { return }
        guard reading.rate == 1 else { return held() }
        guard playIntended, !seeking else { return }
        running = true
        EngineLog.emit("[Passthrough] the picture moves at \(String(format: "%.3f", CMTimeGetSeconds(reading.film))) s, "
                       + "seen by \(road): the track runs from there", category: .engine)
        sound.run(film: reading.film, atHostTime: reading.hostTime)
    }

    /// A second road to the run, needing neither the timebase's notifications nor its KVO: when the host
    /// sees its player playing, and at each tick, a picture that reads moving at 1 with no run standing
    /// is read now and the track runs from there.
    func pictureMayMove(road: String) {
        guard phase == .open, !running, playIntended, !seeking, let reading = picture(), reading.rate == 1 else { return }
        pictureMoved(reading, road: road)
    }

    /// The host was asked to pause: a play still waiting for the opening is not ordered after all, the
    /// sound holds, and nothing runs it again until a play is asked.
    func pauseAsked() {
        playIntended = false
        playWaits = false
        held()
    }

    /// A seek starts: the sound holds, and no reading of the picture runs it until the seek has landed.
    func seekAsked() {
        seeking = true
        held()
    }

    /// The seek has landed: the picture read from now on is at its new place.
    func seekLanded() {
        guard seeking else { return }
        seeking = false
        pictureMayMove(road: "the seek's landing")
    }

    /// A pause, a held skip, a scrub, a seek's start, a stall, the title's end: silence from the next
    /// burst that can still change.
    func held() {
        running = false
        guard phase == .open else { return }
        sound.hold()
    }

    func muted(_ on: Bool) {
        sound.mute(on)
    }

    /// The host was asked for `rate`: any speed but 1 (or a pause) moves the title to decoded sound.
    func rateAsked(_ rate: Float) {
        guard rate != 0, rate != 1, phase == .open || phase == .opening else { return }
        decode(.notNormalSpeed)
    }

    /// The lip-sync offset for a passed-through title, no reload: playing, the run is said again from
    /// the picture now, so it takes effect at once.
    func setLipSync(_ offset: CMTime) {
        sound.setLipSync(offset)
        guard phase == .open, running, let reading = picture(), reading.rate == 1 else { return }
        pictureMoved(reading, road: "the lip sync")
    }

    /// The route changed. Passed through, the carrier is asked again (refused, the title decodes). A title
    /// that went to decoded sound because its sound left HDMI goes back to passthrough once it leaves by
    /// HDMI again.
    func outputChanged() {
        if phase == .open || phase == .opening { return sound.outputChanged() }
        guard decodedForTheRoute, soundLeavesByHDMI() else { return }
        decodedForTheRoute = false
        order(.passThroughAgain)
    }

    /// The output is not ours for a while: the app left the front, or an interruption took the sound.
    /// The stream ends (on a whole burst, at once where the output has stopped) and the carrier is given
    /// back, so whatever the receiver hears meanwhile never meets a stream of ours; the title stays
    /// passed through and opens again from rest when the output comes back.
    func outputLeft() {
        guard phase == .open || phase == .opening else { return }
        title += 1
        phase = .away
        running = false
        sound.close()
    }

    /// The output is ours again (back in front, the interruption over): the title opens again from rest,
    /// behind the receiver's reset, and a play waits for its opening; off HDMI, it goes to decoded sound.
    func outputBack() {
        guard phase == .away, let current else { return }
        guard soundLeavesByHDMI() else { return decode(.notHDMI) }
        load(current.track, asked: current.asked)
    }

    /// The next title in the same player: the stream holds in silence through its load and goes on.
    func nextTitle() {
        title += 1
        held()
        seeking = false
        phase = .none
        current = nil
        openingOver = false
        playWaits = false
    }

    /// The player goes: the stream ends on a whole burst and the carrier is given back; the turn that
    /// does it, said at once, for whoever must wait for it.
    @discardableResult
    func close() -> Task<Void, Never> {
        title += 1
        running = false
        playWaits = false
        playIntended = false
        seeking = false
        phase = .none
        current = nil
        decodedForTheRoute = false
        return sound.close()
    }

    /// The host's periodic tick: every `driftEvery` while the film plays, how far the picture is from
    /// the sound, the picture's rate against the sound's clock, and the stream's counts so far.
    func tick() {
        pictureMayMove(road: "the tick")
        guard phase == .open, running, let reading = picture(), reading.rate == 1 else { return }
        if let last = lastDrift, CMTimeCompare(CMTimeSubtract(reading.hostTime, last), Self.driftEvery) < 0 { return }
        lastDrift = reading.hostTime
        let drift = sound.film(atHostTime: reading.hostTime)
            .map { String(format: "%+.1f ms", CMTimeGetSeconds(CMTimeSubtract(reading.film, $0)) * 1000) } ?? "unplaced"
        let rate = reading.rateAgainstSound.map { String(format: "%.6f", $0) } ?? "unknown"
        EngineLog.emit("[Passthrough] film at \(String(format: "%.1f", CMTimeGetSeconds(reading.film))) s: the picture less the "
                       + "sound \(drift), the picture's rate against the sound's clock \(rate); "
                       + (sound.counted?.summary ?? "no stream"), category: .engine)
    }

    // MARK: - What the sound says back

    private func opened(_ verdict: StreamVerdict, format: PassthroughFormat, title this: Int) {
        guard title == this, phase == .opening else { return }
        switch verdict {
        case .sends:
            phase = .open
            if openingOver { streamReady() }
        case .decodes(let why):
            decode(why)
        case .notAFormat:
            decode(.couldNotStart(format))
        }
    }

    private func heard(_ heard: ReceiverSoundHeard, title this: Int) {
        guard title == this else { return }
        switch heard {
        case .openingOver:
            openingOver = true
            if phase == .open { streamReady() }
        case .decodes(let why):
            decode(why)
        }
    }

    /// The stream is open and past its opening: a waiting play is ordered; a picture already moving
    /// (the stream opened again under it) goes onto the new stream's clock and the track runs from it.
    private func streamReady() {
        if playWaits { return playWanted() }
        guard playIntended, !seeking, let reading = picture(), reading.rate == 1 else { return }
        order(.followSoundClock)
        pictureMoved(reading, road: "the opening's end")
    }

    private func playWanted() {
        guard playWaits else { return }
        playWaits = false
        order(.play)
    }

    /// The one way a title leaves its bursts: the host reloads it decoded at its place.
    private func decode(_ why: AudioPassthroughRefusal) {
        guard phase != .decoding else { return }
        sound.hold()
        phase = .decoding
        running = false
        playWaits = false
        decodedForTheRoute = why == .notHDMI
        order(.decode(why))
    }
}
