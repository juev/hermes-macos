import HermesCore
import SwiftUI

/// What the window shows: the dashboard address until one is connected, then its chats.
struct RootView: View {
    @State private var connection = ConnectionModel()
    @AppStorage("appearance") private var appearance = "system"
    @AppStorage("language") private var language = "system"

    var body: some View {
        content
            .environment(\.locale, language == "system" ? .autoupdatingCurrent : Locale(identifier: language))
            .preferredColorScheme(appearance == "system" ? nil : appearance == "dark" ? .dark : .light)
            .task { prepareNotifications() }
            .task { await connection.restore() }
            .onOpenURL { url in
                guard let endpoint = Endpoint(serverLink: url) else { return }
                connection.disconnect()
                connection.address = endpoint.base.absoluteString
            }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
                connection.networkChanged(available: true)
            }
            .onDisappear { connection.cancel() }
    }

    @ViewBuilder
    private var content: some View {
        if case .connected = connection.phase,
           let session = connection.dashboardSession,
           let gateway = connection.gatewaySession,
           let hub = connection.chatHub, let history = connection.history {
            ChatScreen(
                session: session,
                history: history,
                gateway: gateway,
                hub: hub,
                connection: connection,
                gatewayState: connection.gateway,
                onDisconnect: { connection.disconnect() }
            )
            .id(ObjectIdentifier(session))
        } else if connection.isRestoring {
            // The address is known and the tokens are being read: asking for the address again would
            // be asking a question the app can answer itself.
            RestoringView(address: connection.address)
        } else {
            ConnectView(model: connection)
        }
    }

    private func prepareNotifications() {
        TurnNotifier.shared.prepare()
    }
}
