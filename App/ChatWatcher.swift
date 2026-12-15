import HermesCore

/// A chat that is not on screen but still runs: it keeps just enough of the turn to say how it ended.
@MainActor
final class ChatWatcher {
    var items: [ChatItem] = []

    func apply(_ event: GatewayEvent) {
        if items.isEmpty, event.type == "message.complete" {
            items = [.assistant(AssistantTurn(key: "watched", parts: [], streaming: true))]
        }
        items = LiveTurn.apply(event, to: items)
    }

    var text: String {
        if case .assistant(let turn)? = items.last { return turn.answer }
        return ""
    }
}
