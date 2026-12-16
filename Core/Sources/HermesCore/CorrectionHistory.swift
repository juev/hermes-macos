import Foundation

/// Display state for the open chat. The composer admits one submission at a time.
/// A pending correction is provisional until the Gateway chooses a delivery mode.
public struct CorrectionHistory: Sendable {
    public private(set) var accepted: [ChatCorrection]
    private var sending: (bubble: UserBubble, point: CorrectionPoint, sentAt: Date)?
    public var hasEarlier = false

    public init(_ accepted: [ChatCorrection] = []) {
        self.accepted = accepted
    }

    public mutating func begin(_ bubble: UserBubble, at point: CorrectionPoint, sentAt: Date = Date()) {
        sending = (bubble, point, bubble.timestamp ?? sentAt)
    }

    /// Only accepted corrections belong in the profile cache. Other receipts go
    /// back to the regular delivery list, including an uncertain send.
    @discardableResult
    public mutating func finish(_ id: String, delivery: Delivery) -> Bool {
        guard let sending, sending.bubble.key == id else { return false }
        self.sending = nil
        guard delivery == .redirected || delivery == .steered else { return false }
        accepted.append(ChatCorrection(bubble: sending.bubble, point: sending.point, delivery: delivery, sentAt: sending.sentAt))
        return true
    }

    /// session.undo drops only the last turn, even when the words to resubmit
    /// came from an earlier bubble. Use the same fresh ID as prompt.submit.
    public mutating func retry(_ bubble: UserBubble, id: String, items: inout [ChatItem], deliveries: inout Deliveries) -> Bool {
        let index = items.lastIndex { if case .user(let user) = $0 { !user.steer } else { false } } ?? items.endIndex
        let turns = items[index...]
        let prompt = UserBubble(key: id, text: bubble.text, attachments: bubble.attachments, quote: bubble.quote,
                                invocation: bubble.invocation, sent: bubble.sent, submissionID: id)
        items.replaceSubrange(index..., with: [.user(prompt)])
        guard !accepted.isEmpty else { return false }
        var keys = Set(turns.map(\.id))
        for case .user(let user) in turns {
            if let id = user.submissionID { keys.insert(id) }
        }
        let discarded = Set(accepted.filter { $0.belongsToTurn(in: keys) }.map(\.id))
        guard !discarded.isEmpty else { return false }
        accepted.removeAll { discarded.contains($0.id) }
        deliveries.discardCorrections(discarded)
        return true
    }

    public func display(_ items: [ChatItem]) -> [ChatItem] {
        var records = accepted
        if let sending {
            records.append(ChatCorrection(bubble: sending.bubble, point: sending.point, delivery: .sending))
        }
        return CorrectionDisplay.project(items, corrections: records, hasEarlier: hasEarlier)
    }

    public func pending(_ rows: [Deliveries.Row]) -> [Deliveries.Row] {
        guard !rows.isEmpty else { return [] }
        let inline = Set(accepted.map(\.id))
        return rows.filter { $0.id != sending?.bubble.key && !inline.contains($0.id) }
    }
}
