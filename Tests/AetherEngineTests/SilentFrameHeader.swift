import Foundation
@testable import AetherEngine

/// A Dolby, DTS or TrueHD frame's header read for the channel layout it says, as a check on the silent
/// frames: each must say the layout it is filed under (`SilentFrames.frame(_:_:)`), and the committed
/// clips the layout their parameters give.
enum SilentFrameHeader {
    /// A track's layout as its first frame's header says it, where there is a frame of silence for it.
    static func layout(of frame: [UInt8], format: PassthroughFormat) -> SilentFrames.Layout? {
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
        case .dts, .dtsHD:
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
    private static func channels(acmod: Int, lfe: Bool) -> SilentFrames.Layout? {
        if acmod == 2, !lfe { return .stereo }
        if acmod == 7, lfe { return .surround51 }
        return nil
    }
}
