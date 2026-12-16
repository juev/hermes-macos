import AppKit
import Foundation
import HermesCore
import Observation
import UniformTypeIdentifiers

/// The chats of one dashboard and the history of the one that is open.
@MainActor
@Observable
final class ChatModel {
    enum Loading: Equatable {
        case loading
        case ready
        case failed(String)
    }

    let session: DashboardSession
    let gateway: GatewaySession
    var showModels = false
    var confirmRestart = false
    var commandOutput: String?
    var cards: [Subagent] = []
    var previewURL: URL?
    var visible = true {
        didSet { if visible { flushDeltas() } }
    }
    @ObservationIgnored private var hiddenDeltas: [GatewayEvent] = []
    private var inbox = ReplyInbox()
    private var checkedActivity: [String: Date] = [:]
    private var checkingActivity = false
    private var banners: [ObjectIdentifier: [String: String]] = [:]
    private let hub: ChatHub
    /// The push of this dashboard, with the topic and keys it needs.
    let push: PushModel
    private var chat: ChatSession?
    private enum QueueKey: Hashable { case stored(String), draft(UUID) }
    private var draftQueueID = UUID()
    private var draftStoredID: String?
    private var deliveries: [QueueKey: Deliveries] = [:]
    private var savedDrafts: [QueueKey: (String, [AttachmentDraft])] = [:]
    private var submitting: Set<QueueKey> = []
    private var stopping: Set<QueueKey> = []
    private var queueKey: QueueKey { (selection ?? draftStoredID).map(QueueKey.stored) ?? .draft(draftQueueID) }
    // Keep the stream intact for tool updates, completion and notifications.
    private var corrections = CorrectionHistory()
    var displayedItems: [ChatItem] { corrections.display(items) }
    var pendingRows: [Deliveries.Row] { corrections.pending(deliveries[queueKey]?.rows ?? []) }
    private var needsWatcher: Bool { running || deliveries[queueKey]?.hasQueuedMessages == true }
    private var pickedProvider: String?
    private var waitingQuestions: [AgentQuestion] = []
    private var backfill: Task<Void, Never>?
    private var opening = UUID()
    private var draftWrite: Task<Void, Never>?
    private var unsavedFiles: [AttachmentDraft] = []

    private(set) var sessions: [SessionSummary] = []
    private(set) var sessionsState: Loading = .loading
    private(set) var items: [ChatItem] = []
    private(set) var transcriptState: Loading = .ready
    private(set) var selected: SessionSummary?
    private(set) var selection: String?
    private(set) var hits: [SearchHit] = []
    private(set) var searchState: Loading = .ready
    private var searchTask: Task<Void, Never>?
    private var admin: ChatAdmin?
    /// The chats left while their turn still ran: their session stays open so its end is noticed.
    private var watched: [String: ChatSession] = [:]
    /// Which chat holds the question on screen, which is not always the chat the window shows.
    private var questionOwners: [String: ChatSession] = [:]
    private let pins = LocalPins()
    /// What was read before, so a launch paints before the dashboard answers.
    let cache: ChatCache
    private var prefetchTask: Task<Void, Never>?

    /// What the person typed into the search field; an empty one shows the chats again.
    var query = "" {
        didSet { scheduleSearch() }
    }

    /// The models this dashboard can answer on.
    private(set) var models: ModelOptions?
    /// The app has been told the model costs more and is waiting for a second yes.
    private(set) var modelConfirmation: String?
    private(set) var changingModel = false

    /// The model each chat answers on, as far as this window knows. A switch made here changes one
    /// chat and is kept for that chat alone; a chat that is joined reports the model its live session
    /// runs on, which is better than the stored row and is how a new chat's first model is learnt.
    private var chatModels: [String: String] = [:]

    /// The model picked for a draft that has not been sent yet, kept apart from [models]: a list read
    /// from the dashboard replaces the default, not what the person chose.
    private var pickedDraftModel: String?

    /// True while the list of models is being read, so two callers in one moment ask once.
    private var readingModels = false

    /// What a chat that does not exist yet will answer on: the dashboard's default, or the model
    /// picked in this window before the first message.
    var draftModel: String? {
        isDraft ? (pickedDraftModel ?? models?.model) : nil
    }

    /// The model the open chat answers on: its own if it was switched here, else the one the list
    /// says it started with. A new chat has no history to ask, so it takes the dashboard's default.
    var currentModel: String? {
        if let selection, let known = chatModels[selection] { return known }
        if isDraft { return draftModel }
        return selected?.model
    }

    /// The model a chat answers on, for its row in the header and the list.
    func model(for session: SessionSummary) -> String? {
        chatModels[session.id] ?? session.model
    }

    /// True while the sidebar shows the archive instead of the chats.
    private(set) var showingArchive = false
    private(set) var showingCron = false
    private(set) var hasMore = false
    private var listCount = 50
    private var listRequest = UUID()
    private var listKind: DashboardSession.ListKind { showingArchive ? .archive : showingCron ? .cron : .chats }

    /// The chats split for the sidebar, with the pins this Mac keeps.
    var sections: [Sidebar.Section] {
        Sidebar.sections(sessions)
    }

    var isSearching: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    init(session: DashboardSession, gateway: GatewaySession, hub: ChatHub, history: ChatCache) {
        cache = history
        self.session = session
        self.gateway = gateway
        self.hub = hub
        self.push = PushModel(session: session, profile: history.rootDirectory.lastPathComponent)
        // A push means a turn ended somewhere else — a chat made on a phone is not an event this
        // window receives, so the list is read again and the banner says what arrived.
        self.push.onPush = { [weak self] push in
            guard let self else { return }
            Task { @MainActor in
                await self.refreshSessions()
            }
            if let id = push.sessionID {
                self.notify(id, label: push.job ?? push.platform ?? "Hermes", answer: push.preview, source: .push)
            } else { TurnNotifier.shared.pushArrived(push) }
        }
    }

