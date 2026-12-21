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
    /// The writes `putBack` is refused: "multichannel", "rate", "channels".
    var refusesPuttingBack: Set<String> = []
    /// The channel count past which the session throws, as a route refusing an ask does (-50).
    var throwsAbove: Int?
    /// The mode the engine sets as it starts a film (`.moviePlayback`), until something asks another.
    var modeName = "AVAudioSessionModeMoviePlayback"
    /// Every write, in order: "carrier <rate> <channels or -> <active>", "active multichannel <bool>", "channels <n>",
    /// "mode <name>".
    let log = StepLog()

    func ask(multichannel: Bool, sampleRate: Double, channels: Int?, activate: Bool) throws {
        asks += 1
        log.add("carrier \(Int(sampleRate)) \(channels.map(String.init) ?? "-") \(activate)")
        supportsMultichannelContent = multichannel
        preferredSampleRate = sampleRate
        // As the device's: a count of 0 is not asked.
        if let channels, channels > 0 { preferredOutputNumberOfChannels = channels }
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

    func setMode(named name: String) throws {
        log.add("mode \(name)")
        modeName = name
    }

    func preferChannels(_ count: Int) throws {
        log.add("channels \(count)")
        if let throwsAbove, count > throwsAbove { throw NSError(domain: NSOSStatusErrorDomain, code: -50) }
        preferredOutputNumberOfChannels = count
        if count > 0, !wrapsInMAT { outputNumberOfChannels = min(count, maximumOutputNumberOfChannels) }
    }

    func putBack(multichannel: Bool, sampleRate: Double, channels: Int) -> [String] {
        log.add("put back \(multichannel) \(Int(sampleRate)) \(channels)")
        var refused: [String] = []
        if refusesPuttingBack.contains("multichannel") { refused.append("multichannel") } else { supportsMultichannelContent = multichannel }
        if refusesPuttingBack.contains("rate") { refused.append("rate") } else if sampleRate > 0 {
            preferredSampleRate = sampleRate
            self.sampleRate = sampleRate
        }
        if refusesPuttingBack.contains("channels") { refused.append("channels") } else { preferredOutputNumberOfChannels = channels }
        return refused
    }
}
