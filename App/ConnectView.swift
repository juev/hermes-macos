import HermesCore
import SwiftUI

struct ConnectView: View {
    @Bindable var model: ConnectionModel
    @State private var offline = false
    @State private var removing = false

    var body: some View {
        Form {
            Section("Dashboard") {
                TextField("Server address", text: $model.address, prompt: Text("https://hermes.example.org"))
                    .onSubmit { if !model.isBusy { model.connect() } }
                if !model.servers.isEmpty {
                    Menu("Saved servers") {
                        ForEach(model.servers, id: \.self) { server in
                            Button(server) { model.address = server }
                        }
                    }
                    if let endpoint = model.endpoint, model.servers.contains(endpoint.base.absoluteString) {
                        Button("Read saved chats") { model.cancel(); offline = true }
                        Button("Remove server…", role: .destructive) { removing = true }
                            .confirmationDialog("Remove this server, its sign-in and saved history?", isPresented: $removing) {
                                Button("Remove", role: .destructive) { model.signOut(remove: true) }
                            }
                    }
                }
            }.disabled(model.isBusy)
            RouteForm(model: model)
                .disabled(model.isBusy)
            Section {
                switch model.phase {
                case .failed(let reason): Text(reason).foregroundStyle(.red)
                case .waitingForBrowser: Text("Finish signing in in your browser.")
                case .checking: ProgressView("Checking the dashboard…")
                default: EmptyView()
                }
                if model.isBusy {
                    Button("Cancel") { model.cancel() }
                } else {
                    Button("Connect") { model.connect() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(model.endpoint == nil || model.route == nil)
                }
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $offline) {
            if let server = model.endpoint?.base.absoluteString {
                OfflineChats(server: server, cache: ChatCache.history(server: server, tokens: AppSecrets.vault.tokens(for: server)))
            }
        }
        .frame(maxWidth: 620)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct OfflineChats: View {
    let server: String
    let cache: ChatCache
    @State private var selected: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let rows = SessionPage(cache.read(ChatCache.sessionsName(server: server)) ?? .null).sessions
        NavigationSplitView {
            List(rows, selection: $selected) { Text($0.label).tag($0.id) }
        } detail: {
            if let selected, let payload = cache.read(ChatCache.transcriptName(chat: selected)) {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        ForEach(Transcript.items(from: StoredMessage.page(payload))) { item in
                            switch item {
                            case .assistant(let reply): Text(verbatim: reply.text)
                            case .user(let user): Text(verbatim: user.text).bold()
                            case .cronReport(let report): Text(verbatim: report.text)
                            }
                        }
                    }.textSelection(.enabled).padding()
                }
            } else { Text("Select a saved chat") }
        }
        .toolbar { Button("Done") { dismiss() } }
        .frame(width: 780, height: 510)
    }
}

struct RouteForm: View {
    @Bindable var model: ConnectionModel
    @State private var testing = false
    @State private var result: String?

    var body: some View {
        Section("Network") {
            Picker("Connection", selection: $model.mode) {
                if model.mode == nil { Text("Choose a route").tag(NetworkRoute.Mode?.none) }
                ForEach(NetworkRoute.Mode.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag(Optional($0)) }
            }
            if model.mode == nil {
                Text("The previous route is unavailable. Choose how to reach this dashboard before connecting.")
            } else if model.mode != .system {
                TextField("Proxy host", text: $model.host)
                TextField("Port", text: $model.port)
                Text("Browser sign-in uses your browser’s network settings.").font(.caption)
            }
            Button("Test Connection") {
                guard let route = model.route, let endpoint = model.endpoint else { return }
                testing = true
                result = nil
                Task {
                    defer { testing = false }
                    let tokens = AppSecrets.vault.tokens(for: endpoint.base.absoluteString)
                    let report: String
                    do { report = try await route.test(endpoint, tokens: tokens) }
                    catch { report = ErrorMessage.of(error) }
                    if endpoint == model.endpoint && route == model.route { result = report }
                }
            }
            .disabled(testing || model.route == nil || model.endpoint == nil)
            .onChange(of: model.route) { result = nil }
            .onChange(of: model.address) { result = nil }
            if testing { ProgressView().controlSize(.small) }
            if let result { Text(result).textSelection(.enabled) }
        }
    }
}
