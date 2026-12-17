import Foundation

/// What the carrier plays while the host plays nothing, so a receiver goes into its decoder before a
/// passed-through track's first burst and stays there (`AetherEngine.quietPassthroughCarrier(_:)`).
///
/// A receiver fed the bursts as plain PCM (the carrier says nothing else) has to find them in the
/// words before it decodes: on the owner's soundbar that took one to two seconds of static at the
/// start of every clip, and a session's first clip, four seconds long, was over before it locked on
/// (2026-12-17). Once it has locked on it stays so across seconds of silence. So the carrier plays
/// quiet bursts from the moment it is held.
public enum PassthroughQuiet: String, Sendable, Hashable, CaseIterable {
    /// IEC 61937-1 pause bursts: no audio in them at all. A receiver that still plays them as PCM
    /// plays a constant and a 48 kHz tone, nothing anyone hears.
    case pauseBursts
    /// Dolby Digital Plus frames of silence, in the bursts a film's own would ride in: for a receiver
    /// that ignores pause bursts. One that dropped back to PCM would play these as a buzz.
    case encodedSilence
}

/// The bytes of the quiet bursts, as the carrier's samples (16-bit little-endian words, two channels).
enum QuietBursts {
    /// One stretch of carrier the player repeats without a seam: whole bursts only.
    static func loop(_ quiet: PassthroughQuiet) -> Data {
        switch quiet {
        case .pauseBursts:
            let burst = pauseBurst
            return Data((0..<pausesPerLoop).flatMap { _ in burst })
        case .encodedSilence:
            return silenceBurst
        }
    }

    // MARK: - Pause bursts (IEC 61937-1, data type 3)

    /// The pause burst's repetition period, in carrier frames: 4, the period IEC 61937-3 gives a pause
    /// between Dolby Digital Plus bursts (and Kodi uses between E-AC-3 and TrueHD bursts; 3 between
    /// Dolby Digital's), the formats the 192 kHz carrier was made for.
    static let pausePeriodFrames = 4
    /// 1,920 frames, 10 ms of carrier.
    static let pausesPerLoop = IEC61937Packer.carrierRate / 100 / pausePeriodFrames

    /// Pa, Pb, the data type 3 (pause) with nothing in its other bits, the length 32 bits, then the
    /// payload: the gap's length in the audio's samples, and a word kept at zero. The gap length is
    /// optional and a following pause carries 0; the carrier's gap has no known end, so every pause
    /// carries 0. Followed from IEC 61937-1's pause data-burst as Kodi's `CAEPackIEC61937::PackPause`
    /// (xbmc master 385cc675, `xbmc/cores/AudioEngine/Utils/AEPackIEC61937.cpp`) lays it out and
    /// `CAEBitstreamPacker::PackPause` picks its period; nothing of Kodi's (GPL) code is taken.
    static let pauseBurst: Data = {
        var out = Data(capacity: pausePeriodFrames * IEC61937Packer.bytesPerFrame)
        for word in [0xF872, 0x4E1F, 3, 32, 0, 0] as [UInt16] {
            out.append(UInt8(truncatingIfNeeded: word))
            out.append(UInt8(truncatingIfNeeded: word >> 8))
        }
        out.append(Data(count: pausePeriodFrames * IEC61937Packer.bytesPerFrame - out.count))
        return out
    }()

    // MARK: - Encoded silence (IEC 61937-3, data type 21)

    /// One Dolby Digital Plus frame of silence: 48 kHz, six audio blocks (1,536 samples, 32 ms), 5.1,
    /// 96 kb/s, 384 bytes. Made once by FFmpeg 9.0.2's `eac3` encoder from `anullsrc=r=48000:cl=5.1`
    /// (`-b:a 96k -f eac3`, the fourth frame, every frame after the first two being the same); FFmpeg's
    /// own decoder gives it back as silence (its dither, below -100 dBFS). It is the encoder's output
    /// for no input: no one's sound, and nothing of FFmpeg's code.
    static let silentFrame = Data(base64Encoded: """
        C3cAvz+HwAAgAAAAAgAAAAOwHwAEBAQBAQEAQEBAEBAQBAQEGPnz58+fPnz58+ff86vnz58+fPnz58f86vnz58+fPnz58f86\
        vnz58+fPnz58f86vnz58+fPnz58f86vnz58+fPnz58f86gAAADa1rWta18AAAbWta1rXwAABta1rWtfAAAG1rWta1r4AAA2t\
        a1rWvgAADAAAABta1rWta+AAANrWta1r4AAA2ta1rWvgAADa1rWta18AAAbWta1rXwAABgAAAA2ta1rWtfAAAG1rWta18AAA\
        bWta1rXwAABta1rWta+AAANrWta1r4AAAwAAAAbWta1rWvgAADa1rWta+AAANrWta1r4AAA2ta1rWtfAAAG1rWta18AAAYAA\
        AANrWta1rXwAABta1rWtfAAAG1rWta18AAAbWta1rWvgAADa1rWta+AAAMAAAAG1rWta1r4AAA2ta1rWvgAADa1rWta+AAAN\
        rWta1rXwAABta1rWtfAAAGAAAAAAAGiS
        """, options: .ignoreUnknownCharacters)!

    /// The silent frame in a Dolby Digital Plus burst at its standard period on the carrier (6,144
    /// frames), packed as a film's own frames are.
    static let silenceBurst: Data = {
        var packer = IEC61937Packer(format: .dolbyDigitalPlus)
        return silentFrame.withUnsafeBytes { packer.pack($0).bursts.first! }
    }()
}
