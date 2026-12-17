#if os(iOS)
import AVFoundation
import Network
import RemoteKit
import SwiftUI
import UIKit

@MainActor
final class Session: ObservableObject, Identifiable {
    enum Target {
        case pair(PairingLink)
        case saved(SavedMac)
    }

    enum State: Equatable {
        case connecting
        case connected
        case reconnecting(String)
        case failed(String)
    }

    nonisolated let id = UUID()
    @Published private(set) var state: State = .connecting
    @Published private(set) var macName: String
    @Published private(set) var hostInfo: HostInfo?
    @Published private(set) var stats: HostStats?
    @Published private(set) var route = ""
    @Published private(set) var routeAddress = ""
    @Published private(set) var rttMs: Double?
    @Published private(set) var videoSize: CGSize = .zero
    @Published private(set) var clientFPS: Double = 0
    @Published var notice: String?
    @Published var pendingModifiers: Modifiers = []
    @Published private(set) var unlocking = false
    /// 短暂提示（剪贴板已同步、解锁结果等）。
    @Published var toast: String?
    private var toastTask: Task<Void, Never>?
    private var canvasSize: CGSize = .zero
    private var resizeTask: Task<Void, Never>?
    private var lastVirtualSpec: VirtualDisplaySpec?

    // 本地光标
    var cursorSink: ((CursorPosition) -> Void)?
    var cursorImageSink: ((CursorImage) -> Void)?
    private var cursor = CursorPosition(x: 0.5, y: 0.5, visible: false)
    private var hostCursor: CursorPosition?
    private var lastLocalMove: CFTimeInterval = 0
    private var reconcileTask: Task<Void, Never>?
    private var lastCursorImage: CursorImage?

    // 文件发送
    struct Transfer: Equatable {
        var name: String
        var fileIndex: Int
        var fileCount: Int
        var progress: Double
    }
    @Published private(set) var transfer: Transfer?
    private var transferTask: Task<Void, Never>?
    private var ackWaiters: [UUID: (index: Int, cont: CheckedContinuation<Void, Error>)] = [:]
    private var lastAck: [UUID: Int] = [:]
    private var resultWaiters: [UUID: CheckedContinuation<String, Error>] = [:]
    /// 没有等待者时收到的失败结果（传输途中 Mac 报错）。
    private var transferFailures: [UUID: String] = [:]

    // 应用
    @Published private(set) var apps: [AppEntry] = []
    @Published private(set) var appsLoading = false

    let videoView = VideoLayerView()
    private let audioPlayer = AudioPlayer()
    private let mic = MicStreamer()
    @Published private(set) var micActive = false
    private weak var model: AppModel?
    private var target: Target
    private var connection: RemoteConnection?
    private var racers: [NWConnection] = []
    private var pipeline: VideoPipeline?
    private var wantsConnection = true
    private var retryDelay: TimeInterval = 0.5
    private var retryTask: Task<Void, Never>?
    private var pingTimer: Timer?
    private let pathMonitor = NWPathMonitor()
    private var attempt = 0

    var macID: UUID? {
        switch target {
        case .pair(let l): l.macID
        case .saved(let m): m.id
        }
    }

