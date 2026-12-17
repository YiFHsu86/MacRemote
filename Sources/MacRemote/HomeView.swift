#if os(iOS)
import RemoteKit
import SwiftUI

struct HomeView: View {
    @EnvironmentObject var model: AppModel
    @State private var showScanner = false
    @State private var showPaste = false
    @State private var pasteText = ""
    @State private var editing: SavedMac?
    @State private var showSettings = false

    var body: some View {
        ZStack {
            home
            // 不用 fullScreenCover：根视图控制器必须是 RootHostingController，指针锁定才生效。
            if let session = model.session {
                RemoteDesktopView(session: session)
                    .environmentObject(model)
                    .transition(.move(edge: .bottom))
                    .zIndex(1)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: model.session?.id)
    }

    private var home: some View {
        NavigationStack {
            List {
                if model.macs.isEmpty {
                    Section { Onboarding(scan: { showScanner = true }) }
                } else {
                    Section("我的 Mac") {
                        ForEach(model.macs) { mac in
                            Button { model.connect(mac) } label: { MacRow(mac: mac) }
                                .swipeActions {
                                    Button("忘记", role: .destructive) { model.forget(mac) }
                                    Button("编辑") { editing = mac }.tint(.gray)
                                }
                                .contextMenu {
                                    Button("连接", systemImage: "play.fill") { model.connect(mac) }
                                    Button("编辑地址", systemImage: "pencil") { editing = mac }
                                    Button("忘记这台 Mac", systemImage: "trash", role: .destructive) { model.forget(mac) }
                                }
                        }
                    }
                    Section {
                        Button("扫码配对另一台 Mac", systemImage: "qrcode.viewfinder") { showScanner = true }
                    }
                }
            }
            .navigationTitle("MacRemote")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("设置", systemImage: "gearshape") { showSettings = true }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button("扫描 Mac 上的二维码", systemImage: "qrcode.viewfinder") { showScanner = true }
                        Button("粘贴配对链接", systemImage: "doc.on.clipboard") {
                            pasteText = UIPasteboard.general.string ?? ""
                            showPaste = true
                        }
                    } label: { Image(systemName: "plus") }
                }
            }
            .sheet(isPresented: $showScanner) {
                ScannerSheet { link in
                    showScanner = false
                    model.pair(link)
                }
            }
            .sheet(item: $editing) { mac in MacEditView(mac: mac) }
            .sheet(isPresented: $showSettings) { SettingsView() }
            .alert("粘贴配对链接", isPresented: $showPaste) {
                TextField("macremote://pair?...", text: $pasteText)
                Button("配对") {
                    if let link = PairingLink(string: pasteText) { model.pair(link) } else { model.alert = "链接无效" }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("在 Mac 伴侣程序里点“复制配对链接”，通过“通用剪贴板”粘贴到这里。")
            }
            .alert(model.alert ?? "", isPresented: Binding(get: { model.alert != nil }, set: { if !$0 { model.alert = nil } })) {
                Button("好") {}
            }
            .onAppear { model.autoConnectIfNeeded() }
        }
    }
}

struct MacRow: View {
    let mac: SavedMac

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "desktopcomputer").font(.title2).foregroundStyle(.tint).frame(width: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text(mac.name).font(.headline).foregroundStyle(.primary)
                Text(mac.routeSummary.isEmpty ? "没有地址" : mac.routeSummary).font(.caption).foregroundStyle(.secondary)
                if let d = mac.lastConnected {
                    Text("上次连接 \(d.formatted(.relative(presentation: .named)))" + (mac.lastRoute.map { " · \($0)" } ?? ""))
                        .font(.caption2).foregroundStyle(.tertiary)
                }
            }
            Spacer()
            Image(systemName: "chevron.right").foregroundStyle(.tertiary)
        }
        .padding(.vertical, 4)
    }
}

struct Onboarding: View {
    let scan: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("用 iPhone 控制你的 Mac", systemImage: "macbook.and.iphone").font(.title3.bold())
            step(1, "在 Mac 上打开 MacRemoteHost，按提示允许“屏幕录制”和“辅助功能”。")
            step(2, "iPhone 和 Mac 连同一个 Wi-Fi，扫描 Mac 上显示的二维码。")
            step(3, "想在外面用：两台设备都装 Tailscale 并登录同一账号，出门前在家连一次。")
            Button(action: scan) {
                Label("扫描二维码", systemImage: "qrcode.viewfinder").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
        .padding(.vertical, 8)
    }

    private func step(_ n: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(n)").font(.caption.bold()).frame(width: 22, height: 22).background(.tint.opacity(0.15), in: Circle())
            Text(text).font(.subheadline)
        }
    }
}

