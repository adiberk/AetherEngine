import Foundation
import AudioToolbox
import CoreMedia

/// The stream's output for a carrier the renderer can't carry untouched (`Carrier.Output.outputUnit`):
/// the system's output unit (Remote IO on a device) fed straight from a ring (`UnitRing`), with nothing
/// handed to an `AVSampleBufferAudioRenderer`. The renderer plays through an audio queue that runs a
/// time-stretcher even at speed 1, which two channels survive bit for bit and eight do not: a Samsung
/// HW-Q990F showed MAT frames through the renderer as multichannel PCM and the same bytes through
/// Remote IO as Dolby Atmos (upstream AetherEngine issue 1302, `RemoteIOBurstOutput`, read 2026-12-20).
///
/// The unit's side facing the app takes the carrier's own format (16-bit signed integer, packed, its
/// channels, 192 kHz) with no channel layout, so nothing reorders the words: the burst's 16-bit words
/// fill each frame in order, as they do on two channels. Once initialized, its side facing the hardware
/// must read exactly that rate and channel count, or nothing is started: a converter between them would
/// play the words as noise, so every piece is refused with the formats read and the stream fails, which
/// moves the title to decoded sound.
///
/// Its clock is its renders': each says the host time its first frame is heard at, so frames map to host
/// time both ways from the last one, the frame counted as played is the one heard now (so a close
/// drains the unit's buffer and the output's latency before the unit is disposed), and the picture
/// follows the device's audio output clock (`CMAudioClock`), the clock the unit renders on. The unit never flushes by itself. An interruption
/// stops its renders: its clock stands, and the stream fails as stuck.
///
/// Never heard: no receiver has played anything from this output yet.
final class UnitOutput: ReceiverOutput, @unchecked Sendable {
    /// How much the ring holds ahead of the unit: more than the stream's lead and a piece.
    static let ringSeconds: TimeInterval = 0.5

    let outputClock: CMClock
    private let carrier: Carrier
    private let ring: UnitRing
    private let lock = NSLock()
    // Guarded by `lock`.
    private var unit: AudioUnit?
    private var failure: String?

    /// An output unit for `carrier`, its frames heard `latency` after each render's host time (the
    /// session's output latency, read by the maker so nothing here waits on the audio server).
    init(carrier: Carrier, latency: TimeInterval) {
        self.carrier = carrier
        ring = UnitRing(carrier: carrier, seconds: Self.ringSeconds, latency: CMTime(seconds: latency, preferredTimescale: 1_000_000))
        outputClock = AudioOutputClock.make()
        do {
            unit = try Self.makeUnit(carrier: carrier, ring: ring)
        } catch {
            failure = "\(error)"
            EngineLog.emit("[Passthrough] output unit not made: \(error)", category: .engine)
        }
    }

    deinit {
        if let unit { Self.dispose(unit) }
    }

    /// The frame heard now, not the frame the unit has taken: a close waits for it to reach the last
    /// burst's end, so the unit's buffer and the output's latency play out before the unit goes.
    var playedFrame: Int64 { ring.heardFrame(at: CMClockGetTime(CMClockGetHostTimeClock())) }
    func frame(atHostTime hostTime: CMTime) -> Int64? { ring.frame(atHostTime: hostTime) }
    func hostTime(atFrame frame: Int64) -> CMTime? { ring.hostTime(atFrame: frame) }

    func enqueue(_ words: Data, at frame: Int64) -> ReceiverOutputAnswer {
        let (made, failed) = lock.withLock { (unit != nil, failure) }
        if let failed { return .failed(failed) }
        guard made else { return .failed("the output unit has stopped") }
        return ring.write(words, at: frame)
    }

    /// The unit never flushes what it was given by itself.
    func onSystemFlush(_ flushed: @escaping @Sendable (Int64) -> Void) {}

    func start() {
        lock.withLock {
            guard let unit, failure == nil else { return }
            let status = AudioOutputUnitStart(unit)
            if status != noErr { failure = "the output unit would not start (\(status))" }
            EngineLog.emit("[Passthrough] output unit \(status == noErr ? "started" : "would not start (\(status))"): "
                           + "\(carrier.channels) ch at \(Carrier.rate) Hz", category: .engine)
        }
    }

