#if os(iOS)
import RemoteKit
import SwiftUI

struct Shortcut: Codable, Identifiable, Hashable {
    var id = UUID()
    var title: String
    var keyCode: UInt16
    var modifiers: Modifiers

    var keysLabel: String {
        var s = ""
        if modifiers.contains(.control) { s += "⌃" }
        if modifiers.contains(.option) { s += "⌥" }
        if modifiers.contains(.shift) { s += "⇧" }
        if modifiers.contains(.command) { s += "⌘" }
        return s + Shortcut.keyName(keyCode)
    }

    static func keyName(_ code: UInt16) -> String {
        if let special = SpecialKey.allCases.first(where: { $0.keyCode == code }) {
            switch special {
            case .escape: return "esc"
            case .tab: return "⇥"
            case .returnKey: return "↩"
            case .delete: return "⌫"
            case .forwardDelete: return "⌦"
            case .space: return "空格"
            case .left: return "←"
            case .right: return "→"
            case .up: return "↑"
            case .down: return "↓"
            default: return special.rawValue.uppercased()
            }
        }
        for ch in "abcdefghijklmnopqrstuvwxyz0123456789-=[];',./`\\" where KeyCodes.keyCode(for: ch)?.code == code {
            return String(ch).uppercased()
        }
        return "#\(code)"
    }

    static func make(_ title: String, _ ch: Character, _ m: Modifiers) -> Shortcut {
        Shortcut(title: title, keyCode: KeyCodes.keyCode(for: ch)!.code, modifiers: m)
    }

    static let presets: [Shortcut] = [
        make("拷贝", "c", .command), make("粘贴", "v", .command), make("剪切", "x", .command),
        make("撤销", "z", .command), make("重做", "z", [.command, .shift]), make("全选", "a", .command),
        make("保存", "s", .command), make("查找", "f", .command), make("新建标签", "t", .command),
        make("关闭窗口", "w", .command), make("退出应用", "q", .command),
        Shortcut(title: "切换应用", keyCode: SpecialKey.tab.keyCode, modifiers: .command),
        Shortcut(title: "聚焦搜索", keyCode: SpecialKey.space.keyCode, modifiers: .command),
        Shortcut(title: "调度中心", keyCode: SpecialKey.up.keyCode, modifiers: .control),
        Shortcut(title: "显示桌面", keyCode: SpecialKey.f11.keyCode, modifiers: []),
        make("截屏区域", "4", [.command, .shift]), make("截屏工具", "5", [.command, .shift]),
        Shortcut(title: "强制退出", keyCode: SpecialKey.escape.keyCode, modifiers: [.command, .option]),
        make("隐藏应用", "h", .command), make("偏好设置", ",", .command),
    ]

    static let defaultSet: [Shortcut] = presets.filter {
        ["拷贝", "粘贴", "撤销", "全选", "切换应用", "聚焦搜索", "调度中心", "关闭窗口", "截屏区域"].contains($0.title)
    }
}

@MainActor
final class ShortcutStore: ObservableObject {
    static let shared = ShortcutStore()
    @Published var items: [Shortcut] { didSet { save() } }

    private init() {
        items = UserDefaults.standard.data(forKey: "shortcuts").flatMap { try? JSONDecoder().decode([Shortcut].self, from: $0) }
            ?? Shortcut.defaultSet
    }

    private func save() { UserDefaults.standard.set(try? JSONEncoder().encode(items), forKey: "shortcuts") }
    func reset() { items = Shortcut.defaultSet }
}

struct ShortcutBar: View {
    @ObservedObject var session: Session
    @ObservedObject var store = ShortcutStore.shared

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(store.items) { s in
                    Button { session.keyPress(s.keyCode, modifiers: s.modifiers) } label: {
                        VStack(spacing: 1) {
                            Text(s.keysLabel).font(.system(size: 13, weight: .semibold, design: .rounded))
                            Text(s.title).font(.system(size: 9)).opacity(0.7)
                        }
                        .frame(minWidth: 54, minHeight: 38)
                        .padding(.horizontal, 4)
                    }
                    .buttonStyle(KeyStyle(active: false))
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
        .background(Color(white: 0.06))
    }
}

struct ShortcutEditor: View {
    @ObservedObject var store = ShortcutStore.shared
    @State private var custom = Shortcut(title: "", keyCode: 0, modifiers: .command)
    @State private var customKey = ""

    var body: some View {
        Form {
            Section {
                ForEach(store.items) { s in LabeledContent(s.title, value: s.keysLabel) }
                    .onDelete { store.items.remove(atOffsets: $0) }
                    .onMove { store.items.move(fromOffsets: $0, toOffset: $1) }
            } header: {
                Text("快捷键栏")
            } footer: {
                Text("左滑删除，拖动右侧把手调整顺序。")
            }
            Section("添加常用快捷键") {
                ForEach(Shortcut.presets.filter { p in !store.items.contains { $0.title == p.title } }, id: \.title) { p in
                    Button { store.items.append(Shortcut(title: p.title, keyCode: p.keyCode, modifiers: p.modifiers)) } label: {
                        LabeledContent(p.title, value: p.keysLabel)
                    }
                }
            }
            Section("自定义") {
                TextField("名称", text: $custom.title)
                HStack {
                    modToggle("⌃", .control); modToggle("⌥", .option); modToggle("⇧", .shift); modToggle("⌘", .command)
                }
                TextField("按键（一个字母、数字或符号）", text: $customKey)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Button("添加") {
                    guard let ch = customKey.lowercased().first, let code = KeyCodes.keyCode(for: ch)?.code else { return }
                    var s = custom
                    s.id = UUID()
                    s.keyCode = code
                    if s.title.isEmpty { s.title = s.keysLabel }
                    store.items.append(s)
                    custom = Shortcut(title: "", keyCode: 0, modifiers: .command)
                    customKey = ""
                }
                .disabled(customKey.lowercased().first.flatMap { KeyCodes.keyCode(for: $0) } == nil)
            }
            Section { Button("恢复默认", role: .destructive) { store.reset() } }
        }
        .navigationTitle("快捷键")
        .toolbar { EditButton() }
    }

    private func modToggle(_ label: String, _ m: Modifiers) -> some View {
        Button(label) {
            if custom.modifiers.contains(m) { custom.modifiers.remove(m) } else { custom.modifiers.insert(m) }
        }
        .buttonStyle(.bordered)
        .tint(custom.modifiers.contains(m) ? .accentColor : .gray)
    }
}
#endif
