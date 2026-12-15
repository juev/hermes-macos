import Foundation

/// The socket of one dashboard, kept open: a ticket, a connection, and another try when it drops.
///
/// A dashboard closes a socket whenever it restarts or the network changes, and neither is the
/// client's business. The session takes a fresh ticket — each one opens one socket — reconnects with
/// a pause that starts short and grows, and only stops when the sign-in is over or the caller says so.
public actor GatewaySession {
    public enum State: Sendable, Equatable {
        case idle
        case connecting
        case ready
        /// Between two attempts, waiting out the pause.
        case waiting
        case failed(String)
        case stopped
    }

    private let endpoint: Endpoint
    private let credentials: any SessionCredentials
    private var transport: any SocketTransport
    private let firstPause: Duration
    private let maxPause: Duration
    private var onEvent: GatewayConnection.EventHandler?
    private var onRequest: GatewayConnection.RequestHandler?
    private let onState: (@Sendable (State) -> Void)?
    private var onConnection: (@Sendable (Int) -> Void)?

    private var loop: Task<Void, Never>?
    private var connection: GatewayConnection?
    private var state: State = .idle
    private var wanted = false
    /// How many connections became ready: a number that only grows, so a chat that starts listening
    /// late still learns a connection came and can join its session again on it.
    private var generation = 0
    private var attempt = UUID()
    private var deadline: Task<Void, Never>?
    private var probe: Task<Void, Never>?
    private var capabilities: GatewayReady?
    private let setupTimeout: Duration
    private var staging: [String: PhotoStaging] = [:]
    func photos(_ live: String) -> PhotoStaging {
        if let stage = staging[live] { return stage }
        let stage = PhotoStaging()
        staging[live] = stage
        return stage
    }

    public init(
        endpoint: Endpoint,
        credentials: any SessionCredentials,
        transport: any SocketTransport = URLSessionSocketTransport(),
        firstPause: Duration = .seconds(1),
        maxPause: Duration = .seconds(30),
        setupTimeout: Duration = .seconds(10),
        onEvent: GatewayConnection.EventHandler? = nil,
        onRequest: GatewayConnection.RequestHandler? = nil,
        onState: (@Sendable (State) -> Void)? = nil
    ) {
        self.endpoint = endpoint
        self.credentials = credentials
        self.transport = transport
        self.firstPause = firstPause
        self.maxPause = maxPause
        self.setupTimeout = setupTimeout
        self.onEvent = onEvent
        self.onRequest = onRequest
        self.onState = onState
    }

    public func currentState() -> State { state }

    /// Who hears that a connection became ready, with the number of that connection. A chat joins its
    /// session again on every one after the first, because the live id it held may be gone.
    @discardableResult
    public func setConnectionHandler(_ handler: (@Sendable (Int) -> Void)?) -> Int {
        onConnection = handler
        return generation
    }

    /// How many connections became ready so far.
    public func currentGeneration() -> Int { generation }

    /// Who hears about the events and the questions of the gateway. The chat takes them once it has
    /// joined a session; until then nothing is listening.
    public func setHandlers(
        onEvent: GatewayConnection.EventHandler?,
        onRequest: GatewayConnection.RequestHandler? = nil
    ) {
        self.onEvent = onEvent
        self.onRequest = onRequest
    }

    /// Keeps a socket open until `stop`. Safe to call twice.
    public func start() {
        guard !wanted else { return }
        wanted = true
        reconnect()
    }

    public func stop() {
        wanted = false
        retire()
        setState(.stopped)
    }

    private func retire() {
        attempt = UUID()
        deadline?.cancel()
        probe?.cancel()
        probe = nil
        capabilities = nil
        loop?.cancel()
        loop = nil
        let open = connection
        connection = nil
        if open != nil {
            Task { await open?.close() }
        }
    }

    /// Points the session at another route: the next attempt is made with [transport]. A `URLSession`
    /// keeps the proxy it was built with and cannot be re-aimed, so the transport is replaced rather
    /// than shared when the route under the socket changes.
    public func setTransport(_ transport: any SocketTransport) {
        self.transport = transport
    }

    /// Drops the socket under way, so the session opens another one with the transport it has now,
    /// without waiting out the pause the last failure earned.
    public func reconnect() {
        guard wanted else { return }
        retire()
        schedule(after: .zero, pause: firstPause, refusals: 0)
    }

    public func networkChanged(available: Bool) {
        guard wanted else { return }
        if state == .waiting && available { reconnect(); return }
        guard state == .ready, let current = connection, probe == nil else { return }
        guard capabilities?.heartbeat == true else {
            if available { reconnect() }
            return
        }
        probe = Task { [attempt] in
            do { _ = try await current.call("gateway.ping", timeout: .seconds(5)) }
            catch {
                if self.attempt == attempt { reconnect() }
                return
            }
            if self.attempt == attempt { probe = nil }
        }
    }

    struct Binding: Sendable, Equatable {
        let generation: Int
        let canonical: Bool
    }

    func binding() async throws -> Binding {
        let current = try await ready(timeout: .seconds(20))
        guard connection === current, let capabilities else { throw GatewayError.notConnected }
        return Binding(generation: generation, canonical: capabilities.sessionAuthority)
    }

    func call(on binding: Binding, _ method: String, params: [String: JSONValue] = [:],
              timeout: Duration = .seconds(30)) async throws -> JSONValue {
        guard generation == binding.generation, state == .ready, let current = connection else {
            throw GatewayError.notConnected
        }
        let result = try await current.call(method, params: params, timeout: timeout)
        guard connection === current else { throw GatewayError.closed }
        return result
    }

    /// Calls a method on the connection under way. A chat opened while the socket is still coming up
    /// waits for it instead of failing at once: the window starts the socket and opens a chat in the
    /// same breath, and the order of those two is not something a person should be able to feel.
    public func call(_ method: String, params: [String: JSONValue] = [:], timeout: Duration = .seconds(30)) async throws -> JSONValue {
        let connection = try await ready(timeout: .seconds(20))
        return try await connection.call(method, params: params, timeout: timeout)
    }

    /// The connection that is up, waiting for it if the session is still connecting.
    private func ready(timeout: Duration) async throws -> GatewayConnection {
        let deadline = ContinuousClock.now + timeout
        while true {
            if case .ready = state, let connection { return connection }
            switch state {
            case .stopped, .failed:
                throw GatewayError.notConnected
            case .idle where !wanted:
                throw GatewayError.notConnected
            default:
                break
            }
            guard ContinuousClock.now < deadline else {
                throw GatewayError.timedOut(method: "gateway.ready")
            }
            try await Task.sleep(for: .milliseconds(40))
        }
    }

    func respond(on binding: Binding, to request: ServerRequest, result: JSONValue) async -> Bool {
        guard generation == binding.generation, state == .ready, let connection else { return false }
        return await connection.respond(to: request, result: result)
    }

    func refuse(_ request: ServerRequest, reason: String, on binding: Binding? = nil) async {
        if let binding, binding.generation != generation || state != .ready { return }
        await connection?.refuse(request, reason: reason)
    }

    // MARK: - The loop

    private func schedule(after delay: Duration, pause: Duration, refusals: Int) {
        let id = attempt
        setState(delay > .zero ? .waiting : .connecting)
        loop = Task { [self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard wanted, id == attempt else { return }
            setState(.connecting)
            deadline = Task {
                try? await Task.sleep(for: setupTimeout)
                guard !Task.isCancelled, id == attempt, state == .connecting else { return }
                retry(pause, refusals: 0)
            }
            do {
                let ticket = try await credentials.socketTicket()
                guard id == attempt else { return }
                let connection = GatewayConnection(
                    url: endpoint.socketURL(ticket: ticket),
                    transport: transport,
                    onEvent: { [weak self] event in
                        guard let self else { return }
                        await self.handle(event, from: id)
                    },
                    onRequest: { [weak self] request in
                        guard let self else { return }
                        await self.handle(request, from: id)
                    }
                )
                self.connection = connection
                let info = try await connection.start(timeout: setupTimeout)
                guard id == attempt else { await connection.close(); return }
                deadline?.cancel()
                capabilities = info
                setState(.ready)
                generation += 1
                onConnection?(generation)
                await connection.waitForEnd()
                if id == attempt { retry(firstPause, refusals: 0) }
            } catch {
                guard id == attempt else { return }
                var count = 0
                if let gatewayError = error as? GatewayError, case .refused(let status) = gatewayError {
                    // A fresh ticket may fix one refusal; three in a row mean the sign-in is over.
                    count = refusals + 1
                    if count >= 3 {
                        wanted = false
                        retire()
                        setState(.failed("The dashboard refused the socket (\(status)). The sign-in may be over."))
                        return
                    }
                }
                if error as? SessionError == .signInRequired || (error as? DashboardError)?.needsSignIn == true {
                    // No attempt can succeed without a sign-in, and saying so beats a silent loop.
                    wanted = false
                    retire()
                    setState(.failed("The sign-in is over. Sign in again to keep the connection."))
                    return
                }
                retry(pause, refusals: count)
            }
        }
    }

    private func retry(_ pause: Duration, refusals: Int) {
        retire()
        schedule(after: pause, pause: min(pause * 2, maxPause), refusals: refusals)
    }

    private func handle(_ event: GatewayEvent, from id: UUID) async {
        guard id == attempt else { return }
        if let live = event.sessionID, capabilities?.sessionAuthority == false {
            await staging[live]?.boundary(event)
        }
        guard id == attempt else { return }
        await onEvent?(event)
    }

    private func handle(_ request: ServerRequest, from id: UUID) async {
        guard id == attempt else { return }
        await onRequest?(request)
    }

    private func setState(_ next: State) {
        state = next
        onState?(next)
    }
}
