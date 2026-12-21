import Foundation
import CoreMedia

/// A passed-through title's sound, wired once per load on either picture path: the engine owns one
/// `PassedThroughFilm` for as long as the player is open (so its stream goes on from one title to the
/// next, whichever host plays its picture), hands it to the host, which reports what its picture does,
/// and carries out its orders. Nothing of it is made while `LoadOptions.audioPassthrough` is nil.
extension AetherEngine {
    /// A native load's session is built: its passed-through track (if any) is said to the film, which
    /// asks the stream beside the load (none if the load's fresh start did not set the display up again,
    /// `freshStartRefused`); a title with none ends a stream left open by the last one.
    func passThroughFilm(session: HLSVideoEngine, host: NativeAVPlayerHost, freshStartRefused: AudioPassthroughRefusal?) {
        guard loadedOptions.audioPassthrough != nil || passedThroughFilm != nil else {
            host.passedThroughFilm = nil
            return
        }
        let film = passedThroughFilm ?? makePassedThroughFilm()
        host.passedThroughFilm = film
        guard let track = session.passedThroughTrack, let asked = loadedOptions.audioPassthrough else {
            return film.loadDecoded()
        }
        film.setLipSync(CMTime(seconds: loadedOptions.audioDelaySeconds, preferredTimescale: 48_000))
        film.load(track, asked: asked, freshStartRefused: freshStartRefused)
    }

    /// A software load's host is built: it drives the film with its own track once its clock exists
    /// (`SoftwarePlaybackHost.tellFilm`): a passed-through track opens the stream beside the load, a
    /// decoded one ends a stream left open by the last title.
    func passThroughFilm(softwareHost host: SoftwarePlaybackHost) {
        guard loadedOptions.audioPassthrough != nil || passedThroughFilm != nil else {
            host.passedThroughFilm = nil
            return
        }
        host.passedThroughFilm = passedThroughFilm ?? makePassedThroughFilm()
    }

    /// A native load whose passed-through track will open the receiver's stream from rest, behind its
    /// reset, on an engine the last session left as it was (no final stop between), starts as a load
    /// after a final stop does, before that reset: criteria carried over from the last session go back to
    /// the panel's default and are written again (`modeToWriteAgain`, here ahead of the item's load so
    /// the picture never loads under the switch), and a native host kept from it is let go, so this load
    /// makes its own. Heard on the owner's bar (2026-12-20): every start after a final stop was clean,
    /// and every reload that skipped its mode write as unchanged on a kept host was static; which of the
    /// two clears it is not known, so both. A title not passed through, or whose stream goes on (the next
    /// episode, a seek, a pause), changes nothing. Says why no stream may open if the mode write could not
    /// set the display up again (`DisplayCriteriaController.writeAgainFromDefault`), else nil.
    func startFreshForTheReceiver(_ session: HLSVideoEngine, generation: UInt64) async throws -> AudioPassthroughRefusal? {
        guard let track = session.passedThroughTrack, let asked = loadedOptions.audioPassthrough,
              passedThroughFilm?.opensFromRest(track, asked: asked) ?? CarrierHold.shared.leavesByHDMI else { return nil }
        var refused: AudioPassthroughRefusal?
        if let write = modeToWriteAgain() {
            refused = await write()
            try checkLoadCurrent(generation)
        }
        if let kept = nativeHost {
            kept.tearDown()
            nativeHost = nil
            currentAVPlayer = nil
            pendingInPlaceItemHandover = false
            EngineLog.emit("[Passthrough] a fresh start for the receiver's stream: native host \(kept.number), kept from the last "
                           + "session, is let go", category: .engine)
        }
        return refused
    }

    /// The mode half of a fresh start, for a stream about to open from rest: criteria this engine wrote
    /// for a session that has ended go back to the panel's default and are written again, the route and
    /// the display waited for until they have stayed back (`DisplayCriteriaController.writeAgainFromDefault`),
    /// answering why no stream may open if they never did. Nil when there is nothing to write (criteria
    /// written for this session, none, or another player's). The film waits for it before every open
    /// from rest (`PassedThroughFilm.load`), whichever path asked: the software host's, a native load's
    /// (which has run it already, ahead of its item, so it is nil there).
    func modeToWriteAgain() -> (@MainActor () async -> AudioPassthroughRefusal?)? {
        guard displayCriteria.holdsCarriedCriteria else { return nil }
        if SharedOutputCoordinator.shared.othersActive(besides: ObjectIdentifier(self)) {
            EngineLog.emit("[Passthrough] a fresh start for the receiver's stream: another player holds the panel's mode, "
                           + "so it is not written again", category: .engine)
            return nil
        }
        let generation = loadGeneration
        return { [weak self] in
            guard let self else { return nil }
            EngineLog.emit("[Passthrough] a fresh start for the receiver's stream: the mode carried over goes back "
                           + "to the default and is written again", category: .engine)
            return await self.displayCriteria.writeAgainFromDefault(outputBack: { CarrierHold.shared.leavesByHDMI },
                                                                    isCurrent: { self.loadGeneration == generation })
        }
    }

