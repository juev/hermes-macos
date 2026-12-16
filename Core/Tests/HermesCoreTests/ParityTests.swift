import Foundation
import Network
import Testing
@testable import HermesCore

struct ParityTests {
    // The local proxy fixture supplies both endpoints. Never register against a real dashboard.
    @Test func proxyPushFixture() async throws {
        guard let proxy = ProcessInfo.processInfo.environment["HERMES_TEST_PROXY"] else { return }
        let route = try #require(NetworkRoute(url: proxy))
        try #require(route.host == "127.0.0.1" && route.mode != .system)
        let endpoint = try #require(Endpoint(address: "http://dashboard.invalid"))
        let session = DashboardSession(endpoint: endpoint, route: route)
        let subscription = PushSubscription(endpoint: "https://dashboard.invalid/topic", keys: try PushKeys(),
                                            name: "test", device: "test")
        try await session.pushAPI.register(subscription, token: "fixture")
        let stream = try await URLSessionLineStream(route: session.route).lines(
            from: endpoint.url("topic/json"), headers: ["Authorization":"Bearer fixture"])
        var lines: [String] = []
        for try await line in stream { lines.append(line) }
        #expect(lines == [#"{"event": "open"}"#])
    }

    @Test func adminOAuthFlows() throws {
        let endpoint = try #require(Endpoint(address: "example.test/base"))
        let start = try ServerAction.signIn("calendar").request(endpoint: endpoint, token: "test")
        #expect(start.url.path == "/base/api/mcp/servers/calendar/auth")
        #expect(start.method == "POST")
        let check = try ServerAction.oauth("flow").request(endpoint: endpoint, token: "test")
        let cancel = try ServerAction.cancelOAuth("flow").request(endpoint: endpoint, token: "test")
        #expect(check.url.path == "/base/api/mcp/oauth/flows/flow")
        #expect(check.method == "GET" && cancel.url == check.url && cancel.method == "DELETE")
    }

