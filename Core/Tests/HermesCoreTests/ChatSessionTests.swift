import Foundation
import Testing
@testable import HermesCore

@Suite("A chat open over the socket")
struct ChatSessionTests {
    private let endpoint = Endpoint(address: "https://hermes.example.test")!

    private func connected(
        _ transport: ScriptedTransport,
        credentials: any SessionCredentials = FakeCredentials()
    ) async -> GatewaySession {
        let gateway = GatewaySession(
            endpoint: endpoint,
            credentials: credentials,
            transport: transport,
            firstPause: .milliseconds(20),
            maxPause: .milliseconds(80)
        )
        await gateway.start()
        try? await waitUntil { await gateway.currentState() == .ready }
        return gateway
    }

    private func answer(_ socket: FakeSocket, for method: String, result: JSONValue) async throws {
        try await waitUntil {
            socket.sentFrames.contains { $0["method"]?.stringValue == method }
        }
        let request = try #require(socket.sentFrames.last { $0["method"]?.stringValue == method })
        let id = try #require(request["id"]?.stringValue)
        let frame: JSONValue = ["jsonrpc": "2.0", "id": .string(id), "result": result]
        socket.push(frame.encodedString)
    }

    @Test(arguments: [true, false])
    func correctionFallback(definite: Bool) async throws {
        let socket = FakeSocket()
        socket.push(readyFrame(sessionAuthority: true))
        let gateway = await connected(ScriptedTransport([.socket(socket)]))
        let chat = ChatSession(gateway: gateway)
        async let join = chat.join(storedID: "stored")
        try await answer(socket, for: "session.resume", result: ["session_id":"live", "running":true, "execution_generation":17])
        _ = try await join
        async let send = chat.submit("change", id: "client")
        try await answer(socket, for: "config.get", result: ["value":"steer"])
        try await answer(socket, for: "session.steer", result: definite ? ["status":"rejected","delivered":false] : ["status":"rejected"])
        if definite {
            try await answer(socket, for: "prompt.submit", result: ["status":"queued","admission_id":"A"])
        }
        let outcome = try await send
        #expect(outcome.delivery == (definite ? .queued : .unknown))
        let submissions = socket.sentFrames.filter { $0["method"] == "prompt.submit" }
        #expect(submissions.count == (definite ? 1 : 0))
        if definite { #expect(submissions.first?["params"]?["submission_id"] == "client") }
        await gateway.stop()
    }

    @Test func lostReceiptNeverReplayed() async throws {
        let first = FakeSocket()
        let next = FakeSocket()
        first.push(readyFrame(sessionAuthority: true))
        next.push(readyFrame(sessionAuthority: true))
        let gateway = await connected(ScriptedTransport([.socket(first), .socket(next)]))
        let chat = ChatSession(gateway: gateway)
        async let join = chat.join(storedID: "stored")
        try await answer(first, for: "session.resume", result: ["session_id":"live"])
        _ = try await join
        async let send = chat.submit("exactly once")
        try await waitUntil { first.sentFrames.contains { $0["method"] == "prompt.submit" } }
        first.finish()
        do {
            _ = try await send
            Issue.record("Lost receipt was treated as successful")
        } catch { }
        try await waitUntil { await gateway.currentGeneration() == 2 }
        async let resume = chat.rejoin()
        try await answer(next, for: "session.resume", result: ["session_id":"live"])
        _ = try await resume
        #expect(first.sentFrames.filter { $0["method"] == "prompt.submit" }.count == 1)
        #expect(!next.sentFrames.contains { $0["method"] == "prompt.submit" })
        await gateway.stop()
    }

    @Test func explicitPhotoAndDraftModel() async throws {
        let socket = FakeSocket()
        socket.push(readyFrame(sessionAuthority: true))
        let gateway = await connected(ScriptedTransport([.socket(socket)]))
        let chat = ChatSession(gateway: gateway)
        async let create = chat.create(provider: "p", model: "m")
        try await answer(socket, for: "session.create", result: ["session_id":"live","stored_session_id":"stored"])
        _ = try await create
        #expect(socket.sentFrames.last?["params"] == ["source":"gui","provider":"p","model":"m"])
        let photo = AttachmentDraft(name: "pic.png", mime: "image/png", data: Data([1]))
        async let submit = chat.submit("caption", files: [photo])
        try await answer(socket, for: "runtime.describe", result: [:])
        try await answer(socket, for: "image.attach_bytes", result: ["path":"/image","mime":"image/png"])
        try await answer(socket, for: "prompt.submit", result: ["status":"started"])
        _ = try await submit
        #expect(socket.sentFrames.last?["params"]?["attachments"] == [["path":"/image","mime":"image/png"]])
        await gateway.stop()
    }

    @Test(arguments: ["queue", "steer", "interrupt"])
    func busy(policy: String) async throws {
        let socket = FakeSocket()
        socket.push(readyFrame(sessionAuthority: true))
        let gateway = await connected(ScriptedTransport([.socket(socket)]))
        let chat = ChatSession(gateway: gateway)
        async let join = chat.join(storedID: "stored")
        try await answer(socket, for: "session.resume", result: [
            "session_id":"live", "running":true, "execution_generation":17,
            "prompts":[["kind":"approval", "prompt_id":"p", "execution_generation":16, "choices":["once","deny"]]]
        ])
        _ = try await join
        let params = try #require(socket.sentFrames.last?["params"])
        #expect(params["close_on_disconnect"] == nil && params["inline_images"] == nil)
        let questions = Recorder<AgentQuestion>()
        await chat.setQuestionSink { questions.record($0) }
        let question = try #require(questions.all.first)
        async let response = chat.answer(question, with: AgentAnswer.approval("once"))
        try await answer(socket, for: "approval.respond", result: ["status":"resolved","prompt_id":"p"])
        let accepted = await response
        #expect(accepted)
        #expect(socket.sentFrames.last?["params"]?["execution_generation"] == 16)
        var items: [ChatItem] = [.user(UserBubble(key: "p", text: "start")),
                                 .assistant(AssistantTurn(key: "a", parts: [.text("before")], streaming: true))]
        var history = CorrectionHistory()
        var deliveries = Deliveries()
        let change = UserBubble(key: "c", text: "change")
        deliveries.begin(change)
        history.begin(change, at: try #require(CorrectionPoint.capture(items)))
        async let send = chat.submit(change.text, id: change.key)
        try await answer(socket, for: "config.get", result: ["value": .string(policy)])
        items = LiveTurn.apply(GatewayEvent(params: ["type":"message.delta", "payload":["text":"after"]]), to: items)
        let provisional = history.display(items)
        #expect(history.pending(deliveries.rows).isEmpty)
        #expect(provisional.count == 4)
        if case .user(let pending) = provisional.dropFirst(2).first {
            #expect(pending.correctionDelivery == .sending)
        } else { Issue.record("The pending correction must precede the new delta") }
        let method = policy == "queue" ? "prompt.submit" : policy == "steer" ? "session.steer" : "session.redirect"
        try await answer(socket, for: method, result: ["status": policy == "interrupt" ? "redirected" : "queued"])
        let receipt = try await send
        deliveries.acknowledge(change.key, receipt: receipt, items: &items)
        history.finish(change.key, delivery: receipt.delivery)
        let rendered = history.display(items)
        #expect(items.count == 2)
        if policy == "queue" {
            #expect(history.pending(deliveries.rows).map(\.delivery) == [.queued])
            #expect(rendered == items)
        } else {
            #expect(history.pending(deliveries.rows).isEmpty)
            #expect(rendered.map(\.id) == provisional.map(\.id))
            if case .user(let correction) = rendered.dropFirst(2).first {
                #expect(correction.correctionDelivery == receipt.delivery)
            } else { Issue.record("Missing correction") }
        }
        #expect(receipt.delivery == (policy == "queue" ? .queued : policy == "steer" ? .steered : .redirected))
        #expect(!socket.sentFrames.contains { $0["method"] == "session.interrupt" })
        #expect(socket.sentFrames.last?["params"]?["queued"] == nil)
        if policy != "queue" { #expect(socket.sentFrames.last?["params"]?["execution_generation"] == 17) }
        await gateway.stop()
    }

    @Test(arguments: [Delivery.unknown, .failed, .cancelled])
    func rejectedCorrection(_ status: Delivery) throws {
        let items: [ChatItem] = [.user(UserBubble(key: "p", text: "start")),
                                 .assistant(AssistantTurn(key: "a", parts: [.text("before")], streaming: true))]
        var history = CorrectionHistory()
        var deliveries = Deliveries()
        let change = UserBubble(key: "c", text: "change")
        deliveries.begin(change)
        history.begin(change, at: try #require(CorrectionPoint.capture(items)))
        var working = items
        deliveries.acknowledge(change.key, receipt: Receipt(live: "live", admission: nil, delivery: status), items: &working)
        history.finish(change.key, delivery: status)
        #expect(history.display(working) == items)
        #expect(history.accepted.isEmpty)
        #expect(history.pending(deliveries.rows).map(\.delivery) == [status])
    }

    @Test("Joining a stored chat asks for its live session")
    func join() async throws {
        let socket = FakeSocket()
        socket.push(readyFrame())
        let transport = ScriptedTransport([.socket(socket)])
        let gateway = await connected(transport)
        let chat = ChatSession(gateway: gateway)

        async let joined = chat.join(storedID: "stored-1")
        try await answer(socket, for: "session.resume", result: [
            "session_id": "live-1",
            "stored_session_id": "stored-1",
            "running": true,
            "info": ["model": "gpt-6.1-sol", "running": true],
            "inflight": ["assistant": "half an ans"]
        ])
        let opened = try await joined

        #expect(opened.liveID == "live-1")
        #expect(opened.storedID == "stored-1")
        #expect(opened.running)
        #expect(opened.model == "gpt-6.1-sol")
        #expect(opened.streamed == "half an ans")

        let request = try #require(socket.sentFrames.last { $0["method"]?.stringValue == "session.resume" })
        #expect(request["params"]?["session_id"]?.stringValue == "stored-1")
        #expect(request["params"]?["omit_messages"]?.boolValue == true)
        await gateway.stop()
    }

    @Test("A join without a live session is an error")
    func noLiveSession() async throws {
        let socket = FakeSocket()
        socket.push(readyFrame())
        let gateway = await connected(ScriptedTransport([.socket(socket)]))
        let chat = ChatSession(gateway: gateway)

        async let joined = chat.join(storedID: "stored-1")
        try await answer(socket, for: "session.resume", result: [:])
        do {
            _ = try await joined
            Issue.record("A join without a session did not throw")
        } catch let error as ChatError {
            #expect(error == .noLiveSession)
        }
        await gateway.stop()
    }

    @Test("A prompt goes into the live session, and a stop ends it")
    func prompt() async throws {
        let socket = FakeSocket()
        socket.push(readyFrame())
        let gateway = await connected(ScriptedTransport([.socket(socket)]))
        let chat = ChatSession(gateway: gateway)

        async let joined = chat.join(storedID: "stored-1")
        try await answer(socket, for: "session.resume", result: ["session_id": "live-1"])
        _ = try await joined

        async let sending = chat.submit("Привет")
        try await waitUntil { socket.sentFrames.contains { $0["method"]?.stringValue == "prompt.submit" } }
        let sent = try #require(socket.sentFrames.last { $0["method"]?.stringValue == "prompt.submit" })
        #expect(sent["params"]?["session_id"]?.stringValue == "live-1")
        #expect(sent["params"]?["text"]?.stringValue == "Привет")
        #expect(sent["params"]?["queued"] == nil)
        #expect(sent["params"]?["submission_id"]?.stringValue?.isEmpty == false)
        let sentFrame: JSONValue = ["jsonrpc": "2.0", "id": sent["id"] ?? "x", "result": [:]]
        socket.push(sentFrame.encodedString)
        _ = try await sending

        async let stopping = chat.interrupt()
        try await waitUntil { socket.sentFrames.contains { $0["method"]?.stringValue == "session.interrupt" } }
        let stop = try #require(socket.sentFrames.last { $0["method"]?.stringValue == "session.interrupt" })
        let stopFrame: JSONValue = ["jsonrpc": "2.0", "id": stop["id"] ?? "x", "result": [:]]
        socket.push(stopFrame.encodedString)
        try await stopping
        await gateway.stop()
    }

    @Test func previousWorkerCannotClaimQueuedTextAndNextPhoto() async throws {
        let socket = FakeSocket()
        socket.push(readyFrame())
        let gateway = await connected(ScriptedTransport([.socket(socket)]))
        let chat = ChatSession(gateway: gateway, hub: ChatHub(gateway: gateway))
        async let join = chat.join(storedID: "stored")
        try await answer(socket, for: "session.resume", result: ["session_id":"live"])
        _ = try await join
        let received = Recorder<GatewayEvent>()
        await chat.setEventSink { received.record($0) }
        let first = #"{"jsonrpc":"2.0","method":"event","params":{"type":"message.start","session_id":"live","seq":12}}"#
        socket.push(first)
        try await waitUntil { received.all.count == 1 }
        async let send = chat.submit("queued")
        try await answer(socket, for: "prompt.submit", result: ["status":"queued"])
        _ = try await send
        socket.push(first)
        socket.push(#"{"jsonrpc":"2.0","method":"event","params":{"type":"message.complete","session_id":"live","seq":13,"payload":{"status":"error"}}}"#)
        try await waitUntil { received.all.last?.seq == 13 }
        #expect(received.all.compactMap(\.seq) == [12, 13])
        await #expect(throws: SubmissionError.busy) { try await chat.checkPhoto() }
        let stage = await gateway.photos("live")
        await #expect(throws: SubmissionError.busy) { try await stage.acquire(photo: true) }
        await gateway.stop()
    }

    @Test("Only the events of this chat reach the sink")
    func events() async throws {
        let socket = FakeSocket()
        socket.push(readyFrame())
        let gateway = await connected(ScriptedTransport([.socket(socket)]))
        let chat = ChatSession(gateway: gateway)

        async let joined = chat.join(storedID: "stored-1")
        try await answer(socket, for: "session.resume", result: ["session_id": "live-1"])
        _ = try await joined

        let seen = Recorder<GatewayEvent>()
        await chat.setEventSink { seen.record($0) }

        socket.push(#"{"jsonrpc":"2.0","method":"event","params":{"type":"message.delta","session_id":"live-1","payload":{"text":"hi"}}}"#)
        socket.push(#"{"jsonrpc":"2.0","method":"event","params":{"type":"message.delta","session_id":"another","payload":{"text":"no"}}}"#)
        try await waitUntil { seen.all.count == 1 }

        #expect(seen.all.first?.type == "message.delta")
        #expect(seen.all.first?.sessionID == "live-1")
        await gateway.stop()
    }

    @Test("Sending without a join is refused")
    func notJoined() async throws {
        let socket = FakeSocket()
        socket.push(readyFrame())
        let gateway = await connected(ScriptedTransport([.socket(socket)]))
        let chat = ChatSession(gateway: gateway)
        do {
            try await chat.submit("hi")
            Issue.record("A prompt without a join did not throw")
        } catch let error as ChatError {
            #expect(error == .notConnected)
        }
        await gateway.stop()
    }

    @Test("A question the join hands back reaches the window")
    func questionFromJoin() async throws {
        let socket = FakeSocket()
        socket.push(readyFrame())
        let gateway = await connected(ScriptedTransport([.socket(socket)]))
        let chat = ChatSession(gateway: gateway)

        // The window wires its sink after the join, so an approval asked during a gap has nobody to
        // go to when the answer arrives: it waits in the chat instead of being lost.
        let asked = Recorder<AgentQuestion>()
        let approval: JSONValue = [
            "id": "srv-9",
            "method": "approval",
            "params": ["session_id": "live-1", "command": "rm -rf build", "choices": ["once", "deny"]]
        ]
        async let joined = chat.join(storedID: "stored-1")
        try await answer(socket, for: "session.resume", result: [
            "session_id": "live-1",
            "open_requests": [approval]
        ])
        _ = try await joined

        await chat.setQuestionSink { asked.record($0) }
        try await waitUntil { asked.all.count == 1 }
        #expect(asked.all.first?.id == "srv-9")
        await gateway.stop()
    }

    @Test("A chat joins its session again after the socket came back")
    func rejoin() async throws {
        let first = FakeSocket()
        first.push(readyFrame())
        let second = FakeSocket()
        second.push(readyFrame())
        let transport = ScriptedTransport([.socket(first), .socket(second)])
        let gateway = await connected(transport)
        let chat = ChatSession(gateway: gateway)

        async let joined = chat.join(storedID: "stored-1")
        try await answer(first, for: "session.resume", result: ["session_id": "live-1"])
        _ = try await joined

        // The socket drops. The live session survives it, but the window stopped hearing the turn.
        first.finish()
        try await waitUntil { transport.sockets.count == 2 }
        try await waitUntil { await gateway.currentState() == .ready }

        async let rejoining = chat.rejoin()
        try await answer(second, for: "session.resume", result: ["session_id": "live-1", "running": 1, "inflight": ["assistant": "half an ans"]])
        let again = try await rejoining

        #expect(again?.liveID == "live-1")
        #expect(again?.running == true)
        #expect(again?.streamed == "half an ans")
        let resume = try #require(second.sentFrames.last { $0["method"]?.stringValue == "session.resume" })
        #expect(resume["params"]?["session_id"]?.stringValue == "stored-1")
        await gateway.stop()
    }
}

extension JSONValue {
    /// The frame as the socket would carry it, for a script to push back.
    var encodedString: String {
        guard let data = try? encoded() else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}

@Suite("Files sent with a message")
struct AttachmentTests {
    private let endpoint = Endpoint(address: "https://hermes.example.test")!

    private func opened(_ socket: FakeSocket) async -> (GatewaySession, ChatSession) {
        let gateway = GatewaySession(
            endpoint: endpoint,
            credentials: FakeCredentials(),
            transport: ScriptedTransport([.socket(socket)]),
            firstPause: .milliseconds(20),
            maxPause: .milliseconds(80)
        )
        await gateway.start()
        try? await waitUntil { await gateway.currentState() == .ready }
        let chat = ChatSession(gateway: gateway)

        async let joined = chat.join(storedID: "stored-1")
        try? await waitUntil { socket.sentFrames.contains { $0["method"]?.stringValue == "session.resume" } }
        if let request = socket.sentFrames.last(where: { $0["method"]?.stringValue == "session.resume" }) {
            let frame: JSONValue = ["jsonrpc": "2.0", "id": request["id"] ?? "x", "result": ["session_id": "live-1"]]
            socket.push(frame.encodedString)
        }
        _ = try? await joined
        return (gateway, chat)
    }

    @Test("A picture goes to the vision queue of the turn")
    func image() async throws {
        let socket = FakeSocket()
        socket.push(readyFrame())
        let (gateway, chat) = await opened(socket)

        let draft = AttachmentDraft(name: "shot.png", mime: "image/png", data: Data([0x89, 0x50, 0x4E, 0x47]))
        async let attaching = chat.attach(draft)
        try await waitUntil { socket.sentFrames.contains { $0["method"]?.stringValue == "image.attach_bytes" } }
        let frame = try #require(socket.sentFrames.last { $0["method"]?.stringValue == "image.attach_bytes" })
        #expect(frame["params"]?["session_id"]?.stringValue == "live-1")
        #expect(frame["params"]?["filename"]?.stringValue == "shot.png")
        #expect(frame["params"]?["content_base64"]?.stringValue == draft.data.base64EncodedString())

        let answer: JSONValue = ["jsonrpc": "2.0", "id": frame["id"] ?? "x", "result": [:]]
        socket.push(answer.encodedString)
        #expect(try await attaching == nil)
        await gateway.stop()
    }

    @Test("Any other file answers with the text that names it")
    func file() async throws {
        let socket = FakeSocket()
        socket.push(readyFrame())
        let (gateway, chat) = await opened(socket)

        let draft = AttachmentDraft(name: "notes.md", mime: "text/markdown", data: Data("# hi".utf8))
        async let attaching = chat.attach(draft)
        try await waitUntil { socket.sentFrames.contains { $0["method"]?.stringValue == "file.attach" } }
        let frame = try #require(socket.sentFrames.last { $0["method"]?.stringValue == "file.attach" })
        #expect(frame["params"]?["name"]?.stringValue == "notes.md")
        #expect(frame["params"]?["data_url"]?.stringValue == "data:text/markdown;base64," + draft.data.base64EncodedString())

        let answer: JSONValue = ["jsonrpc": "2.0", "id": frame["id"] ?? "x", "result": ["ref_text": "@file:/opt/data/uploads/notes.md"]]
        socket.push(answer.encodedString)
        #expect(try await attaching == "@file:/opt/data/uploads/notes.md")
        await gateway.stop()
    }

    @Test("An attachment without a joined chat is refused")
    func notJoined() async throws {
        let socket = FakeSocket()
        socket.push(readyFrame())
        let gateway = GatewaySession(
            endpoint: endpoint,
            credentials: FakeCredentials(),
            transport: ScriptedTransport([.socket(socket)]),
            firstPause: .milliseconds(20)
        )
        await gateway.start()
        try? await waitUntil { await gateway.currentState() == .ready }
        let chat = ChatSession(gateway: gateway)
        do {
            _ = try await chat.attach(AttachmentDraft(name: "a", mime: "text/plain", data: Data("a".utf8)))
            Issue.record("An attachment without a join did not throw")
        } catch let error as ChatError {
            #expect(error == .notConnected)
        }
        await gateway.stop()
    }
}

@Suite("A chat that is not open")
struct ChatAdminTests {
    private let endpoint = Endpoint(address: "https://hermes.example.test")!

    private func connected(_ socket: FakeSocket) async -> GatewaySession {
        let gateway = GatewaySession(
            endpoint: endpoint,
            credentials: FakeCredentials(),
            transport: ScriptedTransport([.socket(socket)]),
            firstPause: .milliseconds(20)
        )
        await gateway.start()
        try? await waitUntil { await gateway.currentState() == .ready }
        return gateway
    }

    private func answer(_ socket: FakeSocket, method: String, result: JSONValue) async throws {
        try await waitUntil { socket.sentFrames.contains { $0["method"]?.stringValue == method } }
        let request = try #require(socket.sentFrames.last { $0["method"]?.stringValue == method })
        let frame: JSONValue = ["jsonrpc": "2.0", "id": request["id"] ?? "x", "result": result]
        socket.push(frame.encodedString)
    }

    @Test("A rename joins the chat for the call and lets it go")
    func rename() async throws {
        let socket = FakeSocket()
        socket.push(readyFrame())
        let gateway = await connected(socket)
        let admin = ChatAdmin(gateway: gateway)

        async let renaming = admin.rename(storedID: "stored-1", title: "Новое имя")
        try await answer(socket, method: "session.resume", result: ["session_id": "live-1"])
        try await answer(socket, method: "session.title", result: [:])
        try await answer(socket, method: "session.close", result: [:])
        try await renaming

        let resume = try #require(socket.sentFrames.last { $0["method"]?.stringValue == "session.resume" })
        #expect(resume["params"]?["lazy"]?.boolValue == true)
        #expect(resume["params"]?["omit_messages"]?.boolValue == true)
        let title = try #require(socket.sentFrames.last { $0["method"]?.stringValue == "session.title" })
        #expect(title["params"]?["session_id"]?.stringValue == "live-1")
        #expect(title["params"]?["title"]?.stringValue == "Новое имя")
        #expect(socket.sentFrames.contains { $0["method"]?.stringValue == "session.close" })
        await gateway.stop()
    }

    @Test("An archive and a delete name the chat the sidebar knows")
    func archiveAndDelete() async throws {
        let socket = FakeSocket()
        socket.push(readyFrame())
        let gateway = await connected(socket)
        let admin = ChatAdmin(gateway: gateway)

        async let archiving = admin.archive(storedID: "stored-1", archived: true)
        try await answer(socket, method: "session.archive", result: [:])
        try await archiving
        let archive = try #require(socket.sentFrames.last { $0["method"]?.stringValue == "session.archive" })
        #expect(archive["params"]?["session_key"]?.stringValue == "stored-1")
        #expect(archive["params"]?["archived"]?.boolValue == true)

        async let deleting = admin.delete(storedID: "stored-2")
        try await answer(socket, method: "session.delete", result: [:])
        try await deleting
        let deletion = try #require(socket.sentFrames.last { $0["method"]?.stringValue == "session.delete" })
        #expect(deletion["params"]?["session_id"]?.stringValue == "stored-2")
        await gateway.stop()
    }

    @Test("A chat that cannot be joined is not renamed")
    func noJoin() async throws {
        let socket = FakeSocket()
        socket.push(readyFrame())
        let gateway = await connected(socket)
        let admin = ChatAdmin(gateway: gateway)

        async let renaming = admin.rename(storedID: "stored-1", title: "x")
        try await answer(socket, method: "session.resume", result: [:])
        do {
            try await renaming
            Issue.record("A chat without a live session was renamed")
        } catch let error as ChatError {
            #expect(error == .noLiveSession)
        }
        #expect(!socket.sentFrames.contains { $0["method"]?.stringValue == "session.title" })
        await gateway.stop()
    }
}

@Suite("A chat that does not exist yet")
struct NewChatTests {
    private let endpoint = Endpoint(address: "https://hermes.example.test")!

    @Test("Creating a chat asks for a new session and keeps it")
    func create() async throws {
        let socket = FakeSocket()
        socket.push(readyFrame())
        let gateway = GatewaySession(
            endpoint: endpoint,
            credentials: FakeCredentials(),
            transport: ScriptedTransport([.socket(socket)]),
            firstPause: .milliseconds(20)
        )
        await gateway.start()
        try? await waitUntil { await gateway.currentState() == .ready }
        let chat = ChatSession(gateway: gateway)

        async let creating = chat.create()
        try await waitUntil { socket.sentFrames.contains { $0["method"]?.stringValue == "session.create" } }
        let request = try #require(socket.sentFrames.last { $0["method"]?.stringValue == "session.create" })
        #expect(request["params"]?["source"]?.stringValue == "macos")
        #expect(request["params"]?["close_on_disconnect"]?.boolValue == false)

        let answer: JSONValue = ["jsonrpc": "2.0", "id": request["id"] ?? "x", "result": [
            "session_id": "live-new", "stored_session_id": "stored-new"
        ]]
        socket.push(answer.encodedString)
        #expect(try await creating == "live-new")
        #expect(await chat.storedIdentity() == "stored-new")

        // The new session takes prompts at once.
        async let sending = chat.submit("Привет")
        try await waitUntil { socket.sentFrames.contains { $0["method"]?.stringValue == "prompt.submit" } }
        let prompt = try #require(socket.sentFrames.last { $0["method"]?.stringValue == "prompt.submit" })
        #expect(prompt["params"]?["session_id"]?.stringValue == "live-new")
        let promptAnswer: JSONValue = ["jsonrpc": "2.0", "id": prompt["id"] ?? "x", "result": [:]]
        socket.push(promptAnswer.encodedString)
        _ = try await sending
        await gateway.stop()
    }

    @Test("A dashboard that creates nothing is an error")
    func noSession() async throws {
        let socket = FakeSocket()
        socket.push(readyFrame())
        let gateway = GatewaySession(
            endpoint: endpoint,
            credentials: FakeCredentials(),
            transport: ScriptedTransport([.socket(socket)]),
            firstPause: .milliseconds(20)
        )
        await gateway.start()
        try? await waitUntil { await gateway.currentState() == .ready }
        let chat = ChatSession(gateway: gateway)

        async let creating = chat.create()
        try await waitUntil { socket.sentFrames.contains { $0["method"]?.stringValue == "session.create" } }
        let request = try #require(socket.sentFrames.last { $0["method"]?.stringValue == "session.create" })
        let answer: JSONValue = ["jsonrpc": "2.0", "id": request["id"] ?? "x", "result": [:]]
        socket.push(answer.encodedString)
        do {
            _ = try await creating
            Issue.record("A dashboard that created nothing was taken as success")
        } catch let error as ChatError {
            #expect(error == .noLiveSession)
        }
        await gateway.stop()
    }
}

@Suite("Asking for the last turn again")
struct ChatRetryTests {
    private let endpoint = Endpoint(address: "https://hermes.example.test")!

    @Test("A retry undoes the last turn with the intent the dashboard reads")
    func retry() async throws {
        let socket = FakeSocket()
        socket.push(readyFrame())
        let gateway = GatewaySession(
            endpoint: endpoint,
            credentials: FakeCredentials(),
            transport: ScriptedTransport([.socket(socket)]),
            firstPause: .milliseconds(20)
        )
        await gateway.start()
        try? await waitUntil { await gateway.currentState() == .ready }
        let chat = ChatSession(gateway: gateway)

        async let joined = chat.join(storedID: "stored-1")
        try await waitUntil { socket.sentFrames.contains { $0["method"]?.stringValue == "session.resume" } }
        let resume = try #require(socket.sentFrames.last { $0["method"]?.stringValue == "session.resume" })
        let resumeAnswer: JSONValue = ["jsonrpc": "2.0", "id": resume["id"] ?? "x", "result": ["session_id": "live-1"]]
        socket.push(resumeAnswer.encodedString)
        _ = try await joined

        async let retrying = chat.retry()
        try await waitUntil { socket.sentFrames.contains { $0["method"]?.stringValue == "session.undo" } }
        let undo = try #require(socket.sentFrames.last { $0["method"]?.stringValue == "session.undo" })
        #expect(undo["params"]?["session_id"]?.stringValue == "live-1")
        #expect(undo["params"]?["intent"]?.stringValue == "retry")
        let undoAnswer: JSONValue = ["jsonrpc": "2.0", "id": undo["id"] ?? "x", "result": [:]]
        socket.push(undoAnswer.encodedString)
        try await retrying
        await gateway.stop()
    }
}
