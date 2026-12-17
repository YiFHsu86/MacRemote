import Foundation

public struct DisplayInfo: Codable, Hashable, Identifiable, Sendable {
    public var id: UInt32
    public var name: String
    /// 点（逻辑分辨率）。
    public var width: Int
    public var height: Int
    public var isMain: Bool

    public init(id: UInt32, name: String, width: Int, height: Int, isMain: Bool) {
        self.id = id; self.name = name; self.width = width; self.height = height; self.isMain = isMain
    }
}

public struct HostInfo: Codable, Equatable, Sendable {
    public var macID: UUID
    public var name: String
    public var version: String
    public var displays: [DisplayInfo]
    public var currentDisplayID: UInt32?
    public var inputAllowed: Bool
    public var screenPermission: Bool
    public var accessibilityPermission: Bool
    public var addresses: [String]
    public var port: UInt16
    // 0.2.0 起新增，均为可选以兼容旧版本。
    public var locked: Bool?
    public var virtualDisplayID: UInt32?
    public var clipboardSync: Bool?
    /// Mac 上装了“MacRemote 麦克风”驱动（0.5.0 起）。
    public var micAvailable: Bool?
    /// Mac 连着的外网中继地址（0.6.0 起），手机据此在外网连接。
    public var relay: String?

    public init(macID: UUID, name: String, version: String, displays: [DisplayInfo], currentDisplayID: UInt32?,
                inputAllowed: Bool, screenPermission: Bool, accessibilityPermission: Bool, addresses: [String], port: UInt16,
                locked: Bool? = nil, virtualDisplayID: UInt32? = nil, clipboardSync: Bool? = nil, micAvailable: Bool? = nil, relay: String? = nil) {
        self.macID = macID; self.name = name; self.version = version; self.displays = displays
        self.currentDisplayID = currentDisplayID; self.inputAllowed = inputAllowed; self.screenPermission = screenPermission
        self.accessibilityPermission = accessibilityPermission; self.addresses = addresses; self.port = port
        self.locked = locked; self.virtualDisplayID = virtualDisplayID; self.clipboardSync = clipboardSync
        self.micAvailable = micAvailable; self.relay = relay
    }
}

public struct StreamRequest: Codable, Equatable, Sendable {
    /// 画面长边上限（像素），短边按显示器比例。
    public var maxLongEdge: Int
    public var fps: Int
    public var displayID: UInt32?
    /// 请求一块按手机比例创建的虚拟显示器（0.2.0 起）。
    public var virtualDisplay: VirtualDisplaySpec?
    /// 客户端自己画光标：画面里不带光标，Mac 另发光标位置与形状（0.3.0 起）。
    public var localCursor: Bool?
    /// 把 Mac 的声音一起传过来（0.4.0 起）。
    public var audio: Bool?

    public init(maxLongEdge: Int, fps: Int, displayID: UInt32? = nil, virtualDisplay: VirtualDisplaySpec? = nil, localCursor: Bool? = nil,
                audio: Bool? = nil) {
        self.maxLongEdge = maxLongEdge; self.fps = fps; self.displayID = displayID; self.virtualDisplay = virtualDisplay
        self.localCursor = localCursor; self.audio = audio
    }
}

/// 虚拟显示器的逻辑尺寸（点）；HiDPI 时像素为 2 倍。
public struct VirtualDisplaySpec: Codable, Equatable, Sendable {
    public var width: Int
    public var height: Int
    public var hiDPI: Bool

    public init(width: Int, height: Int, hiDPI: Bool = true) {
        self.width = width; self.height = height; self.hiDPI = hiDPI
    }

    /// 等比缩放到宽 ≥ 800、高 ≥ 600（实测 macOS 不接受更小的 HiDPI 虚拟屏）、长边 ≤ 3840，宽高比限制在 3:1 内，取 8 的倍数。
    public var normalized: VirtualDisplaySpec {
        var w = Double(max(width, 1)), h = Double(max(height, 1))
        if w / h > 3 { w = h * 3 }
        if h / w > 3 { h = w * 3 }
        let up = max(800 / w, 600 / h)
        if up > 1 { w *= up; h *= up }
        if max(w, h) > 3840 { let k = 3840 / max(w, h); w *= k; h *= k }
        let r = { (v: Double) in max(8, Int(v.rounded()) / 8 * 8) }
        return VirtualDisplaySpec(width: r(w), height: r(h), hiDPI: hiDPI)
    }
}

