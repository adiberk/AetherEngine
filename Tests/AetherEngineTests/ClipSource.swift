import Foundation
import CoreMedia
@testable import AetherEngine

/// A track's packets held in order, as the store beside the segments holds them, answering the stream
/// by time; more can come later (a stall's end). Two packets may share a time, as a file's coarse
/// stamps make them; each keeps the order it came in.
final class ClipSource: TrackSource, @unchecked Sendable {
    private let lock = NSLock()
    /// Each packet at its place on the film's clock, in carrier frames, by place and then order.
    private var packets: [(film: Int64, order: Int, data: Data)] = []
    private var fileEnded = false

    init(_ packets: [(film: Int64, data: Data)] = []) {
        add(packets)
    }

    func add(_ more: [(film: Int64, data: Data)]) {
        lock.withLock {
            let first = packets.count
            packets += more.enumerated().map { ($0.element.film, first + $0.offset, $0.element.data) }
            packets.sort { ($0.film, $0.order) < ($1.film, $1.order) }
        }
    }

    /// The file is read to its end: the last packet held is the track's last.
    func endFile() { lock.withLock { fileEnded = true } }

    var end: CMTime? { lock.withLock { fileEnded ? packets.last.map { Carrier.time($0.film) } : nil } }

    func packet(from film: CMTime) -> TrackPacket? {
        let from = Carrier.frames(film)
        return first { $0.film >= from }
    }

    var held: TrackPacketsHeld {
        lock.withLock { TrackPacketsHeld(packets: packets.count, bytes: packets.reduce(0) { $0 + $1.data.count }) }
    }

    func packet(after packet: TrackPacket) -> TrackPacket? {
        let film = Carrier.frames(packet.film)
        return first { ($0.film, $0.order) > (film, packet.order) }
    }

    /// The first packet, in order, from where `isPast` turns true.
    private func first(_ isPast: ((film: Int64, order: Int, data: Data)) -> Bool) -> TrackPacket? {
        lock.withLock {
            var low = 0, high = packets.count
            while low < high {
                let mid = (low + high) / 2
                if isPast(packets[mid]) { high = mid } else { low = mid + 1 }
            }
            return low < packets.count ? TrackPacket(film: Carrier.time(packets[low].film), order: packets[low].order, data: packets[low].data) : nil
        }
    }
}
