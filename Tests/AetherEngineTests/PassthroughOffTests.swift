import Testing
@testable import AetherEngine

/// With passthrough off (the host's switch off, its default: `LoadOptions.audioPassthrough` nil or
/// empty, the carrier never held) nothing of passthrough is made: the paths every title takes (play,
/// pause, stop, the host's lead-in choices, the carrier's held reading and its release) reach neither
/// the carrier nor the lead-in, so no session is written, no observer registered and no output built.
@Suite("Passthrough off makes nothing of it")
struct PassthroughOffTests {
    @MainActor
    @Test("a title's play, pause and stop, and the host's passthrough words, make no carrier and no lead-in")
    func nothingOfPassthroughIsMade() throws {
        let engine = try AetherEngine()
        AetherEngine.passthroughLeadIn = .pauseBursts
        defer { AetherEngine.passthroughLeadIn = nil }
        engine.play()
        engine.pause()
        engine.stop()
        #expect(!AetherEngine.passthroughCarrierIsHeld)
        AetherEngine.releasePassthroughCarrier()
        #expect(PassthroughCarrier.made == nil)
        #expect(CarrierHold.made == nil)
    }
}