    init(model: AppModel, target: Target) {
        self.model = model
        self.target = target
        switch target {
        case .pair(let l): macName = l.macName
        case .saved(let m): macName = m.name
        }
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor in self?.networkChanged() }
        }
        pathMonitor.start(queue: DispatchQueue(label: "path"))
    }

    // MARK: 生命周期

    func start() {
        wantsConnection = true
        connect()
    }

    func stop() {
        wantsConnection = false
        teardown(reason: .cancelled)
        pathMonitor.cancel()
    }

    func suspend() {
        guard wantsConnection else { return }
        if micActive { stopMic(notify: true) }
        teardown(reason: .cancelled)
        state = .reconnecting("已暂停")
    }

    func resume() {
        guard wantsConnection, connection == nil, racers.isEmpty else { return }
        retryNow()
    }

    func retryNow() {
        wantsConnection = true
        retryTask?.cancel()
        retryDelay = 0.5
        if connection == nil { connect() }
    }

    private func networkChanged() {
        if case .reconnecting = state, wantsConnection, connection == nil, racers.isEmpty { retryNow() }
    }

    private func teardown(reason: CloseReason) {
        if transferTask != nil { cancelTransfer() }
        audioPlayer.stop()
        if micActive { stopMic(notify: false) }
        retryTask?.cancel()
        pingTimer?.invalidate()
        racers.forEach { $0.cancel() }
        racers.removeAll()
        let c = connection
        connection = nil
        pipeline = nil
        c?.onClose = nil
        c?.cancel(reason: reason)
    }

    // MARK: 多地址竞速

    private struct Candidate {
        var endpoint: NWEndpoint?
        var route: String
        var address: String
        /// 非空表示经中继拨号。
        var relay: String? = nil
    }

    private func candidates() -> [Candidate] {
        let (addresses, port, id, relay): ([String], UInt16, UUID, String?) = switch target {
        case .pair(let l): (l.addresses, l.port, l.macID, l.relay)
        case .saved(let m): (model?.mac(m.id)?.allAddresses ?? m.allAddresses, model?.mac(m.id)?.port ?? m.port, m.id, model?.mac(m.id)?.relay ?? m.relay)
        }
        var list = addresses.compactMap { a -> Candidate? in
            guard let p = NWEndpoint.Port(rawValue: port) else { return nil }
            return Candidate(endpoint: .hostPort(host: NWEndpoint.Host(a), port: p), route: NetworkInfo.classify(a).label, address: a)
        }
        if let bonjour = model?.browser.endpoint(for: id) {
            list.insert(Candidate(endpoint: bonjour, route: "局域网", address: "Bonjour"), at: 0)
        }
        if let relay, !relay.isEmpty {
            list.append(Candidate(endpoint: nil, route: AddressKind.relay.label, address: relay, relay: relay))
        }
        // 测试用：simctl launch … -MRForceRelay YES（仅启动参数）
        if UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)["MRForceRelay"] != nil {
            list.removeAll { $0.relay == nil }
        }
        return list
    }

    private func connect() {
        teardown(reason: .cancelled)
        attempt += 1
        let current = attempt
        if case .reconnecting = state {} else { state = .connecting }
        let list = candidates()
        guard !list.isEmpty else { return fail("这台 Mac 没有可用地址，请在 Mac 详情里添加地址或重新配对") }

        let queue = DispatchQueue(label: "session.net", qos: .userInteractive)
        var won = false
        var failures: [String] = []
        let total = list.count
        let macID = self.macID
        for c in list {
            if let relayAddress = c.relay {
                // 中继稍晚 0.4 秒起跑：在家时局域网先通，不绕道中继。
                let delay = list.count > 1 ? 0.4 : 0
                queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard !won, let macID else { return }
                    let nw = RelayDialer.dial(relayAddress, macID: macID, queue: queue) { result in
                        switch result {
                        case .success(let nw):
                            guard !won else { return nw.cancel() }
                            won = true
                            Task { @MainActor in self?.raceWon(nw, candidate: c, queue: queue, attempt: current) }
                        case .failure(let e):
                            failures.append("外网中继：\((e as? CloseReason)?.message.replacingOccurrences(of: "连接失败：", with: "") ?? e.localizedDescription)")
                            if failures.count == total, !won {
                                let summary = failures.joined(separator: "\n")
                                Task { @MainActor in self?.raceFailed(summary, attempt: current) }
                            }
                        }
                    }
                    if let nw { Task { @MainActor in self?.racers.append(nw) } }
                }
                continue
            }
            guard let endpoint = c.endpoint else { continue }
            let nw = NWConnection(to: endpoint, using: ConnectionParameters.tcp())
            nw.stateUpdateHandler = { [weak self] st in
                switch st {
                case .ready:
                    guard !won else { return nw.cancel() }
                    won = true
                    Task { @MainActor in self?.raceWon(nw, candidate: c, queue: queue, attempt: current) }
                case .failed(let e), .waiting(let e):
                    nw.stateUpdateHandler = nil
                    nw.cancel()
                    failures.append("\(c.address)：\(e.localizedDescription)")
                    if failures.count == total, !won {
                        let summary = failures.joined(separator: "\n")
                        Task { @MainActor in self?.raceFailed(summary, attempt: current) }
                    }
                default:
                    break
                }
            }
            racers.append(nw)
            nw.start(queue: queue)
        }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            await MainActor.run {
                guard let self, self.attempt == current, self.connection == nil else { return }
                self.raceFailed("连接超时", attempt: current)
            }
        }
    }

    private func raceFailed(_ summary: String, attempt current: Int) {
        guard attempt == current, connection == nil else { return }
        racers.forEach { $0.cancel() }
        racers.removeAll()
        dropped("无法连接到 Mac：\n\(summary)", final: false)
    }

    private func raceWon(_ nw: NWConnection, candidate: Candidate, queue: DispatchQueue, attempt current: Int) {
        guard attempt == current, let model else { return nw.cancel() }
        racers.filter { $0 !== nw }.forEach { $0.cancel() }
        racers.removeAll()
        let handshake: ClientHandshake
        switch target {
        case .pair(let l):
            handshake = ClientHandshake(mode: .pair, deviceID: model.deviceID, keyID: l.pairingID, deviceName: model.deviceName, psk: l.secret)
        case .saved(let m):
            guard let key = model.keychain.get(m.id.uuidString) else { return fail("缺少密钥，请重新配对") }
            handshake = ClientHandshake(mode: .normal, deviceID: model.deviceID, keyID: model.deviceID, deviceName: model.deviceName, psk: key)
        }
        let conn = RemoteConnection(connection: nw, role: .client(handshake), queue: queue)
        conn.label = candidate.address
        let pipeline = VideoPipeline(connection: conn, layer: videoView.displayLayer) { [weak self] size, fps in
            Task { @MainActor in
                if self?.videoSize != size { self?.videoSize = size }
                self?.clientFPS = fps
            }
        }
        conn.onReady = { [weak self] c in
            Task { @MainActor in self?.handshakeDone(c, candidate: candidate) }
        }
        conn.onControl = { [weak self] m in Task { @MainActor in self?.handle(m) } }
        conn.onVideo = { [weak pipeline] data in pipeline?.receive(data) }
        let player = audioPlayer
        conn.onAudio = { data in player.receive(data) }
        conn.onClose = { [weak self, weak conn] reason in
            Task { @MainActor in
                guard let self, let conn, self.connection === conn else { return }
                self.connectionClosed(reason)
            }
        }
        connection = conn
        self.pipeline = pipeline
        conn.start(timeout: 8, alreadyConnected: true)
    }

    private func handshakeDone(_ conn: RemoteConnection, candidate: Candidate) {
        guard conn === connection else { return }
        state = .connected
        retryDelay = 0.5
        route = candidate.route
        routeAddress = candidate.address
        notice = nil
        sendStreamRequest(keepDisplay: true)
        if case .saved(let m) = target { model?.connected(m.id, route: route, info: hostInfo) }
        pingTimer?.invalidate()
        pingTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.connection?.send(.ping(monotonicNanos())) }
        }
        conn.send(.ping(monotonicNanos()))
    }

    var macAudioEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "macAudio") as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: "macAudio")
            objectWillChange.send()
            connection?.send(.setAudio(enabled: newValue))
            if !newValue { audioPlayer.stop() }
        }
    }

    var localCursorEnabled: Bool { UserDefaults.standard.object(forKey: "localCursor") as? Bool ?? true }

    private var currentDisplaySize: CGSize {
        guard let info = hostInfo, let d = info.displays.first(where: { $0.id == info.currentDisplayID }) else { return CGSize(width: 1440, height: 900) }
        return CGSize(width: d.width, height: d.height)
    }

    /// 触控板 / 画面操作后立即在本机移动光标，Mac 回报的位置在操作停止后再校正。
    private func predictCursor(_ event: InputEvent) {
        guard localCursorEnabled else { return }
        let size = currentDisplaySize
        switch event {
        case .moveBy(let dx, let dy):
            cursor.x = min(max(cursor.x + dx / size.width, 0), 1 - 1 / size.width)
            cursor.y = min(max(cursor.y + dy / size.height, 0), 1 - 1 / size.height)
        case .moveTo(let x, let y):
            cursor.x = x
            cursor.y = y
        default:
            return
        }
        cursor.visible = true
        lastLocalMove = CACurrentMediaTime()
        cursorSink?(cursor)
        reconcileTask?.cancel()
        reconcileTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, let self, let host = hostCursor else { return }
            cursor = host
            cursorSink?(host)
        }
    }

    private func hostCursorMoved(_ c: CursorPosition) {
        hostCursor = c
        guard CACurrentMediaTime() - lastLocalMove > 0.3 else { return }
        cursor = c
        cursorSink?(c)
    }

    /// 画面视图重建后补发当前光标。
    func replayCursor() {
        if let img = lastCursorImage { cursorImageSink?(img) }
        cursorSink?(cursor)
    }

    var useVirtualDisplay: Bool {
        get { UserDefaults.standard.bool(forKey: "useVirtualDisplay") }
        set {
            UserDefaults.standard.set(newValue, forKey: "useVirtualDisplay")
            objectWillChange.send()
            sendStreamRequest(keepDisplay: false)
        }
    }

    private func virtualSpec() -> VirtualDisplaySpec? {
        guard useVirtualDisplay, canvasSize.width > 50, canvasSize.height > 50 else { return nil }
        let scale = UserDefaults.standard.double(forKey: "virtualScale")
        let k = scale > 0 ? scale : 1.5
        return VirtualDisplaySpec(width: Int(canvasSize.width * k), height: Int(canvasSize.height * k)).normalized
    }

    private func sendStreamRequest(keepDisplay: Bool) {
        guard let conn = connection, state == .connected else { return }
        let screen = UIScreen.main.nativeBounds.size
        let quality = UserDefaults.standard.integer(forKey: "maxLongEdge")
        let fps = UserDefaults.standard.integer(forKey: "fps")
        let longEdge = min(quality > 0 ? quality : 1920, Int(max(screen.width, screen.height) * 1.5))
        let spec = virtualSpec()
        lastVirtualSpec = spec
        let display = keepDisplay && hostInfo?.currentDisplayID != hostInfo?.virtualDisplayID ? hostInfo?.currentDisplayID : nil
        conn.send(.startStream(StreamRequest(maxLongEdge: max(longEdge, 960), fps: fps > 0 ? fps : 60,
                                             displayID: spec == nil ? display : nil, virtualDisplay: spec, localCursor: localCursorEnabled,
                                             audio: macAudioEnabled)))
    }

    /// 画面区域尺寸变化（旋转、显示/隐藏触控板）：用虚拟屏幕时按新比例重建。
    func canvasResized(_ size: CGSize) {
        guard size != canvasSize else { return }
        canvasSize = size
        guard useVirtualDisplay, state == .connected else { return }
        resizeTask?.cancel()
        resizeTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled, let self else { return }
            if let old = lastVirtualSpec, let new = virtualSpec(),
               abs(Double(old.width) / Double(old.height) - Double(new.width) / Double(new.height)) < 0.08 { return }
            sendStreamRequest(keepDisplay: false)
        }
    }

    func showToast(_ text: String, seconds: Double = 2) {
        toast = text
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { self?.toast = nil }
        }
    }

    // MARK: 剪贴板 / 电源 / 解锁

    func sendClipboard() {
        let pb = UIPasteboard.general
        if pb.hasImages, let image = pb.image {
            guard let data = image.pngData().flatMap({ $0.count <= 12_000_000 ? $0 : nil }) ?? image.jpegData(compressionQuality: 0.85) else { return }
            connection?.send(.clipboardImage(data))
            return showToast("已发送图片到 Mac 剪贴板")
        }
        guard let text = pb.string, !text.isEmpty else { return showToast("iPhone 剪贴板是空的") }
        connection?.send(.clipboard(text))
        showToast("已发送 \(text.count) 个字到 Mac 剪贴板")
    }

    // MARK: 麦克风

    func setMic(_ on: Bool) {
        on ? startMic() : stopMic(notify: true)
    }

    private func startMic() {
        guard !micActive, let conn = connection else { return }
        if hostInfo?.micAvailable == false {
            return showToast("Mac 上没有安装 MacRemote 麦克风驱动：在 Mac 伴侣程序设置里安装")
        }
        AVAudioApplication.requestRecordPermission { [weak self] granted in
            Task { @MainActor in
                guard let self else { return }
                guard granted else { return self.showToast("没有麦克风权限：请到“设置 → MacRemote”打开麦克风") }
                do {
                    try self.mic.start { [weak conn] data in conn?.sendAudio(data) }
                    self.micActive = true
                    conn.send(.micState(active: true))
                } catch {
                    self.showToast("无法打开麦克风：\(error.localizedDescription)")
                }
            }
        }
    }

    private func stopMic(notify: Bool) {
        mic.stop()
        micActive = false
        if notify { connection?.send(.micState(active: false)) }
    }

    // MARK: 应用

    func requestApps() {
        appsLoading = apps.isEmpty
        connection?.send(.requestApps)
    }

    func openApp(_ app: AppEntry) {
        connection?.send(.openApp(path: app.id))
        showToast(app.running ? "已切换到 \(app.name)" : "正在打开 \(app.name)")
    }

    // MARK: 文件

    func sendFiles(_ urls: [URL]) {
        guard transferTask == nil, !urls.isEmpty else { return }
        transferTask = Task { [weak self] in
            guard let self else { return }
            var results: [String] = []
            for (i, url) in urls.enumerated() {
                do {
                    results.append(try await sendFile(url, index: i, count: urls.count))
                } catch is CancellationError {
                    results.append("已取消")
                    break
                } catch {
                    results.append("\(url.lastPathComponent)：\(error.localizedDescription)")
                }
            }
            transfer = nil
            transferTask = nil
            let tmp = FileManager.default.temporaryDirectory.standardizedFileURL.path
            for url in urls where url.standardizedFileURL.path.hasPrefix(tmp) {
                try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
            }
            showToast(urls.count == 1 ? (results.first ?? "") : "已发送 \(urls.count) 个文件到 Mac 的 下载/MacRemote")
        }
    }

    func cancelTransfer() {
        transferTask?.cancel()
        ackWaiters.values.forEach { $0.cont.resume(throwing: CancellationError()) }
        ackWaiters.removeAll()
        resultWaiters.values.forEach { $0.resume(throwing: CancellationError()) }
        resultWaiters.removeAll()
    }

    private struct TransferError: LocalizedError {
        var errorDescription: String?
    }

    private func sendFile(_ url: URL, index: Int, count: Int) async throws -> String {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = Int(try handle.seekToEnd())
        try handle.seek(toOffset: 0)
        guard size <= FileChunk.maxFileSize else { throw TransferError(errorDescription: "文件超过 2 GB") }
        let total = max(1, (size + FileChunk.size - 1) / FileChunk.size)
        let id = UUID()
        let name = url.lastPathComponent
        lastAck[id] = -1
        defer { lastAck[id] = nil }
        defer { transferFailures[id] = nil }
        for i in 0 ..< total {
            try Task.checkCancellation()
            if let failure = transferFailures[id] { throw TransferError(errorDescription: failure) }
            guard let conn = connection else { throw TransferError(errorDescription: "连接已断开") }
            // 滑动窗口：最多 window 块未确认，避免大文件挤占画面带宽。
            if i - (lastAck[id] ?? -1) > FileChunk.window {
                try await withCheckedThrowingContinuation { cont in ackWaiters[id] = (i - FileChunk.window, cont) }
            }
            let data = try handle.read(upToCount: FileChunk.size) ?? Data()
            conn.send(.fileChunk(FileChunk(id: id, name: name, index: i, total: total, data: data)))
            transfer = Transfer(name: name, fileIndex: index, fileCount: count, progress: Double(i + 1) / Double(total))
        }
        if let failure = transferFailures[id] { throw TransferError(errorDescription: failure) }
        return try await withCheckedThrowingContinuation { cont in resultWaiters[id] = cont }
    }

    private func fileAcked(_ id: UUID, _ index: Int) {
        lastAck[id] = max(lastAck[id] ?? -1, index)
        if let w = ackWaiters[id], index >= w.index {
            ackWaiters[id] = nil
            w.cont.resume()
        }
    }

    func power(_ action: PowerAction) {
        connection?.send(.power(action))
        switch action {
        case .lock: showToast("已锁定 Mac")
        case .displaySleep: showToast("已关闭 Mac 显示器")
        case .sleep: showToast("Mac 将进入睡眠")
        case .wake: showToast("已唤醒显示器")
        }
    }

    func unlockWithBiometrics() async {
        guard let id = macID, !unlocking else { return }
        unlocking = true
        defer { unlocking = false }
        do {
            let password = try await UnlockVault.read(for: id, reason: "解锁 \(macName)")
            connection?.send(.unlock(password: password))
            try? await Task.sleep(for: .seconds(5))
        } catch {
            showToast(error.localizedDescription)
        }
    }

    private func handle(_ m: ControlMessage) {
        switch m {
        case .hostInfo(let info):
            let wasVirtual = hostInfo?.virtualDisplayID != nil && hostInfo?.currentDisplayID == hostInfo?.virtualDisplayID
            hostInfo = info
            if !wasVirtual, let v = info.virtualDisplayID, v == info.currentDisplayID {
                showToast("正在显示新建的扩展屏幕“\(info.displays.first { $0.id == v }?.name ?? "iPhone 屏幕")”，不是 Mac 原来的桌面。要看原桌面：点右上角显示器图标选 Mac 的显示器", seconds: 6)
            }
            macName = info.name
            if !info.screenPermission { notice = "Mac 未授予屏幕录制权限" } else if !info.accessibilityPermission { notice = "Mac 未授予辅助功能权限，无法控制" }
            else if !info.inputAllowed { notice = "Mac 关闭了远程键盘和指针" }
            if let id = macID, state == .connected { model?.connected(id, route: route, info: info) }
        case .pairAccepted(let accepted):
            guard case .pair(let link) = target, let model else { return }
            let mac = model.paired(accepted, link: link)
            target = .saved(mac)
            model.connected(mac.id, route: route, info: hostInfo)
        case .stats(let s):
            stats = s
        case .pong(let t):
            rttMs = Double(monotonicNanos() - t) / 1e6
        case .notice(let text):
            notice = text
        case .clipboard(let text):
            guard UserDefaults.standard.object(forKey: "clipboardFromMac") as? Bool ?? true else { return }
            UIPasteboard.general.string = text
            showToast("已同步 Mac 剪贴板")
        case .cursor(let c):
            hostCursorMoved(c)
        case .cursorImage(let img):
            lastCursorImage = img
            cursorImageSink?(img)
        case .clipboardImage(let data):
            guard UserDefaults.standard.object(forKey: "clipboardFromMac") as? Bool ?? true, let image = UIImage(data: data) else { return }
            UIPasteboard.general.image = image
            showToast("已同步 Mac 剪贴板图片")
        case .fileAck(let id, let index):
            fileAcked(id, index)
        case .fileResult(let id, let ok, let message):
            if let w = ackWaiters.removeValue(forKey: id) { ok ? w.cont.resume() : w.cont.resume(throwing: TransferError(errorDescription: message)) }
            if let r = resultWaiters.removeValue(forKey: id) {
                ok ? r.resume(returning: message) : r.resume(throwing: TransferError(errorDescription: message))
            } else if !ok {
                transferFailures[id] = message
            }
        case .micStatus(let active, let message):
            if !active, micActive { stopMic(notify: false) }
            showToast(message)
        case .apps(let list):
            apps = list
            appsLoading = false
        case .unlockResult(let ok, let message):
            unlocking = false
            showToast(message)
            if ok { pendingModifiers = [] }
        case .bye(let reason):
            let final = reason != "Mac 已停止共享"
            connectionClosed(.rejected(reason), final: final)
        default:
            break
        }
    }

    private func connectionClosed(_ reason: CloseReason, final: Bool? = nil) {
        teardown(reason: .cancelled)
        let isFinal: Bool
        if let final { isFinal = final } else if case .rejected = reason { isFinal = true } else { isFinal = false }
        dropped(reason.message, final: isFinal)
    }

    private func dropped(_ message: String, final: Bool) {
        if final || !wantsConnection {
            wantsConnection = false
            return fail(message)
        }
        state = .reconnecting(message)
        guard UIApplication.shared.applicationState != .background else { return }
        let delay = retryDelay
        retryDelay = min(retryDelay * 2, 5)
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            await MainActor.run { if self?.connection == nil, self?.wantsConnection == true { self?.connect() } }
        }
    }

    private func fail(_ message: String) {
        teardown(reason: .cancelled)
        state = .failed(message)
    }

    // MARK: 输入

    func send(_ event: InputEvent) {
        connection?.send(.input(event))
        predictCursor(event)
    }

    func selectDisplay(_ id: UInt32) {
        connection?.send(.selectDisplay(id: id))
    }

    /// 切回 Mac 的实体显示器；若正在用手机尺寸的扩展屏幕，一并关掉。
    func showPhysicalDisplay(_ id: UInt32) {
        if useVirtualDisplay {
            UserDefaults.standard.set(false, forKey: "useVirtualDisplay")
            objectWillChange.send()
            guard let conn = connection, state == .connected else { return }
            lastVirtualSpec = nil
            let screen = UIScreen.main.nativeBounds.size
            let quality = UserDefaults.standard.integer(forKey: "maxLongEdge")
            let fps = UserDefaults.standard.integer(forKey: "fps")
            conn.send(.startStream(StreamRequest(maxLongEdge: max(min(quality > 0 ? quality : 1920, Int(max(screen.width, screen.height) * 1.5)), 960),
                                                 fps: fps > 0 ? fps : 60, displayID: id, localCursor: localCursorEnabled, audio: macAudioEnabled)))
        } else {
            selectDisplay(id)
        }
    }

    func keyPress(_ code: UInt16, modifiers: Modifiers = []) {
        send(.key(code: code, down: true, modifiers: modifiers))
        send(.key(code: code, down: false, modifiers: modifiers))
    }

    func keyPress(_ key: SpecialKey) {
        keyPress(key.keyCode, modifiers: consumeModifiers())
    }

    func toggleModifier(_ m: Modifiers) {
        if pendingModifiers.contains(m) { pendingModifiers.remove(m) } else { pendingModifiers.insert(m) }
    }

    private func consumeModifiers() -> Modifiers {
        let m = pendingModifiers
        pendingModifiers = []
        return m
    }

    /// 软键盘上屏的文字：带修饰键时按键码发（⌘C 等），否则整段作为 Unicode 文本。
    func typeText(_ text: String) {
        var buffer = ""
        func flush() { if !buffer.isEmpty { send(.text(buffer)); buffer = "" } }
        for ch in text {
            if ch == "\n" { flush(); keyPress(.returnKey); continue }
            if ch == "\t" { flush(); keyPress(.tab); continue }
            if !pendingModifiers.isEmpty, let (code, shift) = KeyCodes.keyCode(for: ch) {
                flush()
                var mods = consumeModifiers()
                if shift { mods.insert(.shift) }
                keyPress(code, modifiers: mods)
                continue
            }
            buffer.append(ch)
        }
        flush()
    }
}

