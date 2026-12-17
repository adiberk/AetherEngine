import Foundation

/// Packs one compressed track into IEC 61937 data bursts for a two-channel 16-bit PCM carrier at
/// 192 kHz (`PassthroughFormat`). Written from the standard's structure (IEC 61937-1 for the burst,
/// -3 for E-AC-3, -5 for DTS type IV, -9 for MAT); its output is checked byte for byte against
/// FFmpeg's `spdif` muxer, which the engine's FFmpeg build does not include.
///
/// A burst is the preamble (Pa, Pb, the data type, the payload's length), the payload as 16-bit
/// words, and zeros up to the burst's repetition period, every word little-endian as the carrier's
/// samples are; the payload's bytes are taken in pairs, the first the word's high byte. A burst lasts
/// exactly as long as the audio it carries, so time on the carrier is time in the source.
struct IEC61937Packer {
    static let carrierRate = 192_000
    /// Two channels of 16 bits.
    static let bytesPerFrame = 4
    private static let headerBytes = 8

    let format: PassthroughFormat
    /// The bytes of room a TrueHD access unit gets (`MATFramer`).
    let trueHDRoom: Int

    // E-AC-3: frames gathered until the burst holds six audio blocks.
    private var eac3Held = Data()
    private var eac3Count = 0
    // DTS: frames still sent core only after one overflowed its burst.
    private var dtsCoreOnlyLeft = 0
    private var mat: MATFramer

    init(format: PassthroughFormat, trueHDRoom: Int = MATFramer.roomOnTheCarrier) {
        self.format = format
        self.trueHDRoom = trueHDRoom
        mat = MATFramer(room: trueHDRoom)
    }

    /// One source packet in, the bursts it completes out (none while a burst is still gathering).
    mutating func pack(_ packet: UnsafeRawBufferPointer) -> [Data] {
        guard packet.count > 0 else { return [] }
        switch format {
        case .dolbyDigitalPlus: return packEAC3(packet).map { [$0] } ?? []
        case .dts: return packDTS(packet).map { [$0] } ?? []
        case .trueHD: return mat.frames(from: packet).map(Self.matBurst)
        }
    }

    /// Everything held is dropped: a seek or a restart starts on the next packet.
    mutating func reset() {
        eac3Held.removeAll(keepingCapacity: true)
        eac3Count = 0
        dtsCoreOnlyLeft = 0
        mat.reset()
    }

    // MARK: - The burst

    static func burst(dataType: UInt16, lengthCode: UInt16, payload: UnsafeRawBufferPointer, period: Int) -> Data? {
        let padding = (period - headerBytes - payload.count) & ~1
        guard period - headerBytes - payload.count >= 0 else { return nil }
        var out = Data(capacity: period)
        for word in [0xF872, 0x4E1F, dataType, lengthCode] as [UInt16] {
            out.append(UInt8(truncatingIfNeeded: word))
            out.append(UInt8(truncatingIfNeeded: word >> 8))
        }
        var i = 0
        while i + 1 < payload.count {
            out.append(payload[i + 1])
            out.append(payload[i])
            i += 2
        }
        // A lone last byte is the high byte of its word.
        if payload.count & 1 == 1 {
            out.append(0)
            out.append(payload[payload.count - 1])
        }
        out.append(Data(count: padding))
        return out
    }

    // MARK: - E-AC-3 (data type 21)

    private static let eac3Period = 6144 * bytesPerFrame
    private static let eac3BlocksPerFrame = [6, 3, 2, 1]

    private mutating func packEAC3(_ frame: UnsafeRawBufferPointer) -> Data? {
        // A frame of fewer than six blocks waits for the others (numblkscod; fscod 3 always has six).
        var frames = 1
        if frame.count > 5, frame[5] >> 3 > 10, frame[4] & 0xC0 != 0xC0 {
            frames = Self.eac3BlocksPerFrame[Int(frame[4] & 0x30) >> 4]
        }
        eac3Held.append(contentsOf: frame)
        eac3Count += 1
        guard eac3Count >= frames else { return nil }
        defer {
            eac3Held.removeAll(keepingCapacity: true)
            eac3Count = 0
        }
        return eac3Held.withUnsafeBytes { held in
            Self.burst(dataType: 21, lengthCode: UInt16(truncatingIfNeeded: held.count), payload: held, period: Self.eac3Period)
        }
    }

    // MARK: - DTS type IV (data type 17)

    /// The core's sampling frequencies by SFREQ.
    private static let dtsRates = [0, 8000, 16000, 32000, 0, 0, 11025, 22050, 44100, 0, 0, 12000, 24000, 48000, 96000, 192000]
    private static let dtsStartCode: [UInt8] = [0x01, 0, 0, 0, 0, 0, 0, 0, 0xFE, 0xFE]
    /// Seconds an overflowing frame sends the core alone for, before the whole frame is tried again.
    static let dtsCoreOnlySeconds = 60

    private mutating func packDTS(_ frame: UnsafeRawBufferPointer) -> Data? {
        // A big-endian core frame first: the sync word, then NBLKS, FSIZE and SFREQ.
        guard frame.count > 9, frame[0] == 0x7F, frame[1] == 0xFE, frame[2] == 0x80, frame[3] == 0x01 else { return nil }
        let blocks = ((Int(frame[4]) << 8 | Int(frame[5])) >> 2 & 0x7F) + 1
        let coreSize = ((Int(frame[5]) << 16 | Int(frame[6]) << 8 | Int(frame[7])) >> 4 & 0x3FFF) + 1
        let sampleRate = Self.dtsRates[Int(frame[8] >> 2) & 0x0F]
        guard sampleRate > 0 else { return nil }
        let samples = blocks << 5
        guard (Self.carrierRate * samples) % sampleRate == 0 else { return nil }
        let periodFrames = Self.carrierRate * samples / sampleRate
        guard let subtype = [512: 0, 1024: 1, 2048: 2, 4096: 3, 8192: 4, 16384: 5][periodFrames] else { return nil }
        let period = periodFrames * Self.bytesPerFrame

        var size = frame.count
        if Self.dtsStartCode.count + 2 + size > period - Self.headerBytes {
            dtsCoreOnlyLeft = sampleRate * Self.dtsCoreOnlySeconds / samples
        }
        if dtsCoreOnlyLeft > 0 {
            size = min(coreSize, frame.count)
            dtsCoreOnlyLeft -= 1
        }
        var payload = Self.dtsStartCode
        payload.append(UInt8(size >> 8))
        payload.append(UInt8(size & 0xFF))
        payload.append(contentsOf: frame[0..<size])
        // The length rounded so its low four bits read 8, which some receivers are said to need.
        let lengthCode = (payload.count + 0x8 + 0xF) & ~0xF - 0x8
        return payload.withUnsafeBytes { bytes in
            Self.burst(dataType: UInt16(17 | subtype << 8), lengthCode: UInt16(truncatingIfNeeded: lengthCode), payload: bytes, period: period)
        }
    }

    // MARK: - TrueHD in MAT (data type 22)

    private static func matBurst(_ frame: Data) -> Data {
        frame.withUnsafeBytes { bytes in
            burst(dataType: 22, lengthCode: UInt16(MATFramer.frameBytes), payload: bytes, period: MATFramer.burstBytes)!
        }
    }
}
