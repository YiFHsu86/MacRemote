#if os(iOS)
import RemoteKit
import SwiftUI
import UIKit

/// 隐藏的文本框：接住软键盘（含中文输入法的上屏结果）与外接键盘。
final class KeyCaptureField: UITextField, UITextFieldDelegate {
    weak var session: Session?
    private var heldUsages: [Int: (code: UInt16, modifiers: Modifiers)] = [:]
    private static let specialUsages: Set<Int> = Set([0x28, 0x29, 0x2A, 0x2B] + Array(0x3A ... 0x45) + Array(0x4A ... 0x52))

    override init(frame: CGRect) {
        super.init(frame: frame)
        autocorrectionType = .no
        autocapitalizationType = .none
        spellCheckingType = .no
        smartQuotesType = .no
        smartDashesType = .no
        smartInsertDeleteType = .no
        inlinePredictionType = .no
        keyboardAppearance = .dark
        tintColor = .clear
        textColor = .clear
        delegate = self
        inputAssistantItem.leadingBarButtonGroups = []
        inputAssistantItem.trailingBarButtonGroups = []
        addTarget(self, action: #selector(changed), for: .editingChanged)
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func changed() {
        guard markedTextRange == nil, let t = text, !t.isEmpty else { return }
        text = ""
        session?.typeText(t)
    }

    override func deleteBackward() {
        if (text ?? "").isEmpty { session?.keyPress(.delete) }
        super.deleteBackward()
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        if markedTextRange == nil, (text ?? "").isEmpty { session?.keyPress(.returnKey) }
        return false
    }

    // MARK: 外接键盘：带 ⌘⌃⌥ 的组合键和功能键直接按键码发送

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var unhandled = Set<UIPress>()
        for press in presses {
            guard let key = press.key, let mapped = map(key) else { unhandled.insert(press); continue }
            heldUsages[key.keyCode.rawValue] = mapped
            session?.send(.key(code: mapped.code, down: true, modifiers: mapped.modifiers))
        }
        if !unhandled.isEmpty { super.pressesBegan(unhandled, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        release(presses, event: event, cancelled: false)
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        release(presses, event: event, cancelled: true)
    }

    private func release(_ presses: Set<UIPress>, event: UIPressesEvent?, cancelled: Bool) {
        var unhandled = Set<UIPress>()
        for press in presses {
            guard let usage = press.key?.keyCode.rawValue, let held = heldUsages.removeValue(forKey: usage) else { unhandled.insert(press); continue }
            session?.send(.key(code: held.code, down: false, modifiers: held.modifiers))
        }
        guard !unhandled.isEmpty else { return }
        if cancelled { super.pressesCancelled(unhandled, with: event) } else { super.pressesEnded(unhandled, with: event) }
    }

    private func map(_ key: UIKey) -> (code: UInt16, modifiers: Modifiers)? {
        let usage = key.keyCode.rawValue
        guard let code = KeyCodes.keyCode(hidUsage: usage) else { return nil }
        var m: Modifiers = []
        if key.modifierFlags.contains(.command) { m.insert(.command) }
        if key.modifierFlags.contains(.control) { m.insert(.control) }
        if key.modifierFlags.contains(.alternate) { m.insert(.option) }
        if key.modifierFlags.contains(.shift) { m.insert(.shift) }
        let chord = !m.subtracting(.shift).isEmpty
        guard chord || (Self.specialUsages.contains(usage) && markedTextRange == nil) else { return nil }
        return (code, m)
    }
}

struct KeyboardCatcher: UIViewRepresentable {
    let session: Session
    @Binding var active: Bool

    func makeUIView(context: Context) -> KeyCaptureField {
        let f = KeyCaptureField()
        f.session = session
        return f
    }

    func updateUIView(_ f: KeyCaptureField, context: Context) {
        f.session = session
        DispatchQueue.main.async {
            if active, !f.isFirstResponder { f.becomeFirstResponder() }
            if !active, f.isFirstResponder { f.resignFirstResponder() }
        }
    }
}

struct KeyBar: View {
    @ObservedObject var session: Session

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                key("esc") { session.keyPress(.escape) }
                key("tab") { session.keyPress(.tab) }
                modifier("⌘", .command)
                modifier("⌥", .option)
                modifier("⌃", .control)
                modifier("⇧", .shift)
                key("←") { session.keyPress(.left) }
                key("↑") { session.keyPress(.up) }
                key("↓") { session.keyPress(.down) }
                key("→") { session.keyPress(.right) }
                key("⌫") { session.keyPress(.delete) }
                key("⌦") { session.keyPress(.forwardDelete) }
                key("⏎") { session.keyPress(.returnKey) }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
        .background(Color(white: 0.1))
    }

    private func key(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label).font(.system(size: 15, weight: .medium, design: .rounded)).frame(minWidth: 40, minHeight: 34)
        }
        .buttonStyle(KeyStyle(active: false))
    }

    private func modifier(_ label: String, _ m: Modifiers) -> some View {
        Button { session.toggleModifier(m) } label: {
            Text(label).font(.system(size: 17, weight: .semibold)).frame(minWidth: 40, minHeight: 34)
        }
        .buttonStyle(KeyStyle(active: session.pendingModifiers.contains(m)))
    }
}

struct KeyStyle: ButtonStyle {
    let active: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(active ? .black : .white)
            .background(active ? Color.white : Color(white: configuration.isPressed ? 0.35 : 0.22), in: RoundedRectangle(cornerRadius: 8))
    }
}
#endif
