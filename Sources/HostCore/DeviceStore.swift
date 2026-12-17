#if os(macOS)
import Foundation
import RemoteKit

public struct PairedDevice: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var pairedAt: Date
    public var lastSeen: Date?
}

/// Mac 端持久化：本机身份 + 已配对设备与其长期密钥。线程安全。
public protocol DeviceStore: AnyObject, Sendable {
    var macID: UUID { get }
    func devices() -> [PairedDevice]
    func key(for id: UUID) -> Data?
    func add(_ device: PairedDevice, key: Data)
    func remove(_ id: UUID)
    func touch(_ id: UUID)
}

/// 正式使用：设备列表存 UserDefaults，密钥存登录钥匙串。
public final class KeychainDeviceStore: DeviceStore, @unchecked Sendable {
    private let defaults = UserDefaults.standard
    private let keychain = KeychainStore(service: "com.ifanhsu.macremote.host.devices")
    private let lock = NSLock()
    public let macID: UUID

    public init() {
        if let s = defaults.string(forKey: "macID"), let id = UUID(uuidString: s) {
            macID = id
        } else {
            macID = UUID()
            defaults.set(macID.uuidString, forKey: "macID")
        }
    }

    public func devices() -> [PairedDevice] {
        lock.lock(); defer { lock.unlock() }
        return load()
    }

    public func key(for id: UUID) -> Data? {
        lock.lock(); defer { lock.unlock() }
        guard load().contains(where: { $0.id == id }) else { return nil }
        return keychain.get(id.uuidString)
    }

    public func add(_ device: PairedDevice, key: Data) {
        lock.lock(); defer { lock.unlock() }
        keychain.set(key, for: device.id.uuidString)
        save(load().filter { $0.id != device.id } + [device])
    }

    public func remove(_ id: UUID) {
        lock.lock(); defer { lock.unlock() }
        keychain.delete(id.uuidString)
        save(load().filter { $0.id != id })
    }

    public func touch(_ id: UUID) {
        lock.lock(); defer { lock.unlock() }
        save(load().map { var d = $0; if d.id == id { d.lastSeen = Date() }; return d })
    }

    private func load() -> [PairedDevice] {
        defaults.data(forKey: "pairedDevices").flatMap { try? JSONDecoder().decode([PairedDevice].self, from: $0) } ?? []
    }

    private func save(_ list: [PairedDevice]) {
        defaults.set(try? JSONEncoder().encode(list), forKey: "pairedDevices")
    }
}

/// 无界面测试模式：整份存一个 0600 的 JSON 文件，不碰钥匙串。
public final class FileDeviceStore: DeviceStore, @unchecked Sendable {
    private struct Content: Codable {
        var macID: UUID
        var devices: [PairedDevice]
        var keys: [UUID: Data]
    }

    private let url: URL
    private let lock = NSLock()
    private var content: Content
    public var macID: UUID { content.macID }

    public init(directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        url = directory.appendingPathComponent("host-store.json")
        content = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(Content.self, from: $0) }
            ?? Content(macID: UUID(), devices: [], keys: [:])
        persist()
    }

    public func devices() -> [PairedDevice] { lock.withLock { content.devices } }
    public func key(for id: UUID) -> Data? { lock.withLock { content.keys[id] } }

    public func add(_ device: PairedDevice, key: Data) {
        lock.withLock {
            content.devices = content.devices.filter { $0.id != device.id } + [device]
            content.keys[device.id] = key
            persist()
        }
    }

    public func remove(_ id: UUID) {
        lock.withLock {
            content.devices.removeAll { $0.id == id }
            content.keys[id] = nil
            persist()
        }
    }

    public func touch(_ id: UUID) {
        lock.withLock {
            content.devices = content.devices.map { var d = $0; if d.id == id { d.lastSeen = Date() }; return d }
            persist()
        }
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(content) else { return }
        try? data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
#endif
