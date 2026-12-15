import AppKit
import HermesCore
import Network
import Observation

@MainActor @Observable
final class ConnectionModel {
    enum Phase: Equatable {
        case idle, checking, waitingForBrowser, connected(ServerStatus), failed(String)
    }

    var address = "" {
        didSet {
            guard oldValue != address else { return }
            cancel()
            select(endpoint.flatMap { NetworkRoute.saved(for: $0.base.absoluteString) })
        }
    }
    var mode: NetworkRoute.Mode? = .system
    var host = "127.0.0.1"
    var port = "1080"
    var route: NetworkRoute? { mode.flatMap { NetworkRoute(mode: $0, host: host, port: port) } }
    var endpoint: Endpoint? { Endpoint(address: address) }
    var isBusy: Bool { phase == .checking || phase == .waitingForBrowser }
    private(set) var phase: Phase = .idle
    private(set) var gateway: GatewaySession.State = .idle
    private(set) var gatewaySession: GatewaySession?
    private(set) var dashboardSession: DashboardSession?
    private(set) var history: ChatCache?
    private(set) var chatHub: ChatHub?
    private(set) var servers = ServerBookmarks().servers
    private(set) var isRestoring = false
    private var task: Task<Void, Never>?
    private var retry: Task<Void, Never>?
    private var attempt = UUID()
    private var storage: VaultTokenStorage?
    private let network = NWPathMonitor()

    init() {
        network.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in self?.networkChanged(available: path.status == .satisfied) }
        }
        network.start(queue: DispatchQueue(label: "Hermes.network"))
    }

    deinit { network.cancel() }

    func select(_ route: NetworkRoute?) {
        mode = route?.mode
        if let route, route.mode != .system {
            host = route.host
            port = String(route.port)
        } else {
            host = "127.0.0.1"
            port = "1080"
        }
    }

    func restore() async {
        guard address.isEmpty, let last = servers.first else { return }
        address = last
        guard route != nil else { return }
        isRestoring = true
        connect(interactive: false)
        await task?.value
        isRestoring = false
    }

    func cancel() {
        attempt = UUID()
        storage?.retire()
        storage = nil
        retry?.cancel()
        retry = nil
        task?.cancel()
        task = nil
        let old = gatewaySession
        gatewaySession = nil
        dashboardSession = nil
        history = nil
        chatHub = nil
        if let old { Task { await old.stop() } }
        gateway = .idle
        phase = .idle
    }

    func disconnect() {
        cancel()
        if let endpoint { select(NetworkRoute.saved(for: endpoint.base.absoluteString)) }
    }

    func signOut(remove: Bool) {
        guard let endpoint else { return }
        let server = endpoint.base.absoluteString
        let saved = history ?? ChatCache.history(server: server, tokens: AppSecrets.vault.tokens(for: server))
        cancel()
        do {
            let profile = saved.rootDirectory.lastPathComponent
            try AppSecrets.vault.forgetTokens(for: server, pushProfile: profile)
            PushStore(profile: profile).forgetSettings()
            try saved.erase()
            if remove {
                ServerBookmarks().forget(server)
                servers = ServerBookmarks().servers
                UserDefaults.standard.removeObject(forKey: "route." + server)
                address = ""
            }
        } catch { phase = .failed(ErrorMessage.of(error)) }
    }

    func networkChanged(available: Bool) {
        if let gatewaySession {
            Task { await gatewaySession.networkChanged(available: available) }
        } else if available, retry != nil {
            connect(interactive: false)
        }
    }

    func connect(interactive: Bool = true) {
        guard let endpoint, let route else { return }
        let server = endpoint.base.absoluteString
        // A path change can wake a failed attempt while the route form is being edited.
        guard interactive || route.canReconnect(to: server) else { return }
        cancel()
        let id = attempt
        if interactive { route.save(for: server) }
        phase = .checking
        let storage = VaultTokenStorage(vault: AppSecrets.vault)
        self.storage = storage
        task = Task { [self] in
            let http = URLSessionTransport(route: route)
            let client = DashboardClient(endpoint: endpoint, transport: http)
            let dashboard = DashboardSession(endpoint: endpoint, route: route, transport: http,
                                             storage: storage)
            do {
                let status = try await client.status()
                try Task.checkCancellation()
                if status.authRequired {
                    if try await needsSignIn(dashboard) {
                        try Task.checkCancellation()
                        guard interactive else { throw SessionError.signInRequired }
                        phase = .waitingForBrowser
                        let providers = status.authProviders
                        let signed = try await SignInFlow(client: client).signIn(
                            provider: providers.count == 1 ? providers.first : nil,
                            receiver: LoopbackReceiver()
                        ) { url in
                            DispatchQueue.main.async { NSWorkspace.shared.open(url) }
                        }
                        try Task.checkCancellation()
                        try await dashboard.adopt(signed)
                    }
                }
                guard attempt == id else { return }
                let socket = GatewaySession(endpoint: endpoint, credentials: dashboard,
                                            transport: URLSessionSocketTransport(route: route),
                                            onState: { [weak self] state in
                    Task { @MainActor in
                        guard let self, self.attempt == id else { return }
                        self.gateway = state
                    }
                })
                let identity = await dashboard.currentTokens
                guard attempt == id else { return }
                history = ChatCache.history(server: server, tokens: identity)
                dashboardSession = dashboard
                gatewaySession = socket
                chatHub = ChatHub(gateway: socket)
                ServerBookmarks().remember(server)
                servers = ServerBookmarks().servers
                phase = .connected(status)
                await socket.start()
                if attempt != id { await socket.stop() }
            } catch {
                guard attempt == id else { return }
                phase = .failed(ErrorMessage.of(error))
                guard error is URLError || (error as? DashboardError)?.status ?? 0 >= 500 else { return }
                retry = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(15))
                    guard let self, self.attempt == id, self.route == route, !Task.isCancelled else { return }
                    self.connect(interactive: false)
                }
            }
        }
    }

    private func needsSignIn(_ session: DashboardSession) async throws -> Bool {
        guard let stored = try await session.load(), !stored.accessToken.isEmpty else { return true }
        do {
            _ = try await session.sessions(limit: 1)
            return false
        } catch let error as DashboardError where error.needsSignIn { return true }
        catch SessionError.signInRequired { return true }
    }
}
