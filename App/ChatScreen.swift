import HermesCore
import HermesUI
import SwiftUI
import QuickLook

/// The chats on the left, the one that is open on the right.
struct ChatScreen: View {
    @State private var model: ChatModel
    @State private var selection: SessionSummary.ID?
    @State private var showingSettings = false
    @Environment(\.locale) private var locale
    @State private var admin = false
    @Environment(\.scenePhase) private var phase
    @State private var renaming: SessionSummary?
    @State private var newTitle = ""
    @State private var deleting: SessionSummary?

    let gatewayState: GatewaySession.State
    let connection: ConnectionModel
    let onDisconnect: () -> Void

    init(
        session: DashboardSession,
        history: ChatCache,
        gateway: GatewaySession,
        hub: ChatHub,
        connection: ConnectionModel,
        gatewayState: GatewaySession.State = .ready,
        onDisconnect: @escaping () -> Void = {}
    ) {
        _model = State(initialValue: ChatModel(session: session, gateway: gateway, hub: hub, history: history))
        self.connection = connection
        self.gatewayState = gatewayState
        self.onDisconnect = onDisconnect
    }

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                // The field keeps its place: whatever is below it changes, it does not.
                Picker("Conversations", selection: Binding(get: { model.showingCron }, set: { value in
                    Task { await model.showCron(value) }
                })) {
                    Text("Chats").tag(false)
                    Text("Cron").tag(true)
                }.pickerStyle(.segmented).labelsHidden().padding(.horizontal)
                SearchField(text: Binding(get: { model.query }, set: { model.query = $0 }))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                Divider()
                Group {
                    if model.isSearching {
                        searchResults
                    } else if model.showingCron {
                        cronRuns
                    } else {
                        sessions
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                if model.hasMore && !model.isSearching {
                    Button("Load more") { Task { await model.loadMore() } }.padding(.bottom, 6)
                }
            }
            .navigationSplitViewColumnWidth(min: 240, ideal: 300, max: 380)
        } detail: {
            VStack(spacing: 0) {
                if gatewayState != .ready {
                    ConnectionBanner(state: gatewayState)
                }
                detail
            }
        }
        .task { await model.start() }
        .quickLookPreview($model.previewURL)
        .onChange(of: phase == .active && !showingSettings && !admin, initial: true) { _, visible in
            model.visible = visible
        }
        .onDisappear {
            model.saveDraft()
            model.withdrawBanners()
            model.push.stopListening()
        }
        .sheet(isPresented: $admin) { ServerView(session: model.session, gateway: model.gateway) }
        .confirmationDialog("Restart the gateway and interrupt active runs?", isPresented: $model.confirmRestart) {
            Button("Restart", role: .destructive) { Task { await model.restart() } }
        }
        .sheet(isPresented: $model.showModels) {
            List {
                ForEach(model.modelList?.providers ?? []) { provider in
                    Section(provider.name) {
                        ForEach(provider.models, id: \.self) { name in
                            Button(name) {
                                model.showModels = false
                                Task { await model.chooseModel(provider: provider.slug, model: name) }
                            }
                        }
                    }
                }
            }.frame(width: 420, height: 360)
            Button("Done") { model.showModels = false }.padding()
        }
        // The list is read again while the window is open: a chat made on a phone is not an event this
        // app receives. Quietly, so the open chat is not disturbed.
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(45))
                if Task.isCancelled { return }
                await model.refreshSessions(checkActivity: true)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.refreshSessions() }
        }
        .onChange(of: selection) { _, id in
            guard let id, id != model.selection else { return }
            Task {
                await model.open(id)
                if selection == id { selection = model.selection }
            }
        }
        .onChange(of: model.selection) { _, id in
            if selection != id { selection = id }
        }
        .sheet(isPresented: $showingSettings) {
            SettingsView(
                push: model.push,
                connection: connection,
                address: model.serverAddress,
                onChangeServer: onDisconnect
            )
        }
        .sheet(item: $renaming) { session in
            RenameChatSheet(title: newTitle) { title in
                renaming = nil
                Task { await model.rename(session, to: title) }
            } onCancel: {
                renaming = nil
            }
        }
        .confirmationDialog(
            "Delete this chat?",
            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
            presenting: deleting
        ) { session in
            Button("Delete \(session.label.prefix(40))", role: .destructive) {
                deleting = nil
                Task { await model.delete(session) }
            }
            Button("Keep it", role: .cancel) { deleting = nil }
        } message: { _ in
            Text("The chat and its messages are removed from the dashboard. This cannot be undone.")
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { admin = true } label: { Label("Manage server", systemImage: "server.rack") }
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task { await model.reload() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .keyboardShortcut("r", modifiers: .command)
                .help("Read the chats and the open one again (⌘R)")
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task { await model.newChat() }
                } label: {
                    Label("New chat", systemImage: "square.and.pencil")
                }
                .keyboardShortcut("n", modifiers: .command)
                .help("Start a chat (⌘N)")
            }
            ToolbarItem(placement: .primaryAction) {
                modelMenu
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showingSettings = true
                } label: {
                    Label("Settings", systemImage: "gearshape")
                }
                .keyboardShortcut(",", modifiers: .command)
                .help("Server and notifications (⌘,)")
            }
        }
    }

    private var cronRuns: some View {
        List(selection: $selection) {
            ForEach(model.sections) { section in
                Section(LocalizedStringKey(Sidebar.title(for: section.group, locale: locale))) {
                    let groups = Dictionary(grouping: section.chats) { Sidebar.cronKey($0) ?? $0.id }
                    ForEach(section.chats) { chat in
                        let name = Sidebar.cronKey(chat) ?? chat.id
                        if let runs = groups[name], runs.first?.id == chat.id {
                            if runs.count > 1 {
                                DisclosureGroup("\(name) (\(runs.count))") {
                                    ForEach(runs) { run in Text(run.label).tag(run.id) }
                                }
                            } else { Text(chat.label).tag(chat.id) }
                        }
                    }
                }
            }
        }
    }

    private var sessions: some View {
        SessionListView(
            sections: model.sections,
            selection: $selection,
            onRename: { session in
                newTitle = session.title.isEmpty ? session.label : session.title
                renaming = session
            },
            onArchive: { session, archived in
                Task { await model.archive(session, archived: archived) }
            },
            onDelete: { session in
                deleting = session
            },
            onPin: { session, pinned in
                model.pin(session, pinned: pinned)
            },
            showingArchive: model.showingArchive,
            onToggleArchive: { Task { await model.toggleArchive() } }
        )
            .overlay {
                if case .loading = model.sessionsState, model.sessions.isEmpty {
                    ProgressView().controlSize(.small)
                }
            }
            .overlay(alignment: .bottom) {
                if case .failed(let message) = model.sessionsState {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(10)
                }
            }
    }

    @ViewBuilder
    private var searchResults: some View {
        switch model.searchState {
        case .failed(let message):
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .padding(10)
        case .loading where model.hits.isEmpty:
            ProgressView().controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .padding(.top, 20)
        case .ready, .loading:
            if model.hits.isEmpty {
                ContentUnavailableView("Nothing found", systemImage: "magnifyingglass", description: Text("No chat holds that."))
            } else {
                SearchResultsView(matches: SearchGrouping.byChat(model.hits), query: model.query, selection: Binding(
                    get: { selection },
                    set: { id in
                        guard let id else { return }
                        Task { await model.openSearchResult(id) }
                    }
                ))
            }
        }
    }

    @ViewBuilder
    /// The name of the chat and what it cost, above the transcript rather than in the toolbar: a
    /// window title is clipped to one rounded pill, and this has more to say than fits in one.
    private var header: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(Theme.Fonts.chatTitle)
                .lineLimit(1)
                .truncationMode(.middle)
            if !subtitle.isEmpty {
                Text(subtitle)
                    .font(Theme.Fonts.sessionMeta)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Theme.Metrics.contentPadding)
        .padding(.vertical, 9)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
    }

    /// The model the chat answers on, and the others it could. Opening the menu reads the list the
    /// first time; a pick on an expensive model comes back asking again.
    private var modelMenu: some View {
        Menu {
            if let models = model.modelList {
                ForEach(models.providers) { provider in
                    Section(provider.name) {
                        ForEach(provider.models, id: \.self) { name in
                            Button {
                                Task { await model.chooseModel(provider: provider.slug, model: name) }
                            } label: {
                                if name == model.currentModel {
                                    Label(name, systemImage: "checkmark")
                                } else {
                                    Text(name)
                                }
                            }
                        }
                    }
                }
            } else {
                Text("Reading the models…")
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "cpu")
                Text(shortModel)
                    .font(.system(size: 11))
            }
        }
        .disabled(!model.hasOpenChat || model.changingModel)
        .help("Choose the model this chat answers on")
        .task { await model.loadModels() }
    }

    /// The model on the button: short enough for a toolbar, exact enough to read.
    private var shortModel: String {
        guard let model = model.currentModel else { return "Model" }
        guard let last = model.split(separator: "/").last else { return model }
        return String(last)
    }

    private var title: String {
        model.selected?.label ?? (model.isDraft ? "New chat" : "No chat open")
    }

    private var subtitle: String {
        if let selected = model.selected { return subtitle(for: selected) }
        guard model.isDraft else { return "" }
        // A chat that has no history answers on the dashboard's default, or on the model picked for
        // it here — and it is the dashboard that names it, from the first message.
        var parts: [String] = []
        if let draftModel = model.draftModel { parts.append(draftModel) }
        parts.append("The dashboard names it from the first message.")
        return parts.joined(separator: " · ")
    }

    private var detail: some View {
        VStack(spacing: 0) {
            header
            if let error = model.sendError { Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled) }
            if let status = model.status { Text(status).font(.caption) }
            if let output = model.commandOutput {
                HStack {
                    ScrollView { Text(verbatim: output).textSelection(.enabled) }.frame(maxHeight: 140)
                    Button("Dismiss") { model.commandOutput = nil }
                }.padding(8)
            }
            if !model.cards.isEmpty {
                ScrollView {
                    ForEach(model.cards) { card in
                        LabeledContent(card.goal, value: [card.status, card.tool].compactMap { $0 }.joined(separator: " · "))
                    }
                }.frame(maxHeight: 120).padding(.horizontal)
            }
            detailBody
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    @ViewBuilder
    private var detailBody: some View {
        switch model.transcriptState {
        case .loading:
            ProgressView("Loading the chat…")
                .controlSize(.small)
        case .failed(let message):
            ContentUnavailableView("The chat could not be read", systemImage: "exclamationmark.triangle", description: Text(message))
        case .ready:
            if model.items.isEmpty && !model.isDraft && !model.hasOpenChat {
                ContentUnavailableView("Nothing here yet", systemImage: "bubble.left", description: Text("This chat has no stored messages."))
            } else {
                VStack(spacing: 0) {
                    if model.isDraft && model.items.isEmpty {
                        ContentUnavailableView("A new chat", systemImage: "square.and.pencil", description: Text("Write the first message; the dashboard names the chat from it."))
                            .frame(maxHeight: .infinity)
                    }
                    if let question = model.question {
                        QuestionCard(
                            question: question,
                            onChoice: { choice in Task { await model.answer(choice, to: question) } },
                            onClarify: { answers in Task { await model.answerClarify(answers, to: question) } },
                            onCancel: { Task { await model.dismissQuestion(question) } },
                            onSecret: { value in Task { await model.answerSecret(value, to: question) } }
                        )
                        .id((model.selection ?? "") + ":" + question.id)
                    }
                    TranscriptView(
                        items: model.displayedItems,
                        chatID: model.selection,
                        history: model.cache,
                        loadFile: { path in try await model.fileData(path) },
                        openFile: { path in model.openFile(path) },
                        onAskAgain: { bubble in Task { await model.askAgain(bubble) } }
                    )
                    ComposerView(
                        text: Binding(get: { model.draft }, set: { model.draft = $0 }),
                        isRunning: model.running,
                        drafts: model.drafts,
                        onAttach: pickFile,
                        onRemove: { model.removeDraft($0) },
                        onSend: { Task { await model.send() } },
                        onStop: { Task { await model.stop() } }
                    )
                    .contextMenu {
                        Button("New chat") { Task { await model.newChat() } }
                        Button("Models") { model.showModels = true }
                        Button("Manage server") { admin = true }
                        Button("Attach a file or a picture") { pickFile() }
                    }
                    if !model.pendingRows.isEmpty {
                        ScrollView {
                            ForEach(model.pendingRows) { row in
                                (Text(LocalizedStringKey(row.delivery.rawValue.capitalized)) + Text(verbatim: ": " + row.bubble.text))
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal)
                            }
                        }
                        .defaultScrollAnchor(.bottom)
                        .frame(height: CGFloat(min(4, model.pendingRows.count)) * 30)
                    }
                }
            }
        }
    }

    /// The system picker: the person chooses the file, the app reads it.
    private func pickFile() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = "Attach a file or a picture to the message"
        if panel.runModal() == .OK, let url = panel.url {
            model.addFile(url)
        }
    }

    private func subtitle(for session: SessionSummary) -> String {
        var parts: [String] = []
        // This chat's own model: switching another chat does not change what this one runs on.
        if let model = model.model(for: session) ?? (session.id == model.selection ? model.currentModel : nil) {
            parts.append(model)
        }
        if !session.source.isEmpty { parts.append(session.source) }
        if session.messageCount > 0 { parts.append("\(session.messageCount) messages") }
        if let usage = session.usage {
            parts.append("in \(Self.tokens(usage.inputTokens)) · out \(Self.tokens(usage.outputTokens))")
            if let cost = usage.costUSD {
                parts.append(String(format: "$%.2f", cost))
            } else if usage.included {
                parts.append("included")
            }
        }
        return parts.joined(separator: " · ")
    }

    /// Tokens as a person reads them at a glance: 6 353 536 is 6.4M.
    static func tokens(_ count: Int) -> String {
        switch count {
        case 1_000_000...: return String(format: "%.1fM", Double(count) / 1_000_000)
        case 1_000...: return String(format: "%.0fk", Double(count) / 1_000)
        default: return "\(count)"
        }
    }
}
