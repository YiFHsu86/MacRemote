import AVFoundation
import Foundation

public enum AudioCodecKind: UInt8, Sendable {
    case opus = 1
    case aac = 2
}

/// 一个压缩音频包（Opus 为 20 ms 一包）。
public struct AudioPacket: Equatable {
    public var seq: UInt32
    public var captureTime: UInt64
    public var codec: AudioCodecKind
    public var sampleRate: UInt32
    public var channels: UInt8
    public var framesPerPacket: UInt16
    public var data: Data

    public init(seq: UInt32, captureTime: UInt64, codec: AudioCodecKind, sampleRate: UInt32, channels: UInt8, framesPerPacket: UInt16, data: Data) {
        self.seq = seq; self.captureTime = captureTime; self.codec = codec; self.sampleRate = sampleRate
        self.channels = channels; self.framesPerPacket = framesPerPacket; self.data = data
    }

    public func encode() -> Data {
        var w = BinaryWriter(capacity: 24 + data.count)
        w.u32(seq)
        w.u64(captureTime)
        w.u8(codec.rawValue)
        w.u32(sampleRate)
        w.u8(channels)
        w.u16(framesPerPacket)
        w.bytes(data)
        return w.data
    }

    public static func decode(_ d: Data) throws -> AudioPacket {
        var r = BinaryReader(d)
        let seq = try r.u32(), t = try r.u64()
        guard let codec = AudioCodecKind(rawValue: try r.u8()) else { throw BinaryError.invalid("未知音频编码") }
        return AudioPacket(seq: seq, captureTime: t, codec: codec, sampleRate: try r.u32(), channels: try r.u8(), framesPerPacket: try r.u16(), data: r.rest())
    }
}

public enum AudioFormats {
    public static func pcm(sampleRate: Double = 48000, channels: AVAudioChannelCount) -> AVAudioFormat {
        AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: channels)!
    }

    public static func compressed(_ codec: AudioCodecKind, sampleRate: Double, channels: UInt32) -> AVAudioFormat? {
        var asbd = AudioStreamBasicDescription(mSampleRate: sampleRate, mFormatID: codec == .opus ? kAudioFormatOpus : kAudioFormatMPEG4AAC,
                                               mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: codec == .opus ? 960 : 1024,
                                               mBytesPerFrame: 0, mChannelsPerFrame: channels, mBitsPerChannel: 0, mReserved: 0)
        return AVAudioFormat(streamDescription: &asbd)
    }
}

/// PCM → Opus（失败回退 AAC）。append 任意长度的 PCM，按包回调。线程不安全，调用方串行使用。
public final class AudioEncoder {
    public let codec: AudioCodecKind
    public let inputFormat: AVAudioFormat
    private let outputFormat: AVAudioFormat
    private let converter: AVAudioConverter
    private var pending: [AVAudioPCMBuffer] = []
    private var seq: UInt32 = 0
    public var onPacket: ((AudioPacket) -> Void)?

    public init(channels: AVAudioChannelCount, sampleRate: Double = 48000, bitrate: Int = 96000) throws {
        inputFormat = AudioFormats.pcm(sampleRate: sampleRate, channels: channels)
        for codec in [AudioCodecKind.opus, .aac] {
            if let out = AudioFormats.compressed(codec, sampleRate: sampleRate, channels: channels), let c = AVAudioConverter(from: inputFormat, to: out) {
                c.bitRate = bitrate
                self.codec = codec
                outputFormat = out
                converter = c
                return
            }
        }
        throw NSError(domain: "MacRemote", code: 10, userInfo: [NSLocalizedDescriptionKey: "没有可用的音频编码器"])
    }

    /// 输入格式不同时自动转换（例如采集到的是交错格式或不同声道数）。
    private var resampler: (AVAudioFormat, AVAudioConverter)?

    public func append(_ buffer: AVAudioPCMBuffer) {
        var input = buffer
        if buffer.format != inputFormat {
            if resampler?.0 != buffer.format { resampler = AVAudioConverter(from: buffer.format, to: inputFormat).map { (buffer.format, $0) } }
            guard let r = resampler?.1,
                  let out = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(Double(buffer.frameLength) * inputFormat.sampleRate / buffer.format.sampleRate) + 32) else { return }
            var done = false
            r.convert(to: out, error: nil) { _, status in
                if done { status.pointee = .noDataNow; return nil }
                done = true
                status.pointee = .haveData
                return buffer
            }
            input = out
        }
        pending.append(input)
        drain()
    }

    private func drain() {
        let time = monotonicNanos()
        while true {
            let out = AVAudioCompressedBuffer(format: outputFormat, packetCapacity: 1, maximumPacketSize: max(converter.maximumOutputPacketSize, 1536))
            var error: NSError?
            let status = converter.convert(to: out, error: &error) { [weak self] _, inStatus in
                guard let self, !pending.isEmpty else { inStatus.pointee = .noDataNow; return nil }
                inStatus.pointee = .haveData
                return pending.removeFirst()
            }
            guard status == .haveData, out.packetCount > 0, out.byteLength > 0 else { return }
            seq &+= 1
            let data = Data(bytes: out.data, count: Int(out.byteLength))
            onPacket?(AudioPacket(seq: seq, captureTime: time, codec: codec, sampleRate: UInt32(inputFormat.sampleRate),
                                  channels: UInt8(inputFormat.channelCount), framesPerPacket: UInt16(outputFormat.streamDescription.pointee.mFramesPerPacket),
                                  data: data))
        }
    }
}

/// 压缩包 → PCM（标准 Float32 非交错）。
public final class AudioDecoder {
    public let outputFormat: AVAudioFormat
    private let inputFormat: AVAudioFormat
    private let converter: AVAudioConverter
    public let codec: AudioCodecKind

    public init(codec: AudioCodecKind, sampleRate: Double, channels: AVAudioChannelCount) throws {
        guard let input = AudioFormats.compressed(codec, sampleRate: sampleRate, channels: channels) else {
            throw NSError(domain: "MacRemote", code: 11, userInfo: [NSLocalizedDescriptionKey: "不支持的音频格式"])
        }
        let output = AudioFormats.pcm(sampleRate: sampleRate, channels: channels)
        guard let c = AVAudioConverter(from: input, to: output) else {
            throw NSError(domain: "MacRemote", code: 12, userInfo: [NSLocalizedDescriptionKey: "没有可用的音频解码器"])
        }
        self.codec = codec
        inputFormat = input
        outputFormat = output
        converter = c
    }

    public func matches(_ p: AudioPacket) -> Bool {
        p.codec == codec && Double(p.sampleRate) == outputFormat.sampleRate && AVAudioChannelCount(p.channels) == outputFormat.channelCount
    }

    public func decode(_ packet: AudioPacket) -> AVAudioPCMBuffer? {
        let compressed = AVAudioCompressedBuffer(format: inputFormat, packetCapacity: 1, maximumPacketSize: packet.data.count)
        packet.data.withUnsafeBytes { compressed.data.copyMemory(from: $0.baseAddress!, byteCount: packet.data.count) }
        compressed.byteLength = UInt32(packet.data.count)
        compressed.packetCount = 1
        compressed.packetDescriptions?.pointee = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0,
                                                                               mDataByteSize: UInt32(packet.data.count))
        guard let out = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: AVAudioFrameCount(max(packet.framesPerPacket, 1024)) * 2) else { return nil }
        var fed = false
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, inStatus in
            if fed { inStatus.pointee = .noDataNow; return nil }
            fed = true
            inStatus.pointee = .haveData
            return compressed
        }
        guard status != .error, out.frameLength > 0 else { return nil }
        return out
    }
}
