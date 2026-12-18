import Foundation

/// What the carrier plays around a passed-through title, from its load until the track's own sound
/// begins and while it is paused, so a receiver goes into its decoder before the track's bursts come
/// (`AetherEngine.passthroughLeadIn`), each made for the track's format (a pause burst at its period, a
/// silent frame of its kind).
///
/// A receiver fed the bursts as plain PCM (the carrier says nothing else) has to find them in the
/// words before it decodes: on the owner's soundbar that took one to two seconds of static at the
/// start of every clip, and a session's first clip, four seconds long, was over before it locked on
/// (2026-12-17). Once it has locked on it stays so across seconds of silence.
public enum PassthroughQuiet: String, Sendable, Hashable, CaseIterable {
    /// IEC 61937-1 pause bursts: no audio in them at all. A receiver that still plays them as PCM
    /// plays a constant and a tone of 48 or 64 kHz, nothing anyone hears.
    case pauseBursts
    /// Silent frames of the track's own format (`SilentFrames`, 5.1), in the bursts a film's own would
    /// ride in: for a receiver that ignores pause bursts. One still playing PCM plays these as a buzz.
    /// Nobody's default.
    case encodedSilence
}

/// How a lead-in ends as its track starts (`AetherEngine.passthroughHandOver`).
public enum PassthroughHandOver: String, Sendable, Hashable, CaseIterable {
    /// Each by its cause, as heard clean on the owner's bar (2026-12-17): a load's (and the one owed after
    /// an interruption, which starts as a load's) at the track's sound, `atTrackSound`; a pause's (a skip,
    /// a scan, a scrub and the chapters' row all hold the film paused) played out first, `drained`. The
    /// other two force one way for both, to compare by ear.
    case byCause
    /// It plays on while the host starts and stops at once as the track's sound begins (the native
    /// host playing, the software clock starting): a few milliseconds of both, never a silent stretch.
    /// Heard on the owner's bar, 2026-12-17: a load's start was clean this way, and with about 0.2 s of
    /// nothing between the two (`drained`), two seconds of static every time; after a skip, a quick static.
    case atTrackSound
    /// It plays to the end of its last whole burst and leaves the output before the host starts: no two
    /// sounds at once, a silent stretch of about 0.2 s plus the host's start. Heard clean after a pause
    /// and a skip, the bar holding through the gap once it has decoded the track.
    case drained

    /// The way a lead-in started for `cause` ends.
    func way(for cause: PassthroughCarrier.LeadInCause) -> PassthroughHandOver {
        guard self == .byCause else { return self }
        return cause == .paused ? .drained : .atTrackSound
    }
}

/// The bytes of the quiet bursts, as the carrier's samples (16-bit little-endian words, two channels).
enum QuietBursts {
    /// One stretch of carrier the player repeats without a seam, made for a track of `format`: whole
    /// bursts only.
    static func loop(_ quiet: PassthroughQuiet, for format: PassthroughFormat) -> Data {
        switch quiet {
        case .pauseBursts:
            let period = pausePeriodFrames(for: format)
            let burst = pauseBurst(periodFrames: period)
            return Data((0..<(loopFrames / period)).flatMap { _ in burst })
        case .encodedSilence:
            return encodedSilence(for: format)
        }
    }

    // MARK: - How the output queues them

    /// What the output queues at a time: whole loops (so wherever it stops queueing, it ends on a
    /// burst's edge), at least 20 ms of carrier.
    static let chunkFrames = IEC61937Packer.carrierRate / 50
    /// How many chunks it keeps queued: 60 ms ahead of the render thread's ask, and as much to play
    /// out at a hand-over.
    static let chunksAhead = 3

    /// `loop` repeated to at least `chunkFrames`, whole loops only.
    static func chunk(of loop: Data) -> Data {
        let loopFrames = max(1, loop.count / IEC61937Packer.bytesPerFrame)
        let times = (chunkFrames + loopFrames - 1) / loopFrames
        return Data((0..<times).flatMap { _ in loop })
    }

    /// Zeros after the last burst, 5 ms: what IEC 61937 puts between bursts anyway, played only so the
    /// output can say when everything before it has left (`QuietOutput.finish`).
    static let tail = Data(count: IEC61937Packer.carrierRate / 200 * IEC61937Packer.bytesPerFrame)

    // MARK: - Pause bursts (IEC 61937-1, data type 3)

    /// A pause burst's repetition period, in carrier frames, for the stream it stands in for: 3 for DTS
    /// (and Dolby Digital), 4 for Dolby Digital Plus and TrueHD, as Kodi's `CAEBitstreamPacker::PackPause`
    /// picks it (xbmc master 385cc675, `xbmc/cores/AudioEngine/Utils/AEBitstreamPacker.cpp`; IEC 61937-3
    /// and -5's own text wasn't to hand). Dolby Digital keeps 4, the period heard clean before it.
    static func pausePeriodFrames(for format: PassthroughFormat) -> Int {
        format == .dts ? 3 : 4
    }

    /// 1,920 frames, 10 ms of carrier: a whole number of either period.
    static let loopFrames = IEC61937Packer.carrierRate / 100

    /// Pa, Pb, the data type 3 (pause) with nothing in its other bits, the length 32 bits, then the
    /// payload: the gap's length in the audio's samples, and a word kept at zero; zeros to the period.
    /// The gap length is optional and a following pause carries 0; the carrier's gap has no known end,
    /// so every pause carries 0. Followed from IEC 61937-1's pause data-burst as Kodi's
    /// `CAEPackIEC61937::PackPause` (xbmc master 385cc675, `xbmc/cores/AudioEngine/Utils/
    /// AEPackIEC61937.cpp`) lays it out; nothing of Kodi's (GPL) code is taken. At a period of 3 the
    /// burst is the header and payload alone.
    static func pauseBurst(periodFrames: Int) -> Data {
        var out = Data(capacity: periodFrames * IEC61937Packer.bytesPerFrame)
        for word in [0xF872, 0x4E1F, 3, 32, 0, 0] as [UInt16] {
            out.append(UInt8(truncatingIfNeeded: word))
            out.append(UInt8(truncatingIfNeeded: word >> 8))
        }
        out.append(Data(count: periodFrames * IEC61937Packer.bytesPerFrame - out.count))
        return out
    }

    // MARK: - Encoded silence

    /// The format's 5.1 silence (`SilentFrames`) packed as a film's own frames are: one burst for the
    /// Dolby formats and DTS; for TrueHD one MAT burst of its silent units, whose stamps step back each
    /// time the loop comes round.
    static func encodedSilence(for format: PassthroughFormat) -> Data {
        let frame = SilentFrames.frame(format, .surround51)
        var packer = IEC61937Packer(format: format)
        guard format == .trueHD else { return frame.withUnsafeBytes { packer.pack($0).bursts.first! } }
        var units = SilentTrueHD(loop: frame, timing: 0)
        // The first MAT frame is finished by the first unit (laid with no room before it) and a frame's
        // room of units after it, the last spilling past its end.
        for _ in 0...(MATFramer.frameBytes / MATFramer.roomOnTheCarrier + 1) {
            if let burst = units.nextUnit().withUnsafeBytes({ packer.pack($0).bursts.first }) { return burst }
        }
        preconditionFailure("TrueHD's silent units filled no MAT frame")
    }
}
