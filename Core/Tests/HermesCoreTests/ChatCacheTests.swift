import Foundation
import Testing
@testable import HermesCore

@Suite("What was read stays on disk")
struct ChatCacheTests {
    private func temporaryRoot() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cache-" + UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test("A payload written comes back the same")
    func roundTrip() async throws {
        let cache = ChatCache(root: temporaryRoot())
        let payload: JSONValue = ["sessions": [["id": "a", "title": "x"]], "total": 1]
        cache.write(payload, name: ChatCache.sessionsName(server: "https://h"))
        let read = cache.read(ChatCache.sessionsName(server: "https://h"))
        #expect(read == payload)
    }

    @Test func profileIsolationAndDelayedWrites() throws {
        let base = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: base) }
        func profile(_ host: String, _ id: String) -> ChatCache {
            .history(server: host, tokens: Tokens(accessToken: "fixture", userID: id), base: base)
        }
        let first = profile("one", "a")
        let name = ChatCache.transcriptName(chat: "same")
        first.write("private", name: name)
        first.write("shorter", name: name, ifMissing: true)
        #expect(profile("one", "a").read(name) == "private")
        #expect(profile("one", "b").read(name) == nil)
        #expect(profile("two", "a").read(name) == nil)
        try first.forget("same")
        first.write("late prefetch", name: name)
        #expect(profile("one", "a").read(name) == nil)
        try first.erase()
        first.write("late draft", name: ChatCache.draftName(nil))
        #expect(profile("one", "a").read(ChatCache.draftName(nil)) == nil)
    }

    @Test("A verified cached prefix determines whether there are earlier messages", arguments: [true, false])
    func prefix(hasEarlier: Bool) {
        let old: JSONValue = ["messages":[["id":1],["id":2]], "pagination":["has_more":.bool(hasEarlier)]]
        let newest: JSONValue = ["messages":[["id":2],["id":3]], "pagination":["has_more":true]]
        let page = ChatCache.preservingPrefix(old, newest: newest)
        #expect(page["messages"]?.arrayValue?.compactMap { $0["id"]?.intValue } == [1,2,3])
        #expect(ChatCache.hasEarlier(in: page) == hasEarlier)
        #expect(ChatCache.hasEarlier(in: newest))
    }

    @Test("Nothing there reads as nothing, not as an error")
    func missing() async throws {
        let cache = ChatCache(root: temporaryRoot())
        #expect(cache.read(ChatCache.transcriptName(chat: "a")) == nil)
    }

    @Test("An old entry is refused when the caller asks for fresh")
    func stale() async throws {
        let root = temporaryRoot()
        let cache = ChatCache(root: root)
        let name = ChatCache.transcriptName(chat: "a")
        cache.write(["a": 1], name: name)
        let url = root.appendingPathComponent(name)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -7200)], ofItemAtPath: url.path)
        #expect(cache.read(name, olderThan: 3600) == nil)
        #expect(cache.read(name) != nil)
    }

    @Test("Accepted corrections survive a fresh profile cache and a rewritten answer, without crossing accounts")
    func reopenCorrections() throws {
        let base = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: base) }
        func profile(_ user: String = "alice", server: String = "one") -> ChatCache {
            .history(server: server, tokens: Tokens(accessToken: "fixture", userID: user), base: base)
        }
        let cache = profile()
        let id = "shared/session"
        let prompt = ChatItem.user(UserBubble(key: "u1", text: "start", rowID: 1))
        func correction(_ text: String, after prefix: String, _ delivery: Delivery) throws -> ChatCorrection {
            let turn = AssistantTurn(key: "stream", parts: [.text(prefix)], streaming: true)
            let point = try #require(CorrectionPoint.capture([prompt, .assistant(turn)]))
            return ChatCorrection(bubble: UserBubble(key: text, text: text), point: point, delivery: delivery)
        }
        let accepted = try [correction("one", after: "A", .redirected), correction("two", after: "AB", .steered)]
        let other = try [Delivery.sending, .failed, .queued, .unknown, .cancelled].map {
            try correction($0.rawValue, after: "AB", $0)
        }
        cache.saveCorrections(accepted + other, for: id)
        let page: JSONValue = ["messages": [
            ["role":"user", "id":1, "content":"start"], ["role":"assistant", "id":2, "content":"final"]
        ]]
        cache.write(page, name: ChatCache.transcriptName(chat: id))
        let reopened = profile()
        let saved = reopened.corrections(for: id)
        #expect(saved.map(\.delivery) == [.redirected, .steered])
        let history = try #require(reopened.read(ChatCache.transcriptName(chat: id)))
        let rows = CorrectionDisplay.project(Transcript.items(from: StoredMessage.page(history)), corrections: saved)
        #expect(rows.map { item -> String in
            switch item {
            case .user(let user): user.text
            case .assistant(let turn): turn.text
            case .cronReport: "unexpected"
            }
        } == ["start", "A", "one", "B", "two", "final"])
        #expect(profile("bob").corrections(for: id).isEmpty)
        #expect(profile(server: "two").corrections(for: id).isEmpty)
        #expect(profile().corrections(for: "different").isEmpty)
        reopened.saveCorrections(saved, for: "trim")
        reopened.keepOnlyChats([id])
        #expect(profile().corrections(for: "trim").isEmpty)
        #expect(profile().corrections(for: id) == saved)
        try reopened.forget(id)
        reopened.saveCorrections(saved, for: id)
        #expect(profile().corrections(for: id).isEmpty)
        reopened.saveCorrections(saved, for: "another")
        try reopened.erase()
        reopened.saveCorrections(saved, for: "another")
        #expect(profile().corrections(for: "another").isEmpty)
    }

    @Test("Chats that left the list leave the cache with it")
    func trimming() async throws {
        let cache = ChatCache(root: temporaryRoot())
        for id in ["a", "b", "c"] {
            cache.write(["id": .string(id)], name: ChatCache.transcriptName(chat: id))
        }
        cache.keepOnlyChats(["a", "c"])
        #expect(cache.read(ChatCache.transcriptName(chat: "b")) == nil)
        #expect(cache.read(ChatCache.transcriptName(chat: "a")) != nil)
    }
}
