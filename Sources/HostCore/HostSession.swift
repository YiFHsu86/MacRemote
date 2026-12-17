#if os(macOS)
import CoreGraphics
import CoreVideo
import Foundation
import RemoteKit

/// 一个已认证设备的会话：采集 → 编码 → 发送，接收输入。状态都在 connection.queue 上。
final class HostSession: @unchecked Sendable {
    static let maxInflight = 3
    static let minKbps = 1500, maxKbps = 30000

    let connection: RemoteConnection
    let deviceID: UUID
    let deviceName: String
    let address: String
    private let synthetic: Bool
    private let queue: DispatchQueue
    private let injector: InputInjector
    private let hostInfo: () -> HostInfo
    private let inputAllowed: () -> Bool
    private let clipboardEnabled: () -> Bool
    private let clipboard: Clipboard
    private let virtualDisplays: VirtualDisplayManager?
    private let power: PowerAssertions
    private var lastClipboardChange = 0
    private var lastLocked = false
    private var usingVirtual = false
    private let files: FileReceiver
    private let mic: MicBridge
    var onMicChanged: ((Bool) -> Void)?
    private let cursorShape = CursorShapeWatcher()
    private var cursorTimer: DispatchSourceTimer?
    private var lastCursor: CursorPosition?
    private let audioQueue = DispatchQueue(label: "host.audio.encode", qos: .userInteractive)
    private var audioEncoder: AudioEncoder?
    var onStatsChanged: ((HostStats) -> Void)?
    var onDisplayChanged: ((CGDirectDisplayID) -> Void)?

    private var source: FrameSource?
    private var encoder: VideoEncoder?
    private var request: StreamRequest?
    private(set) var displayID: CGDirectDisplayID
    private var generation = 0

    private var seq: UInt32 = 0
    private var outstanding = 0
    private var inflight: [UInt32: UInt64] = [:]
    private var latestFrame: CVPixelBuffer?
    private var pendingDirty = false
    private var needKeyframe = true
    private var targetKbps = 10000

    private var statFrames = 0, statBytes = 0, statDropped = 0, statCaptured = 0
    private var latencySamples: [Double] = []
    private var encodeSamples: [Double] = []
    private var statsTimer: DispatchSourceTimer?
    private var warnedNoAccessibility = false
    private(set) var lastStats: HostStats?

    init(connection: RemoteConnection, deviceID: UUID, deviceName: String, address: String, displayID: CGDirectDisplayID,
         synthetic: Bool, logInput: Bool, clipboard: Clipboard, virtualDisplays: VirtualDisplayManager?, power: PowerAssertions, downloads: URL,
         micSink: MicSink,
         hostInfo: @escaping () -> HostInfo, inputAllowed: @escaping () -> Bool, clipboardEnabled: @escaping () -> Bool) {
        self.clipboard = clipboard
        self.virtualDisplays = virtualDisplays
        self.power = power
        self.clipboardEnabled = clipboardEnabled
        files = FileReceiver(directory: downloads)
        mic = MicBridge(sink: micSink)
        self.connection = connection
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.address = address
        self.displayID = displayID
        self.synthetic = synthetic
        self.hostInfo = hostInfo
        self.inputAllowed = inputAllowed
        queue = connection.queue
        injector = InputInjector(displayID: displayID)
        injector.dryRun = synthetic
        if logInput { injector.log = { print("[input] \($0)") } }
        lastClipboardChange = clipboard.changeCount
        lastLocked = synthetic ? false : LockState.isLocked
    }

    /// 当前是否在推虚拟显示器（服务端据此在断开后延迟释放）。
    var isUsingVirtualDisplay: Bool { usingVirtual }

