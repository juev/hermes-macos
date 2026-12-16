import Foundation
import Testing
@testable import HermesCore

private func event(_ type: String, _ payload: [String: JSONValue] = [:]) -> GatewayEvent {
    GatewayEvent(params: ["type": .string(type), "session_id": "live", "payload": .object(payload)])
}

private func words(_ items: [ChatItem]) -> [String] {
    items.flatMap { item -> [String] in
        switch item {
        case .user(let user): return [user.text]
        case .assistant(let answer): return answer.parts.compactMap {
            if case .text(let text) = $0 { return text }
            return nil
        }
        case .cronReport: return []
        }
    }
}

@Suite("Mid-turn corrections")
struct CorrectionTests {
    let prompt = ChatItem.user(UserBubble(key: "prompt", text: "first"))
    let storedPrompt = ChatItem.user(UserBubble(key: "u1", text: "first", rowID: 1, submissionID: "prompt"))

    private func answer(_ key: String, _ parts: [Part]) -> ChatItem {
        .assistant(AssistantTurn(key: key, parts: parts))
    }

    private func correction(_ parts: [Part], id: String = "one", text: String = "change",
                            delivery: Delivery = .steered, replyingTo: ChatItem? = nil) throws -> ChatCorrection {
        let live = AssistantTurn(key: "stream", parts: parts, streaming: true)
        let point = try #require(CorrectionPoint.capture([replyingTo ?? prompt, .assistant(live)]))
        return ChatCorrection(bubble: UserBubble(key: id, text: text), point: point, delivery: delivery)
    }

    private func users(_ rows: [ChatItem]) -> [UserBubble] {
        rows.compactMap { if case .user(let user) = $0 { user } else { nil } }
    }

    private func answers(_ rows: [ChatItem]) -> [AssistantTurn] {
        rows.compactMap { if case .assistant(let turn) = $0 { turn } else { nil } }
    }

