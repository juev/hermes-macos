import Foundation

public enum Delivery: String, Codable, Sendable {
    case sending, queued, redirected, steered, started, sent, failed, cancelled, unknown

    public static func failure(_ error: Error) -> Delivery {
        if error is ChatError || error is SubmissionError { return .failed }
        guard let error = error as? RPCFailure else { return .unknown }
        let reason = error.data?["reason"]?.stringValue ?? ""
        if error.code == -32603 || ["SESSION_OWNER_UNCONFIRMED", "storage_unavailable", "internal_error"].contains(reason) {
            return .unknown
        }
        return .failed
    }

    static func receipt(_ value: JSONValue, canonical: Bool, steer: Bool = false) -> Self {
        switch value["status"]?.stringValue {
        case "queued": return steer ? .steered : .queued
        case "redirected": return .redirected
        case "steered": return .steered
        case "started": return .started
        case "streaming", "accepted", "sent": return .sent
        case "rejected", "failed", "refused": return .failed
        case "terminal":
            switch value["outcome"]?.stringValue {
            case "cancelled": return .cancelled
            case "failed", "error": return .failed
            case "steered": return .steered
            case "completed", "interrupted": return .sent
            default: return .unknown
            }
        default: return !canonical && value.objectValue?.isEmpty == true ? .sent : .unknown
        }
    }
}

public struct Receipt: Sendable, Equatable {
    public let live: String
    public let admission: String?
    public let delivery: Delivery
}

/// One ledger per stored conversation and authorization. The wire can deliver START before the RPC result.
public struct Deliveries: Sendable {
    public struct Row: Identifiable, Sendable {
        public let id: String
        public let bubble: UserBubble
        public var delivery: Delivery
        var admission: Key?
    }
    struct Key: Hashable, Sendable {
        let live: String
        let admission: String
    }
    private var starts: [Key: String] = [:]
    private var cancelled: Set<Key> = []
    private var stored = Set<String>()
    private var projected = Set<String>()
    public private(set) var rows: [Row] = []
    public var hasQueuedMessages: Bool { rows.contains { $0.delivery == .queued } }
    public init() {}

    public mutating func begin(_ bubble: UserBubble) {
        rows.append(Row(id: bubble.key, bubble: bubble, delivery: .sending))
    }

    mutating func discardCorrections(_ ids: Set<String>) {
        rows.removeAll { ids.contains($0.id) && ($0.delivery == .steered || $0.delivery == .redirected) }
    }

    @discardableResult
    public mutating func failed(_ id: String, definitive: Bool) -> Bool {
        guard let index = rows.firstIndex(where: { $0.id == id }), rows[index].delivery == .sending else { return false }
        rows[index].delivery = definitive ? .failed : .unknown
        return true
    }

    public mutating func acknowledge(_ id: String, receipt: Receipt, items: inout [ChatItem]) {
        guard let i = rows.firstIndex(where: { $0.id == id }), rows[i].delivery != .cancelled else { return }
        rows[i].delivery = receipt.delivery
        if [.failed, .queued, .cancelled, .unknown].contains(receipt.delivery) { items.removeAll { $0.id == id } }
        if receipt.delivery == .sent && receipt.admission == nil, items.contains(where: { $0.id == id }) {
            rows.remove(at: i)
            return
        }
        if ![.failed, .unknown, .cancelled].contains(receipt.delivery), let admission = receipt.admission, !admission.isEmpty {
            let key = Key(live: receipt.live, admission: admission)
            rows[i].admission = key
            reconcile(key, items: &items)
        }
    }

    public mutating func restoreHistory(_ history: JSONValue) {
        stored.formUnion((history["messages"]?.arrayValue ?? []).compactMap { $0["display_metadata"]?["submission_id"]?.stringValue })
        rows.removeAll { stored.contains($0.id) }
    }

