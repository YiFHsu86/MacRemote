#if os(macOS)
import AppKit
import CoreGraphics
import Foundation
import RemoteKit

/// 系统光标形状：在主线程读取 NSCursor.currentSystem，变化时回调 PNG。
final class CursorShapeWatcher: @unchecked Sendable {
    private var timer: Timer?
    private var lastSignature: Int?
    var onChange: ((CursorImage) -> Void)?

    func start(synthetic: Bool) {
        DispatchQueue.main.async { [self] in
            timer?.invalidate()
            poll(synthetic: synthetic)
            timer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in self?.poll(synthetic: synthetic) }
        }
    }

    func stop() {
        DispatchQueue.main.async { [self] in
            timer?.invalidate()
            timer = nil
        }
    }

    private func poll(synthetic: Bool) {
        // 新系统上 NSCursor.arrow 的图像可能为空，读 currentSystem；都拿不到时用自绘箭头。
        let cursor = synthetic ? nil : NSCursor.currentSystem
        let image = cursor?.image
        let hot = cursor?.hotSpot ?? CGPoint(x: 4, y: 4)
        let tiff = image.flatMap { $0.size.width > 0 ? $0.tiffRepresentation : nil } ?? Self.fallbackArrow
        let size = image.flatMap { $0.size.width > 0 ? $0.size : nil } ?? CGSize(width: 18, height: 24)
        let signature = tiff.hashValue ^ Int(hot.x * 1000) ^ Int(hot.y * 7)
        guard signature != lastSignature else { return }
        lastSignature = signature
        guard let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:]) else { return }
        onChange?(CursorImage(png: png, hotX: hot.x, hotY: hot.y, width: size.width, height: size.height))
    }

    static let fallbackArrow: Data = {
        let image = NSImage(size: NSSize(width: 18, height: 24), flipped: true) { _ in
            let path = NSBezierPath()
            path.move(to: NSPoint(x: 4, y: 4))
            path.line(to: NSPoint(x: 4, y: 20))
            path.line(to: NSPoint(x: 8, y: 16))
            path.line(to: NSPoint(x: 11, y: 22))
            path.line(to: NSPoint(x: 13.5, y: 21))
            path.line(to: NSPoint(x: 10.5, y: 15))
            path.line(to: NSPoint(x: 15, y: 15))
            path.close()
            NSColor.black.setFill()
            path.fill()
            NSColor.white.setStroke()
            path.lineWidth = 1.2
            path.stroke()
            return true
        }
        return image.tiffRepresentation ?? Data()
    }()
}

/// 接收客户端发来的文件：顺序分块写临时文件，最后一块后改名落盘。
final class FileReceiver {
    private struct Transfer {
        var handle: FileHandle
        var temp: URL
        var name: String
        var next: Int
        var bytes: Int
    }

    let directory: URL
    private var transfers: [UUID: Transfer] = [:]

    init(directory: URL) { self.directory = directory }

    /// 返回要回给客户端的消息。
    func receive(_ chunk: FileChunk) -> [ControlMessage] {
        do {
            if chunk.index == 0 {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let temp = directory.appendingPathComponent(".partial-\(chunk.id.uuidString)")
                FileManager.default.createFile(atPath: temp.path, contents: nil)
                transfers[chunk.id] = Transfer(handle: try FileHandle(forWritingTo: temp), temp: temp, name: Self.sanitize(chunk.name), next: 0, bytes: 0)
            }
            guard var t = transfers[chunk.id], t.next == chunk.index, chunk.total > 0, chunk.index < chunk.total else {
                throw NSError(domain: "MacRemote", code: 1, userInfo: [NSLocalizedDescriptionKey: "分块顺序错误"])
            }
            t.bytes += chunk.data.count
            guard t.bytes <= FileChunk.maxFileSize else {
                throw NSError(domain: "MacRemote", code: 2, userInfo: [NSLocalizedDescriptionKey: "文件过大"])
            }
            try t.handle.write(contentsOf: chunk.data)
            t.next += 1
            transfers[chunk.id] = t
            guard chunk.index == chunk.total - 1 else { return [.fileAck(id: chunk.id, index: chunk.index)] }
            try t.handle.close()
            transfers[chunk.id] = nil
            let dest = uniqueURL(for: t.name)
            try FileManager.default.moveItem(at: t.temp, to: dest)
            return [.fileAck(id: chunk.id, index: chunk.index), .fileResult(id: chunk.id, success: true, message: "已保存到 下载/MacRemote/\(dest.lastPathComponent)")]
        } catch {
            cancel(chunk.id)
            return [.fileResult(id: chunk.id, success: false, message: "传输失败：\(error.localizedDescription)")]
        }
    }

    func cancelAll() { transfers.keys.forEach(cancel) }

    private func cancel(_ id: UUID) {
        guard let t = transfers.removeValue(forKey: id) else { return }
        try? t.handle.close()
        try? FileManager.default.removeItem(at: t.temp)
    }

    static func sanitize(_ name: String) -> String {
        var s = (name as NSString).lastPathComponent.replacingOccurrences(of: ":", with: "-")
        while s.hasPrefix(".") { s.removeFirst() }
        return s.isEmpty ? "未命名" : String(s.prefix(200))
    }

    private func uniqueURL(for name: String) -> URL {
        let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        var url = directory.appendingPathComponent(name)
        var i = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = directory.appendingPathComponent(ext.isEmpty ? "\(base) \(i)" : "\(base) \(i).\(ext)")
            i += 1
        }
        return url
    }
}

/// 应用列表：正在运行的普通应用 + 常见目录里已安装的应用，附 64px 图标。
enum AppCatalog {
    private static let iconCache = NSCache<NSString, NSData>()
    static let searchDirectories = ["/Applications", "/Applications/Utilities", "/System/Applications",
                                    "/System/Applications/Utilities", NSHomeDirectory() + "/Applications"]

    static func list() -> [AppEntry] {
        let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        var entries: [String: AppEntry] = [:]
        for app in running {
            guard let path = app.bundleURL?.path else { continue }
            entries[path] = AppEntry(id: path, name: app.localizedName ?? (path as NSString).lastPathComponent, bundleID: app.bundleIdentifier,
                                     running: true, active: app.isActive, icon: icon(path))
        }
        for dir in searchDirectories {
            guard let items = try? FileManager.default.contentsOfDirectory(atPath: dir) else { continue }
            for item in items where item.hasSuffix(".app") {
                let path = dir + "/" + item
                guard entries[path] == nil else { continue }
                entries[path] = AppEntry(id: path, name: FileManager.default.displayName(atPath: path).replacingOccurrences(of: ".app", with: ""),
                                         bundleID: Bundle(path: path)?.bundleIdentifier, running: false, active: false, icon: icon(path))
            }
        }
        return entries.values.sorted {
            if $0.running != $1.running { return $0.running }
            if $0.active != $1.active { return $0.active }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    static func open(_ path: String) {
        if let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleURL?.path == path }) {
            if app.isHidden { app.unhide() }
            app.activate()
        } else {
            NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: NSWorkspace.OpenConfiguration())
        }
    }

    private static func icon(_ path: String) -> Data? {
        if let cached = iconCache.object(forKey: path as NSString) { return cached as Data }
        let image = NSWorkspace.shared.icon(forFile: path)
        let size = 64
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: 4,
                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(x: 0, y: 0, width: size, height: size))
        NSGraphicsContext.restoreGraphicsState()
        guard let png = rep.representation(using: .png, properties: [:]) else { return nil }
        iconCache.setObject(png as NSData, forKey: path as NSString)
        return png
    }
}
#endif
