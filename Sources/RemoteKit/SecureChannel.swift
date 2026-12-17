import CryptoKit
import Foundation

public enum HandshakeError: Error, Equatable {
    case unsupportedVersion(UInt8)
    case unknownKey
    case badConfirmation
    case malformed
}

public enum HandshakeMode: UInt8, Sendable {
    case normal = 0
    case pair = 1
}

public struct ClientHello: Equatable {
    public static let version: UInt8 = 1
    public var mode: HandshakeMode
    /// 设备的长期标识。
    public var deviceID: UUID
    /// 服务端据此查 PSK：常规模式等于 deviceID，配对模式为一次性配对 ID。
    public var keyID: UUID
    public var ephemeral: Data
    public var nonce: Data
    public var deviceName: String

    public func encode() -> Data {
        var w = BinaryWriter()
        w.u8(Self.version)
        w.u8(mode.rawValue)
        w.uuid(deviceID)
        w.uuid(keyID)
        w.bytes(ephemeral)
        w.bytes(nonce)
        w.shortBytes(Data(deviceName.utf8.prefix(200)))
        return w.data
    }

    public static func decode(_ data: Data) throws -> ClientHello {
        var r = BinaryReader(data)
        let version = try r.u8()
        guard version == Self.version else { throw HandshakeError.unsupportedVersion(version) }
        guard let mode = HandshakeMode(rawValue: try r.u8()) else { throw HandshakeError.malformed }
        let hello = ClientHello(mode: mode, deviceID: try r.uuid(), keyID: try r.uuid(),
                                ephemeral: try r.bytes(32), nonce: try r.bytes(32),
                                deviceName: String(decoding: try r.shortBytes(), as: UTF8.self))
        guard r.remaining == 0 else { throw HandshakeError.malformed }
        return hello
    }
}

public struct ServerHello: Equatable {
    public var ephemeral: Data
    public var nonce: Data
    public var macID: UUID
    public var confirm: Data

    var transcriptPart: Data {
        var w = BinaryWriter()
        w.bytes(ephemeral)
        w.bytes(nonce)
        w.uuid(macID)
        return w.data
    }

    public func encode() -> Data { transcriptPart + confirm }

    public static func decode(_ data: Data) throws -> ServerHello {
        var r = BinaryReader(data)
        let hello = ServerHello(ephemeral: try r.bytes(32), nonce: try r.bytes(32), macID: try r.uuid(), confirm: try r.bytes(32))
        guard r.remaining == 0 else { throw HandshakeError.malformed }
        return hello
    }
}

enum KeySchedule {
    struct Keys {
        var clientToServer: SymmetricKey
        var serverToClient: SymmetricKey
        var confirm: SymmetricKey
    }

    static func transcript(clientHello: Data, serverPart: Data) -> Data {
        Data(SHA256.hash(data: clientHello + serverPart))
    }

    static func derive(shared: SharedSecret, psk: SymmetricKey, transcript: Data) -> Keys {
        var ikm = Data()
        shared.withUnsafeBytes { ikm.append(contentsOf: $0) }
        psk.withUnsafeBytes { ikm.append(contentsOf: $0) }
        let okm = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: ikm), salt: Data("MacRemote-v1".utf8),
                                        info: transcript, outputByteCount: 96)
        let bytes = okm.withUnsafeBytes { Data($0) }
        return Keys(clientToServer: SymmetricKey(data: bytes[0 ..< 32]),
                    serverToClient: SymmetricKey(data: bytes[32 ..< 64]),
                    confirm: SymmetricKey(data: bytes[64 ..< 96]))
    }

    static func confirmation(_ keys: Keys, transcript: Data, label: String) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: transcript + Data(label.utf8), using: keys.confirm))
    }
}

public func randomBytes(_ count: Int) -> Data {
    SymmetricKey(size: SymmetricKeySize(bitCount: count * 8)).withUnsafeBytes { Data($0) }
}

/// 客户端（iPhone）一侧的握手。
public final class ClientHandshake {
    public let hello: ClientHello
    public let helloBytes: Data
    private let privateKey = Curve25519.KeyAgreement.PrivateKey()
    private let psk: SymmetricKey

    public init(mode: HandshakeMode, deviceID: UUID, keyID: UUID, deviceName: String, psk: Data) {
        self.psk = SymmetricKey(data: psk)
        hello = ClientHello(mode: mode, deviceID: deviceID, keyID: keyID,
                            ephemeral: privateKey.publicKey.rawRepresentation, nonce: randomBytes(32), deviceName: deviceName)
        helloBytes = hello.encode()
    }