    // SwiftUI can construct and discard a State initializer on every redraw. Only install
    // the handler on the instance that actually owns the screen.
    func start() async {
        await hub.setConnectionHandler { [weak self] in
            Task { @MainActor in await self?.socketCameBack() }
        }
        await load()
    }

    /// The socket came back. The live session the window was joined to may have gone with the
    /// connection — a dashboard that restarted mints a new one — and the part of the answer that
    /// streamed while nothing was listening is in the history, not in the events this window saw.
    private func socketCameBack() async {
        let generation = await gateway.currentGeneration()
        // A chat left while its turn runs joins again too: its banner is the one thing a turn that
        // ends in the background produces.
        let watching = watched
        for (storedID, chat) in watching {
            guard await chat.needsRejoin(on: generation), watched[storedID] === chat else { continue }
            withdrawBanners(for: chat)
            guard let joined = try? await chat.rejoin(),
                  watched[storedID] === chat else { continue }
            var background: [ChatItem] = []
            deliveries[.stored(storedID), default: Deliveries()].restore(joined.pending, live: joined.liveID, items: &background)
            if !joined.running && deliveries[.stored(storedID)]?.hasQueuedMessages != true {
                watched[storedID] = nil
                await chat.leave()
            }
        }

        guard let selection = selection ?? draftStoredID, let chat,
              await chat.needsRejoin(on: generation), self.chat === chat else { return }
        hiddenDeltas.removeAll()
        withdrawBanners(for: chat)
        question = nil
        waitingQuestions = []
        let wasRunning = running
        if let payload = try? await session.messagesPayload(sessionID: selection) {
            guard await gateway.currentGeneration() == generation, self.chat === chat,
                  (self.selection ?? draftStoredID) == selection else { return }
            showHistory(payload, id: selection)
            transcriptState = .ready
        }
        guard await gateway.currentGeneration() == generation, self.chat === chat,
              let joined = try? await chat.rejoin() else { return }
        guard self.chat === chat, (self.selection ?? draftStoredID) == selection else { return }
        sendError = nil
        running = joined.running
        deliveries[queueKey, default: Deliveries()].restore(joined.pending, live: joined.liveID, items: &items)
        if joined.running {
            items = LiveTurn.resume(items, streamed: joined.streamed)
        } else if wasRunning {
            // The turn ended while nothing was listening: the history read is its answer, and a turn
            // still open on screen is closed rather than left streaming for good.
            items = LiveTurn.close(items, interrupted: false)
        }
    }

    /// What the person is writing.
    var draft = "" {
        didSet {
            draftWrite?.cancel()
            guard hasOpenChat else { return }
            let name = ChatCache.draftName(selection ?? draftStoredID)
            draftWrite = Task { [cache, draft] in
                if !draft.isEmpty { try? await Task.sleep(for: .milliseconds(300)) }
                guard !Task.isCancelled else { return }
                cache.write(.string(draft), name: name)
            }
        }
    }

    func saveDraft() {
        guard hasOpenChat else { return }
        draftWrite?.cancel()
        cache.write(.string(draft), name: ChatCache.draftName(selection ?? draftStoredID))
        if selection == nil && draftStoredID == nil { unsavedFiles = drafts }
        else { savedDrafts[queueKey] = (draft, drafts) }
    }
    /// Files picked for the message under it.
    private(set) var drafts: [AttachmentDraft] = []
    /// True while a turn runs in the open chat.
    private(set) var running = false
    /// What the dashboard says about the turn: "thinking", a queued model, an error.
    private(set) var status: String?
    private(set) var sendError: String?
    /// The question the agent waits on, if any.
    private(set) var question: AgentQuestion?
    /// A chat that exists only in the gateway so far: created, not yet named by its first message.
    private(set) var isDraft = false
    /// True while the gateway is being asked for the session of a new chat. The window shows the
    /// composer at once and only the send waits.
    private(set) var creatingChat = false

    /// True when a message can be written: a stored chat is open, or a new one is being started.
    var hasOpenChat: Bool { selection != nil || isDraft }

    func load() async {
        await push.restoreIfEnabled()

        // What the last launch read, painted at once; the dashboard's answer replaces it when it comes.
        if listKind == .chats, sessions.isEmpty, let cached = cache.read(ChatCache.sessionsName(server: server)) {
            take(SessionPage(cached))
            if sessionsState != .ready { sessionsState = .ready }
        }
        if sessions.isEmpty { sessionsState = .loading }

        let request = UUID()
        listRequest = request
        do {
            guard try await readList(request) else { return }
            sessionsState = .ready
            if selection == nil, !isDraft, let first = sessions.first {
                await open(first.id)
            }
            // Read here as well as by the menu: a read that failed at launch would leave nothing to
            // name the model a new chat answers on, and the menu's task does not come back.
            await loadModels()
            prefetch()
        } catch {
            guard request == listRequest, !Task.isCancelled else { return }
            // A list that was already painted stays: a refresh that fails is not a blank window.
            if sessions.isEmpty {
                sessionsState = .failed(ErrorMessage.of(error))
            } else {
                sendError = ErrorMessage.of(error)
            }
        }
    }

    private func readList(_ request: UUID) async throws -> Bool {
        let payload = try await session.sidebar(listKind, count: listCount)
        guard request == listRequest, !Task.isCancelled else { return false }
        if listKind == .chats { cache.write(payload, name: ChatCache.sessionsName(server: server)) }
        hasMore = payload["has_more"] == true
        take(SessionPage(payload))
        return true
    }

    func loadMore() async {
        guard hasMore else { return }
        listCount += 50
        await load()
    }