/// 光标位置，按当前共享的显示器归一化到 0...1。
public struct CursorPosition: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var visible: Bool

    public init(x: Double, y: Double, visible: Bool) { self.x = x; self.y = y; self.visible = visible }
}

/// 光标形状：PNG 与热点，尺寸单位为 Mac 的点。
public struct CursorImage: Codable, Equatable, Sendable {
    public var png: Data
    public var hotX: Double
    public var hotY: Double
    public var width: Double
    public var height: Double

    public init(png: Data, hotX: Double, hotY: Double, width: Double, height: Double) {
        self.png = png; self.hotX = hotX; self.hotY = hotY; self.width = width; self.height = height
    }
}

public struct FileChunk: Codable, Equatable, Sendable {
    public static let size = 256 * 1024
    public static let window = 6
    public static let maxFileSize = 2 * 1024 * 1024 * 1024
    public var id: UUID
    public var name: String
    public var index: Int
    public var total: Int
    public var data: Data

    public init(id: UUID, name: String, index: Int, total: Int, data: Data) {
        self.id = id; self.name = name; self.index = index; self.total = total; self.data = data
    }
}

public struct AppEntry: Codable, Equatable, Identifiable, Sendable {
    /// .app 的完整路径，作为唯一标识。
    public var id: String
    public var name: String
    public var bundleID: String?
    public var running: Bool
    public var active: Bool
    public var icon: Data?

    public init(id: String, name: String, bundleID: String?, running: Bool, active: Bool, icon: Data?) {
        self.id = id; self.name = name; self.bundleID = bundleID; self.running = running; self.active = active; self.icon = icon
    }
}

public enum PowerAction: String, Codable, Sendable {
    /// 关闭显示器（若系统设置了“立即要求密码”则同时锁定）。
    case displaySleep
    /// 锁定屏幕（⌃⌘Q）。
    case lock
    /// 让 Mac 睡眠；之后无法远程唤醒。
    case sleep
    /// 唤醒显示器。
    case wake
}

public struct HostStats: Codable, Equatable, Sendable {
    public var fps: Double
    public var bitrateKbps: Double
    public var targetKbps: Double
    /// 采集 → 客户端确认的往返耗时（毫秒），含编码、两趟网络与客户端处理。
    public var latencyMs: Double
    public var encodeMs: Double
    public var width: Int
    public var height: Int
    public var codec: String
    public var dropped: Int

    public init(fps: Double, bitrateKbps: Double, targetKbps: Double, latencyMs: Double, encodeMs: Double,
                width: Int, height: Int, codec: String, dropped: Int) {
        self.fps = fps; self.bitrateKbps = bitrateKbps; self.targetKbps = targetKbps; self.latencyMs = latencyMs
        self.encodeMs = encodeMs; self.width = width; self.height = height; self.codec = codec; self.dropped = dropped
    }
}

public struct PairAccepted: Codable, Equatable, Sendable {
    public var macID: UUID
    public var macName: String
    public var deviceKey: Data

    public init(macID: UUID, macName: String, deviceKey: Data) {
        self.macID = macID; self.macName = macName; self.deviceKey = deviceKey
    }
}

public enum MouseButton: String, Codable, Sendable {
    case left, right, middle
}

public struct Modifiers: OptionSet, Codable, Hashable, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let command = Modifiers(rawValue: 1 << 0)
    public static let option = Modifiers(rawValue: 1 << 1)
    public static let control = Modifiers(rawValue: 1 << 2)
    public static let shift = Modifiers(rawValue: 1 << 3)
}

public enum InputEvent: Codable, Equatable, Sendable {
    /// 相对移动，单位为 Mac 显示器的点。
    case moveBy(dx: Double, dy: Double)
    /// 绝对位置，按当前显示器归一化到 0...1。
    case moveTo(x: Double, y: Double)
    case button(MouseButton, down: Bool, clickCount: Int, modifiers: Modifiers)
    /// 像素滚动，正 dy 让内容向下移（等同手指向下拖）。
    case scroll(dx: Double, dy: Double)
    case key(code: UInt16, down: Bool, modifiers: Modifiers)
    case text(String)
}

