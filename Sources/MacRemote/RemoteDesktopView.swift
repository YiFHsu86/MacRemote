#if os(iOS)
import PhotosUI
import RemoteKit
import SwiftUI

struct RemoteDesktopView: View {
    @ObservedObject var session: Session
    @EnvironmentObject var model: AppModel
    @ObservedObject private var pointerLock = PointerLock.shared
    @Environment(\.horizontalSizeClass) private var hSize
    @Environment(\.verticalSizeClass) private var vSize
    @AppStorage("trackpadSensitivity") private var sensitivity = 1.6
    @AppStorage("naturalScroll") private var naturalScroll = true
    @AppStorage("directTouch") private var directTouch = false
    @AppStorage("showShortcuts") private var showShortcuts = true
    @State private var showTrackpad: Bool?
    @State private var keyboardOn = false
    @State private var showDiagnostics = false
    @State private var showPasswordSetup = false
    @State private var confirmSleep = false
    @State private var fitToken = 0
    @State private var showApps = false
    @State private var showPhotoPicker = false
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var showFileImporter = false

    private var trackpadVisible: Bool { showTrackpad ?? (hSize == .compact && vSize == .regular) }

    var body: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                topBar
                ZStack {
                    ScreenCanvas(session: session, fitToken: fitToken, naturalScroll: naturalScroll, directTouch: directTouch)
                    KeyboardCatcher(session: session, active: $keyboardOn).frame(width: 1, height: 1).opacity(0.02)
                    statusOverlay
                    if session.state == .connected, session.hostInfo?.locked == true { lockCard }
                    if let t = session.transfer { transferBar(t) }
                    if session.micActive {
                        VStack {
                            Button { session.setMic(false) } label: {
                                Label("Mac 正在使用 iPhone 麦克风 · 点此停止", systemImage: "mic.fill")
                                    .font(.caption.bold()).padding(.horizontal, 12).padding(.vertical, 6)
                                    .background(Color.red.opacity(0.85), in: Capsule()).foregroundStyle(.white)
                            }
                            .padding(.top, session.transfer == nil ? 10 : 54)
                            Spacer()
                        }
                    }
                    if let toast = session.toast {
                        VStack {
                            Spacer()
                            Text(toast).font(.footnote).padding(.horizontal, 14).padding(.vertical, 8)
                                .background(.ultraThinMaterial, in: Capsule()).padding(.bottom, 12)
                        }
                        .transition(.opacity)
                        .allowsHitTesting(false)
                    }
                }
                .animation(.easeInOut(duration: 0.2), value: session.toast)
                if showShortcuts, session.state == .connected { ShortcutBar(session: session) }
                if keyboardOn { KeyBar(session: session) }
                if trackpadVisible {
                    Trackpad(session: session, sensitivity: sensitivity, naturalScroll: naturalScroll)
                        .frame(height: min(320, geo.size.height * (keyboardOn ? 0.2 : 0.34)))
                        .padding(8)
                }
            }
        }
        .background(Color.black.ignoresSafeArea())
        .onAppear { pointerLock.session = session }
        .onDisappear { pointerLock.wanted = false }
        .preferredColorScheme(.dark)
        .persistentSystemOverlays(.hidden)
        .sheet(isPresented: $showDiagnostics) { DiagnosticsView(session: session) }
        .sheet(isPresented: $showApps) { AppSwitcherView(session: session) }
        .photosPicker(isPresented: $showPhotoPicker, selection: $photoItems, maxSelectionCount: 30, matching: .any(of: [.images, .videos]),
                      preferredItemEncoding: .current)
        .onChange(of: photoItems) { _, items in
            guard !items.isEmpty else { return }
            photoItems = []
            Task {
                session.showToast("正在准备 \(items.count) 个项目…")
                var urls: [URL] = []
                for item in items {
                    if let f = try? await item.loadTransferable(type: PickedFile.self) { urls.append(f.url) }
                }
                session.sendFiles(urls)
            }
        }
        .fileImporter(isPresented: $showFileImporter, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { session.sendFiles(urls) }
        }
        .sheet(isPresented: $showPasswordSetup) {
            if let id = session.macID { UnlockPasswordSheet(macID: id, macName: session.macName) }
        }
        .confirmationDialog("让 Mac 睡眠？", isPresented: $confirmSleep, titleVisibility: .visible) {
            Button("睡眠", role: .destructive) { session.power(.sleep) }
        } message: {
            Text("睡眠后通常无法远程唤醒，需要有人在 Mac 旁边或在同一局域网内操作。")
        }
    }

    private var topBar: some View {
        HStack(spacing: 14) {
            Button { model.closeSession() } label: { Image(systemName: "xmark.circle.fill").font(.title2) }
                .foregroundStyle(.white.opacity(0.85))
            VStack(alignment: .leading, spacing: 1) {
                Text(session.macName).font(.subheadline.bold()).lineLimit(1)
                Text(subtitle).font(.caption2).foregroundStyle(subtitleColor).lineLimit(1)
            }
            Spacer(minLength: 4)
            Button { showApps = true } label: { Image(systemName: "square.grid.2x2") }
            displayMenu
            Button { showTrackpad = !trackpadVisible } label: {
                Image(systemName: trackpadVisible ? "rectangle.and.hand.point.up.left.fill" : "rectangle.and.hand.point.up.left")
            }
            Button { keyboardOn.toggle() } label: { Image(systemName: keyboardOn ? "keyboard.fill" : "keyboard") }
            moreMenu
        }
        .font(.system(size: 18))
        .foregroundStyle(.white)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(white: 0.08))
    }

    @ViewBuilder
    private var displayMenu: some View {
        if let info = session.hostInfo {
            Menu {
                Section("Mac 的显示器（原来的桌面）") {
                    ForEach(info.displays.filter { $0.id != info.virtualDisplayID }) { d in
                        Button { session.showPhysicalDisplay(d.id) } label: {
                            Label("\(d.name)  \(d.width)×\(d.height)",
                                  systemImage: !session.useVirtualDisplay && d.id == info.currentDisplayID ? "checkmark" : "display")
                        }
                    }
                }
                Section("新建一块扩展屏幕") {
                    Toggle(isOn: Binding(get: { session.useVirtualDisplay }, set: { session.useVirtualDisplay = $0 })) {
                        Label("手机尺寸的扩展屏幕", systemImage: "iphone")
                    }
                }
                Button { fitToken += 1 } label: { Label("适应屏幕", systemImage: "arrow.down.right.and.arrow.up.left") }
            } label: { Image(systemName: session.useVirtualDisplay ? "iphone" : "display") }
        }
    }

    private var moreMenu: some View {
        Menu {
            Section {
                Toggle(isOn: Binding(get: { session.macAudioEnabled }, set: { session.macAudioEnabled = $0 })) {
                    Label("播放 Mac 的声音", systemImage: "speaker.wave.2")
                }
                Toggle(isOn: Binding(get: { session.micActive }, set: { session.setMic($0) })) {
                    Label(session.hostInfo?.micAvailable == false ? "用作 Mac 的麦克风（Mac 未装驱动）" : "用作 Mac 的麦克风", systemImage: "mic")
                }
                if pointerLock.available {
                    Toggle(isOn: $pointerLock.wanted) { Label("锁定鼠标指针（外接鼠标 / 触控板）", systemImage: "cursorarrow.square") }
                }
                Toggle(isOn: $showShortcuts) { Label("快捷键栏", systemImage: "command") }
                Toggle(isOn: $directTouch) { Label("直触模式（单指拖 = 鼠标拖）", systemImage: "hand.draw") }
            }
            Section {
                Button { session.sendClipboard() } label: { Label("把剪贴板发到 Mac（文字 / 图片）", systemImage: "doc.on.clipboard") }
                Button { showPhotoPicker = true } label: { Label("发送照片或视频到 Mac…", systemImage: "photo.on.rectangle") }
                Button { showFileImporter = true } label: { Label("发送文件到 Mac…", systemImage: "folder") }
            }
            Section("Mac 电源") {
                Button { session.power(.lock) } label: { Label("锁定屏幕", systemImage: "lock") }
                Button { session.power(.displaySleep) } label: { Label("关闭显示器", systemImage: "moon") }
                Button { session.power(.wake) } label: { Label("唤醒显示器", systemImage: "sun.max") }
                Button(role: .destructive) { confirmSleep = true } label: { Label("睡眠…", systemImage: "powersleep") }
                Button { showPasswordSetup = true } label: { Label("解锁密码…", systemImage: "faceid") }
            }
            Button { showDiagnostics = true } label: { Label("连接诊断", systemImage: "gauge.with.dots.needle.33percent") }
        } label: { Image(systemName: "ellipsis.circle") }
    }

    private func transferBar(_ t: Session.Transfer) -> some View {
        VStack {
            HStack(spacing: 10) {
                ProgressView(value: t.progress).frame(width: 80)
                Text(t.fileCount > 1 ? "\(t.fileIndex + 1)/\(t.fileCount) \(t.name)" : t.name).font(.caption).lineLimit(1)
                Text("\(Int(t.progress * 100))%").font(.caption.monospacedDigit())
                Button { session.cancelTransfer() } label: { Image(systemName: "xmark.circle.fill") }
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(.ultraThinMaterial, in: Capsule())
            .padding(.top, 10)
            Spacer()
        }
    }

    private var lockCard: some View {
        VStack(spacing: 12) {
            Image(systemName: "lock.fill").font(.largeTitle)
            Text("Mac 已锁定").font(.headline)
            if let id = session.macID, UnlockVault.hasPassword(for: id) {
                Button {
                    Task { await session.unlockWithBiometrics() }
                } label: {
                    if session.unlocking { ProgressView().frame(maxWidth: .infinity) } else { Label("用面容 ID 解锁", systemImage: "faceid").frame(maxWidth: .infinity) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(session.unlocking)
            } else {
                Text("保存 Mac 的登录密码后，可用面容 ID 一键解锁。密码只存在这台设备的钥匙串里。")
                    .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button("设置解锁密码") { showPasswordSetup = true }.buttonStyle(.borderedProminent)
            }
            Text("也可以直接在画面上点击并用键盘输入密码。").font(.caption2).foregroundStyle(.tertiary)
        }
        .padding(20)
        .frame(maxWidth: 320)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18))
        .padding()
    }

    private var subtitle: String {
        switch session.state {
        case .connecting: return "正在连接…"
        case .reconnecting: return "正在重新连接…"
        case .failed: return "未连接"
        case .connected:
            var parts = [session.route]
            if let s = session.stats { parts.append("\(Int(s.latencyMs)) ms") }
            if let n = session.notice { parts.append(n) }
            return parts.joined(separator: " · ")
        }
    }

    private var subtitleColor: Color {
        if session.notice != nil { return .orange }
        if case .connected = session.state { return .green.opacity(0.9) }
        return .secondary
    }

    @ViewBuilder
    private var statusOverlay: some View {
        switch session.state {
        case .connected:
            if session.videoSize == .zero { ProgressView("等待画面…").tint(.white).foregroundStyle(.white) }
        case .connecting:
            ProgressView("正在连接 \(session.macName)…").tint(.white).foregroundStyle(.white)
        case .reconnecting(let reason):
            VStack(spacing: 10) {
                ProgressView().tint(.white)
                Text("正在重新连接").font(.headline)
                Text(reason).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            .padding(20).background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 14))
        case .failed(let message):
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill").font(.largeTitle).foregroundStyle(.orange)
                Text(message).font(.subheadline).multilineTextAlignment(.center)
                HStack {
                    Button("重试") { session.retryNow() }.buttonStyle(.borderedProminent)
                    Button("诊断") { showDiagnostics = true }.buttonStyle(.bordered)
                    Button("关闭") { model.closeSession() }.buttonStyle(.bordered)
                }
            }
            .padding(24).frame(maxWidth: 420).background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 16))
            .padding()
        }
    }
}