    /// Takes a page of chats and marks the ones this Mac pinned itself.
    private func take(_ page: SessionPage) {
        let pinnedHere = pins.pins(for: cache.rootDirectory.lastPathComponent)
        sessions = page.sessions.map { chat in
            !chat.pinned && pinnedHere.contains(chat.id) ? chat.settingPinned(true) : chat
        }
        if checkedActivity.isEmpty && listKind == .chats {
            for row in sessions { checkedActivity[row.id] = row.lastActive ?? .distantPast }
        }
    }

    /// Reads the list again without touching the chat on screen: a chat made on a phone, in Telegram
    /// or by a cron run is a chat this window has no event for.
    func refreshSessions(checkActivity: Bool = false) async {
        let request = UUID()
        listRequest = request
        let previous = sessions
        guard (try? await readList(request)) == true else { return }
        sessionsState = .ready
        // The open chat's own row follows the list: its title and count change while it is read.
        if let selection, let updated = sessions.first(where: { $0.id == selection }) {
            selected = updated
        }
        let known = Set(previous.map(\.id))
        let added = sessions.filter { !known.contains($0.id) }
        if !added.isEmpty {
            Log.app.debug("sessions: \(added.count, privacy: .public) new chat(s) from elsewhere")
            prefetch()
        }
        if checkActivity, listKind == .chats, !checkingActivity, push.state != .on,
           UserDefaults.standard.object(forKey: "notifyActivity") as? Bool != false {
            await checkReplies()
        }
    }

    private func checkReplies() async {
        checkingActivity = true
        defer { checkingActivity = false }
        var announced = 0
        for row in sessions {
            guard !Task.isCancelled, announced < 5 else { break }
            let mark = checkedActivity[row.id] ?? .distantPast
            guard let activity = row.lastActive, activity > mark, !row.active else { continue }
            do {
                let answer = try await session.latestAnswer(sessionID: row.id, after: mark)
                guard !Task.isCancelled, listKind == .chats else { return }
                if let answer, notify(row.id, label: row.label, answer: answer.text, source: .history) { announced += 1 }
                checkedActivity[row.id] = activity
            } catch { continue }
        }
    }

    @discardableResult
    private func notify(_ id: String, label: String, answer: String, source: ReplyInbox.Source) -> Bool {
        let reading = visible && NSApp.isActive && (selection ?? draftStoredID) == id
        guard inbox.receive(chat: id, answer: answer, from: source, reading: reading) else { return false }
        TurnNotifier.shared.turnFinished(chat: label, answer: answer)
        return true
    }

    /// Reads the chats around the open one while nothing else needs the wire, so opening one of them
    /// paints from disk instead of waiting.
    private func prefetch() {
        prefetchTask?.cancel()
        let ids = sessions.prefix(30).map(\.id)
        let session = self.session
        let cache = self.cache
        prefetchTask = Task {
            // A few at a time: enough to fill the list while the person reads, not enough to make the
            // dashboard feel hammered.
            await withTaskGroup(of: Void.self) { group in
                var queue = ids[...]
                for _ in 0..<4 {
                    guard let id = queue.popFirst() else { break }
                    group.addTask {
                        if cache.read(ChatCache.transcriptName(chat: id)) != nil { return }
                        guard let payload = try? await session.messagesPayload(sessionID: id) else { return }
                        if !Task.isCancelled { cache.write(payload, name: ChatCache.transcriptName(chat: id), ifMissing: true) }
                    }
                }
                for await _ in group {
                    if Task.isCancelled { return }
                    guard let id = queue.popFirst() else { continue }
                    group.addTask {
                        if cache.read(ChatCache.transcriptName(chat: id)) != nil { return }
                        guard let payload = try? await session.messagesPayload(sessionID: id) else { return }
                        if !Task.isCancelled { cache.write(payload, name: ChatCache.transcriptName(chat: id), ifMissing: true) }
                    }
                }
            }
        }
    }

    private func showHistory(_ payload: JSONValue, id: String) {
        backfill?.cancel()
        let name = ChatCache.transcriptName(chat: id)
        let page = ChatCache.preservingPrefix(cache.read(name), newest: payload)
        cache.write(page, name: name)
        items = Transcript.items(from: StoredMessage.page(page))
        corrections.hasEarlier = ChatCache.hasEarlier(in: page)
        deliveries[queueKey, default: Deliveries()].restoreHistory(page)
        let initial = items
        backfill = Task {
            guard let full = try? await session.backfill(sessionID: id, newest: payload),
                  !Task.isCancelled, selection == id, full != page, full != payload else { return }
            let all = Transcript.items(from: StoredMessage.page(full))
            guard all.count >= initial.count else { return }
            cache.write(full, name: name)
            if items == initial { items = all }
            else if let boundary = initial.first?.id, let i = all.firstIndex(where: { $0.id == boundary }) {
                items.insert(contentsOf: all.prefix(i), at: 0)
            } else { return }
            corrections.hasEarlier = ChatCache.hasEarlier(in: full)
        }
    }

