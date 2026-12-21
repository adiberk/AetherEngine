// The IEC 61937 packing here follows FFmpeg's libavformat/spdifenc.c (the burst's preamble and byte
// order, E-AC-3's six-block grouping, DTS type IV, TrueHD's MAT framing), so this file is under the
// GNU Lesser General Public License, version 2.1 or later, as that file is:
//
//   IEC 61937 muxer
//   Copyright (c) 2009 Bartlomiej Wolowiec
//   Copyright (c) 2010, 2020 Anssi Hannula
//   Copyright (c) 2010 Carl Eugen Hoyos
//
//   FFmpeg is free software; you can redistribute it and/or modify it under the terms of the GNU
//   Lesser General Public License as published by the Free Software Foundation; either version 2.1
//   of the License, or (at your option) any later version.
//
//   FFmpeg is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY; without even
//   the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the GNU Lesser
//   General Public License for more details.
//
//   You should have received a copy of the GNU Lesser General Public License along with FFmpeg; if
//   not, write to the Free Software Foundation, Inc., 51 Franklin Street, Fifth Floor, Boston, MA
//   02110-1301 USA

import Foundation

/// Packs one compressed track of a whole-burst format into IEC 61937 data bursts, as FFmpeg's `spdif`
/// muxer packs them (IEC 61937-1 for the burst, -3 for AC-3 and E-AC-3, -5 for DTS type IV), which the
/// engine's FFmpeg build does not include; checked byte for byte against it. Dolby Digital, Plus and
/// DTS ride the two-channel carrier; DTS-HD two or eight, its period scaled to its `carrier`. TrueHD is
/// never packed here: its MAT frames (IEC 61937-9) are laid on the eight-channel carrier unit by unit
/// (`TrueHDUnitLaying`, through `MATFramer` and `matBurst`, the one TrueHD piece here). Dolby Digital is
/// the one departure: its burst stands in a period four times the standard's, which FFmpeg's muxer has
/// no option for.
///
/// A burst is the preamble (Pa, Pb, the data type, the payload's length), the payload as 16-bit
/// words, and zeros up to the burst's repetition period, every word little-endian as the carrier's
/// samples are; the payload's bytes are taken in pairs, the first the word's high byte. A burst lasts
/// exactly as long as the audio it carries, so time on the carrier is time in the source.
struct IEC61937Packer {
    /// Pa, Pb, the data type and the payload's length.
    static let preambleBytes = 8

    let format: PassthroughFormat
    /// The carrier the bursts ride: a DTS-HD burst's period is its frame's time at the carrier's rate in
    /// two-channel frames (FFmpeg's `dtshd_rate`), four times as many on eight channels.
    let carrier: Carrier

    // E-AC-3: frames gathered until the burst holds six audio blocks.
    private var eac3Held = Data()
    private var eac3Count = 0

    init(format: PassthroughFormat, carrier: Carrier) {
        self.format = format
        self.carrier = carrier
    }

    /// What a packet gave: the bursts it completed (none while one is still gathering), and whether
    /// the packer took it at all. A packet it didn't take (a DTS frame with no core it reads) plays no
    /// part in the bursts, so its time must not place them.
    struct Packed {
        var bursts: [Data]
        var took: Bool
    }

    /// One source packet in.
    mutating func pack(_ packet: UnsafeRawBufferPointer) -> Packed {
        guard packet.count > 0 else { return Packed(bursts: [], took: false) }
        switch format {
        case .dolbyDigital:
            return Packed(bursts: packAC3(packet).map { [$0] } ?? [], took: true)
        case .dolbyDigitalPlus:
            return Packed(bursts: packEAC3(packet).map { [$0] } ?? [], took: true)
        case .dts, .dtsHD:
            let burst = packDTS(packet, whole: format == .dtsHD)
            return Packed(bursts: burst.map { [$0] } ?? [], took: burst != nil)
        case .trueHD:
            preconditionFailure("TrueHD is laid unit by unit (TrueHDUnitLaying), never packed whole")
        }
    }

    /// Everything held is dropped: a seek or a restart starts on the next packet.
    mutating func reset() {
        eac3Held.removeAll(keepingCapacity: true)
        eac3Count = 0
    }

