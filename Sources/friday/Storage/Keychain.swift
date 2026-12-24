import Foundation
import Security

/// The Groq API key, the only secret Friday keeps.
enum Keychain {
    private nonisolated(unsafe) static let item: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.friday.app",
        // Named by an earlier version; renaming it would lose saved keys.
        kSecAttrAccount as String: "classifier-api-key",
    ]

    /// Off the main thread: a read after a re-sign can block on a system prompt.
    static func groqKey() async -> String? {
        await Task.detached(priority: .userInitiated) {
            var query = item
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var found: CFTypeRef?
            guard SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess,
                  let data = found as? Data, let key = String(data: data, encoding: .utf8), !key.isEmpty
            else { return nil }
            return key
        }.value
    }

    /// Nil removes the key. False when the Keychain refused.
    static func setGroqKey(_ key: String?) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            guard let key else {
                let status = SecItemDelete(item as CFDictionary)
                return status == errSecSuccess || status == errSecItemNotFound
            }
            let value = [kSecValueData as String: Data(key.utf8)]
            let status = SecItemUpdate(item as CFDictionary, value as CFDictionary)
            guard status == errSecItemNotFound else { return status == errSecSuccess }
            return SecItemAdd(item.merging(value) { $1 } as CFDictionary, nil) == errSecSuccess
        }.value
    }
}
