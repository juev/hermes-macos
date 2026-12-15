import Foundation

/// A push carries no message ID. Pair equivalent previews from different sources, once each.
public struct ReplyInbox: Sendable {
    public enum Source: Sendable, Hashable { case socket, push, history }
    private struct Entry {
        let chat: String
        let preview: String
        var sources: Set<Source>
    }
    private var recent: [Entry] = []
    public init() {}

    public mutating func receive(chat: String, answer: String, from source: Source, reading: Bool) -> Bool {
        let words = ServiceMessages.readable(answer).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return false }
        let preview = String(words.prefix(600))
        if let index = recent.firstIndex(where: { $0.chat == chat && $0.preview == preview && !$0.sources.contains(source) }) {
            recent[index].sources.insert(source)
            return false
        }
        recent.append(Entry(chat: chat, preview: preview, sources: [source]))
        if recent.count > 128 { recent.removeFirst() }
        return !reading
    }

    public static func latestAnswer(in page: JSONValue, after mark: Date) -> StoredMessage? {
        StoredMessage.page(page).last {
            $0.role == "assistant" && !$0.hidden && ($0.timestamp ?? .distantPast) > mark &&
                !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }
}

/// What a notification says about a finished turn: enough to know whether the answer is worth
/// switching back for, and not the answer itself.
public enum NotificationText {
    /// The most a banner body shows before it is cut.
    public static let previewLength = 180

    public static func title(chat: String) -> String {
        let trimmed = chat.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Hermes" : trimmed
    }

    /// The first words of the answer on one line, cut at a word where it can be cut.
    public static func preview(_ answer: String) -> String {
        let folded = answer.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        guard !folded.isEmpty else { return "The turn is finished." }
        guard folded.count > previewLength else { return folded }
        let cut = String(folded.prefix(previewLength))
        // A cut in the middle of a word reads as a mistake; back off to the last space.
        if let space = cut.lastIndex(of: " "), cut.distance(from: cut.startIndex, to: space) > previewLength / 2 {
            return cut[..<space] + "…"
        }
        return cut + "…"
    }

    /// True when a finished turn deserves a banner: the person is looking elsewhere, so the answer is
    /// not already in front of them.
    public static func shouldNotify(appIsActive: Bool) -> Bool {
        !appIsActive
    }
}
