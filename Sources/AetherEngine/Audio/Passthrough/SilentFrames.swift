import Foundation

/// Silence in a track's own format: what the receiver is sent wherever the track itself isn't (while
/// its title loads, is paused, seeks or waits), so a receiver that is decoding goes on decoding.
///
/// Measured on a soundbar with counting clips (2026-12-17): encoded silence of the track's codec in the
/// same unbroken stream loses nothing of the track behind it, where one missing burst, or pause bursts,
/// cost about three seconds. Its bitrate need not be the track's; its channel layout should be (stereo
/// silence in front of a 5.1 track lost 0.8 s); a DTS core's silence serves DTS-HD MA and DTS:X. Its
/// sample rate must be: a track at another rate gets none, since silence at another rate was never
/// heard and TrueHD's units count their time in the track's samples.
///
/// Each frame is an encoder's output for no input, made by `Scripts/make-silent-frames.sh` (FFmpeg
/// 9.0.2 from `anullsrc` at 48 kHz): no one's sound, and nothing of FFmpeg's code. The Dolby Digital
/// Plus 5.1, Dolby Digital 5.1 and DTS frames are the very ones measured.
enum SilentFrames {
    /// The channel layouts there is a frame of silence for.
    enum Layout: Equatable, Sendable {
        case stereo
        case surround51
    }

    /// What is sent in place of a track.
    struct Silence: Equatable, Sendable {
        let format: PassthroughFormat
        let layout: Layout
        /// One frame, sent again and again; for TrueHD the access units from one major sync to the
        /// next, sent round with their timing counted on (`SilentTrueHD`).
        let frame: Data
    }

    /// The sample rate every frame here is in.
    static let rate = 48_000

    /// The silence for a track of `format` whose first packet is `first`: in the track's layout, or 5.1
    /// where there is no frame of it (7.1 Dolby Digital Plus, which the encoder can't make; a DTS core
    /// that isn't 5.1); none for a track whose rate isn't `rate` or can't be read from that packet.
    static func silence(for format: PassthroughFormat, like first: Data) -> Silence? {
        let header = [UInt8](first)
        let trackRate = sampleRate(of: header, format: format)
        guard trackRate == rate else {
            EngineLog.emit("[Passthrough] no silent \(format.rawValue) frame at this track's rate (\(trackRate.map(String.init) ?? "unread")): "
                           + "only \(rate) Hz", category: .session)
            return nil
        }
        let own = layout(of: header, format: format)
        if own == nil {
            EngineLog.emit("[Passthrough] no silent \(format.rawValue) frame for this track's layout: 5.1 silence stands in", category: .session)
        }
        let layout = own ?? .surround51
        return Silence(format: format, layout: layout, frame: frame(format, layout))
    }

    /// A track's sample rate as its first frame's header says it; nil where it can't be read.
    static func sampleRate(of frame: [UInt8], format: PassthroughFormat) -> Int? {
        switch format {
        case .dolbyDigital, .dolbyDigitalPlus:
            // fscod; Dolby Digital Plus's 3 says the half rates of fscod2.
            guard frame.count > 5, frame[0] == 0x0B, frame[1] == 0x77 else { return nil }
            let code = Int(frame[4] >> 6)
            if code < 3 { return [48_000, 44_100, 32_000][code] }
            let half = Int(frame[4] >> 4 & 3)
            return format == .dolbyDigitalPlus && half < 3 ? [24_000, 22_050, 16_000][half] : nil
        case .dts:
            guard frame.count > 8, frame[0] == 0x7F, frame[1] == 0xFE, frame[2] == 0x80, frame[3] == 0x01 else { return nil }
            let rate = IEC61937Packer.dtsRates[Int(frame[8] >> 2) & 0x0F]
            return rate > 0 ? rate : nil
        case .trueHD:
            // A major sync's audio_sampling_frequency: 48 kHz times two to the code, 44.1 kHz's from 8.
            guard frame.count > 8, frame[4] == 0xF8, frame[5] == 0x72, frame[6] == 0x6F, frame[7] == 0xBA else { return nil }
            let code = Int(frame[8] >> 4)
            if code <= 2 { return 48_000 << code }
            return (8...10).contains(code) ? 44_100 << (code - 8) : nil
        }
    }

