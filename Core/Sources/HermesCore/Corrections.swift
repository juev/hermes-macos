import Foundation

/// Evidence available at Send. Keep visible words across final rewrites, but never copy
/// reasoning, tool arguments or tool output into a receipt.
public struct CorrectionPoint: Codable, Equatable, Sendable {
    fileprivate let answer: String
    fileprivate let prompt: String?
    fileprivate let prefix: [String]
    fileprivate let tools: Set<String>
    fileprivate let reasoning: [Int]
    fileprivate let trailingReasoning: Int

    public static func capture(_ items: [ChatItem]) -> Self? {
        guard case .assistant(let turn)? = items.last, turn.streaming else { return nil }
        let prompt = items.reversed().lazy.compactMap { item -> String? in
            guard case .user(let user) = item else { return nil }
            return user.submissionID ?? user.key
        }.first
        var prefix: [String] = []
        var reasoning: [Int] = []
        var trailing = 0
        var interim = turn.interim[...]
        for part in turn.parts {
            switch part {
            case .reasoning(let text):
                reasoning.append(text.count)
                trailing += 1
            case .text(let text):
                trailing = 0
                // LiveTurn can append deltas directly to an interim that history omits.
                var rest = text[...]
                while let update = interim.first, rest.hasPrefix(update) {
                    prefix.append(interim.removeFirst())
                    rest = rest.dropFirst(update.count)
                }
                if !rest.isEmpty { prefix.append(String(rest)) }
            case .tool: break
            }
        }
        return Self(answer: turn.key, prompt: prompt, prefix: prefix, tools: Set(turn.tools.map(\.id)),
                    reasoning: reasoning, trailingReasoning: trailing)
    }
}

public struct ChatCorrection: Codable, Equatable, Sendable {
    public let id: String
    public let delivery: Delivery
    fileprivate let text: String
    fileprivate let timestamp: Date?
    fileprivate let point: CorrectionPoint

    public init(bubble: UserBubble, point: CorrectionPoint, delivery: Delivery, sentAt: Date? = nil) {
        id = bubble.key
        text = bubble.text
        timestamp = sentAt ?? bubble.timestamp
        self.point = point
        self.delivery = delivery
    }

    func belongsToTurn(in keys: Set<String>) -> Bool {
        keys.contains(point.answer) || point.prompt.map(keys.contains) == true
    }

    fileprivate func row(matching echo: UserBubble? = nil) -> ChatItem {
        .user(UserBubble(key: echo?.key ?? id, text: text, attachments: echo?.attachments ?? [],
                         rowID: echo?.rowID, timestamp: echo?.timestamp ?? timestamp,
                         submissionID: echo?.submissionID ?? id, steer: echo?.steer ?? false,
                         correctionDelivery: delivery))
    }
}

