import Foundation
import AetherLibavcodec
@testable import AetherEngine

/// The clips committed under `PassthroughClips/`, read from the source tree (`#filePath`), never bundled.
enum PassthroughClip {
    static let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("PassthroughClips")

    static func url(_ name: String) -> URL {
        folder.appendingPathComponent(name)
    }

    /// Every audio packet of `url`.
    static func packets(_ url: URL) throws -> [Data] {
        let demuxer = Demuxer()
        try demuxer.open(url: url)
        defer { demuxer.close() }
        let audio = demuxer.firstAudioStreamIndexByType
        var out: [Data] = []
        while let packet = try demuxer.readPacket() {
            if packet.pointee.stream_index == audio, let data = packet.pointee.data {
                out.append(Data(bytes: data, count: Int(packet.pointee.size)))
            }
            var p: UnsafeMutablePointer<AVPacket>? = packet
            trackedPacketFree(&p)
        }
        return out
    }

    /// TrueHD's access units, each by its own length field.
    static func units(_ stream: Data) -> [Data] {
        var at = stream.startIndex
        var out: [Data] = []
        while at + 4 <= stream.endIndex {
            let size = ((Int(stream[at]) << 8 | Int(stream[at + 1])) & 0x0FFF) * 2
            guard size >= 4, at + size <= stream.endIndex else { break }
            out.append(stream[at..<(at + size)])
            at += size
        }
        return out
    }
}
