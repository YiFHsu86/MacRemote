import Foundation
import HostCore
import RemoteKit
import VideoToolbox

let arguments = CommandLine.arguments

func argumentValue(_ name: String) -> String? {
    guard let i = arguments.firstIndex(of: name), i + 1 < arguments.count else { return nil }
    return arguments[i + 1]
}

if arguments.contains("--selftest") {
    // 打包冒烟：编码器可用、显示器可枚举、协议往返正常。
    let encoder = try? VideoEncoder(width: 1280, height: 720, fps: 60, bitrateKbps: 8000)
    let link = PairingLink(macID: UUID(), macName: "t", addresses: ["192.168.1.2"], port: 1, pairingID: UUID(), secret: randomBytes(32))
    let ok = encoder != nil && !Displays.list().isEmpty && PairingLink(url: link.url) == link
    print(ok ? "selftest ok codec=\(encoder!.codec.label) displays=\(Displays.list().count)" : "selftest failed")
    exit(ok ? 0 : 1)
}

if arguments.contains("--virtual-display-test") {
    // M0 验证：创建 1280×800 HiDPI 虚拟显示器，确认系统识别后立即移除（不需要任何权限）。
    print("supported=\(VirtualDisplayManager.isSupported)")
    let manager = VirtualDisplayManager()
    let w = argumentValue("--size").flatMap { Int($0.split(separator: "x").first ?? "") } ?? 1280
    let h = argumentValue("--size").flatMap { Int($0.split(separator: "x").last ?? "") } ?? 800
    guard let id = manager.acquire(VirtualDisplaySpec(width: w, height: h), name: "MacRemote 自测") else {
        print("virtual-display-test failed: 创建失败")
        exit(1)
    }
    RunLoop.main.run(until: Date().addingTimeInterval(1.5))
    let listed = Displays.list().first { $0.id == id }
    let pixel = Displays.pixelSize(id)
    print("created id=\(id) listed=\(listed != nil) points=\(listed.map { "\($0.width)x\($0.height)" } ?? "-") pixels=\(Int(pixel.width))x\(Int(pixel.height))")
    manager.releaseNow()
    RunLoop.main.run(until: Date().addingTimeInterval(1.0))
    let gone = !Displays.list().contains { $0.id == id }
    print("released=\(gone)")
    let hidpi = Int(pixel.width) == (listed?.width ?? 0) * 2
    print("hidpi=\(hidpi)")
    print(listed != nil && gone && hidpi ? "virtual-display-test ok" : "virtual-display-test failed")
    exit(listed != nil && gone && hidpi ? 0 : 1)
}

if arguments.contains("--headless") {
    // 无界面测试模式：--synthetic 用合成画面（不需要屏幕录制权限），--log-input 打印收到的输入。
    var config = HostConfig()
    config.synthetic = arguments.contains("--synthetic")
    config.logInput = arguments.contains("--log-input")
    config.version = HostApp.version
    if let p = argumentValue("--port").flatMap(UInt16.init) { config.port = p }
    if let n = argumentValue("--name") { config.name = n }
    let dir = argumentValue("--store").map { URL(fileURLWithPath: $0) }
        ?? FileManager.default.temporaryDirectory.appendingPathComponent("macremote-headless")
    config.downloadsDirectory = dir.appendingPathComponent("Downloads")
    let server = HostServer(config: config, store: FileDeviceStore(directory: dir))
    var lastLink: URL?
    var lastActive: String?
    var lastRelay: String?
    server.onSnapshot = { s in
        if let e = s.error { print("[host] 错误：\(e)") }
        if let url = s.pairingLink?.url, url != lastLink {
            lastLink = url
            print("[host] 配对链接：\(url.absoluteString)")
        }
        if s.relayAddress != nil, s.relayState.label != lastRelay {
            lastRelay = s.relayState.label
            print("[host] 中继：\(s.relayState.label)")
        }
        let active = s.active.map { "\($0.name) @ \($0.address)" }
        if active != lastActive {
            lastActive = active
            print(active.map { "[host] 已连接：\($0)" } ?? "[host] 无设备连接")
        }
        if let st = s.active?.stats {
            print(String(format: "[stats] %dx%d %@ %.0ffps %.0fkbps 目标%.0fkbps 时延%.1fms 编码%.1fms 丢帧%d",
                         st.width, st.height, st.codec, st.fps, st.bitrateKbps, st.targetKbps, st.latencyMs, st.encodeMs, st.dropped))
        }
    }
    print("[host] 无界面模式 端口 \(config.port) 合成画面=\(config.synthetic) 存储 \(dir.path)")
    server.start()
    if let relay = argumentValue("--relay") {
        server.configureRelay(address: relay, token: argumentValue("--relay-token") ?? ProcessInfo.processInfo.environment["MACREMOTE_RELAY_TOKEN"])
    }
    setvbuf(stdout, nil, _IOLBF, 0)
    RunLoop.main.run()
} else {
    HostApp.main()
}
