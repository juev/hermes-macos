import Foundation
import CryptoKit

/// What the window has already read, kept on disk so opening the app or a chat paints before the
/// dashboard answers. Nothing here is authoritative: a cached page is shown, then replaced by the
/// answer to the same question.
public final class ChatCache: @unchecked Sendable {
    private let root: URL
    private let fileManager: FileManager
    /// Reads and writes are short and rare; a lock keeps them safe without making every caller wait
    /// on an actor — a cache that answers on the next turn of the run loop is a cache that arrives
    /// after the spinner has already been drawn.
    private let lock = NSLock()
    private var retired = false
    private var removed = Set<String>()

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    public init(root: URL, fileManager: FileManager = .default) {
        self.root = root
        self.fileManager = fileManager
    }

    /// Old temporary files have no account identity. Never import them into a profile.
    public static func history(server: String, tokens: Tokens?, base: URL = .applicationSupportDirectory) -> ChatCache {
        let account = tokens.map { $0.userID.isEmpty ? "token:" + ($0.historyID ?? digest($0.accessToken)) : "user:" + $0.userID } ?? "anonymous"
        let profile = [server, tokens?.provider ?? "", account].joined(separator: "\u{0}")
        return ChatCache(root: base.appending(path: "Hermes/History/" + digest(profile)))
    }

    static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public func erase() throws {
        try lock.withLock {
            retired = true
            if fileManager.fileExists(atPath: root.path) { try fileManager.removeItem(at: root) }
        }
    }

    public func forget(_ id: String) throws {
        try lock.withLock {
            for name in [Self.transcriptName(chat: id), Self.correctionsName(id), Self.positionName(id), Self.draftName(id)] {
                removed.insert(name)
                let url = file(named: name)
                if fileManager.fileExists(atPath: url.path) { try fileManager.removeItem(at: url) }
            }
        }
    }

    /// Reads a stored payload; nil when there is none or it is older than [maxAge].
    public func read(_ name: String, olderThan maxAge: TimeInterval? = nil) -> JSONValue? {
        guard let data = withLock({ readLocked(name, olderThan: maxAge) }) else { return nil }
        return try? JSONValue.decode(data)
    }

    private func readLocked(_ name: String, olderThan maxAge: TimeInterval?) -> Data? {
        guard !retired, !removed.contains(name) else { return nil }
        let url = file(named: name)
        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path),
              let modified = attributes[.modificationDate] as? Date else { return nil }
        if let maxAge, Date().timeIntervalSince(modified) > maxAge { return nil }
        return try? Data(contentsOf: url)
    }

    /// Writes a payload, replacing what was there.
    public func write(_ json: JSONValue, name: String, ifMissing: Bool = false) {
        write(name: name, ifMissing: ifMissing) { try json.encoded() }
    }

    private func write(name: String, ifMissing: Bool = false, encode: () throws -> Data) {
        withLock {
            guard !retired, !removed.contains(name) else { return }
            let url = file(named: name)
            if ifMissing && fileManager.fileExists(atPath: url.path) { return }
            do {
                try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try encode().write(to: url, options: .atomic)
            } catch {
                // A cache that cannot be written is not a reason to fail anything.
            }
        }
    }

    // Local display evidence is independent of the server page, which backfill can replace.
    private static func correctionsName(_ id: String) -> String { "corrections/" + digest(id) + ".json" }

    public func corrections(for id: String) -> [ChatCorrection] {
        guard let data = withLock({ readLocked(Self.correctionsName(id), olderThan: nil) }) else { return [] }
        return (try? JSONDecoder().decode([ChatCorrection].self, from: data)) ?? []
    }

    public func saveCorrections(_ corrections: [ChatCorrection], for id: String) {
        let accepted = corrections.filter { $0.delivery == .steered || $0.delivery == .redirected }
        write(name: Self.correctionsName(id)) { try JSONEncoder().encode(accepted) }
    }

    /// Drops every stored chat except the ones named.
    public func keepOnlyChats(_ ids: Set<String>) {
        withLock {
            guard !retired else { return }
            for folder in ["chats", "corrections"] {
                let directory = root.appendingPathComponent(folder, isDirectory: true)
                guard let names = try? fileManager.contentsOfDirectory(atPath: directory.path) else { continue }
                let kept = Set(ids.map { folder == "chats" ? Self.transcriptName(chat: $0) : Self.correctionsName($0) })
                for name in names where name.hasSuffix(".json") && name != "sessions.json" {
                    if !kept.contains(folder + "/" + name) {
                        try? fileManager.removeItem(at: directory.appendingPathComponent(name))
                    }
                }
            }
        }
    }

    /// The bytes on disk, for the tests and for a person wondering where they went.
    public var rootDirectory: URL { root }

    private func file(named name: String) -> URL {
        root.appendingPathComponent(name)
    }
}

extension ChatCache {
    /// The name a dashboard's chat list is kept under, and the one a chat's history is kept under.
    public static func sessionsName(server: String) -> String { "lists/" + digest(server) + ".json" }
    public static func positionName(_ id: String) -> String { "reading/" + digest(id) + ".json" }
    public static func draftName(_ id: String?) -> String { "drafts/" + (id.map(digest) ?? "new") + ".json" }

    public static func hasEarlier(in page: JSONValue, limit: Int = 50) -> Bool {
        page["pagination"]?["has_more"]?.boolValue ?? ((page["messages"]?.arrayValue?.count ?? 0) >= limit)
    }

    static func replacingMessages(in page: JSONValue, with rows: [JSONValue], hasEarlier: Bool) -> JSONValue {
        var merged = page.objectValue ?? [:]
        var pagination = page["pagination"]?.objectValue ?? [:]
        pagination["has_more"] = .bool(hasEarlier)
        merged["pagination"] = .object(pagination)
        merged["messages"] = .array(rows)
        return .object(merged)
    }

    /// Keep a verified prefix while fetching older pages. A changed boundary invalidates the prefix.
    public static func preservingPrefix(_ old: JSONValue?, newest: JSONValue) -> JSONValue {
        guard let old, let rows = old["messages"]?.arrayValue, let page = newest["messages"]?.arrayValue,
              hasEarlier(in: newest),
              let id = page.first?["id"]?.scalarString, let boundary = rows.firstIndex(where: { $0["id"]?.scalarString == id }),
              boundary > 0 else { return newest }
        return replacingMessages(in: newest, with: Array(rows.prefix(boundary)) + page, hasEarlier: hasEarlier(in: old))
    }

    public static func transcriptName(chat id: String) -> String {
        let safe = id.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? id
        return "chats/" + safe + ".json"
    }
}