    func open(_ id: String) async {
        guard !submitting.contains(queueKey) else { return }
        flushDeltas()
        commandOutput = nil
        cards = []
        backfill?.cancel()
        saveDraft()
        let request = UUID()
        opening = request
        let previousID = selection ?? draftStoredID
        let previousChat = chat
        let previousRunning = needsWatcher

        selection = id
        corrections = CorrectionHistory(cache.corrections(for: id))
        (draft, drafts) = savedDrafts.removeValue(forKey: .stored(id)) ?? (cache.read(ChatCache.draftName(id))?.stringValue ?? "", [])
        waitingQuestions = []
        isDraft = false
        creatingChat = false
        draftStoredID = nil
        selected = sessions.first { $0.id == id }
        status = nil
        sendError = nil
        question = nil
        running = false
        chat = nil

        // What was read last time, before anything is awaited: the chat is on screen in the same turn
        // of the run loop as the click. The wire corrects it a moment later.
        if let cached = cache.read(ChatCache.transcriptName(chat: id)) {
            items = Transcript.items(from: StoredMessage.page(cached))
            corrections.hasEarlier = ChatCache.hasEarlier(in: cached)
            transcriptState = .ready
            Log.app.debug("chat \(id.prefix(12), privacy: .public): painted from the cache, \(self.items.count) items")
        } else {
            items = []
            transcriptState = .loading
            Log.app.debug("chat \(id.prefix(12), privacy: .public): nothing cached")
        }

        // Letting go of the chat being left costs a round trip, and the chat being opened has no
        // reason to wait for it.
        if let previousChat {
            Task {
                await release(previousChat, storedID: previousRunning ? previousID : nil, opening: id)
            }
        }

        do {
            let started = Date()
            let payload = try await session.messagesPayload(sessionID: id)
            guard selection == id, opening == request else { return }
            showHistory(payload, id: id)
            transcriptState = .ready
            Log.app.debug("chat \(id.prefix(12), privacy: .public): read from the dashboard in \(Int(Date().timeIntervalSince(started) * 1000)) ms")
        } catch {
            guard selection == id, opening == request else { return }
            if items.isEmpty {
                transcriptState = .failed(ErrorMessage.of(error))
                return
            }
        }

        // Coming back to a chat whose turn never ended: its session is still the live one.
        if let existing = watched.removeValue(forKey: id) {
            chat = existing
            await wire(existing)
            guard self.chat === existing else { return }
            if let joined = try? await existing.rejoin(), self.chat === existing {
                running = joined.running
                deliveries[queueKey, default: Deliveries()].restore(joined.pending, live: joined.liveID, items: &items)
                if running { items = LiveTurn.resume(items, streamed: joined.streamed) }
            }
            guard self.chat === existing else { return }
            transcriptState = .ready
            return
        }

        // The stored history does not know about a turn that runs now: the join does.
        let chat = ChatSession(gateway: gateway, hub: hub)
        self.chat = chat
        do {
            await wire(chat)
            guard self.chat === chat else { return }
            let joined = try await chat.join(storedID: id)
            guard self.chat === chat else { await chat.leave(); return }
            running = joined.running
            deliveries[queueKey, default: Deliveries()].restore(joined.pending, live: joined.liveID, items: &items)
            // The live session knows the model it answers on better than the stored row does: a chat
            // started on another model than the dashboard's default is named only there.
            if let live = joined.model, !live.isEmpty {
                chatModels[id] = live
            }
            if joined.running {
                items = LiveTurn.resume(items, streamed: joined.streamed)
            }
        } catch {
            // A chat that cannot join is still readable; sending is what needs the socket.
            guard self.chat === chat else { return }
            sendError = ErrorMessage.of(error)
        }
    }

    /// Reads a file the person picked into the message under the field.
    func addFile(_ url: URL) {
        do {
            if let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > AttachmentDraft.largestByteCount {
                sendError = "That file is larger than 25 MB, which this client will not send."
                return
            }
            let data = try Data(contentsOf: url)
            guard data.count <= AttachmentDraft.largestByteCount else {
                sendError = "That file is larger than 25 MB, which this client will not send."
                return
            }
            let type = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
            drafts.append(AttachmentDraft(name: url.lastPathComponent, mime: type, data: data))
            sendError = nil
        } catch {
            sendError = "The file could not be read: \(error.localizedDescription)"
        }
    }

    func removeDraft(_ draft: AttachmentDraft) {
        drafts.removeAll { $0.id == draft.id }
    }

    /// Starts a chat that has no name yet: the dashboard names it from the first message.
    func newChat() async {
        guard !submitting.contains(queueKey) else { return }
        flushDeltas()
        commandOutput = nil
        cards = []
        saveDraft()
        backfill?.cancel()
        opening = UUID()
        let previous = chat
        let previousID = selection ?? draftStoredID
        let previousRunning = needsWatcher
        chat = nil
        selection = nil
        selected = nil
        items = []
        corrections = CorrectionHistory()
        running = false
        draftStoredID = nil
        isDraft = true
        draft = cache.read(ChatCache.draftName(nil))?.stringValue ?? ""
        drafts = unsavedFiles
        waitingQuestions = []
        question = nil
        status = nil
        sendError = nil
        transcriptState = .ready
        // A new chat answers on the dashboard's default until one is picked for it here.
        pickedDraftModel = nil
        pickedProvider = nil
        // The first send creates the remote session, so an empty draft stays local.
        draftQueueID = UUID()
        let openingDraft = draftQueueID
        creatingChat = true

        await release(previous, storedID: previousRunning ? previousID : nil, opening: nil)
        guard isDraft, draftQueueID == openingDraft else { return }

        let chat = ChatSession(gateway: gateway, hub: hub)
        self.chat = chat
        await wire(chat)
        guard self.chat === chat else { return }
        creatingChat = false
        // Which model the new chat will answer on is part of what the window promised to show, and
        // the menu's own read does not come back when it failed at launch.
        await loadModels()
    }

    /// The first turn of a new chat is over: the dashboard has stored it, so the list is read again
    /// and the chat is opened by the id the sidebar knows, named like any other.
    private func adoptDraft() async {
        // The model picked for the draft is the one the chat keeps: the list read below names the
        // chat, and the session it is joined to says what it answers on, but neither is asked again.
        let picked = pickedDraftModel
        isDraft = false
        pickedDraftModel = nil
        if let stored = draftStoredID {
            selection = stored
            draftStoredID = nil
            await refreshSessions()
        } else {
            await load()
        }
        if let picked, let selection, chatModels[selection] == nil {
            chatModels[selection] = picked
        }
    }

