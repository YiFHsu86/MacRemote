#if os(macOS)
import AppKit
import CoreGraphics
import Foundation
import RemoteKit
import VirtualDisplayShim

public enum LockState {
    /// 屏幕是否处于锁定状态（登录窗口盖在桌面上）。
    public static var isLocked: Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return dict["CGSSessionScreenIsLocked"] as? Bool ?? false
    }
}

enum PowerControl {
    static func run(_ action: PowerAction, injector: InputInjector, power: PowerAssertions) {
        switch action {
        case .wake:
            power.wakeDisplay()
        case .displaySleep:
            pmset("displaysleepnow")
        case .sleep:
            pmset("sleepnow")
        case .lock:
            // 系统“锁定屏幕”快捷键 ⌃⌘Q。
            injector.handle(.key(code: 12, down: true, modifiers: [.control, .command]), log: false)
            injector.handle(.key(code: 12, down: false, modifiers: [.control, .command]), log: false)
        }
    }

    private static func pmset(_ arg: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        p.arguments = [arg]
        try? p.run()
    }
}

public enum ClipContent: Equatable {
    case text(String)
    case image(Data)
}

/// 剪贴板抽象：合成测试模式用内存实现，不碰用户真实剪贴板。
public protocol Clipboard: AnyObject {
    var changeCount: Int { get }
    func read() -> ClipContent?
    func write(_ content: ClipContent)
}

public final class SystemClipboard: Clipboard {
    static let maxImageBytes = 12 * 1024 * 1024
    public init() {}
    public var changeCount: Int { NSPasteboard.general.changeCount }

    public func read() -> ClipContent? {
        let pb = NSPasteboard.general
        if let s = pb.string(forType: .string), !s.isEmpty { return .text(s) }
        if let png = pb.data(forType: .png), png.count <= Self.maxImageBytes { return .image(png) }
        if let tiff = pb.data(forType: .tiff), let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]), png.count <= Self.maxImageBytes { return .image(png) }
        return nil
    }

    public func write(_ content: ClipContent) {
        let pb = NSPasteboard.general
        pb.clearContents()
        switch content {
        case .text(let s):
            pb.setString(s, forType: .string)
        case .image(let data):
            if let image = NSImage(data: data) { pb.writeObjects([image]) } else { pb.setData(data, forType: .png) }
        }
    }
}

public final class MemoryClipboard: Clipboard {
    private var content: ClipContent?
    public private(set) var changeCount = 0
    public init() {}
    public func read() -> ClipContent? { content }
    public func write(_ c: ClipContent) { content = c; changeCount += 1 }
}

/// 按手机比例创建的虚拟显示器。断开后保留一段时间，短暂掉线重连时窗口不会被系统重新排布。
public final class VirtualDisplayManager: @unchecked Sendable {
    public static let gracePeriod: TimeInterval = 30
    private var display: MRVirtualDisplay?
    private var spec: VirtualDisplaySpec?
    private var releaseWork: DispatchWorkItem?
    private let lock = NSLock()

    public init() {}

    public static var isSupported: Bool { MRVirtualDisplay.isSupported() }

    public var currentID: CGDirectDisplayID? { lock.withLock { display?.displayID } }

    public func acquire(_ requested: VirtualDisplaySpec, name: String) -> CGDirectDisplayID? {
        let spec = requested.normalized
        return lock.withLock {
            releaseWork?.cancel()
            releaseWork = nil
            if let display, self.spec == spec { return display.displayID }
            display = nil
            display = MRVirtualDisplay(name: name, width: UInt32(spec.width), height: UInt32(spec.height), hiDPI: spec.hiDPI, refreshRate: 60)
            self.spec = display == nil ? nil : spec
            guard let id = display?.displayID else { return nil }
            for _ in 0 ..< 25 where Int(CGDisplayBounds(id).width) != spec.width { usleep(40_000) }
            Self.selectMode(id, spec)
            return id
        }
    }

    /// 主动选中“逻辑尺寸 = spec、像素 = 2 倍”的 HiDPI 模式。
    static func selectMode(_ id: CGDirectDisplayID, _ spec: VirtualDisplaySpec) {
        let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        guard let modes = CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode] else { return }
        let scale = spec.hiDPI ? 2 : 1
        if let current = CGDisplayCopyDisplayMode(id), current.width == spec.width, current.pixelWidth == spec.width * scale { return }
        guard let mode = modes.first(where: { $0.width == spec.width && $0.height == spec.height && $0.pixelWidth == spec.width * scale }) else { return }
        CGDisplaySetDisplayMode(id, mode, nil)
        for _ in 0 ..< 25 where CGDisplayCopyDisplayMode(id)?.pixelWidth != spec.width * scale { usleep(40_000) }
    }

    public func release(after delay: TimeInterval = gracePeriod) {
        lock.withLock {
            guard display != nil else { return }
            releaseWork?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.releaseNow() }
            releaseWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    public func releaseNow() {
        lock.withLock {
            releaseWork?.cancel()
            releaseWork = nil
            display = nil
            spec = nil
        }
    }
}
#endif