    func begin() {
        connection.onControl = { [weak self] in self?.handle($0) }
        let mic = mic
        connection.onAudio = { data in mic.receive(data) }
        connection.send(.hostInfo(hostInfo()))
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.5, repeating: 0.5)
        var half = false
        t.setEventHandler { [weak self] in
            guard let self else { return }
            pollClipboardAndLock()
            half.toggle()
            if !half { tickStats() }
        }
        t.resume()
        statsTimer = t
    }

    private func pollClipboardAndLock() {
        if !synthetic {
            let locked = LockState.isLocked
            if locked != lastLocked {
                lastLocked = locked
                connection.send(.hostInfo(hostInfo()))
                // 解锁后画面通常整屏变化，补一个关键帧更快恢复。
                needKeyframe = true
            }
        }
        let count = clipboard.changeCount
        guard count != lastClipboardChange else { return }
        lastClipboardChange = count
        guard clipboardEnabled(), let content = clipboard.read() else { return }
        switch content {
        case .text(let text) where text.utf8.count <= 1_000_000: connection.send(.clipboard(text))
        case .image(let png): connection.send(.clipboardImage(png))
        default: break
        }
    }

    // MARK: 光标

    private func startCursor() {
        stopCursor()
        lastCursor = nil
        cursorShape.onChange = { [weak self] image in self?.queue.async { self?.connection.send(.cursorImage(image)) } }
        cursorShape.start(synthetic: synthetic)
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: 1.0 / 90)
        t.setEventHandler { [weak self] in self?.sendCursor() }
        t.resume()
        cursorTimer = t
    }

    private func stopCursor() {
        cursorTimer?.cancel()
        cursorTimer = nil
        cursorShape.stop()
    }

    private func sendCursor() {
        let b = CGDisplayBounds(displayID)
        guard b.width > 0 else { return }
        let p = synthetic ? (injector.lastPosition ?? CGPoint(x: b.midX, y: b.midY)) : (CGEvent(source: nil)?.location ?? .zero)
        let pos = CursorPosition(x: (p.x - b.minX) / b.width, y: (p.y - b.minY) / b.height, visible: b.contains(p))
        if let last = lastCursor, last.visible == pos.visible, abs(last.x - pos.x) * b.width < 0.5, abs(last.y - pos.y) * b.height < 0.5 { return }
        lastCursor = pos
        connection.send(.cursor(pos))
    }

    /// 会话结束时由服务端调用（在任意线程）。
    func end(reason: String?) {
        queue.async { [self] in
            if usingVirtual { virtualDisplays?.release() }
            stopCursor()
            files.cancelAll()
            if mic.active { _ = mic.setActive(false) }
            statsTimer?.cancel()
            stopPipeline()
            injector.releaseAll()
            if let reason { connection.send(.bye(reason)) }
            queue.asyncAfter(deadline: .now() + 0.2) { self.connection.cancel() }
        }
    }

    func pushHostInfo() {
        queue.async { [self] in connection.send(.hostInfo(hostInfo())) }
    }

    // MARK: 控制消息

    private func handle(_ message: ControlMessage) {
        switch message {
        case .startStream(let req):
            request = req
            if let spec = req.virtualDisplay, !synthetic, let manager = virtualDisplays {
                if let id = manager.acquire(spec, name: "\(deviceName) 屏幕") {
                    displayID = id
                    usingVirtual = true
                } else {
                    connection.send(.notice("无法创建虚拟显示器，改为共享现有显示器"))
                }
            } else {
                if usingVirtual {
                    usingVirtual = false
                    virtualDisplays?.release(after: 0)
                    displayID = CGMainDisplayID()
                }
                if let id = req.displayID, Displays.list().contains(where: { $0.id == id }) { displayID = id }
            }
            restartPipeline()
            if req.localCursor == true { startCursor() } else { stopCursor() }
            if usingVirtual { connection.send(.hostInfo(hostInfo())) }
        case .selectDisplay(let id):
            guard Displays.list().contains(where: { $0.id == id }) else { return }
            if usingVirtual, id != virtualDisplays?.currentID {
                usingVirtual = false
                virtualDisplays?.release(after: 0)
            }
            displayID = id
            onDisplayChanged?(id)
            restartPipeline()
            connection.send(.hostInfo(hostInfo()))
        case .requestKeyframe:
            needKeyframe = true
            if outstanding < Self.maxInflight, let frame = latestFrame { submit(frame) }
        case .frameAck(let ackSeq):
            acknowledge(ackSeq)
        case .ping(let t):
            connection.send(.pong(t))
        case .input(let event):
            guard canInject() else { return }
            injector.handle(event)
        case .clipboard(let text):
            guard clipboardEnabled(), inputAllowed() else { return }
            clipboard.write(.text(text))
            lastClipboardChange = clipboard.changeCount
        case .clipboardImage(let data):
            guard clipboardEnabled(), inputAllowed() else { return }
            clipboard.write(.image(data))
            lastClipboardChange = clipboard.changeCount
        case .fileChunk(let chunk):
            guard inputAllowed() else { return connection.send(.fileResult(id: chunk.id, success: false, message: "Mac 关闭了远程控制")) }
            files.receive(chunk).forEach(connection.send)
        case .setAudio(let enabled):
            guard var req = request, req.audio != enabled else { return }
            req.audio = enabled
            request = req
            restartPipeline()
        case .micState(let on):
            guard inputAllowed() || !on else { return connection.send(.micStatus(active: false, message: "Mac 关闭了远程控制")) }
            let (active, message) = mic.setActive(on)
            connection.send(.micStatus(active: active, message: message))
            onMicChanged?(active)
        case .requestApps:
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let apps = AppCatalog.list()
                self?.queue.async { self?.connection.send(.apps(apps)) }
            }
        case .openApp(let path):
            guard canInject(), !synthetic else { return }
            DispatchQueue.main.async { AppCatalog.open(path) }
        case .power(let action):
            guard inputAllowed() else { return connection.send(.notice("Mac 关闭了远程控制")) }
            if action == .lock, !canInject() { return }
            PowerControl.run(action, injector: injector, power: power)
        case .unlock(let password):
            unlock(password)
        default:
            break
        }
    }

    private func canInject() -> Bool {
        guard inputAllowed() else { return false }
        if !synthetic, !Permissions.accessibility {
            if !warnedNoAccessibility { connection.send(.notice("Mac 未授予辅助功能权限，无法控制键鼠")) }
            warnedNoAccessibility = true
            return false
        }
        return true
    }

    /// 唤醒显示器 → Esc 唤出密码框 → 逐键输入 → 回车 → 2.5 秒后检查是否已解锁。
    private func unlock(_ password: String) {
        guard !synthetic else { return connection.send(.unlockResult(success: true, message: "合成画面模式，未执行")) }
        guard LockState.isLocked else { return connection.send(.unlockResult(success: true, message: "Mac 没有锁定")) }
        guard canInject() else { return connection.send(.unlockResult(success: false, message: "Mac 未授予辅助功能权限")) }
        power.wakeDisplay()
        queue.asyncAfter(deadline: .now() + 0.8) { [self] in
            injector.handle(.key(code: SpecialKey.escape.keyCode, down: true, modifiers: []), log: false)
            injector.handle(.key(code: SpecialKey.escape.keyCode, down: false, modifiers: []), log: false)
            queue.asyncAfter(deadline: .now() + 0.6) { [self] in
                injector.typeSecret(password)
                injector.handle(.key(code: SpecialKey.returnKey.keyCode, down: true, modifiers: []), log: false)
                injector.handle(.key(code: SpecialKey.returnKey.keyCode, down: false, modifiers: []), log: false)
                queue.asyncAfter(deadline: .now() + 2.5) { [self] in
                    let ok = !LockState.isLocked
                    connection.send(.unlockResult(success: ok, message: ok ? "已解锁" : "仍处于锁定状态，密码可能不对"))
                    if ok { needKeyframe = true }
                }
            }
        }
    }

    // MARK: 采集与编码

    private func stopPipeline() {
        generation += 1
        source?.stop()
        source = nil
        audioQueue.sync { audioEncoder = nil }
        encoder?.invalidate()
        encoder = nil
        latestFrame = nil
        inflight.removeAll()
        outstanding = 0
        pendingDirty = false
    }

    private func restartPipeline() {
        guard let request else { return }
        stopPipeline()
        let gen = generation
        let displayID = displayID
        injector.displayID = displayID
        let size = Displays.streamSize(pixel: Displays.pixelSize(displayID), maxLongEdge: request.maxLongEdge)
        let fps = min(max(request.fps, 10), 60)
        let pixels = size.width * size.height
        targetKbps = min(10000, max(Self.minKbps, pixels * fps / 12 / 1000 * 2))
        do {
            let enc = try VideoEncoder(width: size.width, height: size.height, fps: fps, bitrateKbps: targetKbps)
            enc.onFrame = { [weak self] frame in self?.queue.async { self?.deliver(frame, gen: gen) } }
            enc.onDrop = { [weak self] in self?.queue.async { if self?.generation == gen { self?.outstanding -= 1 } } }
            encoder = enc
        } catch {
            connection.send(.notice("视频编码器创建失败：\(error)"))
            return
        }
        let src: FrameSource = synthetic ? SyntheticSource() : ScreenSource()
        if let s = src as? SyntheticSource { injector.onPointer = { [weak s] x, y in s?.marker = (x, y) } }
        src.onFrame = { [weak self] pb in self?.queue.async { self?.captured(pb, gen: gen) } }
        if request.audio == true {
            do {
                let enc = try AudioEncoder(channels: 2)
                enc.onPacket = { [weak self] p in self?.connection.sendAudio(p.encode()) }
                audioQueue.sync { audioEncoder = enc }
                src.onAudio = { [weak self] pcm in self?.audioQueue.async { self?.audioEncoder?.append(pcm) } }
            } catch {
                connection.send(.notice("音频编码器不可用：\(error.localizedDescription)"))
            }
        }
        src.onStop = { [weak self] msg in self?.queue.async { self?.connection.send(.notice("屏幕采集停止：\(msg)")) } }
        source = src
        needKeyframe = true
        Task { [weak self] in
            do {
                try await src.start(displayID: displayID, width: size.width, height: size.height, fps: fps,
                                    showsCursor: request.localCursor != true, audio: request.audio == true)
            } catch {
                self?.queue.async { self?.connection.send(.notice("无法采集屏幕：\(error.localizedDescription)。请在 Mac 上授予屏幕录制权限。")) }
            }
        }
    }

    private func captured(_ frame: CVPixelBuffer, gen: Int) {
        guard gen == generation else { return }
        statCaptured += 1
        latestFrame = frame
        if outstanding >= Self.maxInflight {
            statDropped += 1
            pendingDirty = true
            return
        }
        submit(frame)
    }

    private func submit(_ frame: CVPixelBuffer) {
        guard let encoder else { return }
        outstanding += 1
        pendingDirty = false
        let key = needKeyframe
        needKeyframe = false
        encoder.encode(frame, forceKeyframe: key)
    }

    private func deliver(_ frame: EncodedFrame, gen: Int) {
        guard gen == generation else { return }
        seq &+= 1
        inflight[seq] = frame.captureTime
        statFrames += 1
        let payload = frame.packet(seq: seq).encode()
        statBytes += payload.count
        encodeSamples.append(Double(frame.encodeNanos) / 1e6)
        connection.sendVideo(payload)
    }

    private func acknowledge(_ ackSeq: UInt32) {
        let now = monotonicNanos()
        for (s, t) in inflight where s <= ackSeq {
            inflight[s] = nil
            outstanding -= 1
            if s == ackSeq { latencySamples.append(Double(now - t) / 1e6) }
        }
        outstanding = max(outstanding, inflight.count)
        if pendingDirty, outstanding < Self.maxInflight, let frame = latestFrame { submit(frame) }
    }

    // MARK: 统计与码率

    private func tickStats() {
        guard let encoder else { return }
        let latency = median(latencySamples), encodeMs = median(encodeSamples)
        let dropRate = statCaptured > 0 ? Double(statDropped) / Double(statCaptured) : 0
        if dropRate > 0.15 || latency > 250 {
            targetKbps = max(Self.minKbps, Int(Double(targetKbps) * 0.8))
        } else if dropRate < 0.02, latency < 120, Double(statBytes * 8) / 1000 > Double(targetKbps) * 0.5 {
            targetKbps = min(Self.maxKbps, Int(Double(targetKbps) * 1.08))
        }
        encoder.setBitrate(kbps: targetKbps)
        let stats = HostStats(fps: Double(statFrames), bitrateKbps: Double(statBytes * 8) / 1000, targetKbps: Double(targetKbps),
                              latencyMs: latency, encodeMs: encodeMs, width: encoder.width, height: encoder.height,
                              codec: encoder.codec.label, dropped: statDropped)
        lastStats = stats
        connection.send(.stats(stats))
        onStatsChanged?(stats)
        statFrames = 0; statBytes = 0; statDropped = 0; statCaptured = 0
        latencySamples.removeAll(keepingCapacity: true)
        encodeSamples.removeAll(keepingCapacity: true)
    }

    private func median(_ v: [Double]) -> Double {
        guard !v.isEmpty else { return 0 }
        return v.sorted()[v.count / 2]
    }
}
#endif