/// Only split the display. LiveTurn and Deliveries continue reducing the original transcript.
public enum CorrectionDisplay {
    public static func project(_ items: [ChatItem], corrections: [ChatCorrection], hasEarlier: Bool = false) -> [ChatItem] {
        var rows = items
        var cuts: [String: [Cut]] = [:]
        var checkpoints: [String: ChatCorrection] = [:]
        var detached: [(ChatCorrection, Date)] = []
        var seen = Set<String>()
        for correction in corrections where [.sending, .steered, .redirected].contains(correction.delivery) {
            guard seen.insert(correction.id).inserted else { continue }
            if let index = rows.firstIndex(where: { $0.userID == correction.id }), case .user(let echo) = rows[index] {
                rows[index] = correction.row(matching: echo)
                checkpoints[echo.key] = correction
                continue
            }

            let point = correction.point
            let live = rows.firstIndex { $0.id == point.answer }
            var cut = Cut(correction, stored: live == nil)
            var target = live
            if let prompt = point.prompt, let index = rows.firstIndex(where: {
                guard case .user(let user) = $0 else { return false }
                return user.key == prompt || user.submissionID == prompt
            }) {
                var end = index + 1
                var answers: [Int] = []
                var previous: CorrectionPoint?
                // A previous echo can be part of this same turn or itself be the resumed prompt.
                while end < rows.count {
                    if case .assistant = rows[end] {
                        answers.append(end)
                    } else {
                        // Resume can replace the stream UUID with a stored answer key.
                        // The original prompt still identifies these checkpoints.
                        guard case .user(let user) = rows[end], let matched = checkpoints[user.key],
                              matched.point.prompt == prompt else { break }
                        previous = matched.point
                        answers.removeAll()
                    }
                    end += 1
                }
                if previous != nil || live == nil || answers.count > 1 {
                    cut = Cut(correction, stored: true, after: previous)
                }
                if end < rows.count, case .user(let echo) = rows[end], echo.steer, echo.submissionID == nil,
                   echo.text.trimmed == correction.text.trimmed,
                   cut.matches(answers.flatMap { rows[$0].parts }) {
                    rows[end] = correction.row(matching: echo)
                    checkpoints[echo.key] = correction
                    continue
                }
                // A resumed stream can reuse the first saved answer's key. After a
                // refresh the prefix may span that row, a previous echo and more rows.
                if cut.stored {
                    if case .user = rows[end - 1] {
                        // A silent completion can omit every interim block. Give the
                        // saved prefixes a place after the prompt or the last echo.
                        rows.insert(.assistant(AssistantTurn(key: "checkpoint:" + correction.id, parts: [])), at: end)
                        answers.append(end)
                    }
                    target = answers.first
                    for next in answers.dropFirst() {
                        guard let previous = target, cut.consumeWhole(rows[previous].parts) else { break }
                        target = next
                    }
                }
            }
            if let target, case .assistant = rows[target] {
                cuts[rows[target].id, default: []].append(cut)
            } else if correction.delivery != .sending, let sent = correction.timestamp {
                detached.append((correction, sent))
            }
        }
        if !detached.isEmpty {
            // protocol.md: resolve saved boundaries first. A time match hides only
            // the local copy, never giving an ID-less server row our receipt.
            var claimed = Set(checkpoints.keys)
            let start = items.lazy.compactMap(\.timestamp).first
            for (correction, sent) in detached {
                if hasEarlier {
                    guard let start, sent >= start else { continue }
                }
                let slot = insertionIndex(in: items, after: sent)
                let neighbors = [slot - 1, slot].filter { index in
                    guard items.indices.contains(index), case .user(let user) = items[index],
                          user.rowID != nil, user.steer, user.submissionID == nil, !claimed.contains(user.key),
                          user.text == correction.text.trimmed, let time = user.timestamp else { return false }
                    return abs(time.timeIntervalSince(sent)) <= 5
                }
                if neighbors.count == 1 {
                    claimed.insert(items[neighbors[0]].id)
                } else {
                    rows.insert(correction.row(), at: insertionIndex(in: rows, after: sent))
                }
            }
        }
        guard !cuts.isEmpty else { return rows }
        var result: [ChatItem] = []
        for row in rows {
            if case .assistant(let turn) = row, let points = cuts[row.id] {
                result += split(turn, at: points)
            } else {
                result.append(row)
            }
        }
        return result
    }

    private static func insertionIndex(in rows: [ChatItem], after sent: Date) -> Int {
        rows.firstIndex { row in
            if let time = row.timestamp { return time > sent }
            // An optimistic prompt and its live answer follow the stored page.
            if case .user(let user) = row { return user.rowID == nil }
            if case .assistant(let turn) = row { return turn.streaming }
            return false
        } ?? rows.endIndex
    }

    /// Peel off continuations from the end. Each point describes the whole prefix at Send.
    private static func split(_ turn: AssistantTurn, at cuts: [Cut]) -> [ChatItem] {
        var parts = turn.parts
        var tail = true
        var key = turn.key
        var result: [ChatItem] = []
        var next: Cut?
        for original in cuts.reversed() {
            var cut = original
            // Without an echo, only a later snapshot of this turn can confirm
            // trimming. A rewritten final may just start with the same word.
            if let next, next.correction.point.answer != cut.correction.point.answer {
                let checkpoint = String(cut.prefix.joined())
                if let shown = String(next.prefix.joined()).checkpointPrefix(checkpoint), shown != checkpoint {
                    cut.prefix = [shown[...]]
                }
            }
            next = original
            let (before, after) = cut.split(parts)
            if !after.isEmpty || (tail && (turn.streaming || turn.error != nil || turn.interrupted)) {
                result.append(.assistant(AssistantTurn(
                    key: key, parts: after, streaming: tail && turn.streaming, error: tail ? turn.error : nil,
                    interrupted: tail && turn.interrupted, timestamp: cut.correction.timestamp ?? turn.timestamp
                )))
                tail = false
            }
            if !tail || !cut.stored { key = "before:" + cut.correction.id }
            result.append(cut.correction.row())
            parts = before
        }
        if !parts.isEmpty {
            result.append(.assistant(AssistantTurn(key: key, parts: parts, timestamp: turn.timestamp)))
        }
        return result.reversed()
    }
}