    static func frame(_ format: PassthroughFormat, _ layout: Layout) -> Data {
        switch (format, layout) {
        case (.dolbyDigital, .surround51): return dolbyDigital51
        case (.dolbyDigital, .stereo): return dolbyDigitalStereo
        case (.dolbyDigitalPlus, .surround51): return dolbyDigitalPlus51
        case (.dolbyDigitalPlus, .stereo): return dolbyDigitalPlusStereo
        case (.dts, _): return dts51
        case (.trueHD, .surround51): return trueHD51
        case (.trueHD, .stereo): return trueHDStereo
        }
    }

    /// A track's layout as its first frame's header says it, where there is a frame of silence for it.
    static func layout(of frame: [UInt8], format: PassthroughFormat) -> Layout? {
        switch format {
        case .dolbyDigital:
            // bsid of AC-3, then acmod, the mix levels its value brings, and lfeon.
            guard frame.count > 7, frame[0] == 0x0B, frame[1] == 0x77, frame[5] >> 3 <= 8 else { return nil }
            let acmod = Int(frame[6] >> 5)
            var bit = 51
            if acmod & 1 == 1, acmod != 1 { bit += 2 }
            if acmod & 4 == 4 { bit += 2 }
            if acmod == 2 { bit += 2 }
            let lfe = frame[bit >> 3] >> (7 - (bit & 7)) & 1 == 1
            return channels(acmod: acmod, lfe: lfe)
        case .dolbyDigitalPlus:
            // An independent frame's acmod and lfeon; a dependent frame after it (strmtyp 1) carries
            // more channels than it, as a 7.1 track's does.
            guard frame.count > 5, frame[0] == 0x0B, frame[1] == 0x77, frame[5] >> 3 > 10, frame[2] >> 6 != 1 else { return nil }
            let size = ((Int(frame[2]) & 7) << 8 | Int(frame[3])) * 2 + 2
            if frame.count > size + 2, frame[size] == 0x0B, frame[size + 1] == 0x77, frame[size + 2] >> 6 == 1 { return nil }
            return channels(acmod: Int(frame[4] >> 1 & 7), lfe: frame[4] & 1 == 1)
        case .dts:
            // The core's AMODE (three fronts and two surrounds) and LFF.
            guard frame.count > 10, frame[0] == 0x7F, frame[1] == 0xFE, frame[2] == 0x80, frame[3] == 0x01 else { return nil }
            let amode = (Int(frame[7]) & 0x0F) << 2 | Int(frame[8]) >> 6
            let lfe = frame[10] >> 1 & 3 != 0
            return amode == 9 && lfe ? .surround51 : nil
        case .trueHD:
            // The first unit's major sync: the six-channel presentation's channels (the front pair alone,
            // or with centre, LFE and surrounds); an eight-channel presentation beyond them is another
            // layout.
            guard frame.count > 11, frame[4] == 0xF8, frame[5] == 0x72, frame[6] == 0x6F, frame[7] == 0xBA else { return nil }
            let six = (Int(frame[9]) & 0x0F) << 1 | Int(frame[10]) >> 7
            let eight = (Int(frame[10]) & 0x1F) << 8 | Int(frame[11])
            if six == 1, eight <= 1 { return .stereo }
            if six == 15, eight == 0 || eight == 15 { return .surround51 }
            return nil
        }
    }

    /// Dolby's acmod 2 (left, right) without LFE, or 7 (three fronts, two surrounds) with it.
    private static func channels(acmod: Int, lfe: Bool) -> Layout? {
        if acmod == 2, !lfe { return .stereo }
        if acmod == 7, lfe { return .surround51 }
        return nil
    }

    private static func frame(_ base64: String) -> Data {
        Data(base64Encoded: base64, options: .ignoreUnknownCharacters)!
    }

