#if os(iOS)
import Foundation
import LocalAuthentication
import Security

/// 每台 Mac 的登录密码：只存本机钥匙串，读取需要面容 ID / 触控 ID（或设备密码），不进 iCloud。
enum UnlockVault {
    private static let service = "com.ifanhsu.macremote.unlock"

    enum VaultError: LocalizedError {
        case status(OSStatus)
        case noPasscode

        var errorDescription: String? {
            switch self {
            case .noPasscode: "这台设备没有设置锁屏密码，无法安全保存 Mac 密码"
            case .status(let s): s == errSecUserCanceled ? "已取消" : "钥匙串错误 \(s)"
            }
        }
    }

    private static func query(_ macID: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: macID.uuidString]
    }

    static func hasPassword(for macID: UUID) -> Bool {
        var q = query(macID)
        let context = LAContext()
        context.interactionNotAllowed = true
        q[kSecUseAuthenticationContext as String] = context
        let status = SecItemCopyMatching(q as CFDictionary, nil)
        return status == errSecSuccess || status == errSecInteractionNotAllowed
    }

    static func save(_ password: String, for macID: UUID) throws {
        guard LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else { throw VaultError.noPasscode }
        SecItemDelete(query(macID) as CFDictionary)
        var error: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, .userPresence, &error) else {
            throw VaultError.noPasscode
        }
        var q = query(macID)
        q[kSecValueData as String] = Data(password.utf8)
        q[kSecAttrAccessControl as String] = access
        let status = SecItemAdd(q as CFDictionary, nil)
        guard status == errSecSuccess else { throw VaultError.status(status) }
    }

    static func remove(for macID: UUID) { SecItemDelete(query(macID) as CFDictionary) }

    /// 弹出面容 ID 验证后返回密码。在后台线程执行，避免阻塞界面。
    static func read(for macID: UUID, reason: String) async throws -> String {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                var q = query(macID)
                let context = LAContext()
                context.localizedReason = reason
                q[kSecUseAuthenticationContext as String] = context
                q[kSecReturnData as String] = true
                var out: CFTypeRef?
                let status = SecItemCopyMatching(q as CFDictionary, &out)
                if status == errSecSuccess, let data = out as? Data, let s = String(data: data, encoding: .utf8) {
                    cont.resume(returning: s)
                } else {
                    cont.resume(throwing: VaultError.status(status))
                }
            }
        }
    }
}
#endif
