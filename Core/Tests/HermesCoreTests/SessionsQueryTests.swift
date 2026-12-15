import Foundation
import Testing
@testable import HermesCore

@Suite("The query of the chat list")
struct SessionsQueryTests {
    @Test("One-shot runs and other programmatic sources are left out of the list")
    func excludedSources() async throws {
        let transport = StubTransport([HTTPResponse(status: 200, body: Data(#"{"sessions":[],"total":0}"#.utf8))])
        let endpoint = try #require(Endpoint(address: "https://hermes.example.test"))
        let session = DashboardSession(endpoint: endpoint, transport: transport)

        let page = try await session.sessions()
        #expect(page.sessions.isEmpty)

        let request = try #require(transport.requests.first)
        let components = try #require(URLComponents(url: request.url, resolvingAgainstBaseURL: false))
        #expect(components.path.hasSuffix("/api/sessions"))
        let items = components.queryItems ?? []
        #expect(items.filter { $0.name == "exclude_sources" }.map(\.value)
            == ["cron,oneshot,tool,api_server,acp,hermes_flow,vulcan_delegate,webhook,kanban"])
        #expect(!items.contains { $0.name == "sources" })
    }

    @Test func separateListsAndRawOffsets() async throws {
        let pages: [JSONValue] = [
            ["total": 4, "sessions": [["id":"a"], ["id":"internal","source":"local","created_source":"kanban"]]],
            ["total": 4, "sessions": [["id":"a"], ["id":"b","created_source":"future"]]],
            ["sessions": [["id":"c","source":"cron"], ["id":"a","source":"gui"]]],
            ["sessions": [["id":"d","source":"cron","archived":true]]]
        ]
        let transport = StubTransport(try pages.map { HTTPResponse(status: 200, body: try $0.encoded()) })
        let session = DashboardSession(endpoint: Endpoint(address: "example.test")!, transport: transport)
        let chats = try await session.sidebar(.chats, count: 4)
        let cron = try await session.sidebar(.cron)
        let archive = try await session.sidebar(.archive)
        #expect(SessionPage(chats).sessions.map(\.id) == ["a", "b"])
        #expect(SessionPage(cron).sessions.map(\.id) == ["c"])
        #expect(SessionPage(archive).sessions.map(\.id) == ["d"])
        let queries = transport.requests.compactMap(\.url.query)
        try #require(queries.count == 4)
        #expect(queries[1].contains("offset=2"))
        #expect(queries[2].contains("sources=cron") && !queries[2].contains("exclude_sources"))
        #expect(queries[3].contains("archived=only") && !queries[3].contains("sources"))
    }
}