    /// Dolby Digital Plus 5.1, 768 kb/s: six blocks (32 ms), 3,072 bytes. Measured from cold.
    static let dolbyDigitalPlus51 = frame("""
        C3cF/z+HwAAAAAAAQAAAAJQGGGGGH/Or58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz5
        8+fPnz58+fPnz58+fH/Or58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fP
        nz58+fH/Or58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fH/Or5
        8+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fH/Or58+fPnz58+fP
        nz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fH/OoAAAAAAHAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAB3d3d48eNttttttttvnz582222222222222222222222221rWta1oAAAA
        AAOAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAADu7u7x48bbbbbbbbbfPnz5tttttttttttttttt
        ttttttttrWta1rQAAAAAAcAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAHd3d3jx4222222222+f
        PnzbbbbbbbbbbbbbbbbbbbbbbbbWta1rWgAAAAAA4AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        O7u7vHjxttttttttt8+fPm222222222222222222222222ta1rWtAAAAAABwAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAd3d3ePHjbbbbbbbbb58+fNtttttttttttttttttttttttta1rWtaAAAAAADgAAAAAAAOAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAADu7u7x48bbbbbbbbbfPnz5ttttttttttttttttttttttttrWta
        1rQAAAAAAcAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAHd3d3jx4222222222+fPnzbbbbbbbbb
        bbbbbbbbbbbbbbbWta1rWgAAAAAA4AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAO7u7vHjxtttt
        ttttt8+fPm222222222222222222222222ta1rWtAAAAAABwAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAd3d3ePHjbbbbbbbbb58+fNtttttttttttttttttttttttta1rWtaAAAAAADgAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAA7u7u8ePG222222223z58+bbbbbbbbbbbbbbbbbbbbbbbba1rWta0AAAAAAHAAAAAAAAcAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAHd3d3jx4222222222+fPnzbbbbbbbbbbbbbbbbbbbbb
        bbbWta1rWgAAAAAA4AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAO7u7vHjxttttttttt8+fPm22
        2222222222222222222222ta1rWtAAAAAABwAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAd3d3e
        PHjbbbbbbbbb58+fNtttttttttttttttttttttttta1rWtaAAAAAADgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAA7u7u8ePG222222223z58+bbbbbbbbbbbbbbbbbbbbbbbba1rWta0AAAAAAHAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAB3d3d48eNttttttttvnz582222222222222222222222221rWta1oAAAAAAOAAAA
        AAAA4AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAO7u7vHjxttttttttt8+fPm22222222222222
        2222222222ta1rWtAAAAAABwAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAd3d3ePHjbbbbbbbbb
        58+fNtttttttttttttttttttttttta1rWtaAAAAAADgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AA7u7u8ePG222222223z58+bbbbbbbbbbbbbbbbbbbbbbbba1rWta0AAAAAAHAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAB3d3d48eNttttttttvnz582222222222222222222222221rWta1oAAAAAAOAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAADu7u7x48bbbbbbbbbfPnz5ttttttttttttttttttttttttrWta1rQAAAA
        AAcAAAAAAABwAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAd3d3ePHjbbbbbbbbb58+fNttttttt
        ttttttttttttttttta1rWtaAAAAAADgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA7u7u8ePG22
        2222223z58+bbbbbbbbbbbbbbbbbbbbbbbba1rWta0AAAAAAHAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAB3d3d48eNttttttttvnz582222222222222222222222221rWta1oAAAAAAOAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAADu7u7x48bbbbbbbbbfPnz5ttttttttttttttttttttttttrWta1rQAAAAAAcAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAHd3d3jx4222222222+fPnzbbbbbbbbbbbbbbbbbbbbbbbbWta1
        rWgAAAAAA4AAAAAAADgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA7u7u8ePG222222223z58+b
        bbbbbbbbbbbbbbbbbbbbbbba1rWta0AAAAAAHAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAB3d3
        d48eNttttttttvnz582222222222222222222222221rWta1oAAAAAAOAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAADu7u7x48bbbbbbbbbfPnz5ttttttttttttttttttttttttrWta1rQAAAAAAcAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAHd3d3jx4222222222+fPnzbbbbbbbbbbbbbbbbbbbbbbbbWta1rWgAAAAAA4AA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAO7u7vHjxttttttttt8+fPm222222222222222222222
        222ta1rWtAAAAAABwAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABPC
        """)

