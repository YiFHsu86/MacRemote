#if os(macOS)
import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation
import RemoteKit

/// iPhone 麦克风声音的去处。
public protocol MicSink: AnyObject {
    var isAvailable: Bool { get }
    func start() throws
    func stop()
    func play(_ buffer: AVAudioPCMBuffer)
}

/// 测试用：只计数。
public final class MemoryMicSink: MicSink, @unchecked Sendable {
    public private(set) var frames = 0
    public private(set) var running = false
    public init() {}
    public var isAvailable: Bool { true }
    public func start() throws { running = true }
    public func stop() { running = false }
    public func play(_ buffer: AVAudioPCMBuffer) { frames += Int(buffer.frameLength) }
}

public enum AudioDevices {
    public static let micUID = "MacRemoteAudio_UID"

    public static func device(uid: String) -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var cfUID = uid as CFString
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = withUnsafeMutablePointer(to: &cfUID) { ptr in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<CFString>.size), ptr, &size, &id)
        }
        return status == noErr && id != kAudioObjectUnknown ? id : nil
    }

    public static var defaultInput: AudioDeviceID? {
        get {
            var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice, mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)
            var id = AudioDeviceID(0)
            var size = UInt32(MemoryLayout<AudioDeviceID>.size)
            return AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id) == noErr ? id : nil
        }
    }

    @discardableResult
    public static func setDefaultInput(_ id: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value = id
        return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &value) == noErr
    }
}

/// 把声音播进“MacRemote 麦克风”虚拟设备的输出端；可选地在使用期间把它设为默认输入，结束后恢复原来的输入设备。
/// 用 AudioQueue 按设备 UID 绑定输出（AVAudioEngine 绑定非默认输出设备时偶尔会退回默认设备，实测不可靠）。
public final class VirtualMicSink: MicSink, @unchecked Sendable {
    static let sampleRate = 48000.0
    static let bufferFrames = 480          // 10 ms 一块，3 块轮转
    static let maxQueuedFrames = 7200      // 抖动缓冲上限 150 ms，超出丢最旧的
    private var queue: AudioQueueRef?
    private var previousInput: AudioDeviceID?
    private let lock = NSLock()
    private var fifo: [Float] = []
    private var primed = false
    private var converter: AVAudioConverter?
    public var switchDefaultInput = true

    public init() {}

    public var isAvailable: Bool { AudioDevices.device(uid: AudioDevices.micUID) != nil }

    public func start() throws {
        guard let device = AudioDevices.device(uid: AudioDevices.micUID) else {
            throw NSError(domain: "MacRemote", code: 20, userInfo: [NSLocalizedDescriptionKey: "Mac 上没有安装 MacRemote 麦克风驱动"])
        }
        stop()
        var format = AudioStreamBasicDescription(mSampleRate: Self.sampleRate, mFormatID: kAudioFormatLinearPCM,
                                                 mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 4,
                                                 mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
        var q: AudioQueueRef?
        var status = AudioQueueNewOutput(&format, { userData, q, buffer in
            Unmanaged<VirtualMicSink>.fromOpaque(userData!).takeUnretainedValue().fill(buffer)
            AudioQueueEnqueueBuffer(q, buffer, 0, nil)
        }, Unmanaged.passUnretained(self).toOpaque(), nil, nil, 0, &q)
        guard status == noErr, let q else { throw Self.error("无法创建音频输出（\(status)）") }
        var uid = AudioDevices.micUID as CFString
        status = withUnsafePointer(to: &uid) { AudioQueueSetProperty(q, kAudioQueueProperty_CurrentDevice, $0, UInt32(MemoryLayout<CFString>.size)) }
        guard status == noErr else {
            AudioQueueDispose(q, true)
            throw Self.error("无法打开 MacRemote 麦克风设备（\(status)）")
        }
        lock.withLock { fifo.removeAll(); primed = false }
        let bytes = UInt32(Self.bufferFrames * 4)
        for _ in 0 ..< 3 {
            var b: AudioQueueBufferRef?
            AudioQueueAllocateBuffer(q, bytes, &b)
            guard let b else { continue }
            b.pointee.mAudioDataByteSize = bytes
            memset(b.pointee.mAudioData, 0, Int(bytes))
            AudioQueueEnqueueBuffer(q, b, 0, nil)
        }
        if switchDefaultInput, let current = AudioDevices.defaultInput, current != device {
            previousInput = current
            AudioDevices.setDefaultInput(device)
        }
        status = AudioQueueStart(q, nil)
        guard status == noErr else {
            AudioQueueDispose(q, true)
            restoreDefaultInput()
            throw Self.error("无法启动音频输出（\(status)）")
        }
        lock.withLock { queue = q }
    }

    public func stop() {
        let q = lock.withLock { () -> AudioQueueRef? in
            defer { queue = nil; fifo.removeAll() }
            return queue
        }
        if let q {
            AudioQueueStop(q, true)
            AudioQueueDispose(q, true)
        }
        restoreDefaultInput()
    }

    private func restoreDefaultInput() {
        guard let previous = previousInput else { return }
        // 只在默认输入仍是我们的设备时恢复，用户中途手动换过就不动。
        if AudioDevices.defaultInput == AudioDevices.device(uid: AudioDevices.micUID) { AudioDevices.setDefaultInput(previous) }
        previousInput = nil
    }

    public func play(_ buffer: AVAudioPCMBuffer) {
        guard let mono = monoFloat(buffer) else { return }
        lock.withLock {
            fifo.append(contentsOf: mono)
            if fifo.count > Self.maxQueuedFrames { fifo.removeFirst(fifo.count - Self.maxQueuedFrames) }
        }
    }

    /// 音频线程回调：先攒够 30 ms 再开始放，之后有多少放多少，不够补静音。
    private func fill(_ buffer: AudioQueueBufferRef) {
        let frames = Int(buffer.pointee.mAudioDataBytesCapacity) / 4
        let out = buffer.pointee.mAudioData.assumingMemoryBound(to: Float.self)
        lock.withLock {
            if !primed, fifo.count >= Self.bufferFrames * 3 { primed = true }
            let n = primed ? min(frames, fifo.count) : 0
            for i in 0 ..< n { out[i] = fifo[i] }
            for i in n ..< frames { out[i] = 0 }
            if n > 0 { fifo.removeFirst(n) }
            if primed, fifo.isEmpty { primed = false }
        }
        buffer.pointee.mAudioDataByteSize = UInt32(frames * 4)
    }

    private func monoFloat(_ buffer: AVAudioPCMBuffer) -> [Float]? {
        let target = AudioFormats.pcm(sampleRate: Self.sampleRate, channels: 1)
        var input = buffer
        if buffer.format != target {
            if converter?.inputFormat != buffer.format { converter = AVAudioConverter(from: buffer.format, to: target) }
            guard let c = converter, let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(
                Double(buffer.frameLength) * Self.sampleRate / buffer.format.sampleRate) + 32) else { return nil }
            var fed = false
            c.convert(to: out, error: nil) { _, status in
                if fed { status.pointee = .noDataNow; return nil }
                fed = true
                status.pointee = .haveData
                return buffer
            }
            input = out
        }
        guard let data = input.floatChannelData else { return nil }
        return Array(UnsafeBufferPointer(start: data[0], count: Int(input.frameLength)))
    }

