import HostCore
import RemoteKit
import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var model: HostModel
    @State private var revoking: PairedDevice?

    var body: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    Image(systemName: model.snapshot.active != nil ? "macbook.and.iphone" : "display")
                        .font(.system(size: 30))
                        .foregroundStyle(model.sharing ? Color.accentColor : .secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(statusTitle).font(.headline)
                        Text(statusDetail).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle("共享", isOn: $model.sharing).toggleStyle(.switch).labelsHidden()
                }
                if let e = model.snapshot.error { Label(e, systemImage: "exclamationmark.triangle").foregroundStyle(.red) }
            }

            Section("权限") {
                PermissionRow(title: "屏幕录制", detail: "让 iPhone 看到 Mac 画面", granted: model.screenPermission,
                              action: model.requestScreenRecording)
                PermissionRow(title: "辅助功能", detail: "让 iPhone 点击、滚动和打字", granted: model.accessibilityPermission,
                              action: model.requestAccessibility)
                if model.needsSetup {
                    Text("在系统设置里打开 MacRemoteHost 的开关。屏幕录制授权后可能需要退出并重新打开本程序。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            if let active = model.snapshot.active {
                Section("当前连接") {
                    LabeledContent("设备", value: active.name)
                    LabeledContent("线路", value: "\(active.kind.label) · \(active.address)")
                    if let s = active.stats {
                        LabeledContent("画面", value: "\(s.width)×\(s.height) · \(s.codec) · \(Int(s.fps)) fps")
                        LabeledContent("码率", value: String(format: "%.1f Mbps（目标 %.1f）", s.bitrateKbps / 1000, s.targetKbps / 1000))
                        LabeledContent("时延", value: String(format: "往返 %.0f ms · 编码 %.1f ms", s.latencyMs, s.encodeMs))
                    }
                    if active.micActive { LabeledContent("麦克风", value: "iPhone 正作为 Mac 的麦克风") }
                    if let vid = model.server.virtualDisplays.currentID {
                        LabeledContent("虚拟显示器", value: "运行中（ID \(vid)），断开 30 秒后移除")
                    }
                    Button("断开该设备", role: .destructive) { model.server.disconnectActive() }
                }
            }

            if model.sharing {
                PairingSection()
            }

            Section {
                TextField("中继地址（如 vps.example.com:47421）", text: $model.relayAddress)
                    .textFieldStyle(.roundedBorder)
                SecureField("中继口令", text: $model.relayToken)
                    .textFieldStyle(.roundedBorder)
                HStack {
                    Image(systemName: model.snapshot.relayState == .online ? "checkmark.circle.fill" : "circle.dashed")
                        .foregroundStyle(model.snapshot.relayState == .online ? .green : .secondary)
                    Text(model.snapshot.relayState.label).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("保存并连接", action: model.applyRelay)
                }
            } header: {
                Text("外网中继")
            } footer: {
                Text("在外面（不在同一 Wi-Fi）时，iPhone 经你自己的 VPS 中继连到这台 Mac；画面和输入仍是端到端加密，中继看不到内容。地址留空即关闭。配置后在家扫一次码，或在家连一次，iPhone 会记住中继地址。")
            }

            Section("选项") {
                Toggle("允许远程键盘和指针", isOn: $model.inputAllowed)
                Toggle("同步剪贴板（文本）", isOn: $model.clipboardSync)
                Toggle("共享时保持唤醒", isOn: $model.keepAwake)
                Toggle("登录时自动启动", isOn: $model.launchAtLogin)
                if let e = model.loginItemError { Text(e).font(.caption).foregroundStyle(.red) }
                if model.displays.count > 1 {
                    Picker("默认共享的显示器", selection: $model.displayID) {
                        ForEach(model.displays) { d in Text("\(d.name)（\(d.width)×\(d.height)）").tag(Int(d.id)) }
                    }
                }
            }

            Section {
                HStack {
                    Image(systemName: model.micDeviceReady ? "checkmark.circle.fill" : "mic.slash")
                        .foregroundStyle(model.micDeviceReady ? .green : .secondary)
                    VStack(alignment: .leading) {
                        Text("MacRemote 麦克风驱动")
                        Text(model.micDeviceReady ? "已安装，iPhone 可作为 Mac 的麦克风" : model.micDriverInstalled ? "已安装，等待系统加载" : "未安装")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if model.micDriverInstalled {
                        Button("卸载", role: .destructive, action: model.uninstallMicDriver)
                    } else {
                        Button("安装…", action: model.installMicDriver).disabled(MicDriverInstaller.bundledDriver == nil)
                    }
                }
                Toggle("使用期间自动设为默认输入设备", isOn: $model.micSwitchDefaultInput)
                if let m = model.micDriverMessage { Text(m).font(.caption).foregroundStyle(.secondary) }
            } header: {
                Text("iPhone 麦克风")
            } footer: {
                Text("安装需要管理员密码，会重启系统音频服务（所有声音中断 1～2 秒）。安装后在 iPhone 上打开“用作 Mac 的麦克风”，Mac 上的应用选择“MacRemote 麦克风”作为输入即可；结束后自动恢复原来的输入设备。")
            }

            Section("已配对设备") {
                if model.snapshot.devices.isEmpty {
                    Text("还没有配对的设备").foregroundStyle(.secondary)
                }
                ForEach(model.snapshot.devices) { d in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(d.name)
                            Text("配对于 \(d.pairedAt.formatted(date: .abbreviated, time: .shortened))"
                                + (d.lastSeen.map { " · 最近 \($0.formatted(.relative(presentation: .named)))" } ?? ""))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("撤销", role: .destructive) { revoking = d }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { model.refreshSystemState() }
        .confirmationDialog("撤销 \(revoking?.name ?? "")？", isPresented: Binding(get: { revoking != nil }, set: { if !$0 { revoking = nil } })) {
            Button("撤销", role: .destructive) {
                if let d = revoking { model.server.revoke(d.id) }
                revoking = nil
            }
        } message: {
            Text("该设备会立即断开，之后需要重新扫码配对。")
        }
    }

    private var statusTitle: String {
        if !model.sharing { return "已停止共享" }
        if let a = model.snapshot.active { return "\(a.name) 正在控制" }
        return model.snapshot.running ? "正在共享，等待连接" : "正在启动…"
    }

    private var statusDetail: String {
        model.sharing ? "端口 \(model.snapshot.port) · 同一时间只允许一台设备控制" : "打开开关后 iPhone 才能连接"
    }
}

struct PermissionRow: View {
    let title: String
    let detail: String
    let granted: Bool
    let action: () -> Void

    var body: some View {
        HStack {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(granted ? .green : .orange)
            VStack(alignment: .leading) {
                Text(title)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if granted { Text("已允许").foregroundStyle(.secondary) } else { Button("去授权", action: action) }
        }
    }
}

struct PairingSection: View {
    @EnvironmentObject var model: HostModel

    var body: some View {
        Section("配对新设备") {
            if let link = model.snapshot.pairingLink {
                HStack(alignment: .top, spacing: 16) {
                    if let qr = model.qrImage {
                        Image(nsImage: qr).interpolation(.none).resizable().frame(width: 180, height: 180)
                            .padding(6).background(.white, in: RoundedRectangle(cornerRadius: 8))
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        Text("用 iPhone / iPad 上的 MacRemote 扫描二维码").font(.subheadline)
                        if let exp = model.snapshot.pairingExpiresAt {
                            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                                let left = max(0, Int(exp.timeIntervalSince(ctx.date)))
                                Text("一次性配对码，\(left / 60):\(String(format: "%02d", left % 60)) 后自动更换")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        ForEach(link.addresses, id: \.self) { a in
                            Label("\(NetworkInfo.classify(a).label)  \(a):\(link.port)",
                                  systemImage: NetworkInfo.classify(a) == .tailscale ? "globe" : "wifi")
                                .font(.caption.monospaced())
                        }
                        if let r = link.relay {
                            Label("外网中继  \(r)", systemImage: "point.3.connected.trianglepath.dotted").font(.caption.monospaced())
                        }
                        if link.relay == nil, !link.addresses.contains(where: { NetworkInfo.classify($0) == .tailscale }) {
                            Text("在外面用：在下方“外网中继”填你的 VPS 中继，或在 Mac 和 iPhone 上都装 Tailscale。")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        HStack {
                            Button("复制配对链接", action: model.copyPairingLink)
                            Button("换一个配对码") { model.server.refreshPairing() }
                        }
                    }
                }
                Text("二维码含一次性密钥，请勿外传。").font(.caption).foregroundStyle(.secondary)
            } else {
                Text("共享启动后显示二维码").foregroundStyle(.secondary)
            }
        }
    }
}
