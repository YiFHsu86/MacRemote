#if os(iOS)
import AVFoundation
import RemoteKit
import SwiftUI
import UIKit

/// Mac 画面：点按 = 在该处单击，长按后拖 = 拖拽 / 选字，单指拖 = 滚动（放大时为平移画面），
/// 双指点按 = 右键，捏合 = 缩放。
final class ScreenCanvasView: UIView, UIGestureRecognizerDelegate {
    let videoView: VideoLayerView
    var send: ((InputEvent) -> Void)?
    var videoSize: CGSize = .zero { didSet { if oldValue != videoSize { setNeedsLayout() } } }
    /// Mac 显示器宽度（点），用于把手指位移换算成 Mac 上的像素滚动量。
    var displayWidth: CGFloat = 0
    var naturalScroll = true
    /// 直触模式：单指拖动直接按住鼠标拖（选字、拖窗口），滚动改用双指。
    var directTouch = false
    var onSizeChange: ((CGSize) -> Void)?
    private(set) var zoom: CGFloat = 1
    private var panIsDrag = false
    private var lastTouchType: UITouch.TouchType = .direct
    private var lastHover: CFTimeInterval = 0
    private let cursorLayer = CALayer()
    private var cursorPosition: CursorPosition?
    private var cursorImage: CursorImage?
    private var offset: CGPoint = .zero
    private var lastTap: (time: TimeInterval, point: CGPoint, count: Int)?
    private var lastPan: CGPoint = .zero
    private var pinchStart: (zoom: CGFloat, offset: CGPoint, point: CGPoint) = (1, .zero, .zero)

