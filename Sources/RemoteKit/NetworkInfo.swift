import Foundation

public enum AddressKind: String, Sendable {
    case lan, tailscale, other, relay

    public var label: String {
        switch self {
        case .lan: "局域网"
        case .tailscale: "Tailscale"
        case .other: "手动地址"
        case .relay: "外网中继"
        }
    }
}

public enum NetworkInfo {
    public static func ipv4Octets(_ s: String) -> [Int]? {
        let parts = s.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4, parts.allSatisfy({ (0 ... 255).contains($0) }), s.split(separator: ".").count == 4 else { return nil }
        return parts
    }

    public static let relayLabel = "中继"

    public static func classify(_ host: String) -> AddressKind {
        if host.hasPrefix(relayLabel) { return .relay }
        if host.hasSuffix(".ts.net") { return .tailscale }
        if host.hasSuffix(".local") { return .lan }
        guard let o = ipv4Octets(host) else { return .other }
        if o[0] == 100 && (64 ... 127).contains(o[1]) { return .tailscale }
        if o[0] == 10 || (o[0] == 172 && (16 ... 31).contains(o[1])) || (o[0] == 192 && o[1] == 168) { return .lan }
        return .other
    }

    /// 本机可被访问的 IPv4 地址（排除回环与链路本地），Tailscale 地址排在局域网之后。
    public static func localIPv4Addresses() -> [String] {
        var result: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(ptr.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0,
                  let sa = ptr.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let s = String(cString: host)
            // 169.254/16 链路本地；198.18/15 是代理工具 TUN / Fake-IP 常用段，外部不可达。
            if s.hasPrefix("169.254.") || s.hasPrefix("198.18.") || s.hasPrefix("198.19.") || result.contains(s) { continue }
            result.append(s)
        }
        return result.sorted { rank($0) < rank($1) }
    }

    private static func rank(_ s: String) -> Int {
        switch classify(s) {
        case .lan: 0
        case .tailscale: 1
        case .other, .relay: 2
        }
    }
}