    /// What becomes of a chat the window is leaving: one whose turn still runs keeps its session for
    /// the end of that turn — closing it could stop the turn, and its end deserves a banner — while
    /// any other is let go. [opening] is the chat being opened, which a watcher is not kept for.
    private func release(_ leaving: ChatSession?, storedID: String?, opening: String?) async {
        guard let leaving else { return }
        if let storedID, storedID != opening {
            await watch(leaving, storedID: storedID)
        } else {
            withdrawBanners(for: leaving)
            await leaving.leave()
        }
    }

    private func wire(_ chat: ChatSession) async {
        await chat.setEventSink { [weak self, weak chat] event in
            await MainActor.run {
                guard let self, let chat, self.chat === chat else { return }
                self.apply(event)
            }
        }
        await chat.setQuestionSink { [weak self, weak chat] question in
            await MainActor.run {
                guard let self, let chat, self.chat === chat else { return }
                self.enqueue(question, from: chat)
                if case .approval(let approval) = question {
                    self.banner(approval, owner: chat, label: self.selected?.label ?? "Hermes")
                }
            }
        }
    }

    /// Keeps a chat's session for the rest of its turn and says how the turn ended. The transcript is
    /// not drawn: the chat is not on screen, only its end matters.
    private func watch(_ chat: ChatSession, storedID: String) async {
        let label = sessions.first { $0.id == storedID }?.label ?? "Hermes"
        let watcher = ChatWatcher()
        watched[storedID] = chat

        await chat.setEventSink { [weak self, weak chat] event in
            await MainActor.run {
                guard let self, let chat, self.watched[storedID] === chat else { return }
                let key = QueueKey.stored(storedID)
                if event.type == "approval.settled", let id = ChatSession.promptKey(event.payload) {
                    self.withdraw(id, owner: chat)
                }
                if event.type == "request.cancel", let id = event.payload["id"]?.scalarString {
                    self.withdraw(id, owner: chat)
                }
                if event.type == "session.info", let pending = event.payload["pending"]?.arrayValue {
                    self.deliveries[key, default: Deliveries()].restore(pending, live: event.sessionID, items: &watcher.items)
                }
                if !event.queuedCancellation { watcher.apply(event) }
                self.deliveries[key]?.apply(event, items: &watcher.items)
                guard event.type == "message.complete", !event.queuedCancellation else { return }
                self.notify(storedID, label: label, answer: watcher.text, source: .socket)
                guard self.deliveries[key]?.hasQueuedMessages != true else { return }
                self.watched[storedID] = nil
                self.withdrawBanners(for: chat)
                // The socket reader must be free to receive the session.close reply.
                Task { await chat.leave() }
            }
        }
        await chat.setQuestionSink { [weak self, weak chat] question in
            await MainActor.run {
                guard let self, let chat, self.watched[storedID] === chat else { return }
                if case .approval(let approval) = question {
                    self.banner(approval, owner: chat, label: label)
                }
            }
        }
    }

    /// Sends what the person wrote into the open chat, with the files picked for it.
    func send() async {
        guard !creatingChat, !submitting.contains(queueKey) else { return }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let files = drafts
        guard !text.isEmpty || !files.isEmpty, let chat else { return }
        sendError = nil
        let command = ChatCommand(draft, hasAttachments: !files.isEmpty)
        switch command {
        case .new: draft = ""; await newChat(); return
        case .model: draft = ""; showModels = true; return
        case .stop: draft = ""; await stop(); return
        case .restart: confirmRestart = true; return
        default: break
        }
        // A delayed admission can arrive after more deltas or even message.complete.
        let point = running && command == nil && files.isEmpty ? CorrectionPoint.capture(items) : nil
        var key = queueKey
        submitting.insert(key)
        defer { submitting.remove(key) }
        if isDraft, !(await chat.hasLiveSession) {
            do {
                try await chat.create(provider: pickedProvider, model: pickedDraftModel)
                draftStoredID = await chat.storedIdentity()
                if draftStoredID != nil {
                    draftWrite?.cancel()
                    cache.write(.null, name: ChatCache.draftName(nil))
                    unsavedFiles = []
                    saveDraft()
                }
                submitting.remove(key)
                key = queueKey
                submitting.insert(key)
            } catch {
                sendError = ErrorMessage.of(error)
                return
            }
        }
        if files.contains(where: \.isImage) {
            do { try await chat.checkPhoto() }
            catch { sendError = error.localizedDescription; return }
        }
        let id = UUID().uuidString
        var shown = text.isEmpty
            ? (files.allSatisfy(\.isImage) ? "Describe the picture." : "Look at these files.")
            : text
        var prompt = shown
        if case .server(let typed) = command {
            do {
                let result = try await chat.command(typed)
                guard self.chat === chat else { return }
                if draft == typed { draft = "" }
                switch result["type"]?.stringValue {
                case "exec": commandOutput = result["output"]?.stringValue ?? ""; return
                case "send", "skill":
                    guard let message = result["message"]?.stringValue, !message.isEmpty else { return }
                    prompt = message
                    shown = result["display"]?.stringValue ?? typed
                    commandOutput = result["notice"]?.stringValue
                default: commandOutput = "Unexpected command response."; return
                }
            } catch {
                commandOutput = (error as? RPCFailure)?.message ?? ErrorMessage.of(error)
                return
            }
        }
        let bubble = UserBubble(
            key: id,
            text: shown,
            attachments: files.map { Attachment(path: $0.name, name: $0.name, isImage: $0.isImage) },
            sent: prompt
        )
        deliveries[key, default: Deliveries()].begin(bubble)
        if let point { corrections.begin(bubble, at: point) }
        if draft.trimmingCharacters(in: .whitespacesAndNewlines) == text && drafts == files {
            draft = ""
            drafts = []
        }
        let active = running
        if !active { items.append(.user(bubble)) }
        do {
            let receipt = try await chat.submit(prompt, files: files, id: id, fromComposer: command == nil)
            guard self.chat === chat else { return }
            deliveries[key]?.acknowledge(id, receipt: receipt, items: &items)
            if corrections.finish(id, delivery: receipt.delivery), case .stored(let storedID) = key {
                cache.saveCorrections(corrections.accepted, for: storedID)
            }
            if receipt.delivery == .failed || receipt.delivery == .unknown {
                restoreDraft(text, files)
            }
            if isDraft && draftStoredID != nil { await adoptDraft() }
        } catch {
            guard self.chat === chat else { return }
            let failure = Delivery.failure(error)
            corrections.finish(id, delivery: failure)
            let rejected = failure == .failed
            guard deliveries[key]?.failed(id, definitive: rejected) == true else { return }
            items.removeAll { $0.id == id }
            restoreDraft(text, files)
            sendError = (rejected ? "" : "Delivery not confirmed: ") + ErrorMessage.of(error)
        }
    }

