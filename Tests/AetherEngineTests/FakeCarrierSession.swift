import Foundation
@testable import AetherEngine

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
    /// Two, as the HDMI port read while bursts decoded; six after another app's sound.
    var hdmiPortChannels: Int? = 2

    func ask(multichannel: Bool, sampleRate: Double, channels: Int?, activate: Bool) throws {
        asks += 1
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
}
