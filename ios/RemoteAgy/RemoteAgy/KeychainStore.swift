import Foundation
import Security

enum KeychainStore {
    private static let service = "dev.remoteagy.ios.credentials"
    private static let serverURLKey = "serverURL"
    private static let tokenKey = "apiToken"

    static func saveCredentials(serverURL: String, token: String) {
        saveString(serverURL.trimmingCharacters(in: .whitespacesAndNewlines), account: serverURLKey)
        saveString(token.trimmingCharacters(in: .whitespacesAndNewlines), account: tokenKey)
    }

    static func loadCredentials() -> (serverURL: String, token: String)? {
        guard let url = loadString(account: serverURLKey),
              let token = loadString(account: tokenKey),
              !url.isEmpty,
              !token.isEmpty else {
            return nil
        }
        return (url, token)
    }

    static func clearCredentials() {
        deleteString(account: serverURLKey)
        deleteString(account: tokenKey)
    }

    private static func saveString(_ value: String, account: String) {
        guard let data = value.data(using: .utf8) else { return }
        deleteString(account: account)

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        SecItemAdd(query as CFDictionary, nil)
    }

    private static func loadString(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    private static func deleteString(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}
