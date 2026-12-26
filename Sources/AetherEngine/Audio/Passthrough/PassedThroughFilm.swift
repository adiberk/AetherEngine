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
        /// Reload the title at its place, passed through: the output is back (the sound leaves by HDMI
        /// again after it went to decoded sound for that, or the app or an interruption gave the output
        /// back), once the route and the display have stayed back (`OutputReturnWatch`; a return that
        /// cannot wait them out is said back, `returnFailed`), or the stream has ended with its track and the
        /// picture plays where there is sound (`bringsTheSoundBack(at:)`). Its stream opens from rest in that
        /// reload, as a start's does.
        case passThroughAgain
    }

    /// How often, while the film plays, the log says how far the picture is from the sound.
    static let driftEvery = CMTime(value: 10, timescale: 1)

    /// How far before its track's end the picture may be when the stream has ended: the stream reads and
    /// plays ahead of it (`ReceiverStream.lead`, the output's latency), with room.
    static let endsAhead = CMTime(value: 1, timescale: 1)

    /// How long a title whose output is gone altogether (no route at all: the HDMI link down, the bar or
    /// the TV cycling) waits, paused or playing as it was left, before it goes to decoded sound. A short
    /// loss starts no load: the two heard on 2026-12-21 lasted 3.7 s and 3.1 s, and the decoded load the
    /// second one started at once was reloaded passed through 3 s later into a display not back. Past it
    /// (a TV switched off, another input) the title goes to decoded sound, so a play asked plays, and
    /// the output's return passes it through again by the same road (`outputReturned`).
    static let outputGoneLongest = Duration.seconds(10)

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
        /// The output is not ours for a while (the app off the front, an interruption, the route gone):
        /// the stream has ended and the title waits for it to come back.
        case away
        /// The output is back: the title's reload at its place is ordered (`Order.passThroughAgain`) and
        /// waits for the route and the display to stay back.
        case returning
    }

    private let sound: any PassedThroughSound
    private let soundLeavesByHDMI: @MainActor () -> Bool
    private let outputIsGone: @MainActor () -> Bool
    private let after: @MainActor (Duration, @escaping @MainActor () -> Void) -> Void
    private let picture: @MainActor () -> PictureReading?
    private let order: @MainActor (Order) -> Void
    /// What must come before a stream opens from rest, if anything (the engine's mode written again,
    /// `AetherEngine.modeToWriteAgain`): nil to open at once. It answers why the stream must not open
    /// after all (the display never came back for the mode), or nil to open.
    private let beforeFromRest: @MainActor () -> (@MainActor () async -> AudioPassthroughRefusal?)?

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
    /// The lip-sync offset set: positive puts the sound later than its picture.
    private var lipSync = CMTime.zero
    /// Where the loaded title's stream reads its track, for the ten-second line.
    private var packets: (any TrackSource)?
    /// The title went to decoded sound because its sound left HDMI: back on HDMI, it is passed through again.
    private var decodedForTheRoute = false
    /// A load has begun (`nextTitle`) and not reached the film yet.
    private var loadBegun = false
    /// The output came back while the decoded reload was on its way, which would have ended a return
    /// ordered under it: ordered once that reload has landed.
    private var returnAfterTheLoad = false
    /// Counts the returns ordered, so a host's wait for one is let go when another took its place.
    private(set) var returnNumber = 0

    /// `soundLeavesByHDMI` says whether the sound leaves by HDMI now; `outputIsGone` whether the route
    /// has no output at all; `picture` reads the picture now (nil without one); `order` is the host
    /// carrying out what only it can do; `beforeFromRest` gives what a stream opening from rest waits
    /// for, if anything; `after` runs its work once a time has passed (a test's own clock).
    init(sound: any PassedThroughSound,
         soundLeavesByHDMI: @escaping @MainActor () -> Bool,
         outputIsGone: @escaping @MainActor () -> Bool = { false },
         picture: @escaping @MainActor () -> PictureReading?,
         order: @escaping @MainActor (Order) -> Void,
         beforeFromRest: @escaping @MainActor () -> (@MainActor () async -> AudioPassthroughRefusal?)? = { nil },
         after: @escaping @MainActor (Duration, @escaping @MainActor () -> Void) -> Void = PassedThroughFilm.afterSleeping) {
        self.beforeFromRest = beforeFromRest
        self.sound = sound
        self.soundLeavesByHDMI = soundLeavesByHDMI
        self.outputIsGone = outputIsGone
        self.after = after
        self.picture = picture
        self.order = order
    }

    /// The clock the picture follows (`AVPlayer.sourceClock`) while a stream carries the title.
    var pictureClock: CMClock? { phase == .open ? sound.pictureClock : nil }

    /// The earliest host time a run loses nothing of the track from (the software path schedules its
    /// starts no sooner); nil with no stream open. Read on any thread.
    nonisolated var soundLosesNothingFrom: CMTime? { sound.losesNothingFrom }

    /// Whether `track` passed through now, on the shape `asked` picks for it, would open its stream from
    /// rest, behind the receiver's reset, rather than go on in the stream open
    /// (`PassedThroughSound.opensFromRest(on:)`).
    func opensFromRest(_ track: PassedThroughTrack, asked: AudioPassthrough) -> Bool {
        sound.opensFromRest(on: asked.carrier(for: track.format))
    }

    // MARK: - What the host reports

    /// A title whose track is passed through (`asked` the formats the host confirmed) is loading: the
    /// stream is asked for it beside the load (from rest, behind the receiver's reset), never in front.
    /// This is the one way a stream is asked for: one that opens from rest first waits for what must
    /// come before it (`beforeFromRest`), and a play waits with it. `freshStartRefused` is why the fresh
    /// start the host ran ahead of this load did not set the display up again: no stream opens, and the
    /// title goes to decoded sound.
    func load(_ track: PassedThroughTrack, asked: AudioPassthrough, freshStartRefused: AudioPassthroughRefusal? = nil) {
        title += 1
        let this = title
        packets = track.packets
        phase = .opening
        openingOver = false
        running = false
        seeking = false
        decodedForTheRoute = false
        loadBegun = false
        returnAfterTheLoad = false
        if let freshStartRefused { return refusedFromRest(freshStartRefused) }
        guard opensFromRest(track, asked: asked), let first = beforeFromRest() else { return open(track, asked: asked, title: this) }
        Task { [weak self] in
            let refused = await first()
            guard let self, self.title == this, self.phase == .opening else { return }
            if let refused { return self.refusedFromRest(refused) }
            self.open(track, asked: asked, title: this)
        }
    }

    private func refusedFromRest(_ why: AudioPassthroughRefusal) {
        EngineLog.emit("[Passthrough] the fresh start did not set the display up again (\(why)): no stream opens", category: .engine)
        decode(why)
    }

    static func afterSleeping(_ wait: Duration, _ work: @escaping @MainActor () -> Void) {
        Task { @MainActor in
            try? await Task.sleep(for: wait)
            work()
        }
    }

    private func open(_ track: PassedThroughTrack, asked: AudioPassthrough, title this: Int) {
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
        packets = nil
        running = false
        loadBegun = false
        phase = .closing
        let closed = sound.close()
        Task { @MainActor in
            await closed.value
            guard self.title == this, self.phase == .closing else { return }
            self.phase = .none
            if self.returnAfterTheLoad {
                self.returnAfterTheLoad = false
                return self.outputReturned(road: "the decoded reload's landing")
            }
            self.playWanted()
        }
    }

    /// The host is asked to play: true to play now; false while the opening's silence runs or the last
    /// stream ends, and `Order.play` follows when it may.
    func playAsked() -> Bool {
        playIntended = true
        switch phase {
        case .opening, .closing, .away, .returning:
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
        guard playIntended, !seeking, !bringsTheSoundBack(at: reading.film) else { return }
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

    /// The picture plays at `film`: where there is sound its stream, ended with its track, will not play (a
    /// seek back from the tail, or an end that was not the track's: the source has read past it since),
    /// the title is passed through again at its place, so its sound opens from rest, and this says true.
    /// A picture that only outlasts its sound plays on in silence.
    private func bringsTheSoundBack(at film: CMTime) -> Bool {
        guard sound.hasEnded else { return false }
        let heard = CMTimeSubtract(film, lipSync)
        if let end = packets?.end, CMTimeCompare(CMTimeAdd(heard, Self.endsAhead), end) >= 0 { return false }
        EngineLog.emit("[Passthrough] the stream has ended and the picture plays at \(String(format: "%.3f", CMTimeGetSeconds(film))) s, "
                       + "where there is sound: the title is to be passed through again at its place", category: .engine)
        passThroughAgain()
        return true
    }

    /// The title has played to its end, and nothing brings its picture back: the stream ends with it.
    func titleEnded() {
        running = false
        playIntended = false
        guard phase == .open else { return }
        sound.titleEnded()
    }

    /// A pause, a held skip, a scrub, a seek's start, a stall: silence from the next burst that can still
    /// change.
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
        lipSync = offset
        sound.setLipSync(offset)
        guard phase == .open, running, let reading = picture(), reading.rate == 1 else { return }
        pictureMoved(reading, road: "the lip sync")
    }

    /// The route changed. Passed through, the carrier is asked again (refused with the route gone
    /// altogether, the title waits away; refused otherwise, it decodes). Otherwise it may be the output's
    /// return (`outputReturned`).
    func outputChanged() {
        if phase == .open || phase == .opening { return sound.outputChanged() }
        outputReturned(road: "the route")
    }

    /// The output is not ours for a while: the app left the front, or an interruption took the sound.
    /// The stream ends (on a whole burst, at once where the output has stopped) and the carrier is given
    /// back, so whatever the receiver hears meanwhile never meets a stream of ours; the title stays
    /// passed through and is reloaded at its place when the output comes back (`outputReturned`).
    func outputLeft() {
        guard phase == .open || phase == .opening else { return }
        goAway()
    }

    /// The output may be back, as `road` saw it (the route, the interruption's end, the app active): the
    /// one road back, whichever caller sees it first. A title away, or decoded because its sound left
    /// HDMI, goes back to the receiver's stream by a reload at its place, the load a start takes (so a
    /// stream from rest gets its fresh start first, on a host of its own), ordered once; the host waits
    /// for the route and the display to stay back before it reloads, and a play waits through it. The
    /// route still gone, the title goes on waiting; another output than HDMI, it goes to decoded sound.
    func outputReturned(road: String) {
        guard phase == .away || (decodedForTheRoute && phase != .returning) else { return }
        guard soundLeavesByHDMI() else {
            if phase == .away, !outputIsGone() { decode(.notHDMI) }
            return
        }
        if phase == .decoding || loadBegun {
            if !returnAfterTheLoad {
                EngineLog.emit("[Passthrough] the output is back, seen by \(road): the title is passed through again once its "
                               + "decoded reload has landed", category: .engine)
            }
            returnAfterTheLoad = true
            return
        }
        EngineLog.emit("[Passthrough] the output is back, seen by \(road): the title is to be passed through again once the "
                       + "route and the display have stayed back", category: .engine)
        passThroughAgain()
    }

    private func passThroughAgain() {
        decodedForTheRoute = false
        phase = .returning
        running = false
        returnNumber += 1
        order(.passThroughAgain)
    }

    /// Whether the title's reload for the output's return is ordered and not yet landed: a host that
    /// waited for the route and the display reloads only while it still is.
    var isReturning: Bool { phase == .returning }

    /// The host could not wait out the output's return (`why`: the route or the display still away at
    /// `OutputReturnWatch.longestMs`): the title goes to decoded sound and says why.
    func returnFailed(_ why: AudioPassthroughRefusal) {
        guard phase == .returning else { return }
        decode(why)
    }

    /// The stream ends and the title waits for the output's return; with the route gone altogether, it
    /// waits `outputGoneLongest` before it goes to decoded sound.
    private func goAway() {
        title += 1
        let this = title
        phase = .away
        running = false
        sound.close()
        guard outputIsGone() else { return }
        EngineLog.emit("[Passthrough] the output is gone: the title waits for it, up to \(Self.outputGoneLongest)",
                       category: .engine)
        after(Self.outputGoneLongest) { [weak self] in
            guard let self, self.title == this, self.phase == .away, !self.soundLeavesByHDMI() else { return }
            self.decode(.notHDMI)
        }
    }

    /// The next title in the same player: the stream holds in silence through its load and goes on.
    func nextTitle() {
        title += 1
        loadBegun = true
        held()
        seeking = false
        phase = .none
        openingOver = false
        playWaits = false
    }

    /// The player goes: the stream ends on a whole burst and the carrier is given back; the turn that
    /// does it, said at once, for whoever must wait for it.
    @discardableResult
    func close() -> Task<Void, Never> {
        title += 1
        packets = nil
        running = false
        playWaits = false
        playIntended = false
        seeking = false
        phase = .none
        decodedForTheRoute = false
        loadBegun = false
        returnAfterTheLoad = false
        return sound.close()
    }

    /// The host's periodic tick: every `driftEvery` while the film plays, how far the picture is from
    /// the sound, the picture's rate against the sound's clock, and the stream's counts so far; and at
    /// each, whether a stream that has ended is missed.
    func tick() {
        pictureMayMove(road: "the tick")
        guard phase == .open, running, let reading = picture(), reading.rate == 1, !bringsTheSoundBack(at: reading.film) else { return }
        if let last = lastDrift, CMTimeCompare(CMTimeSubtract(reading.hostTime, last), Self.driftEvery) < 0 { return }
        lastDrift = reading.hostTime
        let drift = sound.film(atHostTime: reading.hostTime)
            .map { String(format: "%+.1f ms", CMTimeGetSeconds(CMTimeSubtract(reading.film, $0)) * 1000) } ?? "unplaced"
        let rate = reading.rateAgainstSound.map { String(format: "%.6f", $0) } ?? "unknown"
        EngineLog.emit("[Passthrough] film at \(String(format: "%.1f", CMTimeGetSeconds(reading.film))) s: the picture less the "
                       + "sound \(drift), the picture's rate against the sound's clock \(rate); "
                       + (sound.counted?.summary ?? "no stream") + "; " + (packets?.held.summary ?? "no source"),
                       category: .engine)
    }

    // MARK: - What the sound says back

    private func opened(_ verdict: StreamVerdict, format: PassthroughFormat, title this: Int) {
        guard title == this, phase == .opening else { return }
        switch verdict {
        case .sends:
            phase = .open
            if openingOver { playWanted() }
        case .decodes(let why):
            refused(why)
        case .notAFormat:
            decode(.couldNotStart(format))
        }
    }

    private func heard(_ heard: ReceiverSoundHeard, title this: Int) {
        guard title == this else { return }
        switch heard {
        case .openingOver:
            openingOver = true
            if phase == .open { playWanted() }
        case .decodes(let why):
            refused(why)
        }
    }

    /// The sound refused the title (`why`): with the route gone altogether the title waits away for it
    /// (a short loss starts no load); otherwise it goes to decoded sound.
    private func refused(_ why: AudioPassthroughRefusal) {
        guard why == .notHDMI, phase == .open || phase == .opening, outputIsGone() else { return decode(why) }
        goAway()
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
