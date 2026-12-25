import Foundation
import Security
#if os(macOS)
import TVPlayerKit
#endif

enum KeychainStore {
    private static let scope = SeikaiClient.origin?.absoluteString ?? "unconfigured"
    #if os(macOS)
    /// Named after the server, as the Keychain item is.
    private static var file: TVSecretFile {
        TVSecretFile("device-\(scope.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "server").json")
    }

    static func save(_ account: PairedAccount) throws { try file.save(JSONEncoder().encode(account)) }
    static func load() throws -> PairedAccount? {
        try file.load().map { try JSONDecoder().decode(PairedAccount.self, from: $0) }
    }
    static func delete() throws { try file.delete() }
    #else
    private static var signedOutKey: String { "seikai.signedOut.\(scope)" }
    private static var storageError: SeikaiClientError {
        .unavailable("Can’t access Keychain. Unlock this device and try again.")
    }
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "org.example.seikai") + ".device",
         kSecAttrAccount as String: scope]
    }

    static func save(_ account: PairedAccount) throws {
        var item = query
        item[kSecValueData as String] = try JSONEncoder().encode(account)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        try delete()
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else {
            throw storageError
        }
    }

    static func load() throws -> PairedAccount? {
        if UserDefaults.standard.bool(forKey: signedOutKey) {
            try delete()
            return nil
        }
        var item = query
        item[kSecReturnData as String] = true
        var result: AnyObject?
        let status = SecItemCopyMatching(item as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw storageError }
        return try JSONDecoder().decode(PairedAccount.self, from: data)
    }

    static func delete() throws {
        // Fail closed across restarts even if Keychain is temporarily locked during sign-out.
        UserDefaults.standard.set(true, forKey: signedOutKey)
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw storageError }
        UserDefaults.standard.removeObject(forKey: signedOutKey)
    }
    #endif
}