    /// Dolby Digital Plus stereo, 192 kb/s: 768 bytes.
    static let dolbyDigitalPlusStereo = frame("""
        C3cBfzSHwAAgAAAARQCMBAQEAQEBAGPnz58+fPnz58+fPnz58+fPnz58+fPnz59/zq+fPnz58+fPnz58+fPnz58+fPnz58+f
        Pnz58+fPnz58+fPnz58f86vnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fAAAAAAA8bbbbePHjx3d3cAAAA
        AAAAAAAAAAAAAAAAAAO7u7vHjxttt8+a1rWta1rWta1rWtAAAAAPG2223jx48d3d3AAAAAAAAAAAAAAAAAAAAAADu7u7x48b
        bbfPmta1rWta1rWta1rQAAAAAB422228ePHju7u4AAAAAAAAAAAAAAAAAAAAAAd3d3ePHjbbb581rWta1rWta1rWtaAAAAAe
        NtttvHjx47u7uAAAAAAAAAAAAAAAAAAAAAAHd3d3jx4222+fNa1rWta1rWta1rWgAAAAADxtttt48ePHd3dwAAAAAAAAAAAA
        AAAAAAAAAA7u7u8ePG223z5rWta1rWta1rWta0AAAAA8bbbbePHjx3d3cAAAAAAAAAAAAAAAAAAAAAAO7u7vHjxttt8+a1rW
        ta1rWta1rWtAAAAAAHjbbbbx48eO7u7gAAAAAAAAAAAAAAAAAAAAAB3d3d48eNttvnzWta1rWta1rWta1oAAAAB422228ePH
        ju7u4AAAAAAAAAAAAAAAAAAAAAAd3d3ePHjbbb581rWta1rWta1rWtaAAAAAAPG2223jx48d3d3AAAAAAAAAAAAAAAAAAAAA
        ADu7u7x48bbbfPmta1rWta1rWta1rQAAAADxtttt48ePHd3dwAAAAAAAAAAAAAAAAAAAAAA7u7u8ePG223z5rWta1rWta1rW
        ta0AAAAAAeNtttvHjx47u7uAAAAAAAAAAAAAAAAAAAAAAHd3d3jx4222+fNa1rWta1rWta1rWgAAAAHjbbbbx48eO7u7gAAA
        AAAAAAAAAAAAAAAAAAB3d3d48eNttvnzWta1rWta1rWta1oAAAAAAAAAAAAAAJTW
        """)

    /// Dolby Digital 5.1, 640 kb/s: 2,560 bytes (32 ms). Measured.
    static let dolbyDigital51 = frame("""
        C3e+qiRA6/hAPpVeGGGGH/Or58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58
        +fPnz58+fH/Or58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fH/
        Or58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fH/Or58+fPnz58
        +fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fH/Or58+fPnz58+fPnz58+fPn
        z58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fH/OuX+OJEiRIkQAAAAAB3jx48d3d3d3AAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAADu7u7bbbbbb581rWta1r58+fPnz58+fPnz58+fAAAAAA7x48eO7u7u7gAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAB3d3dtttttt8+a1rWta18+fPnz58+fPnz58+fPgAAAAAd48ePHd3d3dwAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAA7u7u222222+fNa1rWta+fPnz58+fPnz58+fPnwAAAAAO8ePHju7u7u4AAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAd3d3bbbbbbfPmta1rWtfPnz58+fPnz58+fPnz4AAAAAHePHjx3d3d3cAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAO7u7ttt
        tttvnzWta1rWvnz58+fPnz58+fPnz58AAAAADvAfAAAAAAAADvHjx47u7u7uAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAHd3d
        2222223z5rWta1rXz58+fPnz58+fPnz58+AAAAAB3jx48d3d3d3AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAADu7u7bbbbbb58
        1rWta1r58+fPnz58+fPnz58+fAAAAAA7x48eO7u7u7gAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAB3d3dtttttt8+a1rWta18+
        fPnz58+fPnz58+fPgAAAAAd48ePHd3d3dwAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA7u7u222222+fNa1rWta+fPnz58+fPn
        z58+fPnwAAAAAO8ePHju7u7u4AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAd3d3bbbbbbfPmta1rWtfPnz58+fPnz58+fPnz4A
        AAAAHeA+AAAAAAAAHePHjx3d3d3cAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAO7u7ttttttvnzWta1rWvnz58+fPnz58+fPnz
        58AAAAADvHjx47u7u7uAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAHd3d2222223z5rWta1rXz58+fPnz58+fPnz58+AAAAAB3
        jx48d3d3d3AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAADu7u7bbbbbb581rWta1r58+fPnz58+fPnz58+fAAAAAA7x48eO7u7u
        7gAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAB3d3dtttttt8+a1rWta18+fPnz58+fPnz58+fPgAAAAAd48ePHd3d3dwAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAA7u7u222222+fNa1rWta+fPnz58+fPnz58+fPnwAAAAAO8B8AAAAAAAAO8ePHju7u7u4AAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAd3d3bbbbbbfPmta1rWtfPnz58+fPnz58+fPnz4AAAAAHePHjx3d3d3cAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAO7u7ttttttvnzWta1rWvnz58+fPnz58+fPnz58AAAAADvHjx47u7u7uAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAHd3d2222223z5rWta1rXz58+fPnz58+fPnz58+AAAAAB3jx48d3d3d3AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        ADu7u7bbbbbb581rWta1r58+fPnz58+fPnz58+fAAAAAA7x48eO7u7u7gAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAB3d3dttt
        ttt8+a1rWta18+fPnz58+fPnz58+fPgAAAAAd4D4AAAAAAAAd48ePHd3d3dwAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA7u7u
        222222+fNa1rWta+fPnz58+fPnz58+fPnwAAAAAO8ePHju7u7u4AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAd3d3bbbbbbfPm
        ta1rWtfPnz58+fPnz58+fPnz4AAAAAHePHjx3d3d3cAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAO7u7ttttttvnzWta1rWvnz
        58+fPnz58+fPnz58AAAAADvHjx47u7u7uAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAHd3d2222223z5rWta1rXz58+fPnz58+
        fPnz58+AAAAAB3jx48d3d3d3AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAADu7u7bbbbbb581rWta1r58+fPnz58+fPnz58+fAA
        AAAA7wHwAAAAAAAA7x48eO7u7u7gAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAB3d3dtttttt8+a1rWta18+fPnz58+fPnz58+f
        PgAAAAAd48ePHd3d3dwAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA7u7u222222+fNa1rWta+fPnz58+fPnz58+fPnwAAAAAO8
        ePHju7u7u4AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAd3d3bbbbbbfPmta1rWtfPnz58+fPnz58+fPnz4AAAAAHePHjx3d3d3
        cAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAO7u7ttttttvnzWta1rWvnz58+fPnz58+fPnz58AAAAADvHjx47u7u7uAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAHd3d2222223z5rWta1rXz58+fPnz58+fPnz58+AAAAAB3gAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABBoQ==
        """)

