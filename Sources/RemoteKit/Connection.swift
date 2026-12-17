import Foundation
import Network

public enum CloseReason: Error, Equatable, Sendable {
    /// 对方拒绝（未配对、配对码失效、被撤销……），附带原因代码。
    case rejected(String)
    case failed(String)
    case timeout
    case closed
    case cancelled

    public var message: String {
        switch self {
        case .rejected(let r): RejectReason.describe(r)
        case .failed(let e): "连接失败：\(e)"
        case .timeout: "连接超时"
        case .closed: "连接已断开"
        case .cancelled: "已断开"
        }
    }
}

public enum RejectReason {
    public static let unknownDevice = "unknown-device"
    public static let pairingExpired = "pairing-expired"
    public static let notSharing = "not-sharing"
    public static let replaced = "replaced"
    public static let revoked = "revoked"
    public static let badHandshake = "bad-handshake"

    public static func describe(_ code: String) -> String {
        switch code {
        case unknownDevice: "这台 Mac 不认识本设备，请重新扫码配对"
        case pairingExpired: "配对码已失效，请在 Mac 上刷新后重新扫码"
        case notSharing: "Mac 没有在共享，请在伴侣程序里开始共享"
        case replaced: "另一个连接接管了这台 Mac"
        case revoked: "本设备已在 Mac 上被撤销"
        case badHandshake: "握手失败：密钥不匹配"
        default: code
        }
    }
}

public enum ConnectionParameters {
    public static func tcp() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 6
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5
        tcp.keepaliveInterval = 2
        tcp.keepaliveCount = 3
        let p = NWParameters(tls: nil, tcp: tcp)
        p.serviceClass = .interactiveVideo
        return p
    }
}

/// 一条已加密的远程连接。所有回调都在内部串行队列上触发。
public final class RemoteConnection: @unchecked Sendable {
    public enum Role {
        case client(ClientHandshake)
        case server(macID: UUID, lookup: (ClientHello) -> Result<Data, CloseReason>)
    }

    public let nw: NWConnection
    public let queue: DispatchQueue
    private let role: Role
    private var cipher: SessionCipher?
    private var serverHandshake: ServerHandshake?
    private var closed = false
    private var timeoutWork: DispatchWorkItem?
    private let sendLock = NSLock()

    /// 服务端：对端的 ClientHello；客户端：nil。
    public private(set) var peerHello: ClientHello?
    /// 客户端：服务端声明的 Mac ID。
    public private(set) var peerMacID: UUID?
    public var label: String = ""

    public var onReady: ((RemoteConnection) -> Void)?
    /// 处理器尚未挂上时收到的控制消息先缓存，挂上后按序补发。
    public var onControl: ((ControlMessage) -> Void)? {
        didSet { if onControl != nil { queue.async { self.flushPending() } } }
    }
    private var pendingControl: [ControlMessage] = []
    public var onVideo: ((Data) -> Void)?
    public var onAudio: ((Data) -> Void)?
    public var onClose: ((CloseReason) -> Void)?

    public var isReady: Bool { queue.sync { cipher != nil && !closed } }

    public init(connection: NWConnection, role: Role, queue: DispatchQueue? = nil) {
        nw = connection
        self.role = role
        self.queue = queue ?? DispatchQueue(label: "remote.connection", qos: .userInteractive)
    }

    public convenience init(endpoint: NWEndpoint, handshake: ClientHandshake) {
        self.init(connection: NWConnection(to: endpoint, using: ConnectionParameters.tcp()), role: .client(handshake))
    }