    public mutating func restore(_ pending: [JSONValue], live: String?, items: inout [ChatItem]) {
        rows.removeAll { projected.contains($0.id) }
        projected.removeAll()
        var seen = Set<String>()
        for value in pending {
            guard let id = value["input_id"]?.stringValue, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !stored.contains(id),
                  value["automation"]?.boolValue != true, value["display_kind"]?.stringValue != "hidden",
                  let text = value["text"]?.stringValue, seen.insert(id).inserted else { continue }
            let state: Delivery = value["status"] == nil ? .queued : .receipt(value, canonical: true)
            let index: Int
            if let i = rows.firstIndex(where: { $0.id == id }) {
                guard rows[i].delivery != .cancelled else { continue }
                index = i
                rows[i].delivery = state
            } else {
                projected.insert(id)
                index = rows.count
                rows.append(Row(id: id, bubble: UserBubble(key: id, text: text), delivery: state))
            }
            if state == .queued { items.removeAll { $0.id == id } }
            guard let live, let admission = value["admission_id"]?.stringValue, !admission.isEmpty else { continue }
            let key = Key(live: live, admission: admission)
            rows[index].admission = key
            reconcile(key, items: &items)
        }
    }

    public mutating func apply(_ event: GatewayEvent, items: inout [ChatItem]) {
        guard let live = event.sessionID, let admission = event.admission else { return }
        let key = Key(live: live, admission: admission)
        if event.queuedCancellation { cancelled.insert(key) }
        else if event.type == "message.start", case .assistant(let turn)? = items.last {
            if starts[key] == nil { starts[key] = turn.key }
        } else { return }
        reconcile(key, items: &items)
    }

    private mutating func reconcile(_ key: Key, items: inout [ChatItem]) {
        guard let index = rows.firstIndex(where: { $0.admission == key }) else { return }
        if cancelled.contains(key) { rows[index].delivery = .cancelled; return }
        guard let start = starts[key], let location = items.firstIndex(where: { $0.id == start }) else { return }
        let row = rows.remove(at: index)
        stored.insert(row.id)
        if !items.contains(where: { $0.id == row.id }) { items.insert(.user(row.bubble), at: location) }
    }
}

/// Legacy uploads are implicitly claimed by the next worker. Keep this state across controller changes.
actor PhotoStaging {
    private var locked = false
    private var awaiting = 0
    private var started = false
    private var queued = false
    private var lastBoundary: Int64?
    private var unknown = false
    private var paths: [String] = []
    func check(photo: Bool) throws {
        guard !unknown else { throw SubmissionError.unknownImage }
        guard !locked, !photo || awaiting == 0 else { throw SubmissionError.busy }
    }
    func acquire(photo: Bool) throws -> [String] {
        try check(photo: photo)
        locked = true
        return paths
    }
    func release() { locked = false }
    func uploading() { unknown = true }
    func uploadRefused() { unknown = false }
    func uploaded(_ path: String) { paths.append(path); unknown = false }
    func detached(_ path: String) { paths.removeAll { $0 == path } }
    func submitting() { awaiting += 1 }
    func pickedUp() {
        awaiting = max(0, awaiting - 1)
        if awaiting == 0 { queued = false }
    }

    func receipt(_ delivery: Delivery) {
        if delivery == .queued { queued = awaiting > 0 }
        if [.failed, .steered, .redirected, .cancelled].contains(delivery) { pickedUp() }
    }

    func resumed(running: Bool, cursor: Int64?) {
        guard !locked else { return }
        if let cursor { lastBoundary = cursor }
        started = running
        if !running && !queued { awaiting = 0 }
    }

    /// A failed launch can end before START. A failure after START belongs to the
    /// current worker and says nothing about the next queued prompt (protocol §10).
    func boundary(_ event: GatewayEvent) {
        guard !event.queuedCancellation, event.type == "message.start" || event.type == "message.complete" else { return }
        if let seq = event.seq {
            if let lastBoundary, seq <= lastBoundary { return }
            lastBoundary = seq
        }
        let start = event.type == "message.start"
        if start || (!started && event.payload["status"] == "error") { pickedUp() }
        started = start
    }
}

public enum SubmissionError: Error, LocalizedError {
    case busy, unknownImage, unclaimed, attachment
    public var errorDescription: String? {
        switch self {
        case .busy: "Wait for the server to start the previous message, then send again."
        case .unknownImage: "The image upload was not confirmed. Start a new chat to avoid attaching it to another message."
        case .unclaimed: "The previous image was not picked up. Check that message before sending again."
        case .attachment: "The dashboard did not return a usable attachment."
        }
    }
}