    private func restoreDraft(_ text: String, _ files: [AttachmentDraft]) {
        if draft.isEmpty && drafts.isEmpty { draft = text; drafts = files }
    }

    func restart() async {
        draft = ""
        commandOutput = "Waiting for the gateway…"
        do { _ = try await session.perform(.restart) }
        catch let refusal as DashboardError { commandOutput = refusal.localizedDescription; return }
        catch { commandOutput = "Restart not acknowledged. Checking status…" }
        for _ in 0..<60 {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            if await gateway.currentState() == .ready,
               let status = try? await session.perform(.read(.status)), status["gateway_running"] == true {
                commandOutput = "Gateway running."
                return
            }
        }
        commandOutput = "Could not confirm gateway status. Check before restarting again."
    }

    private func enqueue(_ next: AgentQuestion, from chat: ChatSession) {
        guard question != next, !waitingQuestions.contains(next) else { return }
        questionOwners[next.id] = chat
        if question == nil { question = next } else { waitingQuestions.append(next) }
    }

    private func banner(_ approval: Approval, owner: ChatSession, label: String) {
        let key = ObjectIdentifier(owner)
        guard banners[key]?[approval.id] == nil else { return }
        let token = UUID().uuidString
        banners[key, default: [:]][approval.id] = token
        TurnNotifier.shared.questionAsked(chat: label, approval: approval, identifier: token) { [weak self, weak owner] choice in
            Task { @MainActor in
                guard let self, let owner, self.banners[key]?[approval.id] == token,
                      approval.choices.contains(choice),
                      await owner.answer(.approval(approval), with: AgentAnswer.approval(choice)) else { return }
                self.withdraw(approval.id, owner: owner)
                if self.chat === owner { self.advance(approval.id) }
            }
        }
    }

    private func withdraw(_ id: String, owner: ChatSession) {
        if let token = banners[ObjectIdentifier(owner)]?.removeValue(forKey: id) { TurnNotifier.shared.withdraw(token) }
    }

    private func withdrawBanners(for owner: ChatSession) {
        if let table = banners.removeValue(forKey: ObjectIdentifier(owner)) {
            for token in table.values { TurnNotifier.shared.withdraw(token) }
        }
        questionOwners = questionOwners.filter { $0.value !== owner }
    }

    func withdrawBanners() {
        for table in banners.values { for id in table.values { TurnNotifier.shared.withdraw(id) } }
        banners.removeAll()
    }

    private func advance(_ id: String) {
        if let owner = questionOwners[id] { withdraw(id, owner: owner) }
        questionOwners[id] = nil
        waitingQuestions.removeAll { $0.id == id }
        if question?.id == id { question = waitingQuestions.isEmpty ? nil : waitingQuestions.removeFirst() }
    }

    /// The chat that asked the question on screen: it need not be the one the window shows.
    private func owner(of question: AgentQuestion) -> ChatSession? {
        questionOwners[question.id] ?? chat
    }

    /// Answers the question the agent waits on.
    func answer(_ choice: String, to question: AgentQuestion) async {
        guard self.question == question else { return }
        let chat = owner(of: question)
        if await chat?.answer(question, with: AgentAnswer.approval(choice)) == true, self.chat === chat { advance(question.id) }
        else if self.question == question { sendError = "The approval was not confirmed." }
    }

    func answerClarify(_ answers: [String: String?], to question: AgentQuestion) async {
        guard self.question == question else { return }
        let chat = owner(of: question)
        if await chat?.answer(question, with: AgentAnswer.clarify(answers)) == true, self.chat === chat {
            advance(question.id)
        }
    }

    func answerSecret(_ value: String, to question: AgentQuestion) async {
        guard self.question == question else { return }
        let chat = owner(of: question)
        if await chat?.answer(question, with: AgentAnswer.secret(value)) == true, self.chat === chat {
            advance(question.id)
        }
    }

    func dismissQuestion(_ question: AgentQuestion) async {
        guard self.question == question else { return }
        let chat = owner(of: question)
        switch question {
        case .approval:
            await answer("deny", to: question)
            return
        case .clarify:
            await chat?.answer(question, with: AgentAnswer.clarifyCancelled)
        case .secret:
            await chat?.refuse(question)
        }
        if self.chat === chat { advance(question.id) }
    }