    // MARK: - The burst

    /// The bytes a burst made here fills with its preamble and payload, as its length field says (Dolby
    /// Digital's in bits): cut after them, its payload is whole.
    static func filledBytes(_ burst: Data) -> Int {
        let at = burst.startIndex
        let lengthCode = Int(burst[at + 6]) | Int(burst[at + 7]) << 8
        let payload = burst[at + 4] == 1 ? lengthCode / 8 : lengthCode
        return preambleBytes + ((payload + 1) & ~1)
    }

    static func burst(dataType: UInt16, lengthCode: UInt16, payload: UnsafeRawBufferPointer, period: Int) -> Data? {
        let padding = (period - preambleBytes - payload.count) & ~1
        guard period - preambleBytes - payload.count >= 0 else { return nil }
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

    // MARK: - AC-3 (data type 1)

    /// Four times the standard's 1,536 frames: an AC-3 frame's 32 ms on the 192 kHz carrier.
    static let ac3Period = 6144 * Carrier.twoChannel.bytesPerFrame

    private func packAC3(_ frame: UnsafeRawBufferPointer) -> Data? {
        // The data type carries the bitstream mode (bsmod, byte 5's low bits); the length is in bits.
        let mode = frame.count > 5 ? UInt16(frame[5] & 0x07) : 0
        return Self.burst(dataType: 1 | mode << 8, lengthCode: UInt16(truncatingIfNeeded: ((frame.count + 1) & ~1) << 3),
                          payload: frame, period: Self.ac3Period)
    }

    // MARK: - E-AC-3 (data type 21)

    private static let eac3Period = 6144 * Carrier.twoChannel.bytesPerFrame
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
    /// A DTS frame in its type IV burst: its core alone for `.dts` (whatever else the frame carries never
    /// reaches the receiver), the whole frame for `.dtsHD`, or that frame's core alone when the whole
    /// frame doesn't fit its burst, the next frame whole again: a hold of the core after an overflow only
    /// kept a Denon X1800H on plain DTS (upstream issue 1302, its change 1339).
    private func packDTS(_ frame: UnsafeRawBufferPointer, whole: Bool) -> Data? {
        // A big-endian core frame first: the sync word, then NBLKS, FSIZE and SFREQ. Anything else (no
        // core, a 14-bit or little-endian one) isn't packed; `PassthroughFormat.packs` keeps DTS
        // Express from ever being sent.
        guard frame.count > 9, frame[0] == 0x7F, frame[1] == 0xFE, frame[2] == 0x80, frame[3] == 0x01 else { return nil }
        let blocks = ((Int(frame[4]) << 8 | Int(frame[5])) >> 2 & 0x7F) + 1
        let coreSize = ((Int(frame[5]) << 16 | Int(frame[6]) << 8 | Int(frame[7])) >> 4 & 0x3FFF) + 1
        let sampleRate = Self.dtsRates[Int(frame[8] >> 2) & 0x0F]
        guard sampleRate > 0 else { return nil }
        let samples = blocks << 5
        // The period in IEC 60958 frames (a channel pair's) at FFmpeg's `dtshd_rate`: the carrier's rate a
        // pair, four pairs on eight channels (768,000), so the same time holds four times the bytes.
        let rate = Carrier.rate * carrier.channels / 2
        guard (rate * samples) % sampleRate == 0 else { return nil }
        let periodFrames = rate * samples / sampleRate
        guard let subtype = [512: 0, 1024: 1, 2048: 2, 4096: 3, 8192: 4, 16384: 5][periodFrames] else { return nil }
        let period = periodFrames * Carrier.twoChannel.bytesPerFrame

        let fits = Self.dtsStartCode.count + 2 + frame.count <= period - Self.preambleBytes
        let size = whole && fits ? frame.count : min(coreSize, frame.count)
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

    /// A MAT frame in its burst (data type 22), padded to its period.
    static func matBurst(_ frame: Data) -> Data {
        frame.withUnsafeBytes { bytes in
            burst(dataType: 22, lengthCode: UInt16(MATFramer.frameBytes), payload: bytes, period: MATFramer.burstBytes)!
        }
    }
}
