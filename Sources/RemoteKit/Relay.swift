import CryptoKit
import Foundation
import Network

/// 外网中继协议（与 Relay/macremote_relay.py 对应）。中继只转发字节，端到端加密不变。
public enum RelayProtocol {
    public static let magic = Data("MRR1".utf8)
    public static let hostControl: UInt8 = 1
    public static let hostData: UInt8 = 2
    public static let phone: UInt8 = 3
    public static let defaultPort: UInt16 = 47421

    public enum Status: UInt8, Sendable {
        case ok = 0, badAuth = 1, offline = 2, timeout = 3, badProtocol = 4

        public var message: String {
            switch self {
            case .ok: "已接通"
            case .badAuth: "中继口令不正确"
            case .offline: "Mac 没有连上中继（伴侣程序未运行或未开启外网中继）"
            case .timeout: "等待 Mac 响应超时"
            case .badProtocol: "中继协议错误"
            }
        }
    }

    public static func controlProof(token: String, nonce: Data, macID: UUID) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: nonce + macID.data, using: SymmetricKey(data: Data(token.utf8))))
    }

    public static func dataProof(token: String, connID: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data("data".utf8) + connID, using: SymmetricKey(data: Data(token.utf8))))
    }

    /// 解析 "host:port"、"host"、"[v6]:port"。
    public static func parse(_ s: String) -> (host: String, port: UInt16)? {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return nil }
        if t.hasPrefix("["), let end = t.firstIndex(of: "]") {
            let host = String(t[t.index(after: t.startIndex) ..< end])
            let rest = t[t.index(after: end)...]
            let port = rest.hasPrefix(":") ? UInt16(rest.dropFirst()) : defaultPort
            return port.map { (host, $0) }
        }
        let parts = t.split(separator: ":")
        if parts.count == 2 { return UInt16(parts[1]).map { (String(parts[0]), $0) } }
        if parts.count == 1 { return (t, defaultPort) }
        return (t, defaultPort)  // 裸 IPv6
    }

    public static func endpoint(_ s: String) -> NWEndpoint? {
        guard let (host, port) = parse(s), let p = NWEndpoint.Port(rawValue: port) else { return nil }
        return .hostPort(host: NWEndpoint.Host(host), port: p)
    }
}

/// 读满 n 字节。
func receiveExactly(_ nw: NWConnection, _ n: Int, _ done: @escaping (Data?) -> Void) {
    nw.receive(minimumIncompleteLength: n, maximumLength: n) { data, _, _, _ in
        done(data?.count == n ? data : nil)
    }
}

/// 手机端：经中继连某台 Mac。连接已就绪并收到“接通”后回调；nw 的回调队列为传入的 queue。
public final class RelayDialer: @unchecked Sendable {
    public static func dial(_ address: String, macID: UUID, queue: DispatchQueue,
                            completion: @escaping (Result<NWConnection, Error>) -> Void) -> NWConnection? {
        guard let endpoint = RelayProtocol.endpoint(address) else { return nil }
        let nw = NWConnection(to: endpoint, using: ConnectionParameters.tcp())
        var finished = false
        func finish(_ r: Result<NWConnection, Error>) {
            guard !finished else { return }
            finished = true
            if case .failure = r { nw.cancel() }
            completion(r)
        }
        nw.stateUpdateHandler = { state in
            switch state {
            case .ready:
                nw.stateUpdateHandler = { s in
                    if case .failed(let e) = s { finish(.failure(e)) }
                }
                nw.send(content: RelayProtocol.magic + Data([RelayProtocol.phone]) + macID.data, completion: .contentProcessed { _ in })
                receiveExactly(nw, 1) { d in
                    guard let d, let status = RelayProtocol.Status(rawValue: d[d.startIndex]) else {
                        return finish(.failure(CloseReason.failed("中继无响应")))
                    }
                    status == .ok ? finish(.success(nw)) : finish(.failure(CloseReason.failed(status.message)))
                }
            case .failed(let e), .waiting(let e):
                finish(.failure(e))
            default:
                break
            }
        }
        nw.start(queue: queue)
        return nw
    }
}

/// Mac 端：常驻中继的控制连接；有手机来时建数据连接并交给 onIncoming。自动重连。
public final class RelayAgent: @unchecked Sendable {
    public enum State: Equatable, Sendable {
        case disabled
        case connecting
        case online
        case failed(String)

        public var label: String {
            switch self {
            case .disabled: "未开启"
            case .connecting: "正在连接中继…"
            case .online: "已连上中继"
            case .failed(let m): m
            }
        }
    }

