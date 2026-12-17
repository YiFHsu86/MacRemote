#if os(iOS)
import GameController
import RemoteKit
import SwiftUI
import UIKit

/// iPad 指针锁定：隐藏 iPad 自己的指针，用 GCMouse 的相对位移、按键和滚轮控制 Mac。
@MainActor
final class PointerLock: ObservableObject {
    static let shared = PointerLock()
    @Published var wanted = false { didSet { host?.setNeedsUpdateOfPrefersPointerLocked() } }
    @Published private(set) var isLocked = false
    weak var host: UIViewController?
    weak var session: Session?
    private var lastLeftDown: CFTimeInterval = 0
    private var leftCount = 1
    var sensitivity: Double = 1.2

    var available: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    private init() {
        NotificationCenter.default.addObserver(forName: UIPointerLockState.didChangeNotification, object: nil, queue: .main) { [weak self] note in
            let locked = (note.object as? UIPointerLockState)?.isLocked ?? false
            Task { @MainActor in self?.lockChanged(locked) }
        }
        NotificationCenter.default.addObserver(forName: .GCMouseDidConnect, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.attachMice() }
        }
    }

    private func lockChanged(_ locked: Bool) {
        isLocked = locked
        attachMice()
        if wanted, !locked { session?.showToast("指针未能锁定：请让 App 全屏（不分屏）并连接鼠标或触控板") }
    }

    private func attachMice() {
        for mouse in GCMouse.mice() {
            guard let input = mouse.mouseInput else { continue }
            guard isLocked else {
                input.mouseMovedHandler = nil
                input.leftButton.pressedChangedHandler = nil
                input.rightButton?.pressedChangedHandler = nil
                input.middleButton?.pressedChangedHandler = nil
                input.scroll.valueChangedHandler = nil
                continue
            }
            input.mouseMovedHandler = { [weak self] _, dx, dy in
                Task { @MainActor in
                    guard let self else { return }
                    self.session?.send(.moveBy(dx: Double(dx) * self.sensitivity, dy: -Double(dy) * self.sensitivity))
                }
            }
            input.leftButton.pressedChangedHandler = { [weak self] _, _, pressed in
                Task { @MainActor in self?.button(.left, pressed) }
            }
            input.rightButton?.pressedChangedHandler = { [weak self] _, _, pressed in
                Task { @MainActor in self?.button(.right, pressed) }
            }
            input.middleButton?.pressedChangedHandler = { [weak self] _, _, pressed in
                Task { @MainActor in self?.button(.middle, pressed) }
            }
            input.scroll.valueChangedHandler = { [weak self] _, x, y in
                Task { @MainActor in self?.session?.send(.scroll(dx: Double(x) * 6, dy: Double(y) * 6)) }
            }
        }
    }

    private func button(_ b: MouseButton, _ pressed: Bool) {
        var count = 1
        if b == .left {
            let now = CACurrentMediaTime()
            if pressed {
                leftCount = now - lastLeftDown < 0.35 ? leftCount + 1 : 1
                lastLeftDown = now
            }
            count = leftCount
        }
        session?.send(.button(b, down: pressed, clickCount: count, modifiers: []))
    }
}

/// 根视图控制器：只有它的 prefersPointerLocked 会被系统询问。
final class RootHostingController<Content: View>: UIHostingController<Content> {
    override var prefersPointerLocked: Bool { MainActor.assumeIsolated { PointerLock.shared.wanted } }
}
#endif
