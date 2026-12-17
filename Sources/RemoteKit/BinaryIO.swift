import Foundation

public enum BinaryError: Error, Equatable {
    case truncated
    case invalid(String)
}

public struct BinaryWriter {
    public private(set) var data = Data()

    public init(capacity: Int = 64) { data.reserveCapacity(capacity) }

    public mutating func u8(_ v: UInt8) { data.append(v) }
    public mutating func u16(_ v: UInt16) { append(v.bigEndian) }
    public mutating func u32(_ v: UInt32) { append(v.bigEndian) }
    public mutating func u64(_ v: UInt64) { append(v.bigEndian) }
    public mutating func bytes(_ d: Data) { data.append(d) }
    public mutating func uuid(_ u: UUID) { data.append(u.data) }

    public mutating func shortBytes(_ d: Data) {
        precondition(d.count <= Int(UInt16.max))
        u16(UInt16(d.count))
        data.append(d)
    }

    private mutating func append<T: FixedWidthInteger>(_ v: T) {
        withUnsafeBytes(of: v) { data.append(contentsOf: $0) }
    }
}

public struct BinaryReader {
    private let data: Data
    private var offset: Int

    public init(_ data: Data) {
        self.data = data
        self.offset = data.startIndex
    }

    public var remaining: Int { data.endIndex - offset }

    public mutating func u8() throws -> UInt8 { try bytes(1).first! }
    public mutating func u16() throws -> UInt16 { try integer() }
    public mutating func u32() throws -> UInt32 { try integer() }
    public mutating func u64() throws -> UInt64 { try integer() }

    public mutating func bytes(_ n: Int) throws -> Data {
        guard n >= 0, remaining >= n else { throw BinaryError.truncated }
        let d = data.subdata(in: offset ..< offset + n)
        offset += n
        return d
    }

    public mutating func uuid() throws -> UUID { UUID(data: try bytes(16))! }
    public mutating func shortBytes() throws -> Data { try bytes(Int(try u16())) }
    public mutating func rest() -> Data { (try? bytes(remaining)) ?? Data() }

    private mutating func integer<T: FixedWidthInteger>() throws -> T {
        let d = try bytes(MemoryLayout<T>.size)
        return d.reduce(T(0)) { ($0 << 8) | T($1) }
    }
}

public extension UUID {
    var data: Data { withUnsafeBytes(of: uuid) { Data($0) } }

    init?(data: Data) {
        guard data.count == 16 else { return nil }
        var u: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        withUnsafeMutableBytes(of: &u) { $0.copyBytes(from: data) }
        self.init(uuid: u)
    }
}

public extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    init?(base64URL s: String) {
        var b = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b.count % 4 != 0 { b.append("=") }
        self.init(base64Encoded: b)
    }
}