    private static func error(_ message: String) -> NSError {
        NSError(domain: "MacRemote", code: 22, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

/// 解码 iPhone 发来的麦克风包并送进 MicSink。
final class MicBridge: @unchecked Sendable {
    private let sink: MicSink
    private let queue = DispatchQueue(label: "host.mic", qos: .userInteractive)
    private var decoder: AudioDecoder?
    private(set) var active = false

    init(sink: MicSink) { self.sink = sink }

    var isAvailable: Bool { sink.isAvailable }

    func setActive(_ on: Bool) -> (Bool, String) {
        queue.sync {
            if on == active { return (active, on ? "麦克风已在使用" : "麦克风已停止") }
            if on {
                do {
                    try sink.start()
                    active = true
                    return (true, "iPhone 正在作为 Mac 的麦克风（MacRemote 麦克风）")
                } catch {
                    return (false, error.localizedDescription)
                }
            }
            sink.stop()
            active = false
            decoder = nil
            return (false, "已停止使用 iPhone 麦克风")
        }
    }

    func receive(_ data: Data) {
        queue.async { [self] in
            guard active, let packet = try? AudioPacket.decode(data) else { return }
            if decoder.map({ !$0.matches(packet) }) ?? true {
                decoder = try? AudioDecoder(codec: packet.codec, sampleRate: Double(packet.sampleRate), channels: AVAudioChannelCount(packet.channels))
            }
            if let pcm = decoder?.decode(packet) { sink.play(pcm) }
        }
    }
}

/// 安装 / 卸载驱动：系统会弹出管理员密码框；完成后重启 coreaudiod（所有声音会中断 1～2 秒）。
public enum MicDriverInstaller {
    public static let installedPath = "/Library/Audio/Plug-Ins/HAL/MacRemoteAudio.driver"
    public static var isInstalled: Bool { FileManager.default.fileExists(atPath: installedPath) }

    public static var bundledDriver: URL? {
        Bundle.main.resourceURL.map { $0.appendingPathComponent("MacRemoteAudio.driver") }.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
    }

    public static func install() throws {
        guard let src = bundledDriver else { throw NSError(domain: "MacRemote", code: 30, userInfo: [NSLocalizedDescriptionKey: "安装包里缺少驱动"]) }
        try runPrivileged("""
        mkdir -p /Library/Audio/Plug-Ins/HAL && rm -rf \(quote(installedPath)) && cp -R \(quote(src.path)) \(quote(installedPath)) \
        && chown -R root:wheel \(quote(installedPath)) && killall -9 coreaudiod
        """)
    }

    public static func uninstall() throws {
        try runPrivileged("rm -rf \(quote(installedPath)) && killall -9 coreaudiod")
    }

    private static func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    private static func runPrivileged(_ command: String) throws {
        let escaped = command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        var error: NSDictionary?
        NSAppleScript(source: "do shell script \"\(escaped)\" with administrator privileges")?.executeAndReturnError(&error)
        if let error, (error[NSAppleScript.errorNumber] as? Int) != -128 {
            throw NSError(domain: "MacRemote", code: 31, userInfo: [NSLocalizedDescriptionKey: error[NSAppleScript.errorMessage] as? String ?? "安装失败"])
        }
        if error != nil { throw NSError(domain: "MacRemote", code: 32, userInfo: [NSLocalizedDescriptionKey: "已取消"]) }
    }
}
#endif