    /// Asks the dashboard for the last turn again, with the very text the agent was sent.
    func askAgain(_ bubble: UserBubble) async {
        let key = queueKey
        guard let chat, !isDraft, !bubble.sent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              submitting.insert(key).inserted else { return }
        defer { submitting.remove(key) }
        if running { await stop() }
        do {
            try await chat.retry()
            guard self.chat === chat else { return }
            let id = UUID().uuidString
            if corrections.retry(bubble, id: id, items: &items, deliveries: &deliveries[key, default: Deliveries()]),
               case .stored(let storedID) = key {
                cache.saveCorrections(corrections.accepted, for: storedID)
            }
            sendError = nil
            let receipt = try await chat.submit(bubble.sent, id: id, fromComposer: false)
            if receipt.delivery == .unknown || receipt.delivery == .failed {
                sendError = "Delivery not confirmed."
            }
        } catch {
            guard self.chat === chat else { return }
            sendError = ErrorMessage.of(error)
        }
    }

    func stop() async {
        guard let chat else { return }
        let key = queueKey
        guard stopping.insert(key).inserted else { return }
        defer { stopping.remove(key) }
        do { try await chat.interrupt() }
        catch { if self.chat === chat { sendError = ErrorMessage.of(error) } }
    }

    private func flushDeltas() {
        guard !hiddenDeltas.isEmpty else { return }
        items = hiddenDeltas.reduce(items) { LiveTurn.apply($1, to: $0) }
        hiddenDeltas.removeAll()
    }

    private func apply(_ event: GatewayEvent) {
        if !visible, event.type == "message.delta" || event.type == "reasoning.delta" {
            hiddenDeltas.append(event)
            if hiddenDeltas.count >= 256 { flushDeltas() }
            return
        }
        flushDeltas()
        if event.type.hasPrefix("subagent.") {
            Subagent.update(event, cards: &cards)
            return
        }
        if event.queuedCancellation {
            deliveries[queueKey]?.apply(event, items: &items)
            return
        }
        let wasRunning = running
        switch event.type {
        case "message.start":
            running = true
            status = nil
        case "request.cancel":
            if let id = event.payload["id"]?.scalarString { advance(id) }
        case "approval.settled":
            if let id = ChatSession.promptKey(event.payload) { advance(id) }
        case "session.info":
            if let pending = event.payload["pending"]?.arrayValue {
                deliveries[queueKey, default: Deliveries()].restore(pending, live: event.sessionID, items: &items)
            }
        case "status.update":
            status = event.payload["text"]?.stringValue
        case "thinking.delta":
            status = "Thinking…"
        case "error":
            status = nil
            running = false
            sendError = event.payload["message"]?.stringValue
        case "message.complete":
            running = false
            status = nil
        default:
            break
        }
        items = LiveTurn.apply(event, to: items)
        deliveries[queueKey, default: Deliveries()].apply(event, items: &items)

        if event.type == "message.complete", let owner = chat {
            Task {
                guard self.chat === owner else { return }
                if self.chat === owner, wasRunning, self.isDraft, !self.running,
                   !self.submitting.contains(self.queueKey) {
                    await self.adoptDraft()
                }
            }
        }

        // A session this window does not hold, or a platform that started one: the list has news.
        if ["session.info", "session.created", "session.updated", "platforms.changed"].contains(event.type) {
            Task { await self.scheduleListRefresh() }
        }

        // A turn that ends while the window is behind another one is what a banner is for.
        if event.type == "message.complete", wasRunning {
            let answer: String
            if case .assistant(let turn)? = items.last {
                answer = turn.answer
            } else {
                answer = ""
            }
            notify(selection ?? draftStoredID ?? draftQueueID.uuidString, label: selected?.label ?? "Hermes",
                   answer: answer, source: .socket)
        }
    }