struct UnlockPasswordSheet: View {
    let macID: UUID
    let macName: String
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var error: String?
    @State private var saved = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("\(macName) 的登录密码", text: $password)
                        .textContentType(.password)
                } footer: {
                    Text("只保存在这台设备的钥匙串里（不进 iCloud），每次使用前需要面容 ID / 触控 ID 验证，经加密连接发给 Mac 后由伴侣程序在锁屏输入，不会被记录。Mac 重启后需要先在 Mac 上登录一次。")
                }
                if let error { Text(error).foregroundStyle(.red) }
                if saved || UnlockVault.hasPassword(for: macID) {
                    Section {
                        Button("删除已保存的密码", role: .destructive) {
                            UnlockVault.remove(for: macID)
                            saved = false
                            dismiss()
                        }
                    }
                }
            }
            .navigationTitle("解锁密码")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        do {
                            try UnlockVault.save(password, for: macID)
                            saved = true
                            dismiss()
                        } catch {
                            self.error = error.localizedDescription
                        }
                    }
                    .disabled(password.isEmpty)
                }
            }
        }
    }
}

struct DiagnosticsView: View {
    @ObservedObject var session: Session
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("连接") {
                    LabeledContent("状态", value: stateText)
                    LabeledContent("线路", value: session.route.isEmpty ? "-" : session.route)
                    LabeledContent("地址", value: session.routeAddress.isEmpty ? "-" : session.routeAddress)
                    LabeledContent("网络往返", value: session.rttMs.map { String(format: "%.1f ms", $0) } ?? "-")
                }
                if let s = session.stats {
                    Section("画面") {
                        LabeledContent("分辨率", value: "\(s.width)×\(s.height) · \(s.codec)")
                        LabeledContent("帧率", value: String(format: "Mac 发送 %.0f · 本机显示 %.0f fps", s.fps, session.clientFPS))
                        LabeledContent("码率", value: String(format: "%.1f Mbps（目标 %.1f）", s.bitrateKbps / 1000, s.targetKbps / 1000))
                        LabeledContent("画面时延", value: String(format: "%.0f ms（采集→本机确认）", s.latencyMs))
                        LabeledContent("编码耗时", value: String(format: "%.1f ms", s.encodeMs))
                        LabeledContent("丢帧（背压）", value: "\(s.dropped)/s")
                    }
                }
                if let h = session.hostInfo {
                    Section("Mac") {
                        LabeledContent("名称", value: h.name)
                        LabeledContent("伴侣程序版本", value: h.version)
                        LabeledContent("屏幕录制", value: h.screenPermission ? "已允许" : "未允许")
                        LabeledContent("辅助功能", value: h.accessibilityPermission ? "已允许" : "未允许")
                        LabeledContent("远程输入", value: h.inputAllowed ? "允许" : "已关闭")
                        ForEach(h.addresses, id: \.self) { a in LabeledContent(a, value: NetworkInfo.classify(a).label) }
                    }
                }
                Section {
                    Button("重新连接") { session.retryNow() }
                }
            }
            .navigationTitle("连接诊断")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
    }

    private var stateText: String {
        switch session.state {
        case .connecting: "连接中"
        case .connected: "已连接"
        case .reconnecting(let r): "重连中：\(r)"
        case .failed(let m): m
        }
    }
}
#endif
