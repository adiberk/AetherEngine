import Foundation

/// A compressed audio format the engine can send to an HDMI receiver untouched (`AudioPassthrough`).
///
/// tvOS passes no bitstream through itself, so the track is packed as IEC 61937 data bursts and
/// played as plain 16-bit PCM at 192 kHz, two channels or eight (`AudioPassthrough.carrier(for:)`); a receiver that recognises
/// the bursts decodes them itself. 192 kHz is the one carrier rate for every format here: the output keeps the first rate it
/// was given for as long as it runs (a change of rate leaves the bursts as static on the receivers
/// measured), so it is held from before the first sound until the stream closes (`CarrierHold`).
/// The raw values are the formats' names for a host to map its own by.
public enum PassthroughFormat: String, Sendable, Hashable, CaseIterable, Codable {
    /// Dolby Digital (AC-3): the standard burst, at four times its period so it fills the carrier's
    /// time (the standard's period is for a 48 kHz carrier, which the output can't move to).
    case dolbyDigital
    /// Dolby Digital Plus (E-AC-3), Atmos (JOC) included: the standard burst at 4x the stream's rate.
    case dolbyDigitalPlus
    /// DTS's core formats (DTS Digital Surround, DTS-ES, DTS 96/24): the core alone in the type IV
    /// burst at 192 kHz (IEC 61937-5). Whatever else a frame carries never reaches the receiver.
    case dts
    /// DTS-HD Master Audio, DTS-HD High Resolution and DTS:X: each frame whole (the core and its
    /// extension substream) in the type IV burst at 192 kHz. A receiver that decodes DTS's core may
    /// not decode these (one bar heard plays the core and is silent on whole frames), so a host
    /// confirms the two apart.
    case dtsHD
    /// Dolby TrueHD, Atmos included, in MAT frames on its standard carrier, eight channels at 192 kHz,
    /// played through the system's output unit rather than the renderer. Experimental: upstream reports
    /// one receiver that decodes it and two that play noise; never heard here.
    case trueHD
}
