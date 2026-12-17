import Foundation

/// 二维码里的配对信息：`macremote://pair?...`。含一次性密钥，只在配对窗口内有效。
public struct PairingLink: Equatable, Sendable {
    public static let scheme = "macremote"
    public var macID: UUID
    public var macName: String
    public var addresses: [String]
    public var port: UInt16
    public var pairingID: UUID
    public var secret: Data
    /// 外网中继地址（可选）。
    public var relay: String?

    public init(macID: UUID, macName: String, addresses: [String], port: UInt16, pairingID: UUID, secret: Data, relay: String? = nil) {
        self.macID = macID; self.macName = macName; self.addresses = addresses; self.port = port
        self.pairingID = pairingID; self.secret = secret; self.relay = relay
    }

    public var url: URL {
        var c = URLComponents()
        c.scheme = Self.scheme
        c.host = "pair"
        c.queryItems = [
            URLQueryItem(name: "v", value: "1"),
            URLQueryItem(name: "n", value: macName),
            URLQueryItem(name: "m", value: macID.data.base64URL),
            URLQueryItem(name: "a", value: addresses.joined(separator: ",")),
            URLQueryItem(name: "p", value: String(port)),
            URLQueryItem(name: "i", value: pairingID.data.base64URL),
            URLQueryItem(name: "k", value: secret.base64URL),
        ] + (relay.map { [URLQueryItem(name: "r", value: $0)] } ?? [])
        return c.url!
    }

    public init?(url: URL) {
        guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false), c.scheme == Self.scheme, c.host == "pair" else { return nil }
        var q: [String: String] = [:]
        c.queryItems?.forEach { q[$0.name] = $0.value }
        guard q["v"] == "1",
              let name = q["n"], let m = q["m"].flatMap(Data.init(base64URL:)).flatMap(UUID.init(data:)),
              let a = q["a"], let port = q["p"].flatMap(UInt16.init),
              let i = q["i"].flatMap(Data.init(base64URL:)).flatMap(UUID.init(data:)),
              let k = q["k"].flatMap(Data.init(base64URL:)), k.count == 32 else { return nil }
        self.init(macID: m, macName: name, addresses: a.split(separator: ",").map(String.init).filter { !$0.isEmpty },
                  port: port, pairingID: i, secret: k, relay: q["r"].flatMap { $0.isEmpty ? nil : $0 })
    }

    public init?(string: String) {
        guard let url = URL(string: string.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        self.init(url: url)
    }
}
