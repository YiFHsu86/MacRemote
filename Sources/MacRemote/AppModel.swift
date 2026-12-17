#if os(iOS)
import Network
import RemoteKit
import SwiftUI
import UIKit

struct SavedMac: Codable, Identifiable, Hashable {
    var id: UUID
    var name: String
    /// Mac 下发的地址（自动更新）。
    var addresses: [String]
    /// 用户手填的地址（VPN、域名等）。
    var customAddresses: [String] = []
    var port: UInt16
    /// 外网中继地址（Mac 下发或手填）。
    var relay: String?
    var lastConnected: Date?
    var lastRoute: String?

    var allAddresses: [String] {
        var seen = Set<String>()
        return (customAddresses + addresses).filter { seen.insert($0).inserted }
    }

    var routeSummary: String {
        var kinds = Set(allAddresses.map { NetworkInfo.classify($0) })
        if relay?.isEmpty == false { kinds.insert(.relay) }
        return [AddressKind.lan, .tailscale, .other, .relay].filter(kinds.contains).map(\.label).joined(separator: " · ")
    }
}

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var macs: [SavedMac] = []
    @Published var session: Session?
    @Published var alert: String?

    @AppStorage("autoConnect") var autoConnect = true
    @AppStorage("lastMacID") private var lastMacID = ""

    let deviceID: UUID
    let deviceName = UIDevice.current.name
    let keychain = KeychainStore(service: "com.ifanhsu.macremote.keys")
    let browser = BonjourBrowser()
    private var didAutoConnect = false

    init() {
        if let s = UserDefaults.standard.string(forKey: "deviceID"), let id = UUID(uuidString: s) {
            deviceID = id
        } else {
            deviceID = UUID()
            UserDefaults.standard.set(deviceID.uuidString, forKey: "deviceID")
        }
        macs = (UserDefaults.standard.data(forKey: "macs").flatMap { try? JSONDecoder().decode([SavedMac].self, from: $0) } ?? [])
            .filter { keychain.get($0.id.uuidString) != nil }
        browser.start()
    }

    private func persist() {
        UserDefaults.standard.set(try? JSONEncoder().encode(macs), forKey: "macs")
    }

    func mac(_ id: UUID) -> SavedMac? { macs.first { $0.id == id } }

    func upsert(_ mac: SavedMac) {
        if let i = macs.firstIndex(where: { $0.id == mac.id }) { macs[i] = mac } else { macs.append(mac) }
        persist()
    }

    func forget(_ mac: SavedMac) {
        if session?.macID == mac.id { closeSession() }
        keychain.delete(mac.id.uuidString)
        macs.removeAll { $0.id == mac.id }
        persist()
    }

    // MARK: 连接

    func handle(url: URL) {
        guard let link = PairingLink(url: url) else { return alert = "不是有效的 MacRemote 配对链接" }
        pair(link)
    }

    func pair(_ link: PairingLink) {
        closeSession()
        let s = Session(model: self, target: .pair(link))
        session = s
        s.start()
    }

    func connect(_ mac: SavedMac) {
        if let s = session, s.macID == mac.id {
            if s.state != .connected { s.retryNow() }
            return
        }
        closeSession()
        guard keychain.get(mac.id.uuidString) != nil else { return alert = "缺少这台 Mac 的密钥，请重新扫码配对" }
        let s = Session(model: self, target: .saved(mac))
        session = s
        s.start()
    }

    func closeSession() {
        session?.stop()
        session = nil
    }

    func autoConnectIfNeeded() {
        guard !didAutoConnect, session == nil else { return }
        // 测试用：simctl launch … -MRPairLink "macremote://pair?…"（仅启动参数，不持久化）
        if let s = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)["MRPairLink"] as? String,
           let link = PairingLink(string: s), !macs.contains(where: { $0.id == link.macID }) {
            didAutoConnect = true
            return pair(link)
        }
        guard autoConnect else { return }
        didAutoConnect = true
        if let mac = macs.first(where: { $0.id.uuidString == lastMacID }) ?? (macs.count == 1 ? macs.first : nil) { connect(mac) }
    }

    // MARK: 会话回调

    func paired(_ accepted: PairAccepted, link: PairingLink) -> SavedMac {
        keychain.set(accepted.deviceKey, for: accepted.macID.uuidString)
        var mac = mac(accepted.macID) ?? SavedMac(id: accepted.macID, name: accepted.macName, addresses: link.addresses, port: link.port)
        mac.name = accepted.macName
        mac.addresses = link.addresses
        mac.port = link.port
        if let r = link.relay { mac.relay = r }
        upsert(mac)
        return mac
    }

    func connected(_ macID: UUID, route: String, info: HostInfo?) {
        guard var mac = mac(macID) else { return }
        mac.lastConnected = Date()
        mac.lastRoute = route
        if let info {
            mac.name = info.name
            if !info.addresses.isEmpty { mac.addresses = info.addresses }
            mac.port = info.port
            if let r = info.relay { mac.relay = r }
        }
        upsert(mac)
        lastMacID = macID.uuidString
    }
}

/// 局域网发现：按 TXT 里的 Mac ID 记录 Bonjour 端点，DHCP 换了地址也能连。
final class BonjourBrowser: @unchecked Sendable {
    private var browser: NWBrowser?
    private let lock = NSLock()
    private var found: [UUID: NWEndpoint] = [:]

    func start() {
        guard browser == nil else { return }
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: "_macremote._tcp", domain: nil), using: NWParameters())
        b.browseResultsChangedHandler = { [weak self] results, _ in
            var map: [UUID: NWEndpoint] = [:]
            for r in results {
                if case .bonjour(let txt) = r.metadata, let s = txt["id"], let id = UUID(uuidString: s) { map[id] = r.endpoint }
            }
            self?.lock.withLock { self?.found = map }
        }
        b.start(queue: DispatchQueue(label: "bonjour"))
        browser = b
    }

    func endpoint(for id: UUID) -> NWEndpoint? { lock.withLock { found[id] } }
}
#endif