    init(videoView: VideoLayerView) {
        self.videoView = videoView
        super.init(frame: .zero)
        backgroundColor = .black
        clipsToBounds = true
        isMultipleTouchEnabled = true
        addSubview(videoView)
        cursorLayer.isHidden = true
        cursorLayer.contentsGravity = .resize
        cursorLayer.magnificationFilter = .linear
        layer.addSublayer(cursorLayer)

        let tap = UITapGestureRecognizer(target: self, action: #selector(onTap))
        let twoTap = UITapGestureRecognizer(target: self, action: #selector(onTwoFingerTap))
        twoTap.numberOfTouchesRequired = 2
        let long = UILongPressGestureRecognizer(target: self, action: #selector(onLongPress))
        long.minimumPressDuration = 0.35
        long.allowableMovement = 10
        let pan = UIPanGestureRecognizer(target: self, action: #selector(onPan))
        pan.maximumNumberOfTouches = 1
        pan.require(toFail: long)
        let pan2 = UIPanGestureRecognizer(target: self, action: #selector(onPan))
        pan2.minimumNumberOfTouches = 2
        pan2.maximumNumberOfTouches = 2
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(onPinch))
        // iPad 外接鼠标 / 触控板：悬停移动指针、副键右键、滚轮滚动。
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(onHover))
        let secondary = UITapGestureRecognizer(target: self, action: #selector(onTwoFingerTap))
        secondary.buttonMaskRequired = .secondary
        let wheel = UIPanGestureRecognizer(target: self, action: #selector(onWheel))
        wheel.allowedScrollTypesMask = .all
        wheel.allowedTouchTypes = []
        [tap, twoTap, long, pan, pan2, pinch, hover, secondary, wheel].forEach {
            $0.delegate = self
            addGestureRecognizer($0)
        }
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        lastTouchType = touch.type
        return true
    }

    required init?(coder: NSCoder) { fatalError() }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        (g is UIPinchGestureRecognizer && other is UIPanGestureRecognizer) || (other is UIPinchGestureRecognizer && g is UIPanGestureRecognizer)
    }

    // MARK: 布局

    private var fitRect: CGRect {
        guard videoSize.width > 0, videoSize.height > 0 else { return bounds }
        return AVMakeRect(aspectRatio: videoSize, insideRect: bounds)
    }

    private var contentRect: CGRect {
        let f = fitRect
        let w = f.width * zoom, h = f.height * zoom
        return CGRect(x: bounds.midX - w / 2 + offset.x, y: bounds.midY - h / 2 + offset.y, width: w, height: h)
    }

    private var reportedSize: CGSize = .zero

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.size != reportedSize {
            reportedSize = bounds.size
            onSizeChange?(bounds.size)
        }
        clampOffset()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoView.frame = contentRect
        layoutCursor()
        CATransaction.commit()
    }

    func setCursor(_ p: CursorPosition) {
        cursorPosition = p
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layoutCursor()
        CATransaction.commit()
    }

    func setCursorImage(_ image: CursorImage) {
        cursorImage = image
        cursorLayer.contents = UIImage(data: image.png)?.cgImage
        setCursor(cursorPosition ?? CursorPosition(x: 0.5, y: 0.5, visible: false))
    }

    /// 光标按 Mac 点 → 画面点等比缩放，热点对准位置；最小 12pt 以免看不见。
    private func layoutCursor() {
        guard let p = cursorPosition, let img = cursorImage, p.visible, videoSize != .zero else {
            cursorLayer.isHidden = true
            return
        }
        let r = contentRect
        let k = max(macPointsPerViewPoint > 0 ? 1 / macPointsPerViewPoint : 1, 12 / max(img.height, 1))
        let x = r.minX + p.x * r.width, y = r.minY + p.y * r.height
        cursorLayer.frame = CGRect(x: x - img.hotX * k, y: y - img.hotY * k, width: img.width * k, height: img.height * k)
        cursorLayer.isHidden = false
    }

    func resetZoom() {
        zoom = 1
        offset = .zero
        setNeedsLayout()
    }

    private func clampOffset() {
        let f = fitRect
        let maxX = max(0, (f.width * zoom - bounds.width) / 2), maxY = max(0, (f.height * zoom - bounds.height) / 2)
        offset.x = min(max(offset.x, -maxX), maxX)
        offset.y = min(max(offset.y, -maxY), maxY)
    }

    private func normalized(_ p: CGPoint) -> (Double, Double) {
        let r = contentRect
        return (Double(min(max((p.x - r.minX) / r.width, 0), 1)), Double(min(max((p.y - r.minY) / r.height, 0), 1)))
    }

    /// 画面上 1pt 对应 Mac 上多少点。
    private var macPointsPerViewPoint: CGFloat {
        displayWidth > 0 ? displayWidth / contentRect.width : 1
    }

    // MARK: 手势

    @objc private func onTap(_ g: UITapGestureRecognizer) {
        let p = g.location(in: self)
        let now = CACurrentMediaTime()
        var count = 1
        if let last = lastTap, now - last.time < 0.4, hypot(p.x - last.point.x, p.y - last.point.y) < 24 { count = last.count + 1 }
        lastTap = (now, p, count)
        let (x, y) = normalized(p)
        send?(.moveTo(x: x, y: y))
        send?(.button(.left, down: true, clickCount: count, modifiers: []))
        send?(.button(.left, down: false, clickCount: count, modifiers: []))
    }

    @objc private func onTwoFingerTap(_ g: UITapGestureRecognizer) {
        let (x, y) = normalized(g.location(in: self))
        send?(.moveTo(x: x, y: y))
        send?(.button(.right, down: true, clickCount: 1, modifiers: []))
        send?(.button(.right, down: false, clickCount: 1, modifiers: []))
    }

    @objc private func onLongPress(_ g: UILongPressGestureRecognizer) {
        let (x, y) = normalized(g.location(in: self))
        switch g.state {
        case .began:
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            send?(.moveTo(x: x, y: y))
            send?(.button(.left, down: true, clickCount: 1, modifiers: []))
        case .changed:
            send?(.moveTo(x: x, y: y))
        case .ended, .cancelled, .failed:
            send?(.moveTo(x: x, y: y))
            send?(.button(.left, down: false, clickCount: 1, modifiers: []))
        default:
            break
        }
    }

    @objc private func onHover(_ g: UIHoverGestureRecognizer) {
        guard g.state == .changed || g.state == .began else { return }
        let now = CACurrentMediaTime()
        guard now - lastHover > 1.0 / 120 else { return }
        lastHover = now
        let (x, y) = normalized(g.location(in: self))
        send?(.moveTo(x: x, y: y))
    }

    @objc private func onWheel(_ g: UIPanGestureRecognizer) {
        let t = g.translation(in: self)
        g.setTranslation(.zero, in: self)
        guard g.state == .changed else { return }
        let s = macPointsPerViewPoint
        send?(.scroll(dx: t.x * s, dy: t.y * s))
    }

    @objc private func onPan(_ g: UIPanGestureRecognizer) {
        let t = g.translation(in: self)
        if g.numberOfTouches <= 1, g.maximumNumberOfTouches == 1, zoom <= 1.01 || lastTouchType == .indirectPointer,
           directTouch || lastTouchType == .indirectPointer || panIsDrag {
            return dragPan(g)
        }
        if g.state == .began {
            lastPan = .zero
            if zoom <= 1.01 {
                let (x, y) = normalized(g.location(in: self))
                send?(.moveTo(x: x, y: y))
            }
        }
        let d = CGPoint(x: t.x - lastPan.x, y: t.y - lastPan.y)
        lastPan = t
        guard g.state == .changed else { return }
        if zoom > 1.01 {
            offset.x += d.x
            offset.y += d.y
            setNeedsLayout()
        } else {
            let s = macPointsPerViewPoint * (naturalScroll ? 1 : -1)
            send?(.scroll(dx: d.x * s, dy: d.y * s))
        }
    }

    /// 鼠标拖拽（直触模式、或鼠标按住拖动）。
    private func dragPan(_ g: UIPanGestureRecognizer) {
        let (x, y) = normalized(g.location(in: self))
        switch g.state {
        case .began:
            panIsDrag = true
            send?(.moveTo(x: x, y: y))
            send?(.button(.left, down: true, clickCount: 1, modifiers: []))
        case .changed:
            send?(.moveTo(x: x, y: y))
        default:
            send?(.moveTo(x: x, y: y))
            send?(.button(.left, down: false, clickCount: 1, modifiers: []))
            panIsDrag = false
        }
    }

    @objc private func onPinch(_ g: UIPinchGestureRecognizer) {
        let p = g.location(in: self)
        switch g.state {
        case .began:
            pinchStart = (zoom, offset, p)
        case .changed:
            let newZoom = min(max(pinchStart.zoom * g.scale, 1), 6)
            let k = newZoom / pinchStart.zoom
            // 以手指中心为焦点缩放，同时跟随手指平移。
            let c = CGPoint(x: bounds.midX, y: bounds.midY)
            let start = pinchStart.point
            offset.x = (pinchStart.offset.x - (start.x - c.x)) * k + (p.x - c.x)
            offset.y = (pinchStart.offset.y - (start.y - c.y)) * k + (p.y - c.y)
            zoom = newZoom
            setNeedsLayout()
        default:
            if zoom < 1.05 { resetZoom() }
        }
    }
}

struct ScreenCanvas: UIViewRepresentable {
    @ObservedObject var session: Session
    let fitToken: Int
    let naturalScroll: Bool
    let directTouch: Bool

    final class Coordinator { var fitToken = 0 }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> ScreenCanvasView {
        let v = ScreenCanvasView(videoView: session.videoView)
        v.send = { [weak session] in session?.send($0) }
        v.onSizeChange = { [weak session] size in Task { @MainActor in session?.canvasResized(size) } }
        session.cursorSink = { [weak v] in v?.setCursor($0) }
        session.cursorImageSink = { [weak v] in v?.setCursorImage($0) }
        session.replayCursor()
        return v
    }

    func updateUIView(_ v: ScreenCanvasView, context: Context) {
        v.videoSize = session.videoSize
        v.naturalScroll = naturalScroll
        v.directTouch = directTouch
        let display = session.hostInfo?.displays.first { $0.id == session.hostInfo?.currentDisplayID }
        v.displayWidth = CGFloat(display?.width ?? 0)
        if context.coordinator.fitToken != fitToken {
            context.coordinator.fitToken = fitToken
            v.resetZoom()
        }
    }
}
#endif
