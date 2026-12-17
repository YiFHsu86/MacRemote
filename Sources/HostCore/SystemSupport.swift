#if os(macOS)
import AppKit
import ApplicationServices
import CoreGraphics
import IOKit.pwr_mgt
import RemoteKit

public enum Displays {
    public static func list() -> [DisplayInfo] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        let names: [CGDirectDisplayID: String] = Dictionary(NSScreen.screens.compactMap { screen in
            (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber).map { ($0.uint32Value, screen.localizedName) }
        }, uniquingKeysWith: { a, _ in a })
        return ids.map { id in
            let b = CGDisplayBounds(id)
            return DisplayInfo(id: id, name: names[id] ?? "显示器 \(id)", width: Int(b.width), height: Int(b.height),
                               isMain: CGDisplayIsMain(id) != 0)
        }
    }

    /// 像素尺寸（Retina 下为点的 2 倍等）。
    public static func pixelSize(_ id: CGDirectDisplayID) -> CGSize {
        if let mode = CGDisplayCopyDisplayMode(id) { return CGSize(width: mode.pixelWidth, height: mode.pixelHeight) }
        let b = CGDisplayBounds(id)
        return b.size
    }

    /// 按长边上限等比缩放，宽高取偶数。
    public static func streamSize(pixel: CGSize, maxLongEdge: Int) -> (width: Int, height: Int) {
        let long = max(pixel.width, pixel.height)
        let f = min(1, CGFloat(maxLongEdge) / max(long, 1))
        let even = { (v: CGFloat) in max(2, Int((v * f).rounded()) & ~1) }
        return (even(pixel.width), even(pixel.height))
    }
}

public enum Permissions {
    public static var screenRecording: Bool { CGPreflightScreenCaptureAccess() }
    public static var accessibility: Bool { AXIsProcessTrusted() }

    public static func requestScreenRecording() { CGRequestScreenCaptureAccess() }

    public static func requestAccessibility() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    public static func openSettings(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") { NSWorkspace.shared.open(url) }
    }

    public static func openScreenRecordingSettings() { openSettings("Privacy_ScreenCapture") }
    public static func openAccessibilitySettings() { openSettings("Privacy_Accessibility") }
}

/// 电源断言：共享时阻止系统空闲睡眠；有设备连着时也阻止显示器睡眠。
public final class PowerAssertions: @unchecked Sendable {
    private var system: IOPMAssertionID = 0
    private var display: IOPMAssertionID = 0
    private let lock = NSLock()

    public init() {}

    public func preventSystemSleep(_ on: Bool) {
        lock.withLock { toggle(&system, on, kIOPMAssertionTypePreventUserIdleSystemSleep, "MacRemote 正在共享") }
    }

    public func preventDisplaySleep(_ on: Bool) {
        lock.withLock { toggle(&display, on, kIOPMAssertionTypePreventUserIdleDisplaySleep, "MacRemote 有设备连接") }
    }

    /// 唤醒已熄灭的显示器（等同用户动了一下鼠标）。
    public func wakeDisplay() {
        var id: IOPMAssertionID = 0
        IOPMAssertionDeclareUserActivity("MacRemote 远程连接" as CFString, kIOPMUserActiveLocal, &id)
    }

    private func toggle(_ id: inout IOPMAssertionID, _ on: Bool, _ type: String, _ reason: String) {
        if on, id == 0 {
            IOPMAssertionCreateWithName(type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), reason as CFString, &id)
        } else if !on, id != 0 {
            IOPMAssertionRelease(id)
            id = 0
        }
    }
}
#endif