    /// 校验服务端确认码，返回 ClientFinish 负载与会话加密器。
    public func handle(serverHello data: Data) throws -> (finish: Data, cipher: SessionCipher, macID: UUID) {
        let server = try ServerHello.decode(data)
        let peer = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: server.ephemeral)
        let shared = try privateKey.sharedSecretFromKeyAgreement(with: peer)
        let transcript = KeySchedule.transcript(clientHello: helloBytes, serverPart: server.transcriptPart)
        let keys = KeySchedule.derive(shared: shared, psk: psk, transcript: transcript)
        let expected = KeySchedule.confirmation(keys, transcript: transcript, label: "server")
        guard constantTimeEqual(expected, server.confirm) else { throw HandshakeError.badConfirmation }
        let finish = KeySchedule.confirmation(keys, transcript: transcript, label: "client")
        return (finish, SessionCipher(send: keys.clientToServer, receive: keys.serverToClient), server.macID)
    }
}

/// 服务端（Mac）一侧的握手：收到 ClientHello 后生成 ServerHello，等 ClientFinish 校验。
public struct ServerHandshake {
    public let clientHello: ClientHello
    public let serverHelloBytes: Data
    private let keys: KeySchedule.Keys
    private let transcript: Data

    public init(clientHelloBytes: Data, macID: UUID, lookup: (ClientHello) -> Data?) throws {
        let hello = try ClientHello.decode(clientHelloBytes)
        guard let psk = lookup(hello) else { throw HandshakeError.unknownKey }
        let privateKey = Curve25519.KeyAgreement.PrivateKey()
        let peer = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: hello.ephemeral)
        let shared = try privateKey.sharedSecretFromKeyAgreement(with: peer)
        var server = ServerHello(ephemeral: privateKey.publicKey.rawRepresentation, nonce: randomBytes(32), macID: macID, confirm: Data())
        transcript = KeySchedule.transcript(clientHello: clientHelloBytes, serverPart: server.transcriptPart)
        keys = KeySchedule.derive(shared: shared, psk: SymmetricKey(data: psk), transcript: transcript)
        server.confirm = KeySchedule.confirmation(keys, transcript: transcript, label: "server")
        clientHello = hello
        serverHelloBytes = server.encode()
    }

    public func finish(clientFinish: Data) throws -> SessionCipher {
        let expected = KeySchedule.confirmation(keys, transcript: transcript, label: "client")
        guard constantTimeEqual(expected, clientFinish) else { throw HandshakeError.badConfirmation }
        return SessionCipher(send: keys.serverToClient, receive: keys.clientToServer)
    }
}

func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
    guard a.count == b.count else { return false }
    return zip(a, b).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
}

/// 每方向一个计数器作隐式 nonce；TCP 保序，任何重放、删改、乱序都会解密失败。
public final class SessionCipher {
    public static let overhead = 16
    private let sendKey: SymmetricKey
    private let receiveKey: SymmetricKey
    private var sendCounter: UInt64 = 0
    private var receiveCounter: UInt64 = 0

    init(send: SymmetricKey, receive: SymmetricKey) {
        sendKey = send
        receiveKey = receive
    }

    /// 调用方须保证 seal 的顺序与发送顺序一致。
    public func seal(_ plaintext: Data, type: UInt8) throws -> Data {
        let box = try ChaChaPoly.seal(plaintext, using: sendKey, nonce: Self.nonce(sendCounter), authenticating: Data([type]))
        sendCounter += 1
        return Data(box.ciphertext) + box.tag
    }

    public func open(_ data: Data, type: UInt8) throws -> Data {
        guard data.count >= Self.overhead else { throw BinaryError.truncated }
        let box = try ChaChaPoly.SealedBox(nonce: Self.nonce(receiveCounter), ciphertext: data.dropLast(Self.overhead),
                                           tag: data.suffix(Self.overhead))
        let plain = try ChaChaPoly.open(box, using: receiveKey, authenticating: Data([type]))
        receiveCounter += 1
        return plain
    }

    private static func nonce(_ counter: UInt64) -> ChaChaPoly.Nonce {
        var w = BinaryWriter()
        w.u32(0)
        w.u64(counter)
        return try! ChaChaPoly.Nonce(data: w.data)
    }
}