struct MacEditView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State var mac: SavedMac
    @State private var newAddress = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("名称") { TextField("名称", text: $mac.name) }
                Section {
                    ForEach(mac.addresses, id: \.self) { a in
                        LabeledContent(a, value: NetworkInfo.classify(a).label)
                    }
                } header: {
                    Text("Mac 提供的地址")
                } footer: {
                    Text("每次连接后自动更新。")
                }
                Section {
                    ForEach(mac.customAddresses, id: \.self) { a in
                        LabeledContent(a, value: NetworkInfo.classify(a).label)
                    }
                    .onDelete { mac.customAddresses.remove(atOffsets: $0) }
                    HStack {
                        TextField("IP 或域名，如 mini.tailnet.ts.net", text: $newAddress)
                            .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                        Button("添加") {
                            let a = newAddress.trimmingCharacters(in: .whitespaces)
                            if !a.isEmpty, !mac.customAddresses.contains(a) { mac.customAddresses.append(a) }
                            newAddress = ""
                        }
                    }
                } header: {
                    Text("手动地址")
                } footer: {
                    Text("用自己的 VPN 或固定域名时填写。连接时所有地址同时尝试，先通的用。端口 \(mac.port)。")
                }
                Section {
                    TextField("如 vps.example.com:47421", text: Binding(get: { mac.relay ?? "" }, set: { mac.relay = $0.isEmpty ? nil : $0 }))
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                } header: {
                    Text("外网中继")
                } footer: {
                    Text("不在同一 Wi-Fi 时经中继连接。Mac 开启中继后，在家连一次会自动填好。")
                }
                Section {
                    Button("忘记这台 Mac", role: .destructive) {
                        model.forget(mac)
                        dismiss()
                    }
                }
            }
            .navigationTitle(mac.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        model.upsert(mac)
                        dismiss()
                    }
                }
            }
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @AppStorage("trackpadSensitivity") private var sensitivity = 1.6
    @AppStorage("maxLongEdge") private var maxLongEdge = 1920
    @AppStorage("fps") private var fps = 60
    @AppStorage("naturalScroll") private var naturalScroll = true
    @AppStorage("clipboardFromMac") private var clipboardFromMac = true
    @AppStorage("useVirtualDisplay") private var useVirtualDisplay = false
    @AppStorage("virtualScale") private var virtualScale = 1.5
    @AppStorage("directTouch") private var directTouch = false
    @AppStorage("localCursor") private var localCursor = true
    @AppStorage("macAudio") private var macAudio = true

    var body: some View {
        NavigationStack {
            Form {
                Section("连接") {
                    Toggle("打开 App 时自动连接上次的 Mac", isOn: $model.autoConnect)
                    Toggle("Mac 拷贝的内容自动同步到本机", isOn: $clipboardFromMac)
                    Toggle("播放 Mac 的声音", isOn: $macAudio)
                }
                Section {
                    Toggle("连接后显示手机尺寸的扩展屏幕", isOn: $useVirtualDisplay)
                    Picker("屏幕内容大小", selection: $virtualScale) {
                        Text("大").tag(1.2)
                        Text("适中").tag(1.5)
                        Text("小（显示更多）").tag(1.8)
                    }
                } header: {
                    Text("手机尺寸的扩展屏幕")
                } footer: {
                    Text("在 Mac 上新建一块与本机画面比例一致的扩展屏幕（像多接了一台显示器，初始是空桌面，可以把窗口拖过来），断开 30 秒后自动移除。不开时显示 Mac 原来的桌面。")
                }
                Section {
                    Toggle("直触模式（单指拖 = 鼠标拖）", isOn: $directTouch)
                    Toggle("在本机绘制光标（更跟手）", isOn: $localCursor)
                    NavigationLink("快捷键栏") { ShortcutEditor() }
                } header: {
                    Text("操作")
                } footer: {
                    Text("本机绘制光标：触控板一动光标立刻跟着动，不必等画面传回来。下次连接生效。")
                }
                Section {
                    Picker("清晰度", selection: $maxLongEdge) {
                        Text("流畅 1280").tag(1280)
                        Text("高清 1920").tag(1920)
                        Text("超清 2560").tag(2560)
                    }
                    Picker("帧率", selection: $fps) {
                        Text("30 fps").tag(30)
                        Text("60 fps").tag(60)
                    }
                } header: {
                    Text("画面")
                } footer: {
                    Text("蜂窝网络或上行较慢时选“流畅”。下次连接生效。")
                }
                Section("触控板") {
                    VStack(alignment: .leading) {
                        Text("指针速度 \(String(format: "%.1f", sensitivity))")
                        Slider(value: $sensitivity, in: 0.6 ... 4, step: 0.1)
                    }
                    Toggle("自然滚动", isOn: $naturalScroll)
                }
                Section("本机") {
                    LabeledContent("设备名", value: model.deviceName)
                    LabeledContent("版本", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "-")
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
    }
}
#endif
