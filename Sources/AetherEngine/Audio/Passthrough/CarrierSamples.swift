import Foundation
import CoreMedia
import AudioToolbox

/// The carrier's words as sample buffers for `AVSampleBufferAudioRenderer`: two-channel 16-bit PCM at
/// 192 kHz, each buffer stamped in carrier frames.
enum CarrierSamples {
    static let formatDescription: CMAudioFormatDescription? = {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: Double(IEC61937Packer.carrierRate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(IEC61937Packer.bytesPerFrame), mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(IEC61937Packer.bytesPerFrame), mChannelsPerFrame: 2,
            mBitsPerChannel: 16, mReserved: 0)
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo
        var description: CMAudioFormatDescription?
        let status = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: MemoryLayout<AudioChannelLayout>.size,
            layout: &layout, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &description)
        return status == noErr ? description : nil
    }()

    /// `words` as one buffer starting at carrier frame `start`.
    static func buffer(_ words: Data, at start: Int64) -> CMSampleBuffer? {
        guard let formatDescription, !words.isEmpty else { return nil }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: words.count, blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil, offsetToData: 0, dataLength: words.count, flags: 0, blockBufferOut: &block) == noErr,
              let block else { return nil }
        let copied = words.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: words.count)
        }
        guard copied == noErr else { return nil }
        var sample: CMSampleBuffer?
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: formatDescription,
            sampleCount: words.count / IEC61937Packer.bytesPerFrame,
            presentationTimeStamp: CMTime(value: start, timescale: CMTimeScale(IEC61937Packer.carrierRate)),
            packetDescriptions: nil, sampleBufferOut: &sample) == noErr else { return nil }
        return sample
    }
}
