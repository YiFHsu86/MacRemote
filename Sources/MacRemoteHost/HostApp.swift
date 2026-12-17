import AppKit
import HostCore
import SwiftUI

struct HostApp: App {
    static var version: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev" }

    @StateObject private var model = HostModel()

    var body: some Scene {
        MenuBarExtra {
            MenuContent().environmentObject(model)
        } label: {
            MenuLabel().environmentObject(model)
        }
        Window("MacRemote 伴侣程序", id: "settings") {
            SettingsView()
                .environmentObject(model)
                .frame(minWidth: 520, idealWidth: 560, minHeight: 560, idealHeight: 760)
        }
        .windowResizability(.contentSize)
    }
}

struct MenuLabel: View {
    @EnvironmentObject var model: HostModel
    @Environment(\.openWindow) private var openWindow
    @State private var launched = false

    var body: some View {
        Image(systemName: model.snapshot.active != nil ? "macbook.and.iphone" : model.sharing ? "display" : "display.trianglebadge.exclamationmark")
            .onAppear {
                guard !launched else { return }
                launched = true
                if model.needsSetup { openSettings(openWindow) }
            }
    }
}

@MainActor
func openSettings(_ openWindow: OpenWindowAction) {
    openWindow(id: "settings")
    NSApp.activate(ignoringOtherApps: true)
}

struct MenuContent: View {
    @EnvironmentObject var model: HostModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if let active = model.snapshot.active {
            Text("\(active.name) 正在控制（\(active.kind.label)）")
            Button("断开该设备") { model.server.disconnectActive() }
            Divider()
        }
        Text(model.sharing ? (model.snapshot.running ? "正在共享" : "共享启动中…") : "已停止共享")
        if model.needsSetup { Text("⚠︎ 权限未授予，请打开设置") }
        Toggle("共享这台 Mac", isOn: $model.sharing)
        Toggle("允许远程键盘和指针", isOn: $model.inputAllowed)
        Divider()
        Button("打开设置与配对…") { openSettings(openWindow) }
            .keyboardShortcut(",")
        Button("退出 MacRemote") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}