    @Test(arguments: ["http://localhost:3128", "socks5://127.0.0.1:1080"])
    func loopbackNeverEscapes(_ proxy: String) async throws {
        let route = try #require(NetworkRoute(url: proxy))
        for host in ["localhost.", "127.1", "127.0.0.2", "0x7f000001", "2130706433", "[::1]", "[::ffff:127.0.0.1]"] {
            let url = try #require(URL(string: "https://\(host)/api/status"))
            #expect(throws: NetworkRoute.RouteError.self) { try route.validate(url) }
            try NetworkRoute.system.validate(url)
        }
        try route.validate(URL(string: "https://100.64.0.2")!)
        await #expect(throws: NetworkRoute.RouteError.self) {
            _ = try await URLSessionSocketTransport(route: route).connect(to: URL(string: "ws://localhost/api/ws")!)
        }
    }

    @Test func legacyPhotosStayWithTheirPrompt() async throws {
        let stage = PhotoStaging()
        _ = try await stage.acquire(photo: false)
        await stage.submitting()
        await stage.release()
        await #expect(throws: SubmissionError.self) { try await stage.acquire(photo: true) }
        _ = try await stage.acquire(photo: false)
        await stage.submitting()
        await stage.release()
        await stage.pickedUp()
        await #expect(throws: SubmissionError.self) { try await stage.acquire(photo: true) }
        await stage.pickedUp()
        _ = try await stage.acquire(photo: true)
        await stage.uploading()
        await stage.release()
        await #expect(throws: SubmissionError.self) { try await stage.acquire(photo: false) }
    }

    @Test func pendingSnapshots() {
        var book = Deliveries()
        book.begin(UserBubble(key: "local", text: "same"))
        book.failed("local", definitive: false)
        var items: [ChatItem] = []
        book.restoreHistory(["messages":[["display_metadata":["submission_id":"stored"]]]])
        book.restore([["input_id":"stored","text":"same"], ["input_id":"other","text":"same"],
                      ["input_id":"secret","text":"private","display_kind":"hidden"]], live: "current", items: &items)
        #expect(book.rows.map(\.id) == ["local", "other"])
        book.restore([], live: "current", items: &items)
        #expect(book.rows.map(\.delivery) == [.unknown])
    }

    @Test func pendingSurvivesLateSocketFailure() {
        var book = Deliveries()
        book.begin(UserBubble(key: "one", text: "same"))
        var items: [ChatItem] = [.user(UserBubble(key: "one", text: "same"))]
        book.restore([["input_id":"one","text":"same","admission_id":"A"],
                      ["input_id":"two","text":"same","admission_id":"B"]], live: "current", items: &items)
        let changed = book.failed("one", definitive: false)
        #expect(!changed)
        #expect(items.isEmpty)
        #expect(book.rows.map(\.delivery) == [.queued, .queued])
        for live in ["old", "current"] {
            let cancel = GatewayEvent(params: ["type":"message.complete","session_id":.string(live),
                                               "admission_id":"A","payload":["outcome":"cancelled"]])
            book.apply(cancel, items: &items)
            #expect(book.rows.first?.delivery == (live == "old" ? .queued : .cancelled))
        }
        let start = GatewayEvent(params: ["type":"message.start","session_id":"current","admission_id":"B"])
        items = LiveTurn.apply(start, to: items, newKey: { "reply" })
        book.apply(start, items: &items)
        #expect(items.map(\.id) == ["two", "reply"])
        #expect(!book.hasQueuedMessages)
    }

    @Test func uncertainAdmissionIsNotARefusal() {
        for reason in ["SESSION_OWNER_UNCONFIRMED", "storage_unavailable", "internal_error"] {
            #expect(Delivery.failure(RPCFailure(code: 4000, message: "", data: ["reason": .string(reason)])) == .unknown)
        }
        #expect(Delivery.failure(RPCFailure(code: -32603, message: "")) == .unknown)
        #expect(Delivery.failure(RPCFailure(code: 4001, message: "invalid params")) == .failed)
        #expect(Delivery.failure(GatewayError.closed) == .unknown)
    }

    @Test func commandsAndCron() {
        #expect(ChatCommand("/ReSet", hasAttachments: false) == .new)
        #expect(ChatCommand("/restart", hasAttachments: true) == nil)
        #expect(ChatCommand(" /stop", hasAttachments: false) == nil)
        #expect(ChatCommand("/q follow up", hasAttachments: false) == .server("/q follow up"))
        #expect(Sidebar.cronKey(.init(id: "1", title: "Report · дек 15 13:15", source: "cron")) == "Report")
        #expect(Sidebar.cronKey(.init(id: "2", title: "cron abcdef run", source: "gui")) == nil)
    }

    @Test func lateChildDoesNotReopen() {
        var cards: [Subagent] = []
        for type in ["subagent.tool", "subagent.complete", "subagent.thinking"] {
            Subagent.update(GatewayEvent(params: ["type": .string(type), "payload": ["goal":"report", "task_index":1,
                                                                                   "tool_name":"search"]]), cards: &cards)
        }
        #expect(cards.count == 1)
        #expect(cards.first?.tool == "search")
        #expect(cards.first?.status == "completed")
    }

    @Test func projectedAndSilentMessages() throws {
        let history: JSONValue = ["messages":[
            ["id":1, "role":"assistant", "content":"private", "_compressed_summary":true, "display_content":"answer",
             "display_commentary":["checking",3], "reasoning":"private", "message_uid":"stable", "timestamp":5],
            ["id":2, "role":"assistant", "content":"[SILENT]", "timestamp":6],
            ["id":3, "role":"user", "content":"[System: typed]", "display_metadata":["submission_id":"x"], "timestamp":7]
        ]]
        let items = Transcript.items(from: StoredMessage.page(history))
        #expect(items.count == 2)
        guard case .assistant(let first)? = items.first else { Issue.record("Missing reply"); return }
        #expect(first.parts == [.text("checking"), .text("answer")])
        #expect(first.key.contains("stable"))
        #expect(ReplyInbox.latestAnswer(in: history, after: Date(timeIntervalSince1970: 4))?.rowID == 1)
        #expect(ReplyInbox.latestAnswer(in: history, after: Date(timeIntervalSince1970: 5)) == nil)
    }

    @Test func bannerSources() {
        var inbox = ReplyInbox()
        let text = String(repeating: "я", count: 620)
        let announced = [
            inbox.receive(chat: "a", answer: text, from: .socket, reading: false),
            inbox.receive(chat: "a", answer: String(text.prefix(600)), from: .push, reading: false),
            inbox.receive(chat: "a", answer: text, from: .history, reading: false),
            inbox.receive(chat: "a", answer: "second", from: .push, reading: false),
            inbox.receive(chat: "b", answer: text, from: .history, reading: false),
            inbox.receive(chat: "c", answer: text, from: .socket, reading: true)
        ]
        #expect(announced == [true, false, false, true, true, false])
    }

    @Test func authenticatedAdminAndNoRetry() async throws {
        let stub = StubTransport([HTTPResponse(status: 200, body: Data("{}".utf8))])
        let server = DashboardSession(endpoint: Endpoint(address: "example.test/base")!, transport: stub)
        try await server.adopt(Tokens(accessToken: "test"))
        _ = try await server.perform(.configure("one.two", false))
        let request = try #require(stub.requests.first)
        #expect(request.url.path == "/base/api/config")
        #expect(request.headers["Authorization"] == "Bearer test")
        #expect(request.method == "PUT")
        let payload = try JSONValue.decode(try #require(request.body))
        #expect(payload == ["config":["one":["two":false]]])
        await #expect(throws: URLError.self) { try await server.perform(.job("../x", .delete)) }
        await #expect(throws: URLError.self) { try await server.perform(.restart) }
        #expect(stub.requests.count == 2)
        #expect(stub.requests.last?.url.path == "/base/api/gateway/restart")
    }

    @Test func activityCanHideAnAnswerBehindToolRows() async throws {
        let pages: [JSONValue] = [
            ["pagination":["has_more":true], "messages":[["id":3,"timestamp":9,"role":"tool","content":"ok"],
                ["id":4,"timestamp":10,"role":"assistant","display_commentary":["working"]]]],
            ["pagination":["has_more":true], "messages":[["id":2,"timestamp":8,"role":"assistant","content":"done"],
                ["id":3,"timestamp":9,"role":"tool","content":"ok"]]]
        ]
        let stub = StubTransport(try pages.map { HTTPResponse(status: 200, body: try $0.encoded()) })
        let session = DashboardSession(endpoint: Endpoint(address: "example.test")!, transport: stub)
        let answer = try await session.latestAnswer(sessionID: "a", after: Date(timeIntervalSince1970: 7))
        #expect(answer?.text == "done")
        #expect(stub.requests.count == 2)
    }

    @Test(arguments: [true, false])
    func overlap(matched: Bool) async throws {
        let page: JSONValue = ["messages":[["id":3], ["id":4]], "pagination":["has_more":true]]
        let older: JSONValue = ["messages":[["id":1],["id":2],["id":matched ? 3 : 7]], "pagination":["has_more":false]]
        let stub = StubTransport([HTTPResponse(status: 200, body: try older.encoded())])
        let server = DashboardSession(endpoint: Endpoint(address: "example.test")!, transport: stub)
        let full = try await server.backfill(sessionID: "chat", newest: page)
        #expect(full["messages"]?.arrayValue?.compactMap { $0["id"]?.intValue } == (matched ? [1,2,3,4] : [3,4]))
        #expect(full["pagination"]?["has_more"]?.boolValue == !matched)
        let query = try #require(stub.requests.first?.url.query)
        #expect(query.contains("offset=1") && query.contains("include_compacted=true") && query.contains("order=latest"))
    }

    @Test func routes() throws {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        defaults.set(["host": "proxy"], forKey: "route.invalid")
        #expect(NetworkRoute.saved(for: "invalid", defaults: defaults) == nil)
        defaults.set(true, forKey: "org.evsyukov.hermes.macos.tailnet.enabled")
        #expect(NetworkRoute.saved(for: "mac", defaults: defaults) == nil)
        for value in ["socks5://[::1]:1080", "http://localhost:3128"] {
            let route = try #require(NetworkRoute(url: value))
            route.save(for: "mac", defaults: defaults)
            #expect(NetworkRoute.saved(for: "mac", defaults: defaults) == route)
            #expect(route.canReconnect(to: "mac", defaults: defaults))
            #expect(!NetworkRoute.system.canReconnect(to: "mac", defaults: defaults))
            #expect(NetworkRoute.saved(for: "other", defaults: defaults) == nil)
            #expect(route.configuration().proxyConfigurations.first?.allowFailover == false)
        }
        for value in ["http://localhost:0", "http://localhost:65536", "socks5://user:pass@proxy:1", "invalid"] {
            #expect(NetworkRoute(url: value) == nil)
        }
        defaults.set("broken", forKey: "route.mac")
        #expect(NetworkRoute.saved(for: "mac", defaults: defaults) == nil)
    }

    @Test func wakeFromBackoff() async throws {
        let stalled = FakeSocket()
        let next = FakeSocket()
        next.push(readyFrame())
        let transport = ScriptedTransport([.socket(stalled), .socket(next)])
        let session = GatewaySession(endpoint: Endpoint(address: "example.test")!, credentials: FakeCredentials(),
                                     transport: transport, firstPause: .seconds(60), setupTimeout: .milliseconds(150))
        await session.start()
        try await waitUntil { await session.currentState() == .waiting }
        await session.networkChanged(available: false)
        #expect(transport.sockets.count == 1)
        await session.networkChanged(available: true)
        try await waitUntil { await session.currentState() == .ready }
        stalled.push(readyFrame())
        #expect(await session.currentGeneration() == 1)
        await session.stop()
    }

    @Test(arguments: [true, false]) func ordering(startFirst: Bool) {
        var book = Deliveries()
        var items: [ChatItem] = [.assistant(AssistantTurn(key: "first", parts: [.text("old")]))]
        for id in ["A", "B"] { book.begin(UserBubble(key: id, text: "same")) }
        let receipt = Receipt(live: "s", admission: "second", delivery: .queued)
        let start = GatewayEvent(params: ["type":"message.start", "admission_id":"second", "session_id":"s"])
        if !startFirst { book.acknowledge("B", receipt: receipt, items: &items) }
        items = LiveTurn.apply(start, to: items, newKey: { "reply" })
        book.apply(start, items: &items)
        if startFirst { book.acknowledge("B", receipt: receipt, items: &items) }
        book.apply(start, items: &items)
        #expect(items.map(\.id) == ["first", "B", "reply"])
        let cancel = GatewayEvent(params: ["type":"message.complete", "admission_id":"first", "session_id":"s", "payload":["outcome":"cancelled"]])
        book.apply(cancel, items: &items)
        book.acknowledge("A", receipt: Receipt(live: "s", admission: "first", delivery: .queued), items: &items)
        #expect(book.rows.first?.delivery == .cancelled)
        #expect(items.last?.id == "reply")
    }
}
