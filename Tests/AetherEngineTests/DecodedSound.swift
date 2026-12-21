import XCTest
import AetherLibavcodec
import AetherLibavutil
@testable import AetherEngine

/// What FFmpeg's own decoder makes of a run of packets: channels, samples and the loudest sample.
struct DecodedSound {
    var channels = 0
    var samples = 0
    var loudest: Float = 0

    init(_ format: PassthroughFormat, _ packets: [Data]) throws {
        let id: AVCodecID = switch format {
        case .dolbyDigital: AV_CODEC_ID_AC3
        case .dolbyDigitalPlus: AV_CODEC_ID_EAC3
        case .dts, .dtsHD: AV_CODEC_ID_DTS
        case .trueHD: AV_CODEC_ID_TRUEHD
        }
        let codec = try XCTUnwrap(avcodec_find_decoder(id))
        var context = avcodec_alloc_context3(codec)
        defer { avcodec_free_context(&context) }
        XCTAssertEqual(avcodec_open2(context, codec, nil), 0)
        var packet = av_packet_alloc()
        defer { av_packet_free(&packet) }
        var frame = av_frame_alloc()
        defer { av_frame_free(&frame) }
        for data in packets {
            XCTAssertEqual(av_new_packet(packet, Int32(data.count)), 0)
            data.withUnsafeBytes { packet!.pointee.data.update(from: $0.bindMemory(to: UInt8.self).baseAddress!, count: data.count) }
            XCTAssertEqual(avcodec_send_packet(context, packet), 0, "a packet the decoder refused")
            av_packet_unref(packet)
            while avcodec_receive_frame(context, frame) == 0 {
                take(frame!.pointee)
                av_frame_unref(frame)
            }
        }
    }

    private mutating func take(_ frame: AVFrame) {
        channels = Int(frame.ch_layout.nb_channels)
        let count = Int(frame.nb_samples)
        samples += count
        let format = AVSampleFormat(rawValue: frame.format)
        let planar = av_sample_fmt_is_planar(format) == 1
        let planes = planar ? channels : 1
        let perPlane = planar ? count : count * channels
        for plane in 0..<planes {
            let base = UnsafeRawPointer(frame.extended_data[plane]!)
            for i in 0..<perPlane {
                let value: Float = switch format {
                case AV_SAMPLE_FMT_FLTP, AV_SAMPLE_FMT_FLT: abs(base.load(fromByteOffset: i * 4, as: Float.self))
                case AV_SAMPLE_FMT_S32P, AV_SAMPLE_FMT_S32: abs(Float(base.load(fromByteOffset: i * 4, as: Int32.self)) / Float(Int32.max))
                case AV_SAMPLE_FMT_S16P, AV_SAMPLE_FMT_S16: abs(Float(base.load(fromByteOffset: i * 2, as: Int16.self)) / Float(Int16.max))
                default: .infinity
                }
                loudest = max(loudest, value)
            }
        }
    }
}