    func stop() {
        let stopped = lock.withLock { () -> AudioUnit? in
            defer { unit = nil }
            return unit
        }
        guard let stopped else { return }
        Self.dispose(stopped)
        EngineLog.emit("[Passthrough] output unit stopped: \(ring.framesMissing) frames played as zeros for want of words",
                       category: .engine)
    }

    // MARK: - The unit

    private struct Refused: Error, CustomStringConvertible {
        let description: String
    }

    private static func dispose(_ unit: AudioUnit) {
        AudioOutputUnitStop(unit)
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
    }

    private static func check(_ status: OSStatus, _ what: String) throws {
        guard status == noErr else { throw Refused(description: "\(what) (\(status))") }
    }

    /// The carrier's words as the unit takes them: no layout, so nothing reorders them.
    static func format(_ carrier: Carrier) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: Double(Carrier.rate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(carrier.bytesPerFrame), mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(carrier.bytesPerFrame), mChannelsPerFrame: UInt32(carrier.channels),
            mBitsPerChannel: UInt32(Carrier.bits), mReserved: 0)
    }

    /// Whether the unit's side facing the hardware plays the carrier's words with nothing converted.
    static func playsUntouched(_ hardware: AudioStreamBasicDescription, _ carrier: Carrier) -> Bool {
        abs(hardware.mSampleRate - Double(Carrier.rate)) < 1 && Int(hardware.mChannelsPerFrame) == carrier.channels
    }

    private static func makeUnit(carrier: Carrier, ring: UnitRing) throws -> AudioUnit {
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output, componentSubType: systemOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &description) else { throw Refused(description: "no output unit") }
        var made: AudioUnit?
        try check(AudioComponentInstanceNew(component, &made), "the output unit could not be made")
        guard let unit = made else { throw Refused(description: "no output unit") }
        do {
            var app = format(carrier)
            try check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &app,
                                           UInt32(MemoryLayout<AudioStreamBasicDescription>.size)),
                      "the output unit refused the carrier's format")
            var callback = AURenderCallbackStruct(
                inputProc: { refCon, _, timeStamp, _, frames, data in UnitOutput.render(refCon, timeStamp, frames, data) },
                inputProcRefCon: Unmanaged.passUnretained(ring).toOpaque())
            try check(AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &callback,
                                           UInt32(MemoryLayout<AURenderCallbackStruct>.size)),
                      "the output unit refused its render callback")
            try check(AudioUnitInitialize(unit), "the output unit would not initialize")
            var hardware = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try check(AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &hardware, &size),
                      "the output unit's hardware format could not be read")
            EngineLog.emit("[Passthrough] output unit: the hardware side reads \(hardware.mChannelsPerFrame) ch at "
                           + "\(Int(hardware.mSampleRate)) Hz, the carrier is \(carrier.channels) ch at \(Carrier.rate) Hz",
                           category: .engine)
            guard playsUntouched(hardware, carrier) else {
                throw Refused(description: "the output unit's hardware side runs at \(hardware.mChannelsPerFrame) channels and "
                              + "\(Int(hardware.mSampleRate)) Hz, not the carrier's \(carrier.channels) at \(Carrier.rate)")
            }
            return unit
        } catch {
            dispose(unit)
            throw error
        }
    }

    /// The unit's render callback: the next frames from the ring, stamped with the callback's host time.
    private static func render(_ refCon: UnsafeMutableRawPointer, _ timeStamp: UnsafePointer<AudioTimeStamp>, _ frames: UInt32,
                               _ data: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
        guard let data else { return noErr }
        let ring = Unmanaged<UnitRing>.fromOpaque(refCon).takeUnretainedValue()
        guard let words = UnsafeMutableAudioBufferListPointer(data)[0].mData else { return noErr }
        let stamp = timeStamp.pointee
        let hostTime = stamp.mFlags.contains(.hostTimeValid) ? CMClockMakeHostTimeFromSystemUnits(stamp.mHostTime) : nil
        ring.render(into: words, frames: Int(frames), at: hostTime)
        return noErr
    }

    #if os(macOS)
    private static let systemOutput = kAudioUnitSubType_DefaultOutput
    #else
    private static let systemOutput = kAudioUnitSubType_RemoteIO
    #endif
}
