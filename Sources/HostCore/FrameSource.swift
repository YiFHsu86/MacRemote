#if os(macOS)
import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

public protocol FrameSource: AnyObject {
    /// 在任意线程回调；调用方自行切队列。
    var onFrame: ((CVPixelBuffer) -> Void)? { get set }
    var onStop: ((String) -> Void)? { get set }
    /// 系统声音（PCM），只在 start(audio: true) 时回调。
    var onAudio: ((AVAudioPCMBuffer) -> Void)? { get set }
    func start(displayID: CGDirectDisplayID, width: Int, height: Int, fps: Int, showsCursor: Bool, audio: Bool) async throws
    func stop()
}

/// ScreenCaptureKit 采集：只回调内容有变化的完整帧，静止画面不产生新帧。
public final class ScreenSource: NSObject, FrameSource, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    public var onFrame: ((CVPixelBuffer) -> Void)?
    public var onStop: ((String) -> Void)?
    public var onAudio: ((AVAudioPCMBuffer) -> Void)?
    private var stream: SCStream?
    private let queue = DispatchQueue(label: "host.capture", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "host.capture.audio", qos: .userInteractive)

    public override init() {}

    public func start(displayID: CGDirectDisplayID, width: Int, height: Int, fps: Int, showsCursor: Bool, audio: Bool) async throws {
        // 刚创建的虚拟显示器要过一会儿才出现在可采集列表里。
        var content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        for _ in 0 ..< 15 where !content.displays.contains(where: { $0.displayID == displayID }) {
            try await Task.sleep(for: .milliseconds(200))
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        }
        guard let display = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
            throw NSError(domain: "MacRemote", code: 1, userInfo: [NSLocalizedDescriptionKey: "找不到可采集的显示器"])
        }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.colorSpaceName = CGColorSpace.sRGB
        config.showsCursor = showsCursor
        config.queueDepth = 5
        config.scalesToFit = true
        if audio {
            config.capturesAudio = true
            config.sampleRate = 48000
            config.channelCount = 2
            config.excludesCurrentProcessAudio = true
        }
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        if audio { try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue) }
        try await stream.startCapture()
        self.stream = stream
    }

    public func stop() {
        let s = stream
        stream = nil
        s?.stopCapture { _ in }
    }

    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        if type == .audio {
            if let pcm = Self.pcmBuffer(sampleBuffer) { onAudio?(pcm) }
            return
        }
        guard type == .screen, sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let pixelBuffer = sampleBuffer.imageBuffer else { return }
        onFrame?(pixelBuffer)
    }

    static func pcmBuffer(_ sb: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard sb.isValid, let desc = sb.formatDescription, var asbd = desc.audioStreamBasicDescription,
              let format = AVAudioFormat(streamDescription: &asbd) else { return nil }
        let frames = AVAudioFrameCount(CMSampleBufferGetNumSamples(sb))
        guard frames > 0, let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        pcm.frameLength = frames
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sb, at: 0, frameCount: Int32(frames), into: pcm.mutableAudioBufferList) == noErr else { return nil }
        return pcm
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        onStop?(error.localizedDescription)
    }
}

/// 合成画面：移动色条 + 帧计数方块。不需要屏幕录制权限，用于测试链路。
public final class SyntheticSource: FrameSource, @unchecked Sendable {
    public var onFrame: ((CVPixelBuffer) -> Void)?
    public var onStop: ((String) -> Void)?
    public var onAudio: ((AVAudioPCMBuffer) -> Void)?
    private var timer: DispatchSourceTimer?
    private var audioTimer: DispatchSourceTimer?
    private var audioFrame = 0
    private var pool: CVPixelBufferPool?
    private var tick = 0
    private var width = 0, height = 0
    /// 由输入注入器更新，画在画面上，便于确认输入到达。
    public var marker: (x: Double, y: Double) = (0.5, 0.5)

    public init() {}

    public func start(displayID: CGDirectDisplayID, width: Int, height: Int, fps: Int, showsCursor: Bool, audio: Bool) async throws {
        if audio {
            // 440 Hz 正弦波，每 20 ms 一块。
            let a = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "host.synthetic.audio", qos: .userInteractive))
            a.schedule(deadline: .now(), repeating: 0.02)
            a.setEventHandler { [weak self] in
                guard let self else { return }
                let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
                guard let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 960) else { return }
                b.frameLength = 960
                for c in 0 ..< 2 {
                    for i in 0 ..< 960 { b.floatChannelData![c][i] = Float(0.2 * sin(2 * .pi * 440 * Double(audioFrame + i) / 48000)) }
                }
                audioFrame += 960
                onAudio?(b)
            }
            a.resume()
            audioTimer = a
        }
        self.width = width
        self.height = height
        let attrs: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey: width,
                                      kCVPixelBufferHeightKey: height, kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "host.synthetic", qos: .userInteractive))
        t.schedule(deadline: .now(), repeating: 1.0 / Double(fps))
        t.setEventHandler { [weak self] in self?.render() }
        t.resume()
        timer = t
    }

    public func stop() {
        timer?.cancel()
        timer = nil
        audioTimer?.cancel()
        audioTimer = nil
    }

    private func render() {
        guard let pool else { return }
        var pb: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
        guard let buffer = pb else { return }
        tick += 1
        CVPixelBufferLockBaseAddress(buffer, [])
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt32.self)
        let stride = CVPixelBufferGetBytesPerRow(buffer) / 4
        let colors: [UInt32] = [0xFF2E_3A59, 0xFF3D_5A80, 0xFF98_C1D9, 0xFFE0_FBFC, 0xFFEE_6C4D, 0xFF29_3241]
        var row = [UInt32](repeating: 0, count: width)
        for x in 0 ..< width { row[x] = colors[((x + tick * 6) / max(width / 12, 1)) % colors.count] }
        row.withUnsafeBufferPointer { src in
            for y in 0 ..< height { (base + y * stride).update(from: src.baseAddress!, count: width) }
        }
        let size = max(height / 12, 8)
        let mx = Int(marker.x * Double(width - size)), my = Int(marker.y * Double(height - size))
        for y in my ..< min(my + size, height) {
            for x in mx ..< min(mx + size, width) { base[y * stride + x] = 0xFFFF_FFFF }
        }
        let bx = (tick * 4) % max(width - size, 1)
        for y in 0 ..< min(size / 2, height) {
            for x in bx ..< min(bx + size / 2, width) { base[y * stride + x] = 0xFFFF_D166 }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        onFrame?(buffer)
    }
}
#endif