    private func scheduleSearch() {
        searchTask?.cancel()
        let text = query
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            hits = []
            searchState = .ready
            return
        }
        searchTask = Task { [weak self] in
            // A keystroke per letter would ask the dashboard once per letter.
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            await self?.runSearch(text)
        }
    }

    private func runSearch(_ text: String) async {
        searchState = .loading
        do {
            let found = try await session.search(text)
            guard !Task.isCancelled else { return }
            hits = found
            searchState = .ready
        } catch {
            searchState = .failed(ErrorMessage.of(error))
        }
    }

    /// Opens the chat a result was found in, and clears the search so the list comes back.
    func openSearchResult(_ id: String) async {
        query = ""
        await open(id)
    }

    /// The bytes of a file the agent delivered.
    func fileData(_ path: String) async throws -> Data {
        try await session.download(path)
    }

    /// Writes a delivered file where the system can open it.
    func openFile(_ path: String) {
        Task {
            guard let data = try? await fileData(path) else { return }
            let name = path.split(separator: "/").last.map(String.init) ?? "file"
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            guard name != ".", name != ".." else { return }
            let destination = directory.appendingPathComponent(name)
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
                try data.write(to: destination)
                previewURL = destination
            } catch {
                sendError = "The file could not be written: \(error.localizedDescription)"
            }
        }
    }

    /// Reads the models the dashboard offers: the list is small, and a menu that has to wait for it
    /// would open empty. A read that failed is tried again by the next caller instead of being kept
    /// as a nil for the rest of the run — the tokens may still be on their way at launch.
    func loadModels() async {
        guard models == nil, !readingModels else { return }
        readingModels = true
        defer { readingModels = false }
        models = try? await session.modelOptions()
    }

    /// Answers this chat on another model from its next turn.
    func chooseModel(provider: String, model: String, confirmed: Bool = false) async {
        guard let chat, hasOpenChat else { return }
        if isDraft, !(await chat.hasLiveSession) {
            pickedProvider = provider
            pickedDraftModel = model
            return
        }
        await loadModels()
        changingModel = true
        defer { changingModel = false }
        do {
            switch try await chat.setModel(provider: provider, model: model, confirmed: confirmed) {
            case .set:
                modelConfirmation = nil
                sendError = nil
                if let selection { chatModels[selection] = model }
                // A chat that has no name yet keeps the pick itself: there is no id to keep it under,
                // and the first turn's answer will name one.
                if isDraft { pickedDraftModel = model }
                models = models.map { old in
                    ModelOptions(model: model, provider: provider, providers: old.providers.map { entry in
                        ModelProvider(slug: entry.slug, name: entry.name, models: entry.models,
                                      isCurrent: entry.slug == provider, warning: entry.warning)
                    })
                }
            case .deferred(let warning):
                modelConfirmation = nil
                status = warning ?? "The turn under way keeps the model it started on."
            case .needsConfirmation(let message):
                modelConfirmation = message
                pendingModel = (provider, model)
            }
        } catch {
            sendError = ErrorMessage.of(error)
        }
    }

    /// The list of models, named for the menu.
    var modelList: ModelOptions? { models }

    /// The pick the dashboard was unsure about, remembered so a second yes can finish it.
    private var pendingModel: (provider: String, model: String)?

    func dismissModelConfirmation() {
        modelConfirmation = nil
        pendingModel = nil
    }

    /// The second yes: the same switch, this time told that the price is understood.
    func confirmModelSwitch() async {
        guard let pending = pendingModel else { return }
        modelConfirmation = nil
        pendingModel = nil
        await chooseModel(provider: pending.provider, model: pending.model, confirmed: true)
    }

    /// Shows the archive instead of the chats, or goes back to them.
    func toggleArchive() async {
        await switchList(archive: !showingArchive, cron: false)
    }

    func showCron(_ value: Bool) async {
        guard value != showingCron else { return }
        await switchList(archive: false, cron: value)
    }

    private func switchList(archive: Bool, cron: Bool) async {
        guard !submitting.contains(queueKey) else { return }
        flushDeltas()
        saveDraft()
        listRequest = UUID()
        listCount = 50
        hasMore = false
        backfill?.cancel()
        let previous = chat
        let previousID = needsWatcher ? selection ?? draftStoredID : nil
        chat = nil
        isDraft = false
        running = false
        draftStoredID = nil
        question = nil
        waitingQuestions = []
        sessions = []
        showingArchive = archive
        showingCron = cron
        selection = nil
        selected = nil
        items = []
        corrections = CorrectionHistory()
        await release(previous, storedID: previousID, opening: nil)
        await load()
    }

    /// The list is read once for a burst of events, not once an event.
    private var listRefresh: Task<Void, Never>?

    private func scheduleListRefresh() async {
        listRefresh?.cancel()
        listRefresh = Task {
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            await refreshSessions()
        }
    }

    /// Pins a chat on this Mac, where a plain dashboard refuses to keep it.
    func pin(_ summary: SessionSummary, pinned: Bool) {
        pins.set(summary.id, pinned: pinned, for: cache.rootDirectory.lastPathComponent)
        sessions = sessions.map { $0.id == summary.id ? $0.settingPinned(pinned) : $0 }
    }

    /// Gives a chat another name, over the open chat's session or a join made for the call.
    func rename(_ summary: SessionSummary, to title: String) async {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            if summary.id == selection, let chat {
                try await chat.rename(trimmed)
            } else if let held = watched[summary.id] {
                try await held.rename(trimmed)
            } else {
                try await administrator().rename(storedID: summary.id, title: trimmed)
            }
            await refreshSessions()
        } catch {
            sendError = ErrorMessage.of(error)
        }
    }

    private func deselect(_ id: String, deleting: Bool) async {
        guard selection == id else { return }
        opening = UUID()
        backfill?.cancel()
        flushDeltas()
        if !deleting { saveDraft() }
        let previous = chat
        let watchID = !deleting && needsWatcher ? id : nil
        chat = nil
        selection = nil
        selected = nil
        items = []
        corrections = CorrectionHistory()
        question = nil
        waitingQuestions = []
        running = false
        transcriptState = .ready
        await release(previous, storedID: watchID, opening: nil)
    }

    /// Files a chat away, or takes it back out of the archive.
    func archive(_ summary: SessionSummary, archived: Bool) async {
        guard !submitting.contains(.stored(summary.id)) else { return }
        do {
            try await administrator().archive(storedID: summary.id, archived: archived)
            if showingArchive != archived { await deselect(summary.id, deleting: false) }
            await load()
        } catch {
            sendError = ErrorMessage.of(error)
        }
    }

    /// Deletes a chat and everything in it.
    func delete(_ summary: SessionSummary) async {
        guard !submitting.contains(.stored(summary.id)) else { return }
        do {
            try await administrator().delete(storedID: summary.id)
            await deselect(summary.id, deleting: true)
            if let held = watched.removeValue(forKey: summary.id) {
                withdrawBanners(for: held)
                await held.leave()
            }
            try cache.forget(summary.id)
            pins.set(summary.id, pinned: false, for: cache.rootDirectory.lastPathComponent)
            deliveries[.stored(summary.id)] = nil
            savedDrafts[.stored(summary.id)] = nil
            await load()
        } catch {
            sendError = ErrorMessage.of(error)
        }
    }

    /// The address of the dashboard this window works with.
    var serverAddress: String { server }

    private var server: String { session.endpoint.base.absoluteString }

    private func administrator() -> ChatAdmin {
        if let admin { return admin }
        let made = ChatAdmin(gateway: gateway)
        admin = made
        return made
    }

    func reload() async {
        await load()
        // Re-opening the chat under the person would close its live session, and a turn in it with
        // it; a turn that runs is left alone, and the list is what a refresh is for.
        if let selection, !needsWatcher {
            await open(selection)
        }
    }
}
