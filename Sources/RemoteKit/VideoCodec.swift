import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

public struct EncodedFrame {
    public var isKeyframe: Bool
    public var codec: VideoCodecKind
    public var parameterSets: [Data]
    public var data: Data
    public var width: Int
    public var height: Int
    /// 送入编码器时的 monotonicNanos()。
    public var captureTime: UInt64
    public var encodeNanos: UInt64
}

public enum VideoCodecError: Error {
    case sessionCreate(OSStatus)
    case formatDescription(OSStatus)
    case sampleBuffer(OSStatus)
    case missingFormat
}

/// 低延迟硬件编码：HEVC 优先，失败回退 H.264；无 B 帧，关键帧按需。
public final class VideoEncoder: @unchecked Sendable {
    public let width: Int
    public let height: Int
    public private(set) var codec: VideoCodecKind = .hevc
    public private(set) var bitrateKbps: Int
    private var session: VTCompressionSession?
    private let lock = NSLock()
    public var onFrame: ((EncodedFrame) -> Void)?
    /// 编码器丢弃或出错时回调，调用方据此回收在途计数。
    public var onDrop: (() -> Void)?

    public init(width: Int, height: Int, fps: Int, bitrateKbps: Int, preferHEVC: Bool = true) throws {
        self.width = width
        self.height = height
        self.bitrateKbps = bitrateKbps
        let candidates: [(CMVideoCodecType, VideoCodecKind, Bool)] = (preferHEVC ? [
            (kCMVideoCodecType_HEVC, .hevc, true), (kCMVideoCodecType_HEVC, .hevc, false),
        ] : []) + [(kCMVideoCodecType_H264, .h264, true), (kCMVideoCodecType_H264, .h264, false)]
        var lastStatus: OSStatus = 0
        for (type, kind, lowLatency) in candidates {
            var spec: [CFString: Any] = [:]
            #if os(macOS)
            spec[kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder] = true
            #endif
            if lowLatency { spec[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true }
            var s: VTCompressionSession?
            lastStatus = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height), codecType: type,
                                                    encoderSpecification: spec as CFDictionary, imageBufferAttributes: nil,
                                                    compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &s)
            if lastStatus == noErr, let s {
                session = s
                codec = kind
                break
            }
        }
        guard let session else { throw VideoCodecError.sessionCreate(lastStatus) }
        let props: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_ExpectedFrameRate: fps,
            kVTCompressionPropertyKey_MaxKeyFrameInterval: fps * 20,
            kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: 20,
            kVTCompressionPropertyKey_ProfileLevel: codec == .hevc ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_High_AutoLevel,
            kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality: true,
        ]
        for (k, v) in props { VTSessionSetProperty(session, key: k, value: v as CFTypeRef) }
        applyBitrate()
        VTCompressionSessionPrepareToEncodeFrames(session)
    }

    deinit { invalidate() }

    public func invalidate() {
        lock.lock(); defer { lock.unlock() }
        if let session {
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(session)
        }
        session = nil
    }

    public func setBitrate(kbps: Int) {
        lock.lock(); defer { lock.unlock() }
        guard kbps != bitrateKbps else { return }
        bitrateKbps = kbps
        applyBitrate()
    }

    private func applyBitrate() {
        guard let session else { return }
        let bps = bitrateKbps * 1000
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: bps as CFNumber)
        // 1 秒内最多 1.5 倍均值，避免关键帧把链路瞬间塞满。
        let limits = [Double(bps) * 1.5 / 8, 1.0] as CFArray
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: limits)
    }

    public func encode(_ pixelBuffer: CVPixelBuffer, forceKeyframe: Bool) {
        lock.lock(); defer { lock.unlock() }
        guard let session else { return }
        let captured = monotonicNanos()
        let pts = CMTime(value: CMTimeValue(captured), timescale: 1_000_000_000)
        let options: CFDictionary? = forceKeyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let codec = codec, width = width, height = height
        VTCompressionSessionEncodeFrame(session, imageBuffer: pixelBuffer, presentationTimeStamp: pts, duration: .invalid,
                                        frameProperties: options, infoFlagsOut: nil) { [weak self] status, _, sample in
            guard let self else { return }
            guard status == noErr, let sample, let frame = Self.extract(sample, codec: codec, width: width, height: height,
                                                                        captured: captured) else { self.onDrop?(); return }
            self.onFrame?(frame)
        }
    }

    static func extract(_ sample: CMSampleBuffer, codec: VideoCodecKind, width: Int, height: Int, captured: UInt64) -> EncodedFrame? {
        guard let block = CMSampleBufferGetDataBuffer(sample) else { return nil }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let notSync = attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false
        var sets: [Data] = []
        if !notSync, let format = CMSampleBufferGetFormatDescription(sample) {
            sets = parameterSets(format, codec: codec)
        }
        var length = 0
        var pointer: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &pointer) == noErr else { return nil }
        let data: Data
        if let pointer, CMBlockBufferIsRangeContiguous(block, atOffset: 0, length: length) {
            data = Data(bytes: pointer, count: length)
        } else {
            var d = Data(count: length)
            d.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!) }
            data = d
        }
        return EncodedFrame(isKeyframe: !notSync, codec: codec, parameterSets: sets, data: data, width: width, height: height,
                            captureTime: captured, encodeNanos: monotonicNanos() - captured)
    }

    static func parameterSets(_ format: CMFormatDescription, codec: VideoCodecKind) -> [Data] {
        var count = 0
        var result: [Data] = []
        let get: (Int, UnsafeMutablePointer<UnsafePointer<UInt8>?>, UnsafeMutablePointer<Int>, UnsafeMutablePointer<Int>?) -> OSStatus = { i, ptr, size, cnt in
            codec == .hevc
                ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: i, parameterSetPointerOut: ptr,
                                                                     parameterSetSizeOut: size, parameterSetCountOut: cnt, nalUnitHeaderLengthOut: nil)
                : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: i, parameterSetPointerOut: ptr,
                                                                     parameterSetSizeOut: size, parameterSetCountOut: cnt, nalUnitHeaderLengthOut: nil)
        }
        var p: UnsafePointer<UInt8>?
        var size = 0
        guard get(0, &p, &size, &count) == noErr else { return [] }
        for i in 0 ..< count {
            if get(i, &p, &size, nil) == noErr, let p { result.append(Data(bytes: p, count: size)) }
        }
        return result
    }
}

