import Foundation
import HermesCore
import Security

/// Where the push settings live: the ntfy address and topic beside the app's own defaults, the keys
/// and the password in the Keychain, because they are secrets and outlive a launch.
@MainActor
struct PushStore {
    private let defaults: UserDefaults
    private let profile: String
    private var serverKey: String { "org.evsyukov.hermes.macos.push.server." + profile }
    private var topicKey: String { "org.evsyukov.hermes.macos.push.topic." + profile }
    private var deviceKey: String { "org.evsyukov.hermes.macos.push.device." + profile }
    var enabledKey: String { "org.evsyukov.hermes.macos.push.enabled." + profile }

    init(profile: String, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.profile = profile
    }

    var server: String {
        get { defaults.string(forKey: serverKey) ?? "" }
        nonmutating set { defaults.set(newValue, forKey: serverKey) }
    }

    var topic: String {
        get { defaults.string(forKey: topicKey) ?? "" }
        nonmutating set { defaults.set(newValue, forKey: topicKey) }
    }

    /// A stable id of this Mac, so a new registration replaces the old one.
    var device: String {
        if let known = defaults.string(forKey: deviceKey) { return known }
        let made = "mac-" + UUID().uuidString
        defaults.set(made, forKey: deviceKey)
        return made
    }

    func loadKeys() -> PushKeys? {
        AppSecrets.vault.push(for: profile).keys
    }

    func saveKeys(_ keys: PushKeys) throws {
        var secrets = AppSecrets.vault.push(for: profile)
        secrets.keys = keys
        try AppSecrets.vault.savePush(secrets, for: profile)
    }

    func loadCredentials() -> NtfyCredentials? {
        let secrets = AppSecrets.vault.push(for: profile)
        if let token = secrets.token, !token.isEmpty {
            return NtfyCredentials(kind: .token(token))
        }
        guard let user = secrets.user, let password = secrets.password, !user.isEmpty else { return nil }
        return NtfyCredentials(kind: .basic(user: user, password: password))
    }

    func saveCredentials(user: String, password: String) throws {
        var secrets = AppSecrets.vault.push(for: profile)
        secrets.user = user
        secrets.password = password
        try AppSecrets.vault.savePush(secrets, for: profile)
    }

    func forgetCredentials() throws {
        try AppSecrets.vault.savePush(.init(keys: loadKeys()), for: profile)
    }

    func forgetSettings() {
        for key in [serverKey, topicKey, enabledKey] { defaults.removeObject(forKey: key) }
    }
}

/// The small part of the Keychain this app needs beside the tokens.
enum Keychain {
    private static let service = "org.evsyukov.hermes.macos"

    static func read(account: String) -> Data? {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        query[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }

    static func write(_ data: Data, account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let updated = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if updated == errSecSuccess { return }
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let added = SecItemAdd(item as CFDictionary, nil)
        guard added == errSecSuccess else { throw PushStoreError.keychain(added) }
    }

    static func remove(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}

enum PushStoreError: Error, Equatable {
    case keychain(OSStatus)
}