    /// alreadyConnected：nw 已由调用方启动并处于 ready（多地址竞速后），且其回调队列就是本对象的 queue。
    public func start(timeout: TimeInterval = 8, alreadyConnected: Bool = false) {
        nw.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                beginHandshake()
            case .failed(let e):
                close(.failed(Self.describe(e)), cancel: false)
            case .waiting(let e):
                close(.failed(Self.describe(e)), cancel: true)
            case .cancelled:
                close(.closed, cancel: false)
            default:
                break
            }
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self, cipher == nil else { return }
            close(.timeout)
        }
        timeoutWork = work
        queue.asyncAfter(deadline: .now() + timeout, execute: work)
        if alreadyConnected { queue.async { self.beginHandshake() } } else { nw.start(queue: queue) }
    }

    private var handshakeStarted = false

    private func beginHandshake() {
        guard !handshakeStarted, !closed else { return }
        handshakeStarted = true
        if case .client(let hs) = role { sendRaw(type: .clientHello, payload: hs.helloBytes) }
        receiveFrame()
    }

    public func send(_ message: ControlMessage) {
        guard let data = try? MessageCoding.encode(message) else { return }
        sendSealed(type: .control, payload: data, completion: nil)
    }

    /// completion 在数据交给网络栈后回调（用于统计，不作背压依据）。
    public func sendVideo(_ payload: Data, completion: (() -> Void)? = nil) {
        sendSealed(type: .video, payload: payload, completion: completion)
    }

    public func sendAudio(_ payload: Data) {
        sendSealed(type: .audio, payload: payload, completion: nil)
    }

    public func cancel(reason: CloseReason = .cancelled) {
        queue.async { self.close(reason) }
    }

    /// 发送一条明文拒绝帧后关闭（仅握手前）。
    public func reject(_ code: String) {
        queue.async {
            self.sendRaw(type: .reject, payload: Data(code.utf8))
            self.queue.asyncAfter(deadline: .now() + 0.3) { self.close(.rejected(code)) }
        }
    }

    // MARK: - 内部

    private func sendSealed(type: FrameType, payload: Data, completion: (() -> Void)?) {
        sendLock.lock()
        defer { sendLock.unlock() }
        guard let cipher, !closed, let sealed = try? cipher.seal(payload, type: type.rawValue) else { return }
        nw.send(content: FrameCodec.encode(type: type.rawValue, payload: sealed), completion: .contentProcessed { _ in completion?() })
    }

    private func sendRaw(type: FrameType, payload: Data) {
        nw.send(content: FrameCodec.encode(type: type.rawValue, payload: payload), completion: .contentProcessed { _ in })
    }

    private func receiveFrame() {
        nw.receive(minimumIncompleteLength: FrameCodec.headerSize, maximumLength: FrameCodec.headerSize) { [weak self] data, _, complete, error in
            guard let self, !closed else { return }
            guard let data, data.count == FrameCodec.headerSize else {
                return close(error.map { .failed(Self.describe($0)) } ?? .closed)
            }
            let limit = cipher == nil ? FrameCodec.maxHandshakePayload : FrameCodec.maxPayload
            guard let (type, length) = try? FrameCodec.parseHeader(data, limit: limit) else { return close(.failed("帧格式错误")) }
            if length == 0 {
                handle(type: type, payload: Data())
                if !complete { receiveFrame() } else { close(.closed) }
                return
            }
            nw.receive(minimumIncompleteLength: length, maximumLength: length) { [weak self] body, _, complete, error in
                guard let self, !closed else { return }
                guard let body, body.count == length else {
                    return close(error.map { .failed(Self.describe($0)) } ?? .closed)
                }
                handle(type: type, payload: body)
                if closed { return }
                if complete { close(.closed) } else { receiveFrame() }
            }
        }
    }

    private func handle(type raw: UInt8, payload: Data) {
        guard let type = FrameType(rawValue: raw) else {
            // 新版本才有的加密帧：解密以推进计数器，然后丢弃。
            if FrameType.isSealed(raw), let cipher {
                if (try? cipher.open(payload, type: raw)) == nil { close(.failed("数据校验失败")) }
            }
            return
        }
        do {
            switch (type, role) {
            case (.reject, _):
                close(.rejected(String(decoding: payload.prefix(64), as: UTF8.self)))
            case (.clientHello, .server(let macID, let lookup)) where serverHandshake == nil && cipher == nil:
                let hello = try ClientHello.decode(payload)
                peerHello = hello
                switch lookup(hello) {
                case .failure(let reason):
                    if case .rejected(let code) = reason { reject(code) } else { reject(RejectReason.unknownDevice) }
                case .success(let key):
                    let hs = try ServerHandshake(clientHelloBytes: payload, macID: macID) { _ in key }
                    serverHandshake = hs
                    sendRaw(type: .serverHello, payload: hs.serverHelloBytes)
                }
            case (.clientFinish, .server) where cipher == nil:
                guard let hs = serverHandshake else { throw HandshakeError.malformed }
                cipher = try hs.finish(clientFinish: payload)
                becameReady()
            case (.serverHello, .client(let hs)) where cipher == nil:
                let result = try hs.handle(serverHello: payload)
                peerMacID = result.macID
                sendRaw(type: .clientFinish, payload: result.finish)
                cipher = result.cipher
                becameReady()
            case (.control, _):
                guard let cipher else { throw HandshakeError.malformed }
                let plain = try cipher.open(payload, type: raw)
                // 解密成功但无法解析：对端版本更新或更旧，忽略该消息而不是断开。
                guard let message = try? MessageCoding.decode(plain) else { return }
                if let onControl, pendingControl.isEmpty { onControl(message) } else { pendingControl.append(message); flushPending() }
            case (.audio, _):
                guard let cipher else { throw HandshakeError.malformed }
                let plain = try cipher.open(payload, type: raw)
                onAudio?(plain)
            case (.video, _):
                guard let cipher else { throw HandshakeError.malformed }
                // 先解密再分发：即使没挂处理器也要推进接收计数器，否则后续帧全部校验失败。
                let plain = try cipher.open(payload, type: raw)
                onVideo?(plain)
            default:
                throw HandshakeError.malformed
            }
        } catch {
            if cipher == nil, case .server = role { reject(RejectReason.badHandshake) } else { close(.failed("数据校验失败")) }
        }
    }

    private func flushPending() {
        guard let onControl, !closed else { return }
        let messages = pendingControl
        pendingControl.removeAll()
        messages.forEach(onControl)
    }

    private func becameReady() {
        timeoutWork?.cancel()
        onReady?(self)
    }

    private func close(_ reason: CloseReason, cancel: Bool = true) {
        guard !closed else { return }
        closed = true
        timeoutWork?.cancel()
        if cancel { nw.cancel() }
        let handler = onClose
        onReady = nil; onControl = nil; onVideo = nil; onAudio = nil; onClose = nil
        handler?(reason)
    }

    static func describe(_ e: NWError) -> String {
        switch e {
        case .posix(let code):
            switch code {
            case .ECONNREFUSED: "对方拒绝连接（伴侣程序没在运行？）"
            case .ETIMEDOUT: "连接超时"
            case .EHOSTUNREACH, .ENETUNREACH: "网络不可达"
            case .ECONNRESET: "连接被重置"
            default: "\(code)"
            }
        default: e.localizedDescription
        }
    }
}
