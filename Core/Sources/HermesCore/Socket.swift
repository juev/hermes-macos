import Foundation

/// One open socket of the gateway.
public protocol SocketConnection: Sendable {
    func send(_ text: String) async throws
    /// The next text frame; nil once the other side closed the socket.
    func next() async throws -> String?
    func close()
}

public protocol SocketTransport: Sendable {
    func connect(to url: URL) async throws -> any SocketConnection
}

/// `URLSession` opening the socket. No cache, no cookies: the dashboard's sign-in travels as the
/// one-time ticket in the address, not as a session cookie.
public final class URLSessionSocketTransport: SocketTransport, @unchecked Sendable {
    private let session: URLSession
    private let redirects: RouteRedirects

    public init(timeout: TimeInterval = 30, route: NetworkRoute = .system) {
        redirects = RouteRedirects(route)
        let configuration = route.configuration()
        // A socket is quiet for long stretches by nature: half a minute without a frame is a tool
        // call, not a broken connection. `timeoutIntervalForRequest` is URLSession's "wait for
        // additional data" timer, and on a web socket task it ends the task, so it stays far above
        // any turn and `timeoutIntervalForResource` above that; the heartbeat decides liveness.
        configuration.timeoutIntervalForRequest = max(timeout, 300)
        configuration.timeoutIntervalForResource = .greatestFiniteMagnitude
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        session = URLSession(configuration: configuration)
    }

    public func connect(to url: URL) async throws -> any SocketConnection {
        try redirects.route.validate(url)
        let task = session.webSocketTask(with: url)
        task.delegate = redirects
        task.resume()
        return URLSessionSocketConnection(task: task)
    }
}

final class URLSessionSocketConnection: SocketConnection, @unchecked Sendable {
    private let task: URLSessionWebSocketTask

    init(task: URLSessionWebSocketTask) {
        self.task = task
    }

    func send(_ text: String) async throws {
        try await task.send(.string(text))
    }

    func next() async throws -> String? {
        do {
            switch try await task.receive() {
            case .string(let text): return text
            case .data(let data): return String(decoding: data, as: UTF8.self)
            @unknown default: return nil
            }
        } catch let error as URLError where error.code == .cancelled {
            return nil
        } catch {
            // A refused handshake is an HTTP answer, not a broken socket: the dashboard denies the
            // upgrade with 403 and an empty body, which deserves a sentence of its own.
            if let response = task.response as? HTTPURLResponse, !(200..<300).contains(response.statusCode) {
                throw GatewayError.refused(status: response.statusCode)
            }
            throw error
        }
    }

    func close() {
        task.cancel(with: .normalClosure, reason: nil)
    }
}
