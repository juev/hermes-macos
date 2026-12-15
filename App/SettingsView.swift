import HermesCore
import SwiftUI

struct SettingsView: View {
    @Bindable var push: PushModel
    @Bindable var connection: ConnectionModel
    let address: String
    let onChangeServer: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var signingOut = false
    @AppStorage("appearance") private var appearance = "system"
    @AppStorage("enterSends") private var enterSends = true
    @AppStorage("showWork") private var showWork = false
    @AppStorage("notifyActivity") private var notifyActivity = true
    @AppStorage("language") private var language = "system"

    var body: some View {
        VStack {
            TabView {
                Form {
                    Section("Dashboard") {
                        Text(address).textSelection(.enabled)
                        Button("Change server…") { dismiss(); onChangeServer() }
                        Button("Sign out…", role: .destructive) { signingOut = true }
                            .confirmationDialog("Sign out and remove saved chats from this Mac?", isPresented: $signingOut) {
                                Button("Sign out", role: .destructive) { dismiss(); connection.signOut(remove: false) }
                            }
                    }
                    RouteForm(model: connection)
                    Button("Apply and reconnect") { dismiss(); connection.connect() }
                        .disabled(connection.route == nil || connection.route == connection.dashboardSession?.route)
                }.formStyle(.grouped).tabItem { Text("Server") }
                Form {
                    Picker("Appearance", selection: $appearance) {
                        Text("System").tag("system")
                        Text("Light").tag("light")
                        Text("Dark").tag("dark")
                    }
                    Picker("Language", selection: $language) {
                        Text("System").tag("system")
                        Text("English").tag("en")
                        Text("Русский").tag("ru")
                    }
                    Toggle("Return sends messages", isOn: $enterSends)
                    Toggle("Expand reasoning and tools", isOn: $showWork)
                    Toggle("Check for new replies in the background", isOn: $notifyActivity)
                    Button("Clear temporary cache") { URLCache.shared.removeAllCachedResponses() }
                }.formStyle(.grouped).tabItem { Text("General") }
                ScrollView { PushSettingsForm(model: push).padding() }.tabItem { Text("Notifications") }
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(width: 600, height: 525)
        .onDisappear {
            if let session = connection.dashboardSession { connection.select(session.route) }
        }
    }
}