public enum ControlMessage: Codable, Equatable, Sendable {
    case hostInfo(HostInfo)
    case startStream(StreamRequest)
    case selectDisplay(id: UInt32)
    case requestKeyframe
    case frameAck(seq: UInt32)
    case ping(UInt64)
    case pong(UInt64)
    case stats(HostStats)
    case pairAccepted(PairAccepted)
    case input(InputEvent)
    case notice(String)
    case bye(String)
    // 0.2.0 起
    /// 剪贴板纯文本，双向。
    case clipboard(String)
    case power(PowerAction)
    /// 在锁屏输入密码。只在加密信道内传输，两端都不记录。
    case unlock(password: String)
    case unlockResult(success: Bool, message: String)
    // 0.3.0 起
    case cursor(CursorPosition)
    case cursorImage(CursorImage)
    /// 剪贴板图片（PNG），双向。
    case clipboardImage(Data)
    /// 客户端 → Mac 的文件分块；Mac 每收一块回 fileAck，失败回 fileResult。
    case fileChunk(FileChunk)
    case fileAck(id: UUID, index: Int)
    case fileResult(id: UUID, success: Bool, message: String)
    case requestApps
    case apps([AppEntry])
    /// 切换到正在运行的应用，或打开未运行的应用（按路径）。
    case openApp(path: String)
    // 0.4.0 起
    /// 中途开关 Mac 声音。
    case setAudio(enabled: Bool)
    // 0.5.0 起
    /// 客户端开始 / 停止把麦克风声音（音频帧）传给 Mac。
    case micState(active: Bool)
    /// Mac 对 micState 的答复。
    case micStatus(active: Bool, message: String)
}

public enum VideoCodecKind: UInt8, Sendable {
    case h264 = 1
    case hevc = 2

    public var label: String { self == .hevc ? "HEVC" : "H.264" }
}

/// 视频帧：参数集只在关键帧携带；data 为 4 字节长度前缀的 NAL 序列（AVCC/HVCC）。
public struct VideoPacket: Equatable {
    public var seq: UInt32
    public var captureTime: UInt64
    public var isKeyframe: Bool
    public var codec: VideoCodecKind
    public var width: UInt16
    public var height: UInt16
    public var parameterSets: [Data]
    public var data: Data

    public init(seq: UInt32, captureTime: UInt64, isKeyframe: Bool, codec: VideoCodecKind, width: UInt16, height: UInt16,
                parameterSets: [Data], data: Data) {
        self.seq = seq; self.captureTime = captureTime; self.isKeyframe = isKeyframe; self.codec = codec
        self.width = width; self.height = height; self.parameterSets = parameterSets; self.data = data
    }

    public func encode() -> Data {
        var w = BinaryWriter(capacity: 32 + data.count + parameterSets.reduce(0) { $0 + $1.count + 2 })
        w.u32(seq)
        w.u64(captureTime)
        w.u8(isKeyframe ? 1 : 0)
        w.u8(codec.rawValue)
        w.u16(width)
        w.u16(height)
        w.u8(UInt8(parameterSets.count))
        parameterSets.forEach { w.shortBytes($0) }
        w.bytes(data)
        return w.data
    }

    public static func decode(_ d: Data) throws -> VideoPacket {
        var r = BinaryReader(d)
        let seq = try r.u32(), time = try r.u64(), flags = try r.u8()
        guard let codec = VideoCodecKind(rawValue: try r.u8()) else { throw BinaryError.invalid("未知编码") }
        let width = try r.u16(), height = try r.u16()
        let count = Int(try r.u8())
        let sets = try (0 ..< count).map { _ in try r.shortBytes() }
        return VideoPacket(seq: seq, captureTime: time, isKeyframe: flags & 1 != 0, codec: codec, width: width, height: height,
                           parameterSets: sets, data: r.rest())
    }
}

public enum MessageCoding {
    private static let encoder = JSONEncoder()
    private static let decoder = JSONDecoder()

    public static func encode(_ m: ControlMessage) throws -> Data { try encoder.encode(m) }
    public static func decode(_ d: Data) throws -> ControlMessage { try decoder.decode(ControlMessage.self, from: d) }
}

public func monotonicNanos() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
