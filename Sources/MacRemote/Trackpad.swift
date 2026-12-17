#if os(iOS)
import RemoteKit
import SwiftUI
import UIKit

/// 触控板：单指移动，轻点单击（连点为双击），双指轻点右键，双指拖动滚动，
/// 长按或“轻点后立刻按住”再拖 = 拖拽。
final class TrackpadView: UIView {
    enum Mode { case idle, pending, moving, dragging, pendingTwo, scrolling }

    var send: ((InputEvent) -> Void)?
    var sensitivity: Double = 1.6
    var naturalScroll = true
    private var mode: Mode = .idle
    private var startTime: TimeInterval = 0
    private var lastPoint: CGPoint = .zero
    private var lastMoveTime: TimeInterval = 0
    private var moved: CGFloat = 0
    private var maxFingers = 0
    private var dragArmed = false
    private var lastTapEnd: (time: TimeInterval, count: Int)?
    private var longPressWork: DispatchWorkItem?
    private var remainder: CGPoint = .zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        backgroundColor = UIColor(white: 0.13, alpha: 1)
        layer.cornerRadius = 16
        layer.cornerCurve = .continuous
    }

    required init?(coder: NSCoder) { fatalError() }

    private func active(_ event: UIEvent?) -> [UITouch] {
        (event?.allTouches ?? []).filter { $0.view === self && $0.phase != .ended && $0.phase != .cancelled }
    }

    private func centroid(_ touches: [UITouch]) -> CGPoint {
        guard !touches.isEmpty else { return lastPoint }
        let sum = touches.reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.location(in: self).x, y: $0.y + $1.location(in: self).y) }
        return CGPoint(x: sum.x / CGFloat(touches.count), y: sum.y / CGFloat(touches.count))
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        let now = CACurrentMediaTime()
        let all = active(event)
        let c = centroid(all)
        if mode == .idle {
            startTime = now
            lastMoveTime = now
            moved = 0
            maxFingers = all.count
            remainder = .zero
            dragArmed = lastTapEnd.map { now - $0.time < 0.3 } ?? false
            mode = all.count >= 2 ? .pendingTwo : .pending
            scheduleLongPress()
        } else {
            maxFingers = max(maxFingers, all.count)
            if all.count >= 2, mode == .pending { mode = .pendingTwo }
            if all.count >= 2, mode == .moving { mode = .scrolling }
        }
        lastPoint = c
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        let all = active(event)
        let c = centroid(all)
        let d = CGPoint(x: c.x - lastPoint.x, y: c.y - lastPoint.y)
        lastPoint = c
        moved += hypot(d.x, d.y)
        let now = CACurrentMediaTime()
        let dt = max(now - lastMoveTime, 0.001)
        lastMoveTime = now
        switch mode {
        case .pending:
            guard moved > 4 else { return }
            cancelLongPress()
            if dragArmed {
                send?(.button(.left, down: true, clickCount: 1, modifiers: []))
                mode = .dragging
            } else {
                mode = .moving
            }
            movePointer(d, dt: dt)
        case .moving, .dragging:
            movePointer(d, dt: dt)
        case .pendingTwo:
            if moved > 6 {
                cancelLongPress()
                mode = .scrolling
            }
        case .scrolling:
            let s = 1.4 * (naturalScroll ? 1 : -1)
            send?(.scroll(dx: d.x * s, dy: d.y * s))
        case .idle:
            break
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { finish(event) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { finish(event) }

    private func finish(_ event: UIEvent?) {
        let remaining = active(event)
        guard remaining.isEmpty else {
            lastPoint = centroid(remaining)
            return
        }
        cancelLongPress()
        let now = CACurrentMediaTime()
        let duration = now - startTime
        switch mode {
        case .pending where duration < 0.3 && moved < 8:
            let count = lastTapEnd.map { now - $0.time < 0.4 ? $0.count + 1 : 1 } ?? 1
            send?(.button(.left, down: true, clickCount: count, modifiers: []))
            send?(.button(.left, down: false, clickCount: count, modifiers: []))
            lastTapEnd = (now, count)
        case .pendingTwo where duration < 0.35 && moved < 12 && maxFingers == 2:
            send?(.button(.right, down: true, clickCount: 1, modifiers: []))
            send?(.button(.right, down: false, clickCount: 1, modifiers: []))
            lastTapEnd = nil
        case .dragging:
            send?(.button(.left, down: false, clickCount: 1, modifiers: []))
            lastTapEnd = nil
        default:
            lastTapEnd = nil
        }
        mode = .idle
    }

    /// 带加速度：慢移精确，快甩跨屏。
    private func movePointer(_ d: CGPoint, dt: TimeInterval) {
        let speed = hypot(d.x, d.y) / dt
        let gain = sensitivity * (1 + min(speed / 900, 2.2))
        let x = d.x * gain + remainder.x, y = d.y * gain + remainder.y
        remainder = .zero
        send?(.moveBy(dx: Double(x), dy: Double(y)))
    }

    private func scheduleLongPress() {
        cancelLongPress()
        let work = DispatchWorkItem { [weak self] in
            guard let self, mode == .pending, moved < 8 else { return }
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            send?(.button(.left, down: true, clickCount: 1, modifiers: []))
            mode = .dragging
        }
        longPressWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: work)
    }

    private func cancelLongPress() {
        longPressWork?.cancel()
        longPressWork = nil
    }
}

struct Trackpad: UIViewRepresentable {
    let session: Session
    let sensitivity: Double
    let naturalScroll: Bool

    func makeUIView(context: Context) -> TrackpadView {
        let v = TrackpadView()
        v.send = { [weak session] in session?.send($0) }
        return v
    }

    func updateUIView(_ v: TrackpadView, context: Context) {
        v.sensitivity = sensitivity
        v.naturalScroll = naturalScroll
    }
}
#endif