/// 把 VideoPacket 组装成可直接送显示层 / 解码器的 CMSampleBuffer；关键帧时更新格式描述。
public final class SampleBufferBuilder {
    public private(set) var format: CMVideoFormatDescription?
    public init() {}

    public func reset() { format = nil }

    public func makeSampleBuffer(_ packet: VideoPacket) throws -> CMSampleBuffer {
        if packet.isKeyframe, !packet.parameterSets.isEmpty {
            format = try Self.makeFormat(packet.parameterSets, codec: packet.codec)
        }
        guard let format else { throw VideoCodecError.missingFormat }
        var block: CMBlockBuffer?
        let length = packet.data.count
        var status = CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: length,
                                                        blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                                        dataLength: length, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        guard status == noErr, let block else { throw VideoCodecError.sampleBuffer(status) }
        status = packet.data.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: length) }
        guard status == noErr else { throw VideoCodecError.sampleBuffer(status) }
        var sample: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(value: CMTimeValue(packet.seq), timescale: 60),
                                        decodeTimeStamp: .invalid)
        var size = length
        status = CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: 1,
                                           sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
                                           sampleSizeArray: &size, sampleBufferOut: &sample)
        guard status == noErr, let sample else { throw VideoCodecError.sampleBuffer(status) }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            if !packet.isKeyframe {
                CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                                     Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }
        }
        return sample
    }

    static func makeFormat(_ sets: [Data], codec: VideoCodecKind) throws -> CMVideoFormatDescription {
        var format: CMVideoFormatDescription?
        let nsSets = sets.map { NSData(data: $0) }
        let pointers = nsSets.map { $0.bytes.assumingMemoryBound(to: UInt8.self) }
        let sizes = nsSets.map { $0.length }
        let status = pointers.withUnsafeBufferPointer { p in
            sizes.withUnsafeBufferPointer { s in
                codec == .hevc
                    ? CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: kCFAllocatorDefault, parameterSetCount: sets.count,
                                                                          parameterSetPointers: p.baseAddress!, parameterSetSizes: s.baseAddress!,
                                                                          nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &format)
                    : CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault, parameterSetCount: sets.count,
                                                                          parameterSetPointers: p.baseAddress!, parameterSetSizes: s.baseAddress!,
                                                                          nalUnitHeaderLength: 4, formatDescriptionOut: &format)
            }
        }
        withExtendedLifetime(nsSets) {}
        guard status == noErr, let format else { throw VideoCodecError.formatDescription(status) }
        return format
    }
}

public extension EncodedFrame {
    func packet(seq: UInt32) -> VideoPacket {
        VideoPacket(seq: seq, captureTime: captureTime, isKeyframe: isKeyframe, codec: codec, width: UInt16(width), height: UInt16(height),
                    parameterSets: parameterSets, data: data)
    }
}
