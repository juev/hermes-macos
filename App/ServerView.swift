import HermesCore
import SwiftUI

struct ServerView: View {
    let session: DashboardSession
    let gateway: GatewaySession
    @Environment(\.dismiss) private var dismiss
    @State private var section = ServerSection.status

    var body: some View {
        NavigationSplitView {
            List(ServerSection.allCases, id: \.self, selection: $section) { page in
                Text(LocalizedStringKey(page.rawValue)).tag(page)
            }
        } detail: {
            ServerPanel(session: session, gateway: gateway, page: section).id(section)
        }
        .toolbar { Button("Done") { dismiss() } }
        .frame(width: 860, height: 610)
    }
}

private struct ServerPanel: View {
    let session: DashboardSession
    let gateway: GatewaySession
    let page: ServerSection
    @State private var key = ""
    @State private var value = ""
    @State private var extra = ""
    @State private var destination = "local"
    @State private var file = "agent"
    @State private var level = "ALL"
    @State private var yaml = ""
    @State private var original: String?
    @State private var models: [ModelProvider] = []
    @State private var output = ""
    @State private var link: URL?
    @State private var busy = false
    @State private var confirmation = ""
    @State private var confirmed: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                Text(LocalizedStringKey(page.rawValue)).font(.title2)
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button("Refresh") { perform(.read(page)) }.disabled(busy)
            }
            Form { controls }.formStyle(.grouped).disabled(busy)
            if let link { Link("Continue sign-in in your browser", destination: link) }
            ScrollView([.horizontal, .vertical]) {
                Text(verbatim: output).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
            }.frame(maxWidth: .infinity, minHeight: 160, maxHeight: 245, alignment: .topLeading)
        }
        .padding()
        .task { perform(.read(page)) }
        .confirmationDialog(Text(verbatim: confirmation), isPresented: Binding(
            get: { confirmed != nil }, set: { if !$0 { confirmed = nil } }
        ), titleVisibility: .visible) {
            Button("Confirm", role: .destructive) { confirmed?() }
        }
    }

    @ViewBuilder private var controls: some View {
        switch page {
        case .status:
            HStack {
                Button("System stats") { perform(.stats) }
                Button("Memory") { perform(.memory) }
                Button("Check for updates") { perform(.checkUpdate) }
                change("Update", .update)
            }
            HStack {
                change("Start", .start)
                change("Stop and interrupt runs", .stop)
                change("Restart and interrupt runs", .restart)
            }
            TextField("Action name", text: $key)
            Button("Check action") { perform(.action(key)) }.disabled(key.isEmpty)
        case .model:
            Button("Current model") { perform(.modelInfo) }
            ForEach(models) { provider in
                Menu(provider.name) {
                    if let warning = provider.warning { Text(warning) }
                    ForEach(provider.models, id: \.self) { name in
                        change("Set default: \(name)", .setModel(provider.slug, name, false))
                    }
                }
            }
        case .config:
            Button("Schema") { perform(.schema) }
            TextField("Setting (a.b.c)", text: $key)
            TextField("JSON value", text: $value)
            if !key.isEmpty, let parsed = try? JSONValue.decode(value) {
                change("Save setting", .configure(key, parsed))
            }
            if let original {
                TextEditor(text: $yaml).font(.body.monospaced()).frame(minHeight: 125)
                change("Replace YAML", .saveYAML(yaml)).disabled(yaml == original || yaml.isEmpty)
            }
        case .secrets:
            TextField("Key", text: $key)
            SecureField("Value", text: $value)
            HStack {
                change("Save", .secret(key, value)).disabled(value.isEmpty)
                change("Reveal", .reveal(key))
                change("Delete", .secret(key, nil))
            }.disabled(key.isEmpty)
        case .cron:
            TextField("Job ID or new name", text: $key)
            HStack {
                ForEach(ServerAction.Job.allCases, id: \.self) { op in
                    if op == .runs { Button("Runs") { perform(.job(key, .runs)) } }
                    else { change(op.rawValue.capitalized, .job(key, op)) }
                }
            }.disabled(key.isEmpty)
            TextField("Schedule", text: $extra)
            TextField("Prompt", text: $value, axis: .vertical)
            TextField("Deliver to", text: $destination)
            HStack {
                Button("Delivery targets") { perform(.targets) }
                change("Create job", .newJob(key, extra, value, destination)).disabled(extra.isEmpty || value.isEmpty)
                change("Update job", .updateJob(key, ["schedule": .string(extra), "prompt": .string(value),
                                                       "deliver": .string(destination)]))
                    .disabled(key.isEmpty || extra.isEmpty || value.isEmpty)
            }
        case .tools:
            TextField("Name", text: $key)
            Button("Toolsets") { perform(.toolsets) }
            Group {
                Button("Read skill") { perform(.skillText(key)) }
                HStack { change("Enable skill", .skill(key, true)); change("Disable skill", .skill(key, false)) }
                HStack { change("Enable toolset", .toolset(key, true)); change("Disable toolset", .toolset(key, false)) }
            }.disabled(key.isEmpty)
        case .integrations:
            integrations
        case .channels:
            TextField("Platform ID", text: $key)
            change("Test channel", .testChannel(key)).disabled(key.isEmpty)
        case .logs:
            TextField("Log file", text: $file)
            TextField("Level", text: $level)
            TextField("Component", text: $key)
            TextField("Search", text: $value)
            Button("Filter") { perform(.logs(file, level, key, value)) }
        case .usage:
            HStack {
                ForEach([1, 7, 30, 90], id: \.self) { days in
                    Button("\(days) days") { perform(.usage(days)) }
                }
            }
        }
    }

    @ViewBuilder private var integrations: some View {
        TextField("Server name or connector slug", text: $key)
        TextField("Flow, operation or connection ID", text: $extra)
        Section("MCP") {
            Button("Catalog") { perform(.catalog) }
            HStack {
                change("Enable", .mcp(key, true))
                change("Disable", .mcp(key, false))
                Button("Test") { perform(.testMCP(key)) }
                change("Sign in", .signIn(key))
            }.disabled(key.isEmpty)
            HStack {
                Button("Check sign-in") { perform(.oauth(extra)) }
                change("Cancel sign-in", .cancelOAuth(extra))
            }.disabled(extra.isEmpty)
            SecureField("Environment (JSON object)", text: $value)
            if let env = try? JSONDecoder().decode([String: String].self, from: Data((value.isEmpty ? "{}" : value).utf8)) {
                change("Install from catalog", .installMCP(key, env)).disabled(key.isEmpty)
            }
        }
        Section("Connectors") {
            HStack {
                Button("List") { connector(.list) }
                Button("Catalog") { connector(.catalog) }
                Button("Accounts") { connector(.accounts) }
                Button("Tools") { connector(.tools(key)) }.disabled(key.isEmpty)
            }
            HStack {
                Button("Connect") { connector(.connect(key, nil)) }.disabled(key.isEmpty)
                Button("Reconnect") { connector(.connect(key, extra)) }.disabled(key.isEmpty || extra.isEmpty)
                Button("Check connection") { connector(.wake(extra)) }.disabled(extra.isEmpty)
                Button("Remove…") {
                    confirmation = "Remove connection \(extra)?"
                    confirmed = { connector(.remove(extra)) }
                }.disabled(extra.isEmpty)
            }
        }
    }

    private func change(_ title: String, _ action: ServerAction) -> some View {
        Button(LocalizedStringKey(title)) {
            confirmation = "\(title) — \(key.isEmpty ? page.rawValue : key)?"
            confirmed = { perform(action) }
        }
    }

    private func connector(_ action: ConnectorAction) {
        run { try await action.run(on: gateway) }
    }

    private func perform(_ action: ServerAction) {
        run {
            let result = try await session.perform(action)
            switch action {
            case .read(.config):
                original = result["yaml"]?.stringValue
                yaml = original ?? ""
                return .null
            case .read(.model): models = ModelOptions(result).providers
            case .setModel(let provider, let model, false) where result["confirm_required"] == true:
                confirmation = result["confirm_message"]?.stringValue ?? "Use this more expensive model?"
                confirmed = { perform(.setModel(provider, model, true)) }
            case .saveYAML(let text): original = text
            case .configure: original = nil
            case .secret, .installMCP: value = ""
            case .start, .stop, .restart, .update: key = result["name"]?.stringValue ?? ""
            default: break
            }
            return result
        }
    }

    private func run(_ operation: @escaping @MainActor () async throws -> JSONValue) {
        guard !busy else { return }
        busy = true
        output = ""
        link = nil
        Task {
            defer { busy = false }
            do {
                let result = try await operation()
                let targets = result["targets"]?.arrayValue ?? []
                let address = result["authorization_url"]?.stringValue ??
                    targets.compactMap { $0["connect_url"]?.stringValue }.first
                if let address, let url = URL(string: address), url.scheme == "https", url.host != nil { link = url }
                if let id = result["flow_id"]?.stringValue ?? result["op_id"]?.stringValue { extra = id }
                if let lines = result["lines"]?.stringArray { output = lines.joined(separator: "\n") }
                else if result == .null { output = "OK" }
                else {
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                    output = String(decoding: try encoder.encode(result), as: UTF8.self)
                }
            } catch {
                output = (error as? RPCFailure)?.message ?? ErrorMessage.of(error)
            }
        }
    }
}
