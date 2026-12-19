import Foundation

/// A compressed audio format the engine can send to an HDMI receiver untouched (`AudioPassthrough`).
///
/// tvOS passes no bitstream through itself, so the track is packed as IEC 61937 data bursts and
/// played as plain two-channel 16-bit PCM at 192 kHz; a receiver that recognises the bursts decodes
/// them itself. 192 kHz is the one carrier for every format here: the output keeps the first rate it
/// was given for as long as it runs (a change of rate leaves the bursts as static on the receivers
/// measured), so the host holds it from before the first sound (`AetherEngine.holdPassthroughCarrier()`).
/// The raw values are the formats' names for a host to map its own by.
public enum PassthroughFormat: String, Sendable, Hashable, CaseIterable, Codable {
    /// Dolby Digital (AC-3): the standard burst, at four times its period so it fills the carrier's
    /// time (the standard's period is for a 48 kHz carrier, which the output can't move to).
    case dolbyDigital
    /// Dolby Digital Plus (E-AC-3), Atmos (JOC) included: the standard burst at 4x the stream's rate.
    case dolbyDigitalPlus
    /// DTS, DTS-HD Master Audio and DTS:X: the type IV burst at 192 kHz (IEC 61937-5).
    case dts
    /// Dolby TrueHD, Atmos included, in MAT frames packed four times tighter than the standard
    /// eight-channel carrier allows for; whether a receiver takes that pace is the receiver's.
    case trueHD
}