    public let address: String
    private let token: String
    private let macID: UUID
    private let queue = DispatchQueue(label: "relay.agent")
    private var control: NWConnection?
    private var heartbeat: DispatchSourceTimer?
    private var stopped = false
    private var retryDelay: TimeInterval = 1
    private var lastPong = Date()
    public var onState: ((State) -> Void)?
    /// 数据连接已接通（已启动、已就绪），回调所在队列即 nw 的队列。
    public var onIncoming: ((NWConnection, DispatchQueue) -> Void)?

    public init(address: String, token: String, macID: UUID) {
        self.address = address
        self.token = token
        self.macID = macID
    }

    public func start() { queue.async { self.stopped = false; self.connect() } }

    public func stop() {
        queue.async {
            self.stopped = true
            self.teardown()
            self.onState?(.disabled)
        }
    }

    private func teardown() {
        heartbeat?.cancel()
        heartbeat = nil
        control?.stateUpdateHandler = nil
        control?.cancel()
        control = nil
    }

    private func fail(_ message: String, retry: Bool = true) {
        teardown()
        onState?(.failed(message))
        guard retry, !stopped else { return }
        let delay = retryDelay
        retryDelay = min(retryDelay * 2, 30)
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, !stopped, control == nil else { return }
            connect()
        }
    }

    private func connect() {
        guard let endpoint = RelayProtocol.endpoint(address) else { return fail("中继地址格式不对", retry: false) }
        onState?(.connecting)
        let nw = NWConnection(to: endpoint, using: ConnectionParameters.tcp())
        control = nw
        nw.stateUpdateHandler = { [weak self] state in
            guard let self, control === nw else { return }
            switch state {
            case .ready: authenticate(nw)
            case .failed(let e), .waiting(let e): fail("连不上中继：\(e.localizedDescription)")
            default: break
            }
        }
        nw.start(queue: queue)
    }

    private func authenticate(_ nw: NWConnection) {
        nw.send(content: RelayProtocol.magic + Data([RelayProtocol.hostControl]) + macID.data, completion: .contentProcessed { _ in })
        receiveExactly(nw, 16) { [weak self] nonce in
            guard let self, control === nw else { return }
            guard let nonce else { return fail("中继无响应") }
            nw.send(content: RelayProtocol.controlProof(token: token, nonce: nonce, macID: macID), completion: .contentProcessed { _ in })
            receiveExactly(nw, 1) { [weak self] d in
                guard let self, control === nw else { return }
                guard let d, let status = RelayProtocol.Status(rawValue: d[d.startIndex]) else { return fail("中继无响应") }
                guard status == .ok else { return fail(status.message, retry: status != .badAuth) }
                retryDelay = 1
                lastPong = Date()
                onState?(.online)
                startHeartbeat(nw)
                readControl(nw)
            }
        }
    }

    private func startHeartbeat(_ nw: NWConnection) {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 25, repeating: 25)
        t.setEventHandler { [weak self] in
            guard let self, control === nw else { return }
            if Date().timeIntervalSince(lastPong) > 70 { return fail("中继心跳超时") }
            nw.send(content: Data([0x02]), completion: .contentProcessed { _ in })
        }
        t.resume()
        heartbeat = t
    }

    private func readControl(_ nw: NWConnection) {
        receiveExactly(nw, 1) { [weak self] d in
            guard let self, control === nw else { return }
            guard let d else { return fail("与中继的连接断开") }
            switch d[d.startIndex] {
            case 0x01:
                receiveExactly(nw, 16) { [weak self] cid in
                    guard let self, control === nw else { return }
                    guard let cid else { return fail("与中继的连接断开") }
                    openData(cid)
                    readControl(nw)
                }
            case 0x03:
                lastPong = Date()
                readControl(nw)
            default:
                fail("中继协议错误")
            }
        }
    }

    private func openData(_ connID: Data) {
        guard let endpoint = RelayProtocol.endpoint(address) else { return }
        let q = DispatchQueue(label: "relay.data", qos: .userInteractive)
        let nw = NWConnection(to: endpoint, using: ConnectionParameters.tcp())
        let header = RelayProtocol.magic + Data([RelayProtocol.hostData]) + macID.data + connID
            + RelayProtocol.dataProof(token: token, connID: connID)
        nw.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                nw.stateUpdateHandler = nil
                nw.send(content: header, completion: .contentProcessed { _ in })
                receiveExactly(nw, 1) { d in
                    guard let d, d[d.startIndex] == RelayProtocol.Status.ok.rawValue else { return nw.cancel() }
                    self?.onIncoming?(nw, q)
                }
            case .failed, .waiting:
                nw.cancel()
            default:
                break
            }
        }
        nw.start(queue: q)
    }
}
