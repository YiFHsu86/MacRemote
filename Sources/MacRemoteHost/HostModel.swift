import AppKit
import CoreImage.CIFilterBuiltins
import HostCore
import RemoteKit
import ServiceManagement
import SwiftUI

@MainActor
final class HostModel: ObservableObject {
    @Published private(set) var snapshot = HostSnapshot()
    @Published private(set) var screenPermission = Permissions.screenRecording
    @Published private(set) var accessibilityPermission = Permissions.accessibility
    @Published private(set) var displays: [DisplayInfo] = Displays.list()
    @Published private(set) var qrImage: NSImage?
    @Published var launchAtLogin = SMAppService.mainApp.status == .enabled {
        didSet {
            guard launchAtLogin != (SMAppService.mainApp.status == .enabled) else { return }
            do {
                if launchAtLogin { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                loginItemError = error.localizedDescription
                launchAtLogin = SMAppService.mainApp.status == .enabled
            }
        }
    }
    @Published var loginItemError: String?
    @Published private(set) var micDriverInstalled = MicDriverInstaller.isInstalled
    @Published private(set) var micDeviceReady = AudioDevices.device(uid: AudioDevices.micUID) != nil
    @Published var micDriverMessage: String?
    @AppStorage("relayAddress") var relayAddress = ""
    @Published var relayToken = ""
    private let relayKeychain = KeychainStore(service: "com.ifanhsu.macremote.host.relay")
    @AppStorage("micSwitchDefaultInput") var micSwitchDefaultInput = true {
        didSet { (server.micSink as? VirtualMicSink)?.switchDefaultInput = micSwitchDefaultInput }
    }

    @AppStorage("sharing") var sharing = true { didSet { sharing ? server.start() : server.stop() } }
    @AppStorage("inputAllowed") var inputAllowed = true { didSet { server.inputAllowed = inputAllowed } }
    @AppStorage("keepAwake") var keepAwake = true { didSet { server.keepAwake = keepAwake } }
    @AppStorage("clipboardSync") var clipboardSync = true { didSet { server.clipboardSync = clipboardSync } }
    @AppStorage("displayID") var displayID = Int(CGMainDisplayID()) { didSet { server.selectDisplay(CGDirectDisplayID(displayID)) } }

    let server: HostServer
    private var timer: Timer?
    private var qrSource: URL?

    var needsSetup: Bool { !screenPermission || !accessibilityPermission }

    init() {
        var config = HostConfig()
        config.version = HostApp.version
        server = HostServer(config: config, store: KeychainDeviceStore())
        server.inputAllowed = inputAllowed
        server.keepAwake = keepAwake
        server.clipboardSync = clipboardSync
        (server.micSink as? VirtualMicSink)?.switchDefaultInput = micSwitchDefaultInput
        if !displays.contains(where: { $0.id == UInt32(displayID) }) { displayID = Int(CGMainDisplayID()) }
        server.selectDisplay(CGDirectDisplayID(displayID))
        server.onSnapshot = { [weak self] in self?.apply($0) }
        relayToken = relayKeychain.get("token").map { String(decoding: $0, as: UTF8.self) } ?? ""
        server.configureRelay(address: relayAddress, token: relayToken)
        if sharing { server.start() } else { server.requestSnapshot() }
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshSystemState() }
        }
    }

    private func apply(_ s: HostSnapshot) {
        snapshot = s
        let url = s.pairingLink?.url
        if url != qrSource {
            qrSource = url
            qrImage = url.flatMap { Self.qrCode($0.absoluteString) }
        }
    }

    func refreshSystemState() {
        screenPermission = Permissions.screenRecording
        accessibilityPermission = Permissions.accessibility
        micDriverInstalled = MicDriverInstaller.isInstalled
        micDeviceReady = AudioDevices.device(uid: AudioDevices.micUID) != nil
        let now = Displays.list()
        if now != displays { displays = now }
    }

    func requestScreenRecording() {
        Permissions.requestScreenRecording()
        Permissions.openScreenRecordingSettings()
    }

    func requestAccessibility() {
        Permissions.requestAccessibility()
        Permissions.openAccessibilitySettings()
    }

    /// 保存并应用中继设置（地址存偏好设置，口令存钥匙串）；地址留空即关闭。
    func applyRelay() {
        relayAddress = relayAddress.trimmingCharacters(in: .whitespaces)
        relayToken = relayToken.trimmingCharacters(in: .whitespaces)
        if relayToken.isEmpty { relayKeychain.delete("token") } else { relayKeychain.set(Data(relayToken.utf8), for: "token") }
        server.configureRelay(address: relayAddress, token: relayToken)
    }

    func installMicDriver() {
        do {
            try MicDriverInstaller.install()
            micDriverMessage = "已安装。若“声音”设置里暂时看不到“MacRemote 麦克风”，等几秒或重新打开本程序。"
        } catch {
            micDriverMessage = error.localizedDescription
        }
        refreshSystemState()
    }

    func uninstallMicDriver() {
        do {
            try MicDriverInstaller.uninstall()
            micDriverMessage = "已卸载"
        } catch {
            micDriverMessage = error.localizedDescription
        }
        refreshSystemState()
    }

    func copyPairingLink() {
        guard let url = snapshot.pairingLink?.url else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
    }

    static func qrCode(_ text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
              let cg = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: output.extent.width / 2, height: output.extent.height / 2))
    }
}