    /// The next title in this player is loading: the stream holds in silence through it.
    func passedThroughFilmNextTitle() {
        passedThroughFilm?.nextTitle()
    }

    /// The player goes (a final stop): the film is let go at once, so a load right after makes its own,
    /// and its close is said at once: its stream ends on a whole burst and the carrier is given back on
    /// the process's one line before any open said after it (`ReceiverLine`).
    @discardableResult
    func closePassedThroughFilm() -> Task<Void, Never>? {
        detachPassedThroughFilm()?.close()
    }

    /// The stream ends on a whole burst, the carrier is given back and the film goes: at a final stop,
    /// and before a title whose sound an audio-only host plays. A title with a picture after that opens
    /// a new one, from rest.
    func endPassedThroughFilm() async {
        await detachPassedThroughFilm()?.close().value
    }

    private func detachPassedThroughFilm() -> PassedThroughFilm? {
        guard let film = passedThroughFilm else { return nil }
        passedThroughFilm = nil
        nativeHost?.passedThroughFilm = nil
        softwareHost?.passedThroughFilm = nil
        return film
    }

    /// The lip-sync offset of a passed-through title: from the next run, no reload. False when the title
    /// playing is not passed through, so the caller moves the offset the usual way.
    func setPassedThroughLipSync(_ seconds: Double) -> Bool {
        guard let film = passedThroughFilm, audioDelivery == .passthrough else { return false }
        film.setLipSync(CMTime(seconds: seconds, preferredTimescale: 48_000))
        return true
    }

    private func makePassedThroughFilm() -> PassedThroughFilm {
        let film = PassedThroughFilm(
            sound: ReceiverSound(line: .shared),
            soundLeavesByHDMI: { CarrierHold.shared.leavesByHDMI },
            outputIsGone: { CarrierHold.shared.outputIsGone },
            picture: { [weak self] in self?.filmsHostReading() },
            order: { [weak self] order in self?.passedThroughFilmOrdered(order) },
            beforeFromRest: { [weak self] in self?.modeToWriteAgain() })
        passedThroughFilm = film
        return film
    }

    private func passedThroughFilmOrdered(_ order: PassedThroughFilm.Order) {
        switch order {
        case .play:
            if let host = softwareHost, host.passedThroughFilm != nil {
                host.play()
                hasTransportRolled = true
            } else {
                nativeHost?.play()
            }
        case .decode(let why):
            moveToDecodedSound(why)
        case .passThroughAgain:
            // Back from the background the host rebuilds the session itself, and that load opens it (its
            // fresh start waits for the route and the display).
            guard !needsForegroundVideoRestore else {
                return EngineLog.emit("[AetherEngine] the output is back: the host's own rebuild passes the title through again",
                                      category: .engine)
            }
            guard let film = passedThroughFilm else { return }
            let number = film.returnNumber
            let current = { [weak film] in film.map { $0.isReturning && $0.returnNumber == number } ?? false }
            Task { [weak self] in
                guard let self else { return }
                let verdict = await self.displayCriteria.waitForTheReturn(
                    outputBack: { CarrierHold.shared.leavesByHDMI }, isCurrent: current)
                // A newer load or a close ended the return meanwhile, or another took its place.
                guard self.passedThroughFilm === film, current() else { return }
                switch verdict {
                case .back(let ms):
                    EngineLog.emit("[AetherEngine] the output is back and the display with it, held \(OutputReturnWatch.heldForMs) ms "
                                   + "(\(ms) ms in all): the title is reloaded at its place, passed through", category: .engine)
                    self.reloadAtItsPlace()
                case .outputAway:
                    film.returnFailed(.notHDMI)
                case .displayAway:
                    film.returnFailed(.displayNotBack)
                case .waiting:
                    break
                }
            }
        }
    }

    /// A software title's play was asked: while it waits for its stream's opening the picture stands, so
    /// the phase reads loading, never playing, until the film orders the play (AE#440's roll, for this path).
    func softwarePlayAsked() {
        if softwareHost?.playWaitsForItsSound == true { hasTransportRolled = false }
    }

    /// The picture now, from the host that plays it.
    private func filmsHostReading() -> PictureReading? {
        if let host = softwareHost, host.passedThroughFilm != nil { return host.pictureReading() }
        return nativeHost?.pictureReading()
    }

    /// The one mover of a passed-through title to decoded sound, whatever the cause (the carrier refused
    /// when asked again, the stream failed, a speed other than 1): the title is reloaded at its place,
    /// playing or paused as it was, as it would play with passthrough off for that one load, and
    /// `audioPassthroughRefusal` says why.
    func moveToDecodedSound(_ why: AudioPassthroughRefusal) {
        EngineLog.emit("[AetherEngine] the passed-through title goes to decoded sound at its place: \(why)", category: .engine)
        decodesNextLoad = why
        reloadAtItsPlace()
    }

    private func reloadAtItsPlace() {
        Task { [weak self] in
            do {
                try await self?.reloadAtCurrentPosition()
            } catch {
                EngineLog.emit("[AetherEngine] the passed-through title's reload at its place failed: \(error)", category: .engine)
            }
        }
    }
}
