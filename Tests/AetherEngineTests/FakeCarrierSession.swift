import Foundation
@testable import AetherEngine

/// Steps written down in order from any thread: a fake session's writes and whatever a test puts beside them.
final class StepLog: @unchecked Sendable {
    private let lock = NSLock()
    private var written: [String] = []

    func add(_ step: String) { lock.withLock { written.append(step) } }
    var steps: [String] { lock.withLock { written } }
}

/// An audio session that grants what it's asked, or stays as Continuous Audio Connection keeps it.
final class FakeCarrierSession: CarrierSession {
    var preferredSampleRate = 48_000.0
    var preferredOutputNumberOfChannels = 6
    var supportsMultichannelContent = true
    var sampleRate = 48_000.0
    var outputNumberOfChannels = 6
    var maximumOutputNumberOfChannels = 8
    var ioBufferDuration = 0.0213
    var wrapsInMAT = false
    var asks = 0
    var leavesByHDMI = true
    /// Every write, in order: "carrier <rate> <channels or -> <active>", "active multichannel <bool>", "channels <n>".
    let log = StepLog()

    func ask(multichannel: Bool, sampleRate: Double, channels: Int?, activate: Bool) throws {
        asks += 1
        log.add("carrier \(Int(sampleRate)) \(channels.map(String.init) ?? "-") \(activate)")
        supportsMultichannelContent = multichannel
        preferredSampleRate = sampleRate
        if let channels { preferredOutputNumberOfChannels = channels }
        if wrapsInMAT {
            (self.sampleRate, outputNumberOfChannels, ioBufferDuration) = (48_000, 32, 0.0200)
        } else {
            self.sampleRate = sampleRate
            outputNumberOfChannels = min(channels ?? outputNumberOfChannels, maximumOutputNumberOfChannels)
        }
    }

    func activate(multichannel: Bool) throws {
        log.add("active multichannel \(multichannel)")
        supportsMultichannelContent = multichannel
    }

    func preferChannels(_ count: Int) throws {
        log.add("channels \(count)")
        preferredOutputNumberOfChannels = count
        if count > 0, !wrapsInMAT { outputNumberOfChannels = min(count, maximumOutputNumberOfChannels) }
    }
}