private extension ChatItem {
    var userID: String? {
        guard case .user(let user) = self else { return nil }
        return user.submissionID ?? (user.rowID == nil ? user.key : nil)
    }

    var parts: [Part] {
        if case .assistant(let turn) = self { return turn.parts }
        return []
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }

    // A resumed stream may start with the stored, trimmed checkpoint. Prefer
    // the live spelling so whitespace inside a continued answer stays intact.
    func checkpointPrefix(_ checkpoint: String) -> String? {
        if hasPrefix(checkpoint) { return checkpoint }
        let saved = checkpoint.trimmed
        return !saved.isEmpty && hasPrefix(saved) ? saved : nil
    }
}

private struct Cut {
    let correction: ChatCorrection
    let stored: Bool
    var prefix: ArraySlice<Substring>
    var reasoning: ArraySlice<Int>
    let tools: Set<String>

    init(_ correction: ChatCorrection, stored: Bool, after previous: CorrectionPoint? = nil) {
        self.correction = correction
        self.stored = stored
        let point = correction.point
        prefix = point.prefix.map { $0[...] }[...]
        tools = point.tools.subtracting(previous?.tools ?? [])
        // History can insert reasoning before visible text. Only trailing reasoning spans the cut.
        reasoning = stored ? point.reasoning.suffix(max(0, point.trailingReasoning)) : point.reasoning[...]
        if let previous, let shown = point.prefix.joined().checkpointPrefix(previous.prefix.joined()) {
            _ = partition([.text(shown)], continues: true)
        }
    }

    func matches(_ parts: [Part]) -> Bool {
        let text = parts.compactMap { if case .text(let text) = $0 { text } else { nil } }.joined()
        let tools = parts.compactMap { if case .tool(let tool) = $0 { tool.id } else { nil } }
        return text.trimmed == String(prefix.joined()).trimmed && Set(tools) == self.tools
    }

    mutating func consumeWhole(_ parts: [Part]) -> Bool {
        var trial = self
        let (before, after) = trial.partition(parts, continues: true)
        guard after.isEmpty, before == parts else { return false }
        self = trial
        return true
    }

    mutating func split(_ parts: [Part]) -> ([Part], [Part]) {
        let (before, after) = partition(parts, continues: false)
        // Completion can replace a draft entirely.
        return (before + prefix.map { .text(String($0)) }, after)
    }

    private mutating func partition(_ parts: [Part], continues: Bool) -> ([Part], [Part]) {
        var before: [Part] = []
        var after: [Part] = []
        let lastText = parts.lastIndex { if case .text = $0 { true } else { false } }
        for (index, part) in parts.enumerated() {
            switch part {
            case .tool(let tool):
                if tools.contains(tool.id) { before.append(part) }
                else { after.append(part) }
            case .reasoning(let text):
                if stored && !prefix.isEmpty { before.append(part); continue }
                let count = max(0, reasoning.popFirst() ?? 0)
                if count > 0 { before.append(.reasoning(String(text.prefix(count)))) }
                if text.count > count { after.append(.reasoning(String(text.dropFirst(count)))) }
            case .text(let text):
                var rest = text[...]
                while !rest.isEmpty, let next = prefix.first {
                    if rest.hasPrefix(next) {
                        rest = rest.dropFirst(next.count)
                        prefix.removeFirst()
                    } else if next.hasPrefix(rest), continues || index != lastText {
                        prefix[prefix.startIndex] = next.dropFirst(rest.count)
                        rest = rest[rest.endIndex...]
                    } else if stored && String(next).trimmed == String(rest).trimmed {
                        prefix.removeFirst()
                        rest = rest[rest.endIndex...]
                    } else if prefix.dropFirst().contains(where: { rest.hasPrefix($0) }) {
                        before.append(.text(String(prefix.removeFirst())))
                    } else { break }
                }
                if rest.startIndex != text.startIndex { before.append(.text(String(text[..<rest.startIndex]))) }
                if !rest.isEmpty { after.append(.text(String(rest))) }
            }
        }
        return (before, after)
    }
}
