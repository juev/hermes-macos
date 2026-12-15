import Foundation
import Network
import Darwin

public struct NetworkRoute: Equatable, Sendable {
    public enum Mode: String, CaseIterable, Sendable { case system = "System", http = "HTTP", socks = "SOCKS5" }
    public let mode: Mode
    public let host: String
    public let port: UInt16
    public static let system = NetworkRoute(mode: .system, host: "", port: "")!

    public init?(mode: Mode, host: String, port: String) {
        self.mode = mode
        if mode == .system {
            self.host = ""
            self.port = 0
            return
        }
        let host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let port = UInt16(port), port > 0, !host.isEmpty,
              IPv6Address(host) != nil || host.allSatisfy({ $0.isLetter || $0.isNumber || ".-".contains($0) })
        else { return nil }
        self.host = host
        self.port = port
    }

    public init?(url: String) {
        if url == "system" { self = .system; return }
        guard let parts = URLComponents(string: url), let host = parts.host, let port = parts.port,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty, let scheme = parts.scheme, ["http", "socks5", "socks5h"].contains(scheme)
        else { return nil }
        self.init(mode: scheme == "http" ? .http : .socks,
                  host: host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")), port: String(port))
    }

    public var address: String {
        if mode == .system { return "system" }
        let name = host.contains(":") ? "[\(host)]" : host
        return "\(mode == .http ? "http" : "socks5")://\(name):\(port)"
    }

    func configuration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        guard mode != .system else { return config }
        let proxy = NWEndpoint.hostPort(host: .init(host), port: .init(rawValue: port)!)
        var tunnel = mode == .http ? ProxyConfiguration(httpCONNECTProxy: proxy) : ProxyConfiguration(socksv5Proxy: proxy)
        tunnel.allowFailover = false
        config.proxyConfigurations = [tunnel]
        return config
    }

    // URLSession bypasses even a mandatory ProxyConfiguration for loopback destinations.
    // Check the destination, never the proxy host. inet_aton also accepts shortened and hex IPv4.
    func validate(_ url: URL) throws {
        guard mode != .system else { return }
        guard let raw = url.host(percentEncoded: false) else { throw URLError(.badURL) }
        let host = raw.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]."))
        var address = in_addr()
        if inet_aton(host, &address) != 0 {
            let ip = UInt32(bigEndian: address.s_addr)
            guard ip >> 24 != 127, ip >> 16 != 0xa9fe, ip != 0 else { throw RouteError.localDestination }
        } else if let ip = IPv6Address(host) {
            guard !ip.isLoopback, !ip.isLinkLocal, ip != .any else { throw RouteError.localDestination }
            if let mapped = ip.asIPv4, mapped.isLoopback || mapped.isLinkLocal || mapped == .any {
                throw RouteError.localDestination
            }
        } else if host == "localhost" || host.hasSuffix(".localhost") || host.isEmpty || host.contains(":") {
            throw RouteError.localDestination
        }
    }

    enum RouteError: LocalizedError {
        case localDestination
        var errorDescription: String? {
            "macOS can bypass the proxy for local destinations. Use the dashboard’s network address or select System."
        }
    }

    // Missing and malformed routes differ: a broken proxy setting must never mean "connect directly".
    public static func saved(for server: String, defaults: UserDefaults = .standard) -> NetworkRoute? {
        if let value = defaults.object(forKey: "route." + server) {
            return (value as? String).flatMap(NetworkRoute.init(url:))
        }
        return defaults.bool(forKey: "org.evsyukov.hermes.macos.tailnet.enabled") ? nil : .system
    }

    public func canReconnect(to server: String, defaults: UserDefaults = .standard) -> Bool {
        self == Self.saved(for: server, defaults: defaults)
    }

    public func save(for server: String, defaults: UserDefaults = .standard) {
        defaults.set(address, forKey: "route." + server)
    }

    public func test(_ endpoint: Endpoint, tokens: Tokens?) async throws -> String {
        let client = DashboardClient(endpoint: endpoint, transport: URLSessionTransport(route: self))
        let status = try await client.status()
        var ticket: String?
        if status.authRequired {
            guard let tokens, tokens.isValid(), !tokens.accessToken.isEmpty else {
                return "HTTP OK. Sign in to test WebSocket."
            }
            ticket = try await client.socketTicket(token: tokens.accessToken)
        }
        let socket = GatewayConnection(url: endpoint.socketURL(ticket: ticket), transport: URLSessionSocketTransport(route: self))
        do {
            _ = try await socket.start(timeout: .seconds(10))
            await socket.close()
            return "HTTP OK · WebSocket OK"
        } catch {
            await socket.close()
            throw error
        }
    }
}

/// Check every redirect before URLSession can send a second request.
final class RouteRedirects: NSObject, URLSessionTaskDelegate {
    let route: NetworkRoute
    init(_ route: NetworkRoute) { self.route = route }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        guard let url = request.url, (try? route.validate(url)) != nil else { return nil }
        return request
    }
}
