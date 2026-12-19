import Foundation

/// Two-channel 16-bit carrier words read as an HDMI receiver reads them, knowing nothing of what made
/// them: a preamble (Pa, Pb, the data type, the payload's length), the payload, zeros to the next
/// preamble. It lists the bursts and every break of the rules a receiver was measured to need
/// (`docs/notes/sound-passthrough-2026-12.md` in HomeTV, "The bar's rules, measured"): a burst's start
/// never more than a period and a half after the last one's, every payload whole (neither closed inside
/// nor cut by the next burst's preamble), nothing but zeros between bursts, no pause bursts but an even
/// run of them opening the stream (a cold opening, heard to take a receiver out of plain sound), and
/// the carrier starting on a preamble.
struct BurstReader {
    struct Burst: Equatable {
        /// Carrier frames from the start of what was read.
        let start: Int
        let dataType: UInt8
        /// The payload in the source's byte order.
        let payload: Data
        /// The repetition period its data type says, in carrier frames.
        let period: Int
    }

    private(set) var bursts: [Burst] = []
    private(set) var faults: [String] = []
    /// Pause bursts opening the stream, before its first burst.
    var pauses: Int { pauseStarts.count }
    private var pauseStarts: [Int] = []

    static let bytesPerFrame = 4

    init(_ carrier: Data) {
        let words = [UInt8](carrier)
        guard words.count >= 8 else { faults.append("nothing to read"); return }
        if words[0] != 0x72 || words[1] != 0xF8 { faults.append("frame 0: the carrier doesn't start on a preamble") }
        var at = 0
        while at + 8 <= words.count {
            guard Self.isPreamble(words, at) else {
                if words[at..<(at + Self.bytesPerFrame)].contains(where: { $0 != 0 }) {
                    faults.append("frame \(at / Self.bytesPerFrame): words between bursts that aren't zeros")
                }
                at += Self.bytesPerFrame
                continue
            }
            let dataType = words[at + 4]
            let info = words[at + 5]
            let lengthCode = Int(words[at + 6]) | Int(words[at + 7]) << 8
            // Dolby Digital's and a pause's length is in bits, the others' in bytes.
            let length = dataType == 1 || dataType == 3 ? lengthCode / 8 : lengthCode
            let padded = (length + 1) & ~1
            let frame = at / Self.bytesPerFrame
            guard let period = Self.period(dataType: dataType, info: info) else {
                if dataType == 3, bursts.isEmpty {
                    openingGap(before: frame)
                    pauseStarts.append(frame)
                } else {
                    faults.append("frame \(frame): data type \(dataType)\(dataType == 3 ? ", a pause burst" : "")")
                }
                at = Self.frameAfter(at + 8 + padded)
                continue
            }
            // A preamble on a frame inside the payload: the next burst began before this one's payload
            // ended. It is read from there.
            if let next = stride(from: at + 8, to: min(at + 8 + padded, words.count), by: Self.bytesPerFrame).first(where: { Self.isPreamble(words, $0) }) {
                faults.append("frame \(frame): a payload of \(length) bytes cut by a preamble at frame \(next / Self.bytesPerFrame)")
                at = next
                continue
            }
            guard at + 8 + padded <= words.count else {
                faults.append("frame \(frame): a payload of \(length) bytes cut short at the end")
                break
            }
            if bursts.isEmpty { openingGap(before: frame) }
            if let last = bursts.last, frame - last.start > last.period * 3 / 2 {
                faults.append("frame \(frame): \(frame - last.start) frames after the last burst's start, its period \(last.period)")
            }
            var payload = Data(capacity: padded)
            for i in stride(from: at + 8, to: at + 8 + padded, by: 2) {
                payload.append(words[i + 1])
                payload.append(words[i])
            }
            bursts.append(Burst(start: frame, dataType: dataType, payload: payload.prefix(length), period: period))
            // The rest of the payload's last frame, then on from the next frame.
            at += 8 + padded
            let aligned = Self.frameAfter(at)
            if words[at..<min(aligned, words.count)].contains(where: { $0 != 0 }) {
                faults.append("frame \(frame): words after its payload that aren't zeros")
            }
            at = aligned
        }
        if let last = bursts.last, words.count / Self.bytesPerFrame - last.start > last.period * 3 / 2 {
            faults.append("the end: \(words.count / Self.bytesPerFrame - last.start) frames after the last burst's start")
        }
    }

    /// A cold opening's pause bursts come evenly, as the first two are spaced, and the stream's first
    /// burst no later after the last of them.
    private mutating func openingGap(before frame: Int) {
        guard pauseStarts.count >= 2, let last = pauseStarts.last else { return }
        let spacing = pauseStarts[1] - pauseStarts[0]
        if frame - last > spacing * 3 / 2 {
            faults.append("frame \(frame): a gap in the opening's pause bursts, \(frame - last) frames after the last")
        }
    }

    private static func isPreamble(_ words: [UInt8], _ at: Int) -> Bool {
        at + 4 <= words.count && words[at] == 0x72 && words[at + 1] == 0xF8 && words[at + 2] == 0x1F && words[at + 3] == 0x4E
    }

    /// The first frame boundary at or after byte `at`.
    private static func frameAfter(_ at: Int) -> Int {
        (at + bytesPerFrame - 1) / bytesPerFrame * bytesPerFrame
    }

    /// The carrier frames between two bursts' starts that the data type stands for: Dolby Digital in
    /// four times its standard period (6,144), Dolby Digital Plus 6,144, DTS type IV 512 times two to its
    /// subtype, MAT 15,360. Anything else (a pause burst) isn't a burst a track is sent in.
    static func period(dataType: UInt8, info: UInt8) -> Int? {
        switch dataType {
        case 1, 21: 6144
        case 17: info <= 5 ? 512 << Int(info) : nil
        case 22: 15_360
        default: nil
        }
    }

    /// TrueHD's access units in the MAT payloads, in order: the codes at their places left out, the
    /// zero words between units skipped, each unit taken by its own length.
    var units: [Data] { matUnits.map(\.unit) }

    /// Where each of `units` starts, in bytes of the MAT payloads with their codes left out.
    var unitPlaces: [Int] { matUnits.map(\.place) }

    private var matUnits: [(place: Int, unit: Data)] {
        var stream: [UInt8] = []
        for burst in bursts where burst.dataType == 22 {
            let frame = [UInt8](burst.payload)
            guard frame.count == 61_424 else { continue }
            stream += frame[20..<30_708] + frame[30_720..<61_408]
        }
        var out: [(Int, Data)] = []
        var at = 0
        while at + 4 <= stream.count {
            let word = Int(stream[at]) << 8 | Int(stream[at + 1])
            guard word != 0 else { at += 2; continue }
            let size = (word & 0x0FFF) * 2
            guard at + size <= stream.count else { break }
            out.append((at, Data(stream[at..<(at + size)])))
            at += size
        }
        return out
    }
}
