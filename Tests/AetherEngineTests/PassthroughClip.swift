import Foundation
import AetherLibavcodec
@testable import AetherEngine

/// The clips committed under `PassthroughClips/`, read from the source tree (`#filePath`), never bundled.
enum PassthroughClip {
    static let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("PassthroughClips")

    static func url(_ name: String) -> URL {
        folder.appendingPathComponent(name)
    }

    /// Runs `work` over a copy of the clip `name` holding only its first `bytes`: its header still says the
    /// whole length, so its end of file is not the film's.
    @MainActor static func cutShort(_ name: String, to bytes: Int, _ work: @MainActor (URL) async throws -> Void) async throws {
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)-\(name)")
        try Data(contentsOf: url(name)).prefix(bytes).write(to: copy)
        defer { try? FileManager.default.removeItem(at: copy) }
        try await work(copy)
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

    /// The first audio stream's parameters, as a host reads them to judge the track.
    static func track(_ url: URL) throws -> PassthroughTrack {
        let demuxer = Demuxer()
        try demuxer.open(url: url)
        defer { demuxer.close() }
        guard let stream = demuxer.stream(at: demuxer.firstAudioStreamIndexByType) else { throw CocoaError(.fileReadCorruptFile) }
        return PassthroughTrack(stream.pointee.codecpar.pointee)
    }

    /// The silence the verdict gives the clip's track, from its parameters.
    static func silence(_ name: String, as format: PassthroughFormat) throws -> SilentFrames.Silence {
        let track = try track(url(name))
        guard let silence = SilentFrames.silence(for: format, sampleRate: Int(track.sampleRate), channels: Int(track.channels), on: format.shapes[0]) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return silence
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
