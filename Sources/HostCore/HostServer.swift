#if os(macOS)
import CoreGraphics
import Foundation
import Network
import RemoteKit

public struct HostConfig: Sendable {
    public var port: UInt16 = 47420
    public var synthetic = false
    public var logInput = false
    public var version = "0.0.0"
    public var name = Host.current().localizedName ?? "Mac"
    /// iPhone 发来的文件保存位置。
    public var downloadsDirectory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads/MacRemote")
    public static let serviceType = "_macremote._tcp"
    public static let pairingLifetime: TimeInterval = 300

    public init() {}
}

public struct ActiveDevice: Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var address: String
    public var kind: AddressKind
    public var stats: HostStats?
    public var micActive = false
}

/// 给界面的快照，总在主线程送达。
public struct HostSnapshot: Equatable, Sendable {
    public var running = false
    public var error: String?
    public var pairingLink: PairingLink?
    public var pairingExpiresAt: Date?
    public var addresses: [String] = []
    public var port: UInt16 = 0
    public var active: ActiveDevice?
    public var devices: [PairedDevice] = []
    public var relayAddress: String?
    public var relayState: RelayAgent.State = .disabled

    public init(devices: [PairedDevice] = []) { self.devices = devices }
}

public final class HostServer: @unchecked Sendable {
    public let config: HostConfig
    public let store: DeviceStore
    private let queue = DispatchQueue(label: "host.server", qos: .userInitiated)
    private var listener: NWListener?
    private var handshaking: [ObjectIdentifier: RemoteConnection] = [:]
    private var session: HostSession?
    private var pairing: (id: UUID, secret: Data, expires: Date)?
    private var addresses: [String] = []
    private var addressTimer: DispatchSourceTimer?
    private var snapshot = HostSnapshot()
    private let power = PowerAssertions()
    private var relayAgent: RelayAgent?
    private var relayState: RelayAgent.State = .disabled
    private let clipboard: Clipboard
    public let virtualDisplays = VirtualDisplayManager()

    public var onSnapshot: ((HostSnapshot) -> Void)?
    /// 主线程读写的设置。
    public var inputAllowed = true { didSet { queue.async { self.session?.pushHostInfo() } } }
    public var keepAwake = true { didSet { queue.async { self.updatePower() } } }
    public var clipboardSync = true { didSet { queue.async { self.session?.pushHostInfo() } } }
    public var displayID: CGDirectDisplayID = CGMainDisplayID()

    public let micSink: MicSink

    public init(config: HostConfig, store: DeviceStore, clipboard: Clipboard? = nil, micSink: MicSink? = nil) {
        self.config = config
        self.store = store
        self.clipboard = clipboard ?? (config.synthetic ? MemoryClipboard() : SystemClipboard())
        self.micSink = micSink ?? (config.synthetic ? MemoryMicSink() : VirtualMicSink())
    }

