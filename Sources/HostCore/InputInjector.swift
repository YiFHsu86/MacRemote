#if os(macOS)
import CoreGraphics
import Foundation
import RemoteKit

/// 把远端输入转成 CGEvent。指针限制在当前共享的显示器内。
public final class InputInjector {
    public var displayID: CGDirectDisplayID
    public var log: ((String) -> Void)?
    /// 合成模式下把指针位置回显到画面上。
    public var onPointer: ((Double, Double) -> Void)?
    /// 只记录虚拟指针位置、不真正发事件（合成测试模式，避免动到真实 Mac）。
    public var dryRun = false
    /// 最近一次指针位置（全局坐标，点）。
    public private(set) var lastPosition: CGPoint?
    private let source = CGEventSource(stateID: .hidSystemState)
    private var pressed: Set<MouseButton> = []
    private var position: CGPoint?
    private var heldModifiers: Modifiers = []

    public init(displayID: CGDirectDisplayID) { self.displayID = displayID }

    private var bounds: CGRect { CGDisplayBounds(displayID) }

    private var cursor: CGPoint {
        if dryRun { return position ?? CGPoint(x: bounds.midX, y: bounds.midY) }
        let actual = CGEvent(source: nil)?.location ?? CGPoint(x: bounds.midX, y: bounds.midY)
        if let p = position, hypot(p.x - actual.x, p.y - actual.y) < 2 { return p }
        return actual
    }

    public func handle(_ event: InputEvent, log shouldLog: Bool = true) {
        if shouldLog { log?("\(event)") }
        if dryRun {
            switch event {
            case .moveBy, .moveTo: break
            default: return
            }
        }
        switch event {
        case .moveBy(let dx, let dy):
            let c = cursor
            move(to: CGPoint(x: c.x + dx, y: c.y + dy))
        case .moveTo(let x, let y):
            let b = bounds
            move(to: CGPoint(x: b.minX + x * b.width, y: b.minY + y * b.height))
        case .button(let button, let down, let count, let modifiers):
            if down { pressed.insert(button) } else { pressed.remove(button) }
            let type: CGEventType = switch (button, down) {
            case (.left, true): .leftMouseDown
            case (.left, false): .leftMouseUp
            case (.right, true): .rightMouseDown
            case (.right, false): .rightMouseUp
            case (.middle, true): .otherMouseDown
            case (.middle, false): .otherMouseUp
            }
            let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: cursor, mouseButton: cgButton(button))
            e?.setIntegerValueField(.mouseEventClickState, value: Int64(max(count, 1)))
            e?.flags = flags(modifiers)
            e?.post(tap: .cghidEventTap)
        case .scroll(let dx, let dy):
            let e = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: Int32(dy.rounded()),
                            wheel2: Int32(dx.rounded()), wheel3: 0)
            e?.post(tap: .cghidEventTap)
        case .key(let code, let down, let modifiers):
            if down { pressModifiers(modifiers) }
            let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
            e?.flags = flags(modifiers)
            e?.post(tap: .cghidEventTap)
            if !down { pressModifiers([]) }
        case .text(let text):
            typeText(text)
        }
    }

    /// 在锁屏输入密码：ASCII 按美式键位逐键发送（登录窗口不一定接受 Unicode 事件），其余字符用 Unicode。不记录日志。
    public func typeSecret(_ secret: String) {
        for ch in secret {
            if let (code, shift) = KeyCodes.keyCode(for: ch) {
                let mods: Modifiers = shift ? [.shift] : []
                handle(.key(code: code, down: true, modifiers: mods), log: false)
                handle(.key(code: code, down: false, modifiers: mods), log: false)
            } else {
                typeText(String(ch))
            }
            usleep(12_000)
        }
    }

    /// 断开时松开所有按键，避免 Mac 上卡住。
    public func releaseAll() {
        for b in pressed { handle(.button(b, down: false, clickCount: 1, modifiers: [])) }
        pressModifiers([])
    }

    private func move(to p: CGPoint) {
        let b = bounds
        let clamped = CGPoint(x: min(max(p.x, b.minX), b.maxX - 1), y: min(max(p.y, b.minY), b.maxY - 1))
        position = clamped
        lastPosition = clamped
        onPointer?((clamped.x - b.minX) / b.width, (clamped.y - b.minY) / b.height)
        if dryRun { return }
        let (type, button): (CGEventType, CGMouseButton) =
            pressed.contains(.left) ? (.leftMouseDragged, .left) :
            pressed.contains(.right) ? (.rightMouseDragged, .right) : (.mouseMoved, .left)
        let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: clamped, mouseButton: button)
        e?.flags = flags(heldModifiers)
        e?.post(tap: .cghidEventTap)
    }

    /// 真正按下 / 松开修饰键（⌘Tab 之类需要修饰键处于按下状态）。
    private func pressModifiers(_ target: Modifiers) {
        let all: [(Modifiers, UInt16)] = [(.command, KeyCodes.command), (.shift, KeyCodes.shift), (.option, KeyCodes.option), (.control, KeyCodes.control)]
        for (m, code) in all where heldModifiers.contains(m) != target.contains(m) {
            let down = target.contains(m)
            if down { heldModifiers.insert(m) } else { heldModifiers.remove(m) }
            let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
            e?.flags = flags(heldModifiers)
            e?.post(tap: .cghidEventTap)
        }
    }

    private func typeText(_ text: String) {
        var units = Array(text.utf16)
        while !units.isEmpty {
            let chunk = Array(units.prefix(16))
            units.removeFirst(chunk.count)
            for down in [true, false] {
                let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)
                e?.flags = []
                chunk.withUnsafeBufferPointer { e?.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: $0.baseAddress) }
                e?.post(tap: .cghidEventTap)
            }
        }
    }

    private func cgButton(_ b: MouseButton) -> CGMouseButton {
        switch b {
        case .left: .left
        case .right: .right
        case .middle: .center
        }
    }

    private func flags(_ m: Modifiers) -> CGEventFlags {
        var f: CGEventFlags = []
        if m.contains(.command) { f.insert(.maskCommand) }
        if m.contains(.shift) { f.insert(.maskShift) }
        if m.contains(.option) { f.insert(.maskAlternate) }
        if m.contains(.control) { f.insert(.maskControl) }
        return f
    }
}
#endif
