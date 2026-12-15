import Foundation
import LocalAuthentication
import OSLog
import Security

/// Everything this app keeps in the Keychain, in one item.
///
/// The Keychain asks the person to allow each item once, and an app that reads three of them asks
/// three times. The tokens of every dashboard and the secrets of the push are a small dictionary, so
/// they live under one account and one password — asked for once, however many of them are used.
public final class KeychainVault: @unchecked Sendable {
    nonisolated(unsafe) private static var reads = 0

    static func logRead(_ account: String) {
        reads += 1
        Logger(subsystem: "org.evsyukov.hermes.macos", category: "secrets").info("keychain read \(reads, privacy: .public) for account \(account, privacy: .public)")
    }
    /// What the push needs to exist between launches.
    public struct PushSecrets: Codable, Sendable, Equatable {
        public var keys: PushKeys?
        public var user: String?
        public var password: String?
        public var token: String?

        public init(keys: PushKeys? = nil, user: String? = nil, password: String? = nil, token: String? = nil) {
            self.keys = keys
            self.user = user
            self.password = password
            self.token = token
        }

        public var isEmpty: Bool {
            keys == nil && (user ?? "").isEmpty && (password ?? "").isEmpty && (token ?? "").isEmpty
        }
    }

    private struct Contents: Codable {
        var tokens: [String: Tokens] = [:]
        var push: PushSecrets = PushSecrets()
        var profiles: [String: PushSecrets]?
    }

    public let service: String
    public let account: String
    private let lock = NSLock()
    private var loaded: Contents?
    /// What the first read of this launch found, kept even when it found nothing: a read that was
    /// refused must not be tried again by every request that wants a token, or a denial turns into a
    /// wall of the same dialog.
    private enum Read {
        case found(Contents)
        case missing
        case refused(OSStatus)
    }
    private var attempt: Read?

    private let interactive: Bool
    public init(service: String = "org.evsyukov.hermes.macos", account: String = "vault", interactive: Bool = true) {
        self.interactive = interactive
        self.service = service
        self.account = account
    }

    // MARK: Tokens

    public func tokens(for server: String) -> Tokens? {
        withLock { contents()?.tokens[server] }
    }

    public func saveTokens(_ tokens: Tokens?, for server: String) throws {
        try withLock {
            var current = contents() ?? Contents()
            current.tokens[server] = tokens
            try store(current)
        }
    }

    public func forgetTokens(for server: String, pushProfile: String? = nil) throws {
        try withLock {
            var current = contents() ?? Contents()
            if case .missing = attempt { return }
            current.tokens[server] = nil
            if let pushProfile { current.profiles?[pushProfile] = nil }
            try store(current)
        }
    }

    /// Forgets what the first read found, for a caller that knows the person has just fixed access.
    public func refresh() {
        withLock {
            loaded = nil
            attempt = nil
        }
    }

    /// The addresses the vault holds tokens for: what the sidebar can open without a sign-in.
    public var servers: [String] {
        withLock { contents()?.tokens.keys.sorted() ?? [] }
    }

    // MARK: Push

    public func push(for profile: String? = nil) -> PushSecrets {
        withLock {
            if let profile { return contents()?.profiles?[profile] ?? PushSecrets() }
            return contents()?.push ?? PushSecrets()
        }
    }

    public func savePush(_ push: PushSecrets, for profile: String? = nil) throws {
        try withLock {
            var current = contents() ?? Contents()
            if let profile {
                if current.profiles == nil { current.profiles = [:] }
                current.profiles?[profile] = push.isEmpty ? nil : push
            } else { current.push = push }
            try store(current)
        }
    }

    /// Drops the item: what a test does with what it wrote, and what "forget this Mac" would do.
    public func delete() {
        withLock {
            loaded = Contents()
            attempt = .found(Contents())
            SecItemDelete(baseQuery() as CFDictionary)
        }
    }

    // MARK: The item

    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    private func contents() -> Contents? {
        if let loaded { return loaded }
        switch attempt {
        case .found(let contents): return contents
        case .missing, .refused: return nil
        case .none: break
        }
        // Counted out loud: with ad-hoc signing macOS asks again for every access, so the number of
        // asks a launch makes is the number of reads, and the log is where that can be seen.
        KeychainVault.logRead(account)
        var query = baseQuery()
        query[kSecReturnData as String] = true
        if !interactive {
            let context = LAContext()
            context.interactionNotAllowed = true
            query[kSecUseAuthenticationContext as String] = context
        }
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data,
              let contents = try? JSONDecoder().decode(Contents.self, from: data) else {
            if status == errSecItemNotFound {
                attempt = .missing
            } else {
                // Do not replace an unreadable vault with an empty one.
                let failure = status == errSecSuccess ? errSecDecode : status
                attempt = .refused(failure)
                KeychainVault.logRefusal(failure)
            }
            return nil
        }
        loaded = contents
        attempt = .found(contents)
        return contents
    }

    /// A read macOS would not answer says which answer that was, once per launch.
    static func logRefusal(_ status: OSStatus) {
        Logger(subsystem: "org.evsyukov.hermes.macos", category: "secrets")
            .error("keychain read refused with status \(status, privacy: .public)")
    }

    private func store(_ contents: Contents) throws {
        if case .refused(let status) = attempt {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        let data = try JSONEncoder().encode(contents)
        var query = baseQuery()
        let attributes: [String: Any] = [kSecValueData as String: data]
        var result = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if result == errSecItemNotFound {
            query[kSecValueData as String] = data
            query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            result = SecItemAdd(query as CFDictionary, nil)
        }
        guard result == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(result)) }
        loaded = contents
        attempt = .found(contents)
    }

    private func baseQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }
}

/// The tokens of a dashboard, kept in the vault.
public final class VaultTokenStorage: TokenStorage, @unchecked Sendable {
    public let vault: KeychainVault
    private let lock = NSLock()
    private var retired = false

    /// Do not let an old, in-flight refresh put credentials back after sign-out.
    public func retire() { lock.withLock { retired = true } }

    public init(vault: KeychainVault) {
        self.vault = vault
    }

    public func tokens(for server: String) throws -> Tokens? {
        vault.tokens(for: server)
    }

    public func save(_ tokens: Tokens?, for server: String) throws {
        try lock.withLock {
            guard !retired else { throw CancellationError() }
            if let tokens {
                try vault.saveTokens(tokens, for: server)
            } else {
                try vault.forgetTokens(for: server)
            }
        }
    }
}
