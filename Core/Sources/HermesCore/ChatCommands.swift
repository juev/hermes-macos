import Foundation

public enum ChatCommand: Equatable, Sendable {
    case stop, new, model, restart, server(String)

    public init?(_ text: String, hasAttachments: Bool) {
        guard !hasAttachments,
              let match = text.wholeMatch(of: #/\/([A-Za-z][A-Za-z0-9_-]*)(?:[ \t]+[\s\S]*)?/#) else { return nil }
        switch match.1.lowercased() {
        case "new", "reset": self = .new
        case "stop": self = .stop
        case "model": self = .model
        case "restart": self = .restart
        default: self = .server(text)
        }
    }
}

public struct Subagent: Identifiable, Sendable, Equatable {
    public let id: String
    public let goal: String
    public let status: String
    public let tool: String?

    public static func update(_ event: GatewayEvent, cards: inout [Subagent]) {
        guard ["subagent.spawn_requested", "subagent.start", "subagent.progress", "subagent.tool",
               "subagent.thinking", "subagent.complete"].contains(event.type) else { return }
        let payload = event.payload
        guard let goal = payload["goal"]?.stringValue, !goal.isEmpty else { return }
        let index = payload["task_index"]?.scalarString ?? "0"
        let id = payload["subagent_id"]?.stringValue ?? (payload["delegation_id"]?.stringValue ?? goal) + ":" + index
        let old = cards.firstIndex { $0.id == id }
        let state = payload["status"]?.stringValue ?? (event.type == "subagent.complete" ? "completed" :
            event.type == "subagent.spawn_requested" ? "queued" : "running")
        let terminal = ["completed", "failed", "error", "timeout", "interrupted"]
        if let old, terminal.contains(cards[old].status), !terminal.contains(state) { return }
        let preview = payload["tool_preview"]?.stringValue ?? payload["text"]?.stringValue ?? payload["tool_name"]?.stringValue
        let tool = event.type == "subagent.tool" ? preview : old.flatMap { cards[$0].tool }
        let card = Subagent(id: id, goal: goal, status: state, tool: tool)
        if let old { cards[old] = card } else { cards.append(card) }
    }
}