    @Test("Two corrections stay between the updates they separate, even after completion")
    func twoCorrections() throws {
        var book = Deliveries()
        var items = LiveTurn.apply(event("message.interim", ["text": "progress"]), to: [prompt])
        var points: [CorrectionPoint] = []
        func send(_ text: String, delivery: Delivery) throws {
            points.append(try #require(CorrectionPoint.capture(items)))
            let bubble = UserBubble(key: text, text: text)
            book.begin(bubble)
            book.acknowledge(text, receipt: Receipt(live: "live", admission: nil, delivery: delivery), items: &items)
        }
        try send("one", delivery: .steered)
        items = LiveTurn.apply(event("message.delta", ["text": "middle"]), to: items)
        try send("two", delivery: .redirected)
        items = LiveTurn.apply(event("message.delta", ["text": "end"]), to: items)
        let corrections = zip(book.rows, points).map { ChatCorrection(bubble: $0.bubble, point: $1, delivery: $0.delivery) }
        let expected = ["first", "progress", "one", "middle", "two", "end"]
        for snapshot in [items, LiveTurn.apply(event("message.complete"), to: items)] {
            let display = CorrectionDisplay.project(snapshot, corrections: corrections)
            #expect(words(display) == expected)
            #expect(users(display).map(\.correctionDelivery) == [nil, .steered, .redirected])
            #expect(answers(display).map(\.streaming) == [false, false, answers(snapshot)[0].streaming])
            #expect(answers(snapshot).count == 1)
            #expect(Set(display.map(\.id)).count == display.count)
        }
        let replacement = LiveTurn.apply(event("message.complete", ["text": "replacement"]), to: items)
        let saved = [storedPrompt, answer("a2", [.text("replacement")])]
        for snapshot in [replacement, saved] {
            let display = CorrectionDisplay.project(snapshot, corrections: corrections)
            #expect(words(display) == ["first", "progress", "one", "middle", "two", "replacement"])
            #expect(Set(display.map(\.id)).count == display.count)
        }
    }

    @Test("The receipt changes in place while deltas, tool results and late reasoning reach the working turn")
    func delayedReceipt() throws {
        var items = LiveTurn.apply(event("message.delta", ["text": "before"]), to: [prompt])
        items = LiveTurn.apply(event("tool.start", ["tool_id": "t1", "args_text": "private-args"]), to: items)
        let point = try #require(CorrectionPoint.capture(items))
        let bubble = UserBubble(key: "one", text: "change", sent: "private-directive")
        items = LiveTurn.apply(event("tool.complete", ["tool_id": "t1", "result": "private-result"]), to: items)
        items = LiveTurn.apply(event("reasoning.available", ["text": "late"]), to: items)
        items = LiveTurn.apply(event("tool.start", ["tool_id": "t2"]), to: items)
        items = LiveTurn.apply(event("message.delta", ["text": "after"]), to: items)
        var keys: [String]?
        for delivery in [Delivery.sending, .redirected] {
            let record = ChatCorrection(bubble: bubble, point: point, delivery: delivery)
            let display = CorrectionDisplay.project(items, corrections: [record])
            #expect(words(display) == ["first", "before", "change", "after"])
            #expect(users(display).last?.correctionDelivery == delivery)
            let turns = answers(display)
            #expect(turns.map(\.reasoning) == [nil, "late"])
            #expect(turns.map { $0.tools.map(\.id) } == [["t1"], ["t2"]])
            #expect(turns.first?.tools.first?.output == "private-result")
            #expect(turns.last?.key == items.last?.id)
            if let keys { #expect(display.map(\.id) == keys) }
            keys = display.map(\.id)
        }
        let closed = LiveTurn.apply(event("message.complete", ["status": "error", "error": "failed"]), to: items)
        let record = ChatCorrection(bubble: bubble, point: point, delivery: .redirected)
        #expect(answers(CorrectionDisplay.project(closed, corrections: [record])).map(\.error) == [nil, "failed"])
    }

    @Test("Two identical corrections at one boundary retain send order and the visible prefix key")
    func sameBoundary() throws {
        let parts: [Part] = [.text("repeat")]
        let first = try correction(parts)
        let second = try correction(parts, id: "two", delivery: .redirected)
        let live = [prompt, ChatItem.assistant(AssistantTurn(key: "stream", parts: parts, streaming: true))]
        let initial = CorrectionDisplay.project(live, corrections: [first])
        let continued = LiveTurn.apply(event("message.delta", ["text": "repeat"]), to: live)
        let rows = CorrectionDisplay.project(continued, corrections: [first, second])
        #expect(words(rows) == ["first", "repeat", "change", "change", "repeat"])
        #expect(users(rows).map(\.key) == ["prompt", "one", "two"])
        #expect(answers(rows).first?.key == answers(initial).first?.key)
        #expect(Set(rows.map(\.id)).count == rows.count)
        let checkpoint = ChatItem.user(UserBubble(key: "u3", text: "change", rowID: 3, steer: true))
        let early = CorrectionDisplay.project([storedPrompt, answer("a2", parts), checkpoint], corrections: [first, second])
        #expect(users(early).map(\.correctionDelivery) == [nil, .steered, .redirected])
    }

    @Test("A shorter replacement is still the final answer")
    func shorterFinal() throws {
        let items = LiveTurn.apply(event("message.delta", ["text": "long draft"]), to: [prompt])
        let record = ChatCorrection(bubble: UserBubble(key: "one", text: "change"),
                                    point: try #require(CorrectionPoint.capture(items)), delivery: .redirected)
        let final = LiveTurn.apply(event("message.complete", ["text": "long"]), to: items)
        for snapshot in [final, [storedPrompt, answer("a2", [.text("long")])]] {
            #expect(words(CorrectionDisplay.project(snapshot, corrections: [record])) == ["first", "long draft", "change", "long"])
        }
    }

    @Test("Only visible text, identities, reasoning lengths and receipts survive persistence")
    func roundTrip() throws {
        let run = ToolRun(id: "tool", name: "private-name", context: "private-context", arguments: "private-args", output: "private-output")
        let live = AssistantTurn(key: "stream", parts: [.text("before"), .tool(run), .reasoning("private-reason")], streaming: true)
        let point = try #require(CorrectionPoint.capture([prompt, .assistant(live)]))
        let bubble = UserBubble(key: "one", text: "change", timestamp: Date(timeIntervalSince1970: 123), sent: "private-directive")
        let record = ChatCorrection(bubble: bubble, point: point, delivery: .redirected)
        let data = try JSONEncoder().encode(record)
        #expect(!String(decoding: data, as: UTF8.self).contains("private-"))
        let restored = try JSONDecoder().decode(ChatCorrection.self, from: data)
        #expect(restored == record)
        let items = LiveTurn.apply(event("reasoning.delta", ["text": "after"]), to: [prompt, .assistant(live)])
        let display = CorrectionDisplay.project(items, corrections: [restored])
        #expect(answers(display).map(\.reasoning) == ["private-reason", "after"])
        #expect(users(display).last?.timestamp == bubble.timestamp)
    }

    @Test("A saved prefix can span separate answers or several parts of one folded answer")
    func splitHistory() throws {
        let first: [Part] = [.reasoning("A"), .text("before")]
        let second: [Part] = [.reasoning("B"), .text("middleafter")]
        let split = [answer("a2", first), answer("a3", second)]
        let folded = [answer("a2", first + second)]
        for history in [split, folded] {
            for parts: [Part] in [[.text("beforemiddle")], [.text("before"), .reasoning("B"), .text("middle")]] {
                let display = CorrectionDisplay.project([storedPrompt] + history, corrections: [try correction(parts)])
                let before = answers(Array(display.prefix { $0.id != "one" }))
                #expect(before.flatMap(\.parts) == first + [.reasoning("B"), .text("middle")])
                #expect(answers(display).last?.parts == [.text("after")])
            }
        }
        let display = CorrectionDisplay.project([storedPrompt] + split, corrections: [try correction(first)])
        #expect(display.map(\.id) == ["u1", "a2", "one", "a3"])
        #expect(answers(display).last?.parts == second)
    }

    @Test("Redirects and steers match the trimmed checkpoint once, including before acknowledgement")
    func checkpoints() throws {
        let scaffold = "[Context from the interrupted assistant response]\n[This response was interrupted by a user correction.]\n\nprivate"
        let redirect: JSONValue = ["id": 3, "role": "user", "content": "change", "api_content": .string(scaffold)]
        let steer: JSONValue = ["id": 3, "role": "user", "display_kind": "steer", "content": "wrapped", "display_content": "change"]
        for echo in [redirect, steer] {
            let page: JSONValue = ["messages": [
                ["id": 1, "role": "user", "content": "first", "display_metadata": ["submission_id": "prompt"]],
                ["id": 2, "role": "assistant", "content": "before"],
                echo,
                ["id": 4, "role": "assistant", "content": "after"],
                ["id": 5, "role": "user", "content": "change"],
                ["id": 6, "role": "assistant", "content": "later"]
            ]]
            let history = Transcript.items(from: StoredMessage.page(page))
            #expect(users(history).map(\.sent) == ["first", "change", "change"])
            #expect(users(history).allSatisfy { $0.correctionDelivery == nil })
            for delivery in [Delivery.sending, .redirected] {
                let record = try correction([.text("before\n")], delivery: delivery)
                let display = CorrectionDisplay.project(history, corrections: [record])
                #expect(words(display) == ["first", "before", "change", "after", "change", "later"])
                #expect(users(display).map(\.correctionDelivery) == [nil, delivery, nil])
                #expect(display.map(\.id) == history.map(\.id))
            }
        }
        #expect(StoredMessage(["role": "user", "content": "change", "api_content": .string(" " + scaffold)])?.steer == false)
        #expect(StoredMessage(["role": "user", "display_kind": "hidden", "api_content": .string(scaffold)])?.hidden == true)
        #expect(StoredMessage(["role": "assistant", "api_content": .string(scaffold)])?.steer == false)
    }

    @Test("Later corrections can use the original prompt or the last saved steer as their anchor")
    func resumedCheckpoint() throws {
        let one = ChatItem.user(UserBubble(key: "u3", text: "change", rowID: 3, steer: true))
        let two = ChatItem.user(UserBubble(key: "u5", text: "change", rowID: 5, steer: true))
        let history = [storedPrompt, answer("a2", [.text("before")]), one, answer("a4", [.text("middle")]), two]
        let first = try correction([.text("before")])
        let second = try correction([.text("beforemiddle")], id: "two", delivery: .redirected)
        let resumed = try correction([.text("middle")], id: "two", delivery: .redirected, replyingTo: one)
        for next in [second, resumed] {
            let display = CorrectionDisplay.project(history, corrections: [first, next])
            #expect(display.map(\.id) == history.map(\.id))
            #expect(users(display).map(\.correctionDelivery) == [nil, .steered, .redirected])
        }
    }

    @Test("Submission ID is enough for an early echo, but identical text alone is not")
    func identity() throws {
        let record = try correction([.text("before")], delivery: .sending)
        let exact = ChatItem.user(UserBubble(key: "u3", text: "change", rowID: 3, submissionID: "one"))
        let early = CorrectionDisplay.project([exact], corrections: [record])
        #expect(early.map(\.id) == ["u3"])
        #expect(users(early).first?.correctionDelivery == .sending)
        let marked = ChatItem.user(UserBubble(key: "u4", text: "change", rowID: 4, steer: true))
        let ordinary = ChatItem.user(UserBubble(key: "u4", text: "change", rowID: 4))
        let otherID = ChatItem.user(UserBubble(key: "u4", text: "change", rowID: 4, submissionID: "other", steer: true))
        let before = answer("a2", [.text("before")])
        let later = answer("a3", [.text("later")])
        let tool = answer("a3", [.tool(ToolRun(id: "tool", name: "call"))])
        for tail in [[later, marked], [tool, marked], [ordinary], [otherID]] {
            let display = CorrectionDisplay.project([storedPrompt, before] + tail, corrections: [record])
            #expect(users(display).map(\.correctionDelivery) == [nil, .sending, nil])
        }
        let unrelated = [ChatItem.user(UserBubble(key: "u9", text: "first", rowID: 9)), before, marked]
        #expect(CorrectionDisplay.project(unrelated, corrections: [record]) == unrelated)
    }

    @Test("A resumed answer may keep its key but split into separate rows around the first echo")
    func resumedStreamAndPartialEcho() throws {
        let initial = [storedPrompt, answer("a2", [.text("A")])]
        let resumed = LiveTurn.resume(initial, streamed: "A")
        let first = ChatCorrection(bubble: UserBubble(key: "one", text: "one"),
                                   point: try #require(CorrectionPoint.capture(resumed)), delivery: .steered)
        let continued = LiveTurn.apply(event("message.delta", ["text":"B"]), to: resumed)
        let second = ChatCorrection(bubble: UserBubble(key: "two", text: "two"),
                                    point: try #require(CorrectionPoint.capture(continued)), delivery: .redirected)
        let echo = ChatItem.user(UserBubble(key: "u3", text: "one", rowID: 3, steer: true))
        let saved = initial + [echo, answer("a4", [.text("BC")])]
        let display = CorrectionDisplay.project(saved, corrections: [first, second])
        #expect(words(display) == ["first", "A", "one", "B", "two", "C"])
        #expect(users(display).map(\.correctionDelivery) == [nil, .steered, .redirected])
    }

    @Test("A reconnect between corrections can change the answer key and trim the checkpoint",
          arguments: ["A", "A\n", "  A \n"])
    func reconnectBetweenCorrections(_ initial: String) throws {
        let live = LiveTurn.apply(event("message.delta", ["text": .string(initial)]), to: [prompt])
        let first = ChatCorrection(bubble: UserBubble(key: "one", text: "one"),
                                   point: try #require(CorrectionPoint.capture(live)), delivery: .steered)
        let page = [storedPrompt, answer("a2", [.text("A")])]
        let resumed = LiveTurn.resume(page, streamed: "AB")
        let second = ChatCorrection(bubble: UserBubble(key: "two", text: "two"),
                                    point: try #require(CorrectionPoint.capture(resumed)), delivery: .redirected)
        let one = ChatItem.user(UserBubble(key: "u3", text: "one", rowID: 3, steer: true))
        let two = ChatItem.user(UserBubble(key: "u5", text: "two", rowID: 5, steer: true))
        for saved in [
            [storedPrompt, answer("a2", [.text("ABC")])],
            page + [one, answer("a4", [.text("BC")])],
            page + [one, answer("a4", [.text("B")]), two, answer("a6", [.text("C")])]
        ] {
            let rows = CorrectionDisplay.project(saved, corrections: [first, second])
            #expect(words(rows) == ["first", "A", "one", "B", "two", "C"])
            #expect(users(rows).map(\.correctionDelivery) == [nil, .steered, .redirected])
        }
    }

    @Test("A shared word after trimming is not enough to split a rewritten final")
    func rewrittenAfterWhitespace() throws {
        let first = try correction([.text("A\n")])
        let saved = [storedPrompt, answer("a2", [.text("Another answer")])]
        let rows = CorrectionDisplay.project(saved, corrections: [first])
        #expect(words(rows) == ["first", "A\n", "change", "Another answer"])
    }

    @Test("A silent final leaves the interim and its corrections with the stored prompt")
    func missingAnswer() throws {
        let first = try correction([.text("progress")])
        let second = try correction([.text("progressmore")], id: "two", text: "next")
        let page: JSONValue = ["messages": [
            ["role":"user", "id":1, "content":"first", "display_metadata":["submission_id":"prompt"]],
            ["role":"assistant", "id":2, "content":"[SILENT]"],
            ["role":"user", "id":3, "content":"later"]
        ]]
        let history = Transcript.items(from: StoredMessage.page(page))
        let display = CorrectionDisplay.project(history, corrections: [first, second])
        #expect(words(display) == ["first", "progress", "change", "more", "next", "later"])
        #expect(Set(display.map(\.id)).count == display.count)
    }

    @Test("Server trimming at a previous checkpoint does not duplicate the next correction")
    func trimmedBoundary() throws {
        let first = try correction([.text("A\n")], text: "one")
        let second = try correction([.text("A\nB")], id: "two", text: "two")
        let one = ChatItem.user(UserBubble(key: "u3", text: "one", rowID: 3, steer: true))
        let two = ChatItem.user(UserBubble(key: "u5", text: "two", rowID: 5, steer: true))
        let start = [storedPrompt, answer("a2", [.text("A")]), one]
        for tail in [[answer("a4", [.text("B")]), two, answer("a6", [.text("C")])],
                     [answer("a4", [.text("BC")])]] {
            let rows = CorrectionDisplay.project(start + tail, corrections: [first, second])
            #expect(words(rows) == ["first", "A", "one", "B", "two", "C"])
            #expect(users(rows).map(\.correctionDelivery) == [nil, .steered, .steered])
        }
    }

    @Test("Asking an earlier question again only replaces the last turn and uses the new submission ID")
    func retryEarlierQuestion() throws {
        let original = UserBubble(key: "u1", text: "earlier", rowID: 1, submissionID: "original")
        let kept = try correction([.text("X")], id: "keep", text: "kept", replyingTo: .user(original))
        var records = CorrectionHistory([kept])
        var deliveries = Deliveries()
        var items: [ChatItem] = [.user(original), answer("a1", [.text("X")]), storedPrompt, answer("a2", [.text("A")])]
        _ = records.retry(original, id: "retry", items: &items, deliveries: &deliveries)
        #expect(records.accepted == [kept])
        items = LiveTurn.apply(event("message.delta", ["text":"new"]), to: items)
        records.begin(UserBubble(key: "new-correction", text: "fix"), at: try #require(CorrectionPoint.capture(items)))
        records.finish("new-correction", delivery: .steered)
        let saved: [ChatItem] = [.user(original), answer("a1", [.text("X")]),
            .user(UserBubble(key: "u7", text: "earlier", rowID: 7, submissionID: "retry")), answer("a8", [.text("newend")])]
        #expect(words(records.display(saved)) == ["earlier", "X", "kept", "earlier", "new", "fix", "end"])
    }

    @Test("Retry discards only the replaced turn's corrections, including their receipts")
    func retry() throws {
        let earlier = ChatItem.user(UserBubble(key: "other", text: "earlier"))
        let kept = try correction([.text("X")], id: "keep", text: "kept", replyingTo: earlier)
        let change = UserBubble(key: "drop", text: "obsolete")
        let replaced = try correction([.text("A")], id: change.key, text: change.text)
        var records = CorrectionHistory([kept, replaced])
        var deliveries = Deliveries()
        var items = [earlier, answer("firstAnswer", [.text("X")]), storedPrompt, answer("a2", [.text("A")])]
        deliveries.begin(change)
        deliveries.acknowledge(change.key, receipt: Receipt(live: "live", admission: nil, delivery: .steered), items: &items)
        let changed = records.retry(UserBubble(key: "u1", text: "first"), id: "retry", items: &items, deliveries: &deliveries)
        #expect(changed)
        items = LiveTurn.apply(event("message.delta", ["text":"B"]), to: items)
        #expect(words(records.display(items)) == ["earlier", "X", "kept", "first", "B"])
        #expect(records.pending(deliveries.rows).isEmpty)
        #expect(records.accepted == [kept])
    }

    private func detached(_ id: String, sent: Double, delivery: Delivery = .steered) throws -> ChatCorrection {
        let stream = AssistantTurn(key: "lost", parts: [.text("old draft")], streaming: true)
        let point = try #require(CorrectionPoint.capture([prompt, .assistant(stream)]))
        let bubble = UserBubble(key: id, text: "again", timestamp: Date(timeIntervalSince1970: sent))
        return ChatCorrection(bubble: bubble, point: point, delivery: delivery)
    }

    private func saved(_ id: Int, _ text: String, time: Double, marked: Bool = false, submission: String? = nil) -> ChatItem {
        .user(UserBubble(key: "u\(id)", text: text, rowID: id, timestamp: Date(timeIntervalSince1970: time),
                         submissionID: submission, steer: marked))
    }

    @Test("A detached correction precedes a later reply, even after reopening the cache")
    func detachedOrder() throws {
        let accepted = try detached("c", sent: 20)
        let old = try correction([.text("old draft")], id: "untimed")
        let data = try JSONEncoder().encode([accepted, old])
        let history = CorrectionHistory(try JSONDecoder().decode([ChatCorrection].self, from: data))
        let items = [saved(1, "start", time: 10), saved(7, "next", time: 100),
                     ChatItem.assistant(AssistantTurn(key: "live", parts: [], streaming: true))]
        let rows = history.display(items)
        #expect(rows.map(\.id) == ["u1", "c", "u7", "live"])
        #expect(users(rows).map(\.correctionDelivery) == [nil, .steered, nil])
        #expect(history.accepted == [accepted, old])
    }

    @Test("Only a unique adjacent marked row without an ID can hide a local copy")
    func detachedNeighbors() throws {
        let history = CorrectionHistory([try detached("c", sent: 20)])
        let start = saved(1, "start", time: 10)
        let end = saved(5, "end", time: 90)
        for row in [saved(3, "again", time: 21), saved(3, "again", time: 21, marked: true, submission: "other"),
                    saved(3, "again", time: 25.01, marked: true), saved(3, "different", time: 21, marked: true)] {
            let rows = history.display([start, row, end])
            #expect(rows.map(\.id) == ["u1", "c", "u3", "u5"])
            #expect(rows.contains(row))
        }
        let left = saved(2, "again", time: 15, marked: true)
        let right = saved(3, "again", time: 25, marked: true)
        for echo in [left, right] {
            let items = [start, echo, end]
            #expect(history.display(items) == items)
        }
        #expect(history.display([start, left, right, end]).map(\.id) == ["u1", "u2", "c", "u3", "u5"])
        let separated = [start, saved(4, "other", time: 21), right, end]
        #expect(history.display(separated).map(\.id) == ["u1", "c", "u4", "u3", "u5"])
    }

    @Test("A partial page defers older corrections until backfill reaches them")
    func detachedPage() throws {
        let next = saved(7, "next", time: 100)
        let live = ChatItem.assistant(AssistantTurn(key: "live", parts: [], streaming: true))
        var history = CorrectionHistory([try detached("later", sent: 30), try detached("early", sent: 20, delivery: .redirected)])
        history.hasEarlier = true
        #expect(history.display([next, live]) == [next, live])
        #expect(history.display([live]) == [live])
        let earlier = [saved(1, "start", time: 20), next, live]
        #expect(history.display(earlier).map(\.id) == ["u1", "early", "later", "u7", "live"])
        history.hasEarlier = false
        #expect(history.display([next, live]).map(\.id) == ["early", "later", "u7", "live"])
        let echoes = [saved(3, "again", time: 20.5, marked: true), saved(5, "again", time: 30.5, marked: true), next, live]
        #expect(history.display(echoes) == echoes)
    }

    @Test("An echo can hide only one copy and a saved checkpoint takes priority")
    func detachedClaims() throws {
        let first = try detached("first", sent: 20)
        let second = try detached("second", sent: 20)
        let echo = saved(3, "again", time: 21, marked: true)
        let live = ChatItem.assistant(AssistantTurn(key: "live", parts: [], streaming: true))
        let records = CorrectionHistory([first, second])
        #expect(records.display([echo, live]).map(\.id) == ["second", "u3", "live"])
        let optimistic = ChatItem.user(UserBubble(key: "new", text: "next"))
        let tail = [saved(3, "again", time: 19, marked: true), optimistic, live]
        #expect(CorrectionHistory([first]).display(tail) == tail)
        let start = saved(1, "start", time: 10)
        let anchored = try correction([.text("A")], id: "anchor", text: "again", replyingTo: start)
        let items = [start, answer("a2", [.text("A")]), echo]
        for order in [[first, anchored], [anchored, first]] {
            let rows = CorrectionHistory(order).display(items)
            #expect(rows.map(\.id) == ["u1", "a2", "first", "u3"])
            #expect(users(rows).last?.submissionID == "anchor")
        }
    }

    @Test("A send without a position stays pending; only acceptance enables the send-time fallback")
    func detachedPending() throws {
        let point = try #require(CorrectionPoint.capture([prompt, .assistant(AssistantTurn(key: "lost", parts: [], streaming: true))]))
        var history = CorrectionHistory()
        history.begin(UserBubble(key: "c", text: "again"), at: point, sentAt: Date(timeIntervalSince1970: 20))
        let echo = saved(2, "again", time: 19, marked: true)
        let next = saved(3, "next", time: 100)
        #expect(history.display([echo, next]) == [echo, next])
        #expect(history.display([next]) == [next])
        let pending = try detached("pending", sent: 20, delivery: .sending)
        #expect(CorrectionDisplay.project([next], corrections: [pending]) == [next])
        #expect(history.accepted.isEmpty)
        history.finish("c", delivery: .redirected)
        #expect(history.display([echo, next]) == [echo, next])
        #expect(history.display([next]).map(\.id) == ["c", "u3"])
        #expect(history.accepted.count == 1)
    }

    @Test("Non-corrections and closed turns do not acquire a display boundary")
    func controls() throws {
        let closed = [storedPrompt, answer("a2", [.text("beforeafter")])]
        #expect(CorrectionPoint.capture(closed) == nil)
        #expect(CorrectionPoint.capture([]) == nil)
        for delivery in [Delivery.queued, .failed, .sent, .started, .cancelled, .unknown] {
            let record = try correction([.text("before")], delivery: delivery)
            #expect(CorrectionDisplay.project(closed, corrections: [record]) == closed)
        }
    }
}