    /// Dolby Digital stereo, 192 kb/s: 768 bytes.
    static let dolbyDigitalStereo = frame("""
        C3dQUhRAQ+EG9GNwgICCEBAQQVx8+fPnz58+fPnz58+fPnz58+fPnz58+fPv+dXz58+fPnz58+fPnz58+fPnz58+fPnz58+f
        Pnz58+fPnz58+fPj/nV8+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz58+fPnz4y/xRIkSAAAAAAHjbbbbx48eO7u7g
        AAAAAAAAAAAAAAAAAAAAAB3d3d48eNttvnzWta1rWta1rWta1oAAAAB422228ePHju7u4AAAAAAAAAAAAAAAAAAAAAAd3d3e
        PHjbbb581rWta1rWta1rWtaYAAAAAAAHjbbbbx48eO7u7gAAAAAAAAAAAAAAAAAAAAAB3d3d48eNttvnzWta1rWta1rWta1o
        AAAAB422228ePHju7u4AAAAAAAAAAAAAAAAAAAAAAd3d3ePHjbbb581rWta1rWta1rWtaYAAAAAAAHjbbbbx48eO7u7gAAAA
        AAAAAAAAAAAAAAAAAB3d3d48eNttvnzWta1rWta1rWta1oAAAAB422228ePHju7u4AAAAAAAAAAAAAAAAAAAAAAd3d3ePHjb
        bb581rWta1rWta1rWtaYAAAAAAAHjbbbbx48eO7u7gAAAAAAAAAAAAAAAAAAAAAB3d3d48eNttvnzWta1rWta1rWta1oAAAA
        B422228ePHju7u4AAAAAAAAAAAAAAAAAAAAAAd3d3ePHjbbb581rWta1rWta1rWtaYAAAAAAAHjbbbbx48eO7u7gAAAAAAAA
        AAAAAAAAAAAAAB3d3d48eNttvnzWta1rWta1rWta1oAAAAB422228ePHju7u4AAAAAAAAAAAAAAAAAAAAAAd3d3ePHjbbb58
        1rWta1rWta1rWtaYAAAAAAAHjbbbbx48eO7u7gAAAAAAAAAAAAAAAAAAAAAB3d3d48eNttvnzWta1rWta1rWta1oAAAAB422
        228ePHju7u4AAAAAAAAAAAAAAAAAAAAAAd3d3ePHjbbb581rWta1rWta1rWtaPR7
        """)