    public func start() {
        queue.async { [self] in
            guard listener == nil else { return }
            do {
                let params = ConnectionParameters.tcp()
                params.allowLocalEndpointReuse = true
                let l = try NWListener(using: params, on: NWEndpoint.Port(rawValue: config.port)!)
                l.service = NWListener.Service(name: config.name, type: HostConfig.serviceType,
                                               txtRecord: NWTXTRecord(["id": store.macID.uuidString]))
                l.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    queue.async {
                        switch state {
                        case .ready:
                            self.snapshot.running = true
                            self.snapshot.error = nil
                        case .failed(let e):
                            self.snapshot.running = false
                            self.snapshot.error = "无法监听端口 \(self.config.port)：\(e.localizedDescription)"
                            self.listener?.cancel()
                            self.listener = nil
                        default:
                            break
                        }
                        self.publish()
                    }
                }
                l.newConnectionHandler = { [weak self] nw in self?.accept(nw) }
                l.start(queue: queue)
                listener = l
                refreshAddresses()
                newPairing()
                let t = DispatchSource.makeTimerSource(queue: queue)
                t.schedule(deadline: .now() + 5, repeating: 5)
                t.setEventHandler { [weak self] in self?.periodic() }
                t.resume()
                addressTimer = t
                updatePower()
                restartRelay()
            } catch {
                snapshot.error = "无法启动监听：\(error.localizedDescription)"
                publish()
            }
        }
    }

    public func stop() {
        queue.async { [self] in
            listener?.cancel()
            listener = nil
            addressTimer?.cancel()
            addressTimer = nil
            handshaking.values.forEach { $0.cancel() }
            handshaking.removeAll()
            session?.end(reason: "Mac 已停止共享")
            session = nil
            relayAgent?.stop()
            relayAgent = nil
            relayState = .disabled
            virtualDisplays.release(after: 1)
            pairing = nil
            snapshot = HostSnapshot(devices: store.devices())
            snapshot.relayAddress = relayConfig?.address
            updatePower()
            publish()
        }
    }

    public func refreshPairing() { queue.async { self.newPairing() } }

    /// 配置外网中继；address 为空则关闭。共享停止时不连中继。
    public func configureRelay(address: String?, token: String?) {
        queue.async { [self] in
            let addr = address?.trimmingCharacters(in: .whitespaces) ?? ""
            let tok = token?.trimmingCharacters(in: .whitespaces) ?? ""
            relayConfig = addr.isEmpty || tok.isEmpty ? nil : (addr, tok)
            restartRelay()
        }
    }

    private var relayConfig: (address: String, token: String)?

    private func restartRelay() {
        relayAgent?.stop()
        relayAgent = nil
        guard let cfg = relayConfig, listener != nil else {
            relayState = .disabled
            return publish()
        }
        let agent = RelayAgent(address: cfg.address, token: cfg.token, macID: store.macID)
        agent.onState = { [weak self] st in
            self?.queue.async {
                guard let self, self.relayAgent === agent else { return }
                let changed = self.relayState != st
                self.relayState = st
                if changed { self.session?.pushHostInfo() }
                self.publish()
            }
        }
        agent.onIncoming = { [weak self] nw, q in
            self?.queue.async { self?.accept(nw, queue: q, relayed: true) }
        }
        relayAgent = agent
        agent.start()
    }

    public func disconnectActive() {
        queue.async { [self] in
            session?.end(reason: "Mac 端断开了连接")
            session = nil
            updatePower()
            publish()
        }
    }

    public func revoke(_ id: UUID) {
        queue.async { [self] in
            store.remove(id)
            if session?.deviceID == id {
                session?.end(reason: RejectReason.revoked)
                session = nil
                updatePower()
            }
            publish()
        }
    }

    public func selectDisplay(_ id: CGDirectDisplayID) {
        displayID = id
    }

    public func requestSnapshot() { queue.async { self.publish() } }

    // MARK: - 连接处理

    private func accept(_ nw: NWConnection, queue connQueue: DispatchQueue? = nil, relayed: Bool = false) {
        let address: String
        if relayed {
            address = NetworkInfo.relayLabel
        } else if case .hostPort(let host, _) = nw.endpoint {
            address = "\(host)".components(separatedBy: "%").first ?? "\(host)"
        } else {
            address = "\(nw.endpoint)"
        }
        let c = RemoteConnection(connection: nw, role: .server(macID: store.macID) { [weak self] hello in
            self?.lookup(hello) ?? .failure(.rejected(RejectReason.notSharing))
        }, queue: connQueue)
        c.label = address
        let id = ObjectIdentifier(c)
        handshaking[id] = c
        c.onReady = { [weak self] conn in self?.queue.async { self?.authenticated(conn) } }
        c.onClose = { [weak self] _ in self?.queue.async { self?.handshaking[id] = nil } }
        c.start(timeout: 10, alreadyConnected: relayed)
    }

    /// 在连接队列上调用；只读共享状态，用锁保护的 store 是线程安全的。
    private func lookup(_ hello: ClientHello) -> Result<Data, CloseReason> {
        queue.sync {
            switch hello.mode {
            case .normal:
                if let key = store.key(for: hello.deviceID), hello.keyID == hello.deviceID { return .success(key) }
                return .failure(.rejected(RejectReason.unknownDevice))
            case .pair:
                if let p = pairing, p.id == hello.keyID, p.expires > Date() { return .success(p.secret) }
                return .failure(.rejected(RejectReason.pairingExpired))
            }
        }
    }

    private func authenticated(_ conn: RemoteConnection) {
        handshaking[ObjectIdentifier(conn)] = nil
        guard let hello = conn.peerHello, listener != nil else { return conn.cancel() }
        if hello.mode == .pair {
            // 同一配对码的并发连接只接受第一个。
            guard pairing?.id == hello.keyID else { return conn.cancel() }
            let key = randomBytes(32)
            store.add(PairedDevice(id: hello.deviceID, name: hello.deviceName, pairedAt: Date(), lastSeen: Date()), key: key)
            conn.send(.pairAccepted(PairAccepted(macID: store.macID, macName: config.name, deviceKey: key)))
            newPairing()
        } else {
            store.touch(hello.deviceID)
        }
        if let old = session {
            old.end(reason: RejectReason.replaced)
        }
        let s = HostSession(connection: conn, deviceID: hello.deviceID, deviceName: hello.deviceName, address: conn.label,
                            displayID: displayID, synthetic: config.synthetic, logInput: config.logInput,
                            clipboard: clipboard, virtualDisplays: virtualDisplays, power: power, downloads: config.downloadsDirectory,
                            micSink: micSink,
                            hostInfo: { [weak self] in self?.hostInfo() ?? HostInfo.empty },
                            inputAllowed: { [weak self] in self?.inputAllowed ?? false },
                            clipboardEnabled: { [weak self] in self?.clipboardSync ?? false })
        s.onMicChanged = { [weak self] on in
            self?.queue.async {
                guard let self, self.session === s else { return }
                self.snapshot.active?.micActive = on
                self.publish()
            }
        }
        s.onStatsChanged = { [weak self] stats in
            self?.queue.async {
                guard let self, self.session === s else { return }
                self.snapshot.active?.stats = stats
                self.publish()
            }
        }
        conn.onClose = { [weak self, weak s] _ in
            self?.queue.async {
                guard let self, let s, self.session === s else { return }
                s.end(reason: nil)
                self.session = nil
                self.updatePower()
                self.publish()
            }
        }
        session = s
        power.wakeDisplay()
        updatePower()
        s.begin()
        publish()
    }

    private func hostInfo() -> HostInfo {
        HostInfo(macID: store.macID, name: config.name, version: config.version, displays: Displays.list(),
                 currentDisplayID: session?.displayID ?? displayID, inputAllowed: inputAllowed,
                 screenPermission: config.synthetic || Permissions.screenRecording,
                 accessibilityPermission: config.synthetic || Permissions.accessibility,
                 addresses: addresses, port: config.port,
                 locked: config.synthetic ? false : LockState.isLocked, virtualDisplayID: virtualDisplays.currentID,
                 clipboardSync: clipboardSync, micAvailable: micSink.isAvailable,
                 relay: relayState == .online ? relayConfig?.address : nil)
    }

    // MARK: - 配对与地址

    private func newPairing() {
        pairing = (UUID(), randomBytes(32), Date().addingTimeInterval(HostConfig.pairingLifetime))
        publish()
    }

    private func refreshAddresses() {
        let now = NetworkInfo.localIPv4Addresses()
        if now != addresses {
            addresses = now
            session?.pushHostInfo()
        }
    }

    private func periodic() {
        refreshAddresses()
        if let p = pairing, p.expires <= Date() { newPairing() } else { publish() }
    }

    private func updatePower() {
        power.preventSystemSleep(keepAwake && listener != nil)
        power.preventDisplaySleep(keepAwake && session != nil)
    }

    private func publish() {
        var s = snapshot
        s.running = listener != nil && snapshot.running
        s.addresses = addresses
        s.port = config.port
        s.devices = store.devices()
        s.relayAddress = relayConfig?.address
        s.relayState = relayState
        if let p = pairing, listener != nil {
            s.pairingLink = PairingLink(macID: store.macID, macName: config.name, addresses: addresses, port: config.port,
                                        pairingID: p.id, secret: p.secret, relay: relayConfig?.address)
            s.pairingExpiresAt = p.expires
        } else {
            s.pairingLink = nil
            s.pairingExpiresAt = nil
        }
        if let session {
            s.active = ActiveDevice(id: session.deviceID, name: session.deviceName, address: session.address,
                                    kind: NetworkInfo.classify(session.address), stats: snapshot.active?.id == session.deviceID ? snapshot.active?.stats : nil,
                                    micActive: snapshot.active?.id == session.deviceID ? snapshot.active?.micActive ?? false : false)
        } else {
            s.active = nil
        }
        snapshot = s
        DispatchQueue.main.async { self.onSnapshot?(s) }
    }
}

extension HostInfo {
    static let empty = HostInfo(macID: UUID(), name: "", version: "", displays: [], currentDisplayID: nil, inputAllowed: false,
                                screenPermission: false, accessibilityPermission: false, addresses: [], port: 0)
}
#endif
