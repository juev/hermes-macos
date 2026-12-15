import Foundation

/// A file the person picked to send with the next message, before it is attached.
public struct AttachmentDraft: Sendable, Equatable, Identifiable {
    public let name: String
    public let mime: String
    public let data: Data
    /// Beyond this a message is a transfer, not a chat; the dashboard's own limit is unknown.
    public static let largestByteCount = 25 * 1_024 * 1_024

    public let id = UUID()
    public var isImage: Bool { mime.hasPrefix("image/") }
    public var byteCount: Int { data.count }

    public init(name: String, mime: String, data: Data) {
        self.name = name
        self.mime = mime
        self.data = data
    }
}

public enum ChatError: Error, Equatable {
    /// The dashboard answered a join without a live session.
    case noLiveSession
    /// The socket is not up, so there is nothing to send on.
    case notConnected
}

/// One chat as the gateway knows it while it is open: a live session joined from a stored one, the
/// prompt that goes into it, the stop that ends it, and the events that carry the answer.
public actor ChatSession {
    /// What a join answers: the live session, whether a turn already runs in it, and how much of that
    /// turn was written down before the chat opened.
    public struct Joined: Sendable, Equatable {
        public let liveID: String
        public let storedID: String?
        public let running: Bool
        public let model: String?
        /// What streamed before the join, so a turn in progress can be picked up where it is.
        public let streamed: String
        public let pending: [JSONValue]
    }

    private let gateway: GatewaySession
    private let hub: ChatHub?
    private var liveID: String?
    private var origin: GatewaySession.Binding?
    private var execution: Int?
    private var cursor: Int64?
    private var prompts: [String: [String: JSONValue]] = [:]
    private var answering = Set<String>()
    private var settled = Set<String>()
    private var started = Set<String>()
    /// The chat the sidebar knows, which the live session is joined from: a reconnect joins it again
    /// by this id, because the live one may be gone with the connection.
    private var storedID: String?
    private var waitingForSocket = false
    private var resumeGeneration: Int?
    private var sink: GatewayConnection.EventHandler?
    private var questions: (@Sendable (AgentQuestion) async -> Void)?
    /// Questions that arrived before the window attached its sink — the join hands them back, and a
    /// chat that offered them to nobody would leave the agent waiting on an approval nobody saw.
    private var held: [AgentQuestion] = []
    private var pending: [String: ServerRequest] = [:]

    /// A chat whose events come straight from the session, for one chat at a time.
    public init(gateway: GatewaySession) {
        self.gateway = gateway
        self.hub = nil
    }

    /// A chat registered with [hub], so more than one can be open at once and each gets its own events.
    public init(gateway: GatewaySession, hub: ChatHub) {
        self.gateway = gateway
        self.hub = hub
    }

    /// Who hears the events of this chat. Events of other sessions are not passed on.
    public func setEventSink(_ sink: GatewayConnection.EventHandler?) {
        self.sink = sink
    }

    /// Who hears the questions of this chat: an approval, a choice, a secret. A question this client
    /// does not answer is refused at once, so the agent does not wait for it. A question that came
    /// before there was a sink — the join hands back the ones the connection gap swallowed — is
    /// offered at once rather than waiting in the gateway.
    public func setQuestionSink(_ sink: (@Sendable (AgentQuestion) async -> Void)?) async {
        questions = sink
        guard let sink, !held.isEmpty else { return }
        let waiting = held
        held.removeAll()
        for question in waiting { await sink(question) }
    }

    /// Answers a question the gateway asked. The request is kept until it is answered.
    @discardableResult
    public func answer(_ question: AgentQuestion, with result: JSONValue) async -> Bool {
        if let prompt = prompts[question.id], let origin, let liveID {
            guard let choice = result["choice"]?.stringValue, prompt["choices"]?.stringArray?.contains(choice) == true,
                  let id = prompt["prompt_id"], let generation = prompt["execution_generation"] else { return false }
            guard answering.insert(question.id).inserted else { return false }
            defer { answering.remove(question.id) }
            let reply = try? await gateway.call(on: origin, "approval.respond", params: [
                "session_id": .string(liveID), "execution_generation": generation, "prompt_id": id, "choice": .string(choice)
            ])
            guard self.origin == origin, self.liveID == liveID,
                  ["resolved", "already_resolved"].contains(reply?["status"]?.stringValue ?? ""),
                  reply?["prompt_id"] == id else { return false }
            settle(question.id)
            return true
        }
        guard let origin, let request = pending[question.id], AgentQuestion(request) == question else { return false }
        if case .approval(let approval) = question {
            guard let choice = result["choice"]?.stringValue, approval.choices.contains(choice) else { return false }
        }
        pending[question.id] = nil
        return await gateway.respond(on: origin, to: request, result: result)
    }

    /// Refuses a question — a cancelled prompt, or a secret the person would not type.
    public func refuse(_ question: AgentQuestion, reason: String = "cancelled") async {
        guard let origin, let request = pending.removeValue(forKey: question.id) else { return }
        await gateway.refuse(request, reason: reason, on: origin)
    }

    /// Joins the live session of a stored chat. A dashboard that does not host it answers with a new
    /// live one; either way the answer names it.
    public func join(storedID: String) async throws -> Joined {
        if liveID == nil { self.storedID = storedID }
        waitingForSocket = true
        let binding: GatewaySession.Binding
        do { binding = try await gateway.binding() }
        catch { waitingForSocket = false; throw error }
        waitingForSocket = false
        guard self.storedID != nil else { throw GatewayError.closed }
        resumeGeneration = binding.generation
        defer { if resumeGeneration == binding.generation { resumeGeneration = nil } }
        var params: [String: JSONValue] = ["session_id": .string(storedID), "omit_messages": true]
        if !binding.canonical {
            params["close_on_disconnect"] = false
            params["inline_images"] = false
        }
        let answer = try await gateway.call(on: binding, "session.resume", params: params, timeout: .seconds(120))
        guard resumeGeneration == binding.generation else { throw GatewayError.closed }
        guard let live = answer["session_id"]?.scalarString, !live.isEmpty else {
            throw ChatError.noLiveSession
        }
        if let old = liveID, old != live {
            await hub?.unregister(self, liveID: old)
            started.removeAll()
            settled.removeAll()
        }
        self.storedID = storedID
        origin = binding
        liveID = live
        cursor = answer["last_sequence"]?.int64Value
        let running = answer["running"]?.flag ?? answer["info"]?["running"]?.flag
        execution = running == false ? nil : answer["execution_generation"]?.intValue ?? answer["info"]?["execution_generation"]?.intValue
        if !binding.canonical {
            // A worker can start before this client has sent anything on the live ID.
            let stage = await gateway.photos(live)
            if let running { await stage.resumed(running: running, cursor: cursor) }
        }
        pending.removeAll()
        prompts.removeAll()
        held.removeAll()
        var ids = Set<String>()
        for value in answer["prompts"]?.arrayValue ?? [] {
            guard let prompt = value.objectValue, prompt["kind"] == "approval" else { continue }
            if let id = prompt["prompt_id"]?.stringValue { ids.insert(id) }
            await approval(prompt)
        }

        // A question still waiting is not an event: the gateway hands back the ones the connection
        // gap swallowed with the join, so an agent parked on an approval is answered rather than
        // timed out.
        for entry in answer["open_requests"]?.arrayValue ?? [] {
            guard case .object(let request) = entry,
                  let id = request["id"]?.scalarString,
                  !ids.contains(id), let method = request["method"]?.stringValue else { continue }
            await receive(ServerRequest(id: id, method: method, params: request["params"]?.objectValue ?? [:]))
        }

        guard resumeGeneration == binding.generation else { throw GatewayError.closed }
        await listen()
        let info = answer["info"]
        return Joined(
            liveID: live,
            storedID: answer["stored_session_id"]?.scalarString ?? storedID,
            running: running ?? false,
            model: info?["model"]?.stringValue ?? answer["model"]?.stringValue,
            streamed: answer["inflight"]?["assistant"]?.stringValue ?? "",
            pending: answer["pending"]?.arrayValue ?? info?["pending"]?.arrayValue ?? []
        )
    }

    /// A delayed ready callback must not restart a join already using this socket.
    public func needsRejoin(on generation: Int) -> Bool {
        storedID != nil && !waitingForSocket && (resumeGeneration ?? origin?.generation ?? 0) < generation
    }

    /// Joins the chat again after the socket came back. The live id of the old connection may be gone
    /// — a dashboard that restarted mints a new one — so the stored chat is asked for a live session
    /// again, and the answer carries the questions still waiting on it.
    @discardableResult
    public func rejoin() async throws -> Joined? {
        guard let storedID, !waitingForSocket else { return nil }
        return try await join(storedID: storedID)
    }

    /// Attaches a file to the next turn. A picture goes to the vision queue of that turn and needs no
    /// reference in the prompt; any other file answers with the text that names it, which the prompt
    /// has to carry.
    func attach(_ draft: AttachmentDraft) async throws -> String? {
        guard let liveID, let origin else { throw ChatError.notConnected }
        return try await upload(draft, liveID, origin)["ref_text"]?.stringValue
    }

    private func upload(_ draft: AttachmentDraft, _ liveID: String, _ origin: GatewaySession.Binding) async throws -> JSONValue {
        let encoded = draft.data.base64EncodedString()
        if draft.isImage {
            return try await gateway.call(on: origin, "image.attach_bytes", params: [
                "session_id": .string(liveID),
                "content_base64": .string(encoded),
                "filename": .string(draft.name)
            ], timeout: .seconds(120))
        }
        return try await gateway.call(on: origin, "file.attach", params: [
            "session_id": .string(liveID),
            "data_url": .string("data:\(draft.mime);base64,\(encoded)"),
            "name": .string(draft.name)
        ], timeout: .seconds(120))
    }

    /// Starts a new chat and keeps it as this session. The dashboard names it from the first message,
    /// so a client that wants it in the sidebar afterwards asks for the list again.
    @discardableResult
    public func create(source: String = "macos", provider: String? = nil, model: String? = nil) async throws -> String {
        let binding = try await gateway.binding()
        var params: [String: JSONValue] = ["source": .string(binding.canonical ? "gui" : source)]
        if !binding.canonical { params["close_on_disconnect"] = false }
        if let provider, let model {
            params["provider"] = .string(provider)
            params["model"] = .string(model)
        }
        let answer = try await gateway.call(on: binding, "session.create", params: params)
        guard let live = answer["session_id"]?.scalarString, !live.isEmpty else {
            throw ChatError.noLiveSession
        }
        storedID = answer["stored_session_id"]?.scalarString ?? answer["session_key"]?.scalarString
        if !binding.canonical { _ = await gateway.photos(live) }
        origin = binding
        liveID = live
        await listen()
        return live
    }

    public func storedIdentity() -> String? { storedID }
    public var hasLiveSession: Bool { liveID != nil }

    public func command(_ text: String) async throws -> JSONValue {
        guard let liveID, let origin else { throw ChatError.notConnected }
        return try await gateway.call(on: origin, "slash.exec", params: ["session_id": .string(liveID), "command": .string(text)])
    }

    /// Leave blocked photos in the composer. The actual submit checks again under the staging lock.
    public func checkPhoto() async throws {
        guard let liveID, let origin else { throw ChatError.notConnected }
        if !origin.canonical { try await gateway.photos(liveID).check(photo: true) }
    }

    /// Only admission and file staging are serialized, never the assistant's reply (protocol §5).
    @discardableResult
    public func submit(_ text: String, files: [AttachmentDraft] = [], id: String = UUID().uuidString,
                       fromComposer: Bool = true) async throws -> Receipt {
        guard let liveID, let origin else { throw ChatError.notConnected }
        let stage = origin.canonical ? nil : await gateway.photos(liveID)
        let photo = files.contains(where: \.isImage)
        let old = try await stage?.acquire(photo: photo) ?? []
        do {
            for path in old {
                let reply = try await gateway.call(on: origin, "image.detach", params: ["session_id": .string(liveID), "path": .string(path)])
                guard reply["detached"]?.boolValue != nil else { throw SubmissionError.unknownImage }
                await stage?.detached(path)
                if reply["detached"] == true { throw SubmissionError.unclaimed }
            }
            if origin.canonical && photo { _ = try await gateway.call(on: origin, "runtime.describe") }
            var prompt = text
            var images: [JSONValue] = []
            for file in files {
                if file.isImage { await stage?.uploading() }
                let reply: JSONValue
                do { reply = try await upload(file, liveID, origin) }
                catch let error as RPCFailure where file.isImage && [4001, 4015, 4016].contains(error.code) {
                    await stage?.uploadRefused()
                    throw error
                }
                if file.isImage {
                    guard let path = reply["path"]?.stringValue, !path.isEmpty else { throw SubmissionError.attachment }
                    if let stage { await stage.uploaded(path) }
                    else {
                        guard let mime = reply["mime"]?.stringValue, !mime.isEmpty else { throw SubmissionError.attachment }
                        images.append(["path": .string(path), "mime": .string(mime)])
                    }
                } else {
                    guard let ref = reply["ref_text"]?.stringValue, !ref.isEmpty else { throw SubmissionError.attachment }
                    prompt += "\n" + ref
                }
            }
            guard self.liveID == liveID, self.origin == origin else { throw ChatError.notConnected }
            await stage?.submitting()
            let receipt: Receipt
            do {
                receipt = try await send(prompt, id: id, live: liveID, binding: origin, images: images,
                                         correct: fromComposer && files.isEmpty)
            } catch {
                await stage?.receipt(.failure(error))
                throw error
            }
            await stage?.receipt(receipt.delivery)
            await stage?.release()
            return receipt
        } catch {
            await stage?.release()
            throw error
        }
    }

    private func send(_ text: String, id: String, live: String, binding: GatewaySession.Binding,
                      images: [JSONValue], correct: Bool) async throws -> Receipt {
        var params: [String: JSONValue] = ["session_id": .string(live), "text": .string(text)]
        func receipt(_ value: JSONValue, steer: Bool = false) -> Receipt {
            Receipt(live: live, admission: value["admission_id"]?.stringValue,
                    delivery: .receipt(value, canonical: binding.canonical, steer: steer))
        }
        if binding.canonical, correct, let observed = execution, observed > 0 {
            let config = try await gateway.call(on: binding, "config.get", params: ["session_id": .string(live), "key": "busy"])
            if let policy = config["value"]?.stringValue, ["steer", "interrupt"].contains(policy),
               execution == observed, liveID == live, origin == binding {
                let method = policy == "steer" ? "session.steer" : "session.redirect"
                var correction = params
                correction["execution_generation"] = .number(Double(observed))
                do {
                    let result = try await gateway.call(on: binding, method, params: correction)
                    if result["status"] != "rejected" { return receipt(result, steer: policy == "steer") }
                    guard result["delivered"] == false else { return receipt(.null) }
                } catch let error as RPCFailure where ["stale_generation", "execution_not_ready", "unsupported_control"].contains(error.data?["reason"]?.stringValue ?? "") {}
            }
        }
        if !images.isEmpty { params["attachments"] = .array(images) }
        params["submission_id"] = .string(id)
        do {
            return receipt(try await gateway.call(on: binding, "prompt.submit", params: params))
        } catch let error as RPCFailure where !binding.canonical && error.code == 4000 &&
            error.message == "invalid params for prompt.submit: submission_id: Extra inputs are not permitted" {
            params["submission_id"] = nil
            return receipt(try await gateway.call(on: binding, "prompt.submit", params: params))
        }
    }

    /// Gives the chat another name. The dashboard titles a chat by its start until one is given.
    public func rename(_ title: String) async throws {
        guard let liveID, let origin else { throw ChatError.notConnected }
        _ = try await gateway.call(on: origin, "session.title", params: [
            "session_id": .string(liveID),
            "title": .string(title)
        ])
    }

    /// Asks for the last turn again: the dashboard drops it, and the prompt that asked for it goes
    /// in once more (`session.undo` with `intent: retry`).
    public func retry() async throws {
        guard let liveID, let origin else { throw ChatError.notConnected }
        _ = try await gateway.call(on: origin, "session.undo", params: [
            "session_id": .string(liveID),
            "intent": "retry"
        ])
    }

    /// Asks the dashboard to answer this chat on another model. A running turn keeps the old one, and
    /// an expensive model is asked for twice — once to hear that it is expensive.
    public func setModel(provider: String, model: String, confirmed: Bool = false) async throws -> ModelChange {
        guard let liveID, let origin else { throw ChatError.notConnected }
        var params: [String: JSONValue] = [
            "session_id": .string(liveID),
            "key": "model",
            "value": .string("\(model) --provider \(provider)")
        ]
        if confirmed { params["confirm_expensive_model"] = true }
        let answer = try await gateway.call(on: origin, "config.set", params: params)
        if answer["confirm_required"]?.boolValue == true {
            return .needsConfirmation(message: answer["confirm_message"]?.stringValue ?? "This model costs more than the one in use.")
        }
        if answer["deferred"]?.boolValue == true {
            return .deferred(warning: answer["warning"]?.stringValue)
        }
        return .set
    }

    /// Stops the turn under way.
    public func interrupt() async throws {
        guard let liveID, let origin else { throw ChatError.notConnected }
        _ = try await gateway.call(on: origin, "session.interrupt", params: ["session_id": .string(liveID)])
    }

    /// Lets the live session go, so the gateway does not hold it for a client that closed the chat.
    public func leave() async {
        resumeGeneration = nil
        storedID = nil
        guard let liveID, let origin else { return }
        self.liveID = nil
        self.origin = nil
        prompts.removeAll()
        pending.removeAll()
        held.removeAll()
        if let hub {
            guard await hub.unregister(self, liveID: liveID) else { return }
        } else {
            await gateway.setHandlers(onEvent: nil, onRequest: nil)
        }
        _ = try? await gateway.call(on: origin, "session.close", params: ["session_id": .string(liveID)])
    }

    /// Who hears this chat's events and questions: the hub when there is one, the session alone otherwise.
    private func listen() async {
        if let hub, let liveID {
            await hub.register(self, liveID: liveID)
            return
        }
        await gateway.setHandlers(
            onEvent: { [weak self] event in
                guard let self else { return }
                await self.receive(event)
            },
            onRequest: { [weak self] request in
                guard let self else { return }
                await self.receive(request)
            }
        )
    }

    func receive(_ event: GatewayEvent) async {
        guard let liveID, event.sessionID == liveID else { return }
        if let seq = event.seq, event.type.hasPrefix("message.") || event.type.hasPrefix("reasoning.") || event.type.hasPrefix("tool.") {
            if let cursor, seq <= cursor { return }
            cursor = seq
        }
        switch event.type {
        case "message.start":
            if let id = event.admission, !started.insert(id).inserted { return }
            execution = event.execution
        case "session.info":
            if event.payload["running"]?.flag == false { execution = nil }
            else if let generation = event.execution { execution = generation }
        case "message.complete" where !event.queuedCancellation:
            if let generation = event.execution, let execution, generation != execution { return }
            execution = nil
        case "approval.request": await approval(event.payload)
        case "request.cancel":
            if let id = event.payload["id"]?.scalarString {
                pending[id] = nil
                held.removeAll { $0.id == id }
            }
        case "approval.settled":
            if let key = Self.promptKey(event.payload) { settle(key) }
        default: break
        }
        await sink?(event)
    }

    public static func promptKey(_ value: [String: JSONValue]) -> String? {
        guard let id = value["prompt_id"]?.stringValue, !id.isEmpty,
              let generation = value["execution_generation"]?.intValue else { return nil }
        return "approval:\(generation):\(id)"
    }

    private func settle(_ key: String) {
        settled.insert(key)
        prompts[key] = nil
        held.removeAll { $0.id == key }
    }

    private func approval(_ value: [String: JSONValue]) async {
        guard value["kind"] == "approval", let key = Self.promptKey(value), !settled.contains(key), prompts[key] == nil,
              let choices = value["choices"]?.stringArray, !choices.isEmpty,
               choices.count == value["choices"]?.arrayValue?.count,
               choices.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else { return }
        prompts[key] = value
        let question = AgentQuestion.approval(Approval(id: key, kind: .command,
            command: value["command"]?.stringValue ?? "", description: value["description"]?.stringValue ?? "", choices: choices))
        if let questions { await questions(question) } else { held.append(question) }
    }

    func receive(_ request: ServerRequest) async {
        // A question of another chat is not this chat's to answer.
        if let session = request.params["session_id"]?.scalarString, session != liveID { return }
        guard let question = AgentQuestion(request) else {
            guard let origin else { return }
            Task { await gateway.refuse(request, reason: "This client does not answer that question", on: origin) }
            return
        }
        pending[question.id] = request
        guard let questions else {
            // No sink yet: the join answers before the window wires the chat up, and a question handed
            // to nobody would leave the agent waiting on an approval no window shows.
            held.append(question)
            return
        }
        await questions(question)
    }
}