    /// A DTS core frame, 5.1 at 48 kHz, 16 blocks (512 samples), 1,509 kb/s: 2,012 bytes, big-endian.
    /// Measured, in front of DTS-HD MA too.
    static let dts51 = frame("""
        f/6AAfw8fbJ3AAU4AAnve97///+AAAA22222B/4Af+AH//bbbbbbbYAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAM
        Y1rmtYxi1rWtSlJQcowhCEIQhCxjWua1jGLWta1KUlByjCEIQhCELGNa5rWMYta1rUpSUHKMIQhCEIQsY1rmtYxi1rWtSlJQ
        cowhCEIQhCxjWua1jGLWta1KUlByjCEIQhCEIAAAAAAAAAAAAAAAAAAAAAAAAAACRI8eUHjxIkSCBAgQIECBAAAAAAAAAAAA
        AAAAAkSPHlB48SJEggQIECBAgQAAAAAAAAAAAAAAAAJEjx5QePEiRIIECBAgQIEAAAAAAAAAAAAAAAACRI8eUHjxIkSCBAgQ
        IECBAAAAAAAAAAAAAAAAAkSPHlB48SJEggQIECBAgQAAAAAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAARERERERERERERERESSSSKqrVVQAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAERERERER
        EREREREREkkkiqq1VUAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAABERERERERERERERERJJJIqqtVVAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAARERERERERERERERESSSSKqrVVQAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAERERERERERERERER
        Ekkkiqq1VUAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAABERERERERERERERERJJJIqqtVVAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAARERERERERERERERESSSSKqrVVQAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEREREREREREREREREkkkiqq1
        VUAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAABERERERERERERERERJJJIqqtVVAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAARERERERERERERERESSSSKqrVVQAAAAAAAAAAAAAAf/+AAAAAAAAAAAAA=
        """)

    /// TrueHD 5.1 at 48 kHz: the sixteen access units from one major sync to the next, 402 bytes.
    /// Never heard: no receiver here decodes TrueHD on this carrier (`MATFramer`).
    static let trueHD51 = frame("""
        kEwE2Phyb7oAB4APt1IAAAAAjH8gPAAAAAAAAAAA5NEgFyA68eoFAAEQAAAAAQhAAAAAAk6CBIABAyAAQIAAJEAx1HQCAAAG
        Oo6AQAAAgABCUvHqBQAlUAAAAAEIQAAAAAIQYgvQggSAAQMgAEDIABAyAAQIAAAAAkQDHUdAIAAAY6joBAAADHUdAIAAAY6j
        oBAAACAAosCgDQUAYARgCZFAgBACAOrakUCAEAIAQAiiVOAIBShgAmAEQADpHUAA6R0QCAVQYAJgBEAA6R1AAOkdsAgFeGAC
        YARAAOkdQADpHeAIBaBgAmAEQADpHUAA6R0ACAXIYAJgBEAA6R1AAOkdsAgF8GACYARAAOkdQADpHeAIBhhgAmAEQADpHUAA
        6R0wCAZAYAJgBEAA6R1AAOkdkAgGaGACYARAAOkdQADpHeAIBpBgAmAEQADpHUAA6R1ACAa4YAJgBEAA6R1AAOkdkAgG4GAC
        YARAAOkdQADpHeAIBwhgAmAEQADpHUAA6R1QCAcwYAJgBEAA6R1AAOkd
        """)

    /// TrueHD stereo at 48 kHz: sixteen access units, 234 bytes. Never heard either.
    static let trueHDStereo = frame("""
        ACgE2Phyb7oAUKABt1IAAAAAjH8QFAAAAAAAAAAANCggF/HqBQABEAAAAAEIQAAAAAJOggSAAQMgAECAACRAMdR0AgAABjqO
        gEAAAIAAQlLwBwUAYASRQIAQAgDq2hAFBShgAkAA6R3gBQVQYAJAAOkdQAUFeGACQADpHRAFBaBgAkAA6R3wBQXIYAJAAOkd
        QAUF8GACQADpHRAFBhhgAkAA6R3ABQZAYAJAAOkdYAUGaGACQADpHRAFBpBgAkAA6R2wBQa4YAJAAOkdYAUG4GACQADpHRAF
        BwhgAkAA6R2gBQcwYAJAAOkd
        """)
}
