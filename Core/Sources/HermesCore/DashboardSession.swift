import Foundation

public enum SessionError: Error, Equatable {
    /// The refresh token is gone or was refused: only the browser sign-in helps now.
    case signInRequired
}

/// What a socket needs to come up: the one-time ticket, or nothing at all when the dashboard asks
/// for no sign-in.
public protocol SessionCredentials: Sendable {
    func socketTicket() async throws -> String?
}

/// The tokens of one dashboard, kept in memory and in the Keychain, refreshed a minute before they
/// run out, and dropped when the server says the session is over.
public actor DashboardSession: SessionCredentials {
    public nonisolated let endpoint: Endpoint
    private var client: DashboardClient
    public nonisolated let route: NetworkRoute
    private let storage: (any TokenStorage)?
    private let skew: TimeInterval
    private let now: @Sendable () -> Date
    private var tokens: Tokens?
    private var requiresSignIn = false
    private var renewal: Task<Tokens, Error>?

    public init(
        endpoint: Endpoint,
        route: NetworkRoute = .system,
        transport: (any HTTPTransport)? = nil,
        storage: (any TokenStorage)? = nil,
        skew: TimeInterval = 60,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.endpoint = endpoint
        self.route = route
        client = DashboardClient(endpoint: endpoint, transport: transport ?? URLSessionTransport(route: route))
        self.storage = storage
        self.skew = skew
        self.now = now
    }

    public var currentTokens: Tokens? { tokens }

    public func perform(_ action: ServerAction) async throws -> JSONValue {
        let token = try await accessToken()
        let request = try action.request(endpoint: endpoint, token: token)
        let response = try await client.transport.send(request)
        guard response.isSuccess else { throw DashboardError(status: response.status, response: response) }
        return response.json ?? .null
    }

    public var pushAPI: PushAPI { PushAPI(endpoint: endpoint, transport: client.transport) }

    public func download(_ path: String) async throws -> Data {
        try await FileDownload(endpoint: endpoint, transport: client.transport).data(path: path, token: accessToken())
    }

    public func setTransport(_ transport: any HTTPTransport) {
        client = DashboardClient(endpoint: endpoint, transport: transport)
    }

    /// Reads what the Keychain kept for this server, at launch.
    @discardableResult
    public func load() throws -> Tokens? {
        let stored = try storage?.tokens(for: endpoint.base.absoluteString)
        tokens = stored
        if stored != nil { requiresSignIn = true }
        return stored
    }

    /// Takes the tokens of a finished sign-in and keeps them.
    public func adopt(_ tokens: Tokens?) throws {
        try storage?.save(tokens, for: endpoint.base.absoluteString)
        self.tokens = tokens
        if tokens != nil { requiresSignIn = true }
        renewal?.cancel()
        renewal = nil
    }

    /// A token that can be sent now; nil when the dashboard asked for none.
    public func accessToken() async throws -> String? {
        guard let current = tokens else {
            if requiresSignIn { throw SessionError.signInRequired }
            return nil
        }
        if current.isValid(at: now(), skew: skew) { return current.accessToken }
        guard current.canRefresh else {
            try? adopt(nil)
            throw SessionError.signInRequired
        }
        if renewal == nil {
            renewal = Task { [client] in try await client.refresh(current) }
        }
        guard let request = renewal else { throw SessionError.signInRequired }
        do {
            let renewed = try await request.value
            guard renewed.provider == current.provider, current.userID.isEmpty || renewed.userID == current.userID else {
                if renewal == request { try adopt(nil) }
                throw SessionError.signInRequired
            }
            if tokens == current, renewal == request { try adopt(renewed) }
            guard tokens == renewed else { throw SessionError.signInRequired }
            return renewed.accessToken
        } catch {
            if renewal == request {
                renewal = nil
                if let failure = error as? DashboardError, failure.needsSignIn || failure.status == 400 {
                    try adopt(nil)
                }
            }
            if tokens == nil { throw SessionError.signInRequired }
            throw error
        }
        // Anything else, 503 above all, keeps the tokens: the identity provider may come back.
    }

    /// What a list of chats does with the archive.
    public enum Archive: String, Sendable {
        case exclude
        case only
        case all
    }

    public enum ListKind: Sendable { case chats, cron, archive }
    static let excludedSources = "cron,oneshot,tool,api_server,acp,hermes_flow,vulcan_delegate,webhook,kanban"

    /// Offsets count raw rows, including duplicates when activity changes between pages (§6).
    public func sidebar(_ kind: ListKind, count: Int = 50) async throws -> JSONValue {
        let excluded = Set(Self.excludedSources.components(separatedBy: ","))
        var seen = Set<String>()
        var rows: [JSONValue] = []
        var offset = 0
        var more = false
        repeat {
            try Task.checkCancellation()
            let limit = min(50, count - offset)
            let page = try await sessionsPayload(limit: limit, offset: offset,
                                                 archived: kind == .archive ? .only : .exclude, cron: kind == .cron)
            guard let raw = page["sessions"]?.arrayValue else { throw URLError(.cannotParseResponse) }
            for row in raw {
                guard let chat = SessionSummary(row), !chat.id.isEmpty else { continue }
                if let archived = row["archived"]?.flag, archived != (kind == .archive) { continue }
                if kind == .cron && chat.source != "cron" { continue }
                if kind == .chats && (excluded.contains(chat.source) ||
                    excluded.contains(row["created_source"]?.stringValue ?? "")) { continue }
                if seen.insert(chat.id).inserted { rows.append(row) }
            }
            offset += raw.count
            more = !raw.isEmpty && (page["total"]?.intValue.map { offset < $0 } ?? (raw.count == limit))
        } while more && offset < count
        return ["sessions": .array(rows), "has_more": .bool(more)]
    }

    /// The chats the sidebar shows, newest activity first.
    public func sessions(limit: Int = 50, offset: Int = 0, archived: Archive = .exclude) async throws -> SessionPage {
        SessionPage(try await sessionsPayload(limit: limit, offset: offset, archived: archived))
    }

    /// The same payload the page is read from, so the window can keep it for the next launch.
    public func sessionsPayload(limit: Int = 50, offset: Int = 0, archived: Archive = .exclude, cron: Bool = false) async throws -> JSONValue {
        let token = try await accessToken()
        var query = [
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "offset", value: String(offset)),
            URLQueryItem(name: "order", value: "recent"),
            URLQueryItem(name: "archived", value: archived.rawValue),
            URLQueryItem(name: "min_messages", value: "1")
        ]
        if archived == .exclude {
            query.append(cron ? URLQueryItem(name: "sources", value: "cron")
                              : URLQueryItem(name: "exclude_sources", value: Self.excludedSources))
        }
        return try await client.get("api/sessions", query: query, token: token)
    }

    /// Newest page first, in chronological order within each page (protocol §6).
    public func messages(sessionID: String, limit: Int = 500) async throws -> [StoredMessage] {
        StoredMessage.page(try await messagesPayload(sessionID: sessionID, limit: limit))
    }

    /// The same payload the history is read from, so a chat can be painted from disk next time.
    public func messagesPayload(sessionID: String, limit: Int = 50, offset: Int = 0) async throws -> JSONValue {
        let token = try await accessToken()
        return try await client.get("api/sessions/\(sessionID)/messages", query: [
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "order", value: "latest"),
            URLQueryItem(name: "offset", value: String(offset)),
            URLQueryItem(name: "include_compacted", value: "true"),
            URLQueryItem(name: "inline_images", value: "false")
        ], token: token)
    }

    public func latestAnswer(sessionID: String, after mark: Date) async throws -> StoredMessage? {
        let newest = try await messagesPayload(sessionID: sessionID)
        let history = try await backfill(sessionID: sessionID, newest: newest, untilAnswerAfter: mark)
        return ReplyInbox.latestAnswer(in: history, after: mark)
    }

    public func backfill(sessionID: String, newest: JSONValue, untilAnswerAfter mark: Date? = nil) async throws -> JSONValue {
        var rows = newest["messages"]?.arrayValue ?? []
        guard ChatCache.hasEarlier(in: newest) else { return newest }
        var visited = Set<String>()
        while let boundary = rows.first?["id"]?.scalarString, !boundary.isEmpty, visited.insert(boundary).inserted {
            try Task.checkCancellation()
            if let mark {
                if let time = rows.first?["timestamp"]?.numericValue, time <= mark.timeIntervalSince1970 { break }
                if ReplyInbox.latestAnswer(in: ["messages": .array(rows)], after: mark) != nil { break }
            }
            let page = try await messagesPayload(sessionID: sessionID, limit: 101, offset: rows.count - 1)
            guard let older = page["messages"]?.arrayValue, older.count > 1,
                  older.last?["id"]?.scalarString == boundary,
                  older.first?["id"]?.scalarString != boundary else {
                // A notification check must retry a gap before advancing its read mark.
                if mark != nil { throw URLError(.cannotParseResponse) }
                break
            }
            rows.insert(contentsOf: older.dropLast(), at: 0)
            if !ChatCache.hasEarlier(in: page, limit: 101) {
                return ChatCache.replacingMessages(in: newest, with: rows, hasEarlier: false)
            }
        }
        return ChatCache.replacingMessages(in: newest, with: rows, hasEarlier: true)
    }

    /// The models this dashboard can answer on, and the one it is set to.
    public func modelOptions() async throws -> ModelOptions {
        let token = try await accessToken()
        return ModelOptions(try await client.get("api/model/options", token: token))
    }

    /// The chats whose stored text matches [query], with the line around each match.
    public func search(_ query: String, limit: Int = 50) async throws -> [SearchHit] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let token = try await accessToken()
        let json = try await client.get("api/sessions/search", query: [
            URLQueryItem(name: "q", value: trimmed),
            URLQueryItem(name: "limit", value: String(limit))
        ], token: token)
        return SearchHit.page(json)
    }

    public func socketTicket() async throws -> String? {
        guard let token = try await accessToken() else { return nil }
        return try await client.socketTicket(token: token)
    }
}
