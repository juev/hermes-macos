import Foundation

/// Dashboard administration. Routes follow Android data/remote/AdminApi.kt.
public enum ServerSection: String, CaseIterable, Sendable {
    case status = "Status", model = "Models", config = "Configuration", secrets = "Secrets"
    case cron = "Cron", tools = "Tools", integrations = "Integrations", channels = "Channels"
    case logs = "Logs", usage = "Usage"

    var path: String {
        switch self {
        case .status: "status"
        case .model: "model/options"
        case .config: "config/raw"
        case .secrets: "env"
        case .cron: "cron/jobs"
        case .tools: "skills"
        case .integrations: "mcp/servers"
        case .channels: "messaging/platforms"
        case .logs: "logs"
        case .usage: "analytics/usage"
        }
    }
}

public enum ServerAction: Sendable {
    case read(ServerSection), stats, schema, toolsets, catalog, modelInfo, memory, targets
    case start, stop, restart, checkUpdate, update, action(String)
    case logs(String, String, String, String), usage(Int), cancelOAuth(String)
    case setModel(String, String, Bool), saveYAML(String), configure(String, JSONValue)
    case secret(String, String?), reveal(String)
    case newJob(String, String, String, String), updateJob(String, JSONValue), job(String, Job)
    case skill(String, Bool), skillText(String), toolset(String, Bool), mcp(String, Bool), testMCP(String)
    case installMCP(String, [String: String]), signIn(String), oauth(String), testChannel(String)
    public enum Job: String, CaseIterable, Sendable { case runs, trigger, pause, resume, delete }

    func request(endpoint: Endpoint, token: String?) throws -> HTTPRequest {
        func segment(_ name: String) throws -> String {
            guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\\") else {
                throw URLError(.badURL)
            }
            return name
        }
        func make(_ path: String, _ method: String = "GET", _ body: JSONValue? = nil,
                  query: [URLQueryItem] = []) -> HTTPRequest {
            let headers = token.map { ["Authorization": "Bearer \($0)"] } ?? [:]
            let request = HTTPRequest(method: method, url: endpoint.url("api/" + path, query: query), headers: headers)
            return body.map(request.json) ?? request
        }
        switch self {
        case .read(let page):
            return make(page.path, query: page == .usage ? [.init(name: "days", value: "30")] : [])
        case .stats: return make("system/stats")
        case .schema: return make("config/schema")
        case .modelInfo: return make("model/info")
        case .memory: return make("memory")
        case .toolsets: return make("tools/toolsets")
        case .catalog: return make("mcp/catalog")
        case .targets: return make("cron/delivery-targets")
        case .start: return make("gateway/start", "POST")
        case .stop: return make("gateway/stop", "POST", query: [.init(name: "interrupt", value: "true")])
        case .restart: return make("gateway/restart", "POST")
        case .checkUpdate: return make("hermes/update/check")
        case .update: return make("hermes/update", "POST")
        case .action(let name): return make("actions/\(try segment(name))/status", query: [.init(name: "lines", value: "200")])
        case .usage(let days): return make("analytics/usage", query: [.init(name: "days", value: String(days))])
        case .logs(let file, let level, let component, let search):
            let query = ["file": file, "lines": "200", "level": level, "component": component, "search": search]
            return make("logs", query: query.filter { !$0.value.isEmpty }.map { .init(name: $0.key, value: $0.value) })
        case .setModel(let provider, let model, let confirm):
            var body: [String: JSONValue] = ["provider": .string(provider), "model": .string(model), "scope": "main"]
            if confirm { body["confirm_expensive_model"] = true }
            return make("model/set", "POST", .object(body))
        case .saveYAML(let text): return make("config/raw", "PUT", ["yaml_text": .string(text)])
        case .configure(let key, let value):
            let nested = key.split(separator: ".").reversed().reduce(value) { .object([String($1): $0]) }
            return make("config", "PUT", ["config": nested])
        case .secret(let key, let value):
            guard let value else { return make("env", "DELETE", ["key": .string(key)]) }
            return make("env", "PUT", ["key": .string(key), "value": .string(value)])
        case .reveal(let key): return make("env/reveal", "POST", ["key": .string(key)])
        case .newJob(let name, let schedule, let prompt, let deliver):
            return make("cron/jobs", "POST", ["name": .string(name), "schedule": .string(schedule),
                                             "prompt": .string(prompt), "deliver": .string(deliver)])
        case .updateJob(let id, let changes):
            return make("cron/jobs/\(try segment(id))", "PUT", ["updates": changes])
        case .job(let id, let op):
            let path = "cron/jobs/" + (try segment(id))
            if op == .delete { return make(path, "DELETE") }
            return make(path + "/" + op.rawValue, op == .runs ? "GET" : "POST")
        case .skill(let name, let on): return make("skills/toggle", "PUT", ["name": .string(name), "enabled": .bool(on)])
        case .skillText(let name): return make("skills/content", query: [.init(name: "name", value: name)])
        case .toolset(let name, let on): return make("tools/toolsets/\(try segment(name))", "PUT", ["enabled": .bool(on)])
        case .mcp(let name, let on): return make("mcp/servers/\(try segment(name))/enabled", "PUT", ["enabled": .bool(on)])
        case .testMCP(let name): return make("mcp/servers/\(try segment(name))/test", "POST")
        case .installMCP(let name, let env):
            return make("mcp/catalog/install", "POST", ["name": .string(name), "env": .object(env.mapValues(JSONValue.string)), "enable": true])
        case .signIn(let name): return make("mcp/servers/\(try segment(name))/auth", "POST")
        case .oauth(let id): return make("mcp/oauth/flows/\(try segment(id))")
        case .cancelOAuth(let id): return make("mcp/oauth/flows/\(try segment(id))", "DELETE")
        case .testChannel(let id): return make("messaging/platforms/\(try segment(id))/test", "POST")
        }
    }
}

public enum ConnectorAction: Sendable {
    case list, catalog, accounts, connect(String, String?), wake(String), remove(String), tools(String)

    public func run(on gateway: GatewaySession) async throws -> JSONValue {
        let owner: JSONValue = ["type": "account"]
        switch self {
        case .list: return try await gateway.call("connectors.list", params: ["owner": owner])
        case .catalog: return try await gateway.call("connectors.catalog")
        case .accounts: return try await gateway.call("connectors.accounts")
        case .connect(let slug, let id):
            var params: [String: JSONValue] = ["owner": owner, "connectors": [.string(slug)], "reconnect": .bool(id != nil)]
            if let id { params["connection_id"] = .string(id) }
            return try await gateway.call("connectors.connect", params: params, timeout: .seconds(45))
        case .wake(let id): return try await gateway.call("connectors.operation.wake", params: ["owner": owner, "op_id": .string(id)])
        case .remove(let id): return try await gateway.call("connectors.accounts.remove", params: ["connection_id": .string(id)])
        case .tools(let slug): return try await gateway.call("connectors.tools", params: ["slug": .string(slug), "refresh": false])
        }
    }
}