/// 视频接收：在网络队列上解包、组样本、送显示层，并立即回 ack 作为背压信号。
final class VideoPipeline: @unchecked Sendable {
    private weak var connection: RemoteConnection?
    private let renderer: AVSampleBufferVideoRenderer
    private let builder = SampleBufferBuilder()
    private let onUpdate: (CGSize, Double) -> Void
    private var size = CGSize.zero
    private var lastKeyframeRequest: UInt64 = 0
    private var frames = 0
    private var windowStart = monotonicNanos()

    init(connection: RemoteConnection, layer: AVSampleBufferDisplayLayer, onUpdate: @escaping (CGSize, Double) -> Void) {
        self.connection = connection
        renderer = layer.sampleBufferRenderer
        self.onUpdate = onUpdate
        renderer.flush()
    }

    func receive(_ data: Data) {
        guard let packet = try? VideoPacket.decode(data) else { return }
        connection?.send(.frameAck(seq: packet.seq))
        if renderer.status == .failed {
            renderer.flush()
            builder.reset()
            requestKeyframe()
            return
        }
        do {
            let sample = try builder.makeSampleBuffer(packet)
            renderer.enqueue(sample)
        } catch {
            requestKeyframe()
            return
        }
        frames += 1
        let s = CGSize(width: Int(packet.width), height: Int(packet.height))
        let now = monotonicNanos()
        if s != size || now - windowStart > 1_000_000_000 {
            let fps = Double(frames) / (Double(now - windowStart) / 1e9)
            if now - windowStart > 1_000_000_000 { frames = 0; windowStart = now }
            size = s
            onUpdate(s, fps)
        }
    }

    private func requestKeyframe() {
        let now = monotonicNanos()
        guard now - lastKeyframeRequest > 500_000_000 else { return }
        lastKeyframeRequest = now
        connection?.send(.requestKeyframe)
    }
}

final class VideoLayerView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    var displayLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        displayLayer.videoGravity = .resize
        backgroundColor = .black
    }

    required init?(coder: NSCoder) { fatalError() }
}
#endif
