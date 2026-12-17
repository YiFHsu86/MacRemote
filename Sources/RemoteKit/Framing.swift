import Foundation

public enum FrameType: UInt8 {
    case clientHello = 0x10
    case serverHello = 0x11
    case clientFinish = 0x12
    case reject = 0x1F
    case control = 0x20
    case video = 0x21
    case audio = 0x22

    /// 0x20 及以上都是握手后的加密帧。
    public static func isSealed(_ raw: UInt8) -> Bool { raw >= 0x20 }
}

public enum FrameCodec {
    public static let headerSize = 5
    public static let maxPayload = 32 * 1024 * 1024
    public static let maxHandshakePayload = 1024

    public static func encode(type: UInt8, payload: Data) -> Data {
        var w = BinaryWriter(capacity: headerSize + payload.count)
        w.u8(type)
        w.u32(UInt32(payload.count))
        w.bytes(payload)
        return w.data
    }

    public static func parseHeader(_ header: Data, limit: Int = maxPayload) throws -> (type: UInt8, length: Int) {
        var r = BinaryReader(header)
        let type = try r.u8()
        let length = Int(try r.u32())
        guard length <= limit else { throw BinaryError.invalid("帧过长：\(length) 字节") }
        return (type, length)
    }
}

/// 流式拆帧：喂入任意切分的字节，取出完整帧。
public struct FrameDecoder {
    private var buffer = Data()
    public var limit: Int

    public init(limit: Int = FrameCodec.maxPayload) { self.limit = limit }

    public mutating func append(_ data: Data) { buffer.append(data) }

    public mutating func next() throws -> (type: UInt8, payload: Data)? {
        guard buffer.count >= FrameCodec.headerSize else { return nil }
        let (type, length) = try FrameCodec.parseHeader(buffer.prefix(FrameCodec.headerSize), limit: limit)
        guard buffer.count >= FrameCodec.headerSize + length else { return nil }
        let start = buffer.startIndex + FrameCodec.headerSize
        let payload = buffer.subdata(in: start ..< start + length)
        buffer = Data(buffer[(start + length)...])
        return (type, payload)
    }
}
