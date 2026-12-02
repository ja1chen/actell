import AgentKit
import Foundation

/// One durable record per accepted assignment or message. Its ID is also the recipient's
/// turn ID if it starts a turn. A message delivered to a waiting turn needs no new turn.
struct CollaborationWork: Codable, Identifiable, Sendable {
    enum Kind: String, Codable { case assignment, message }
    enum State: String, Codable {
        case queued, running, delivered, completed, failed, interrupted
        var hasResult: Bool { self == .completed || self == .failed || self == .interrupted }
    }
    let id: UUID
    let kind: Kind
    let sender: UUID
    let recipient: UUID
    let senderTurn: UUID
    let taskID: UUID?
    let createsSession: Bool
    let name: String?
    var text: String
    var references: [String]
    var state: State = .queued
    var result: String?
    var resultRead = false
    var pendingAttention: String?
    var receivedInTurn: UUID?
    var updatedAt: Date?

    var inputContext: String {
        var lines = ["Collaboration \(kind.rawValue) from session \(sender.uuidString)."]
        if let taskID { lines.append("Task ID: \(taskID.uuidString).") }
        lines.append("Finish with your result in your final answer. It is returned to the sender automatically. Use send_message for a question or progress update. Wait only if you need an answer to continue. Sending feedback requires no acknowledgement.")
        if !references.isEmpty { lines.append("Shared references:\n" + references.joined(separator: "\n")) }
        return lines.joined(separator: "\n") + "\n\n"
    }
}

struct CollaborationUpdate: Encodable {
    let kind: String
    let source: UUID
    let taskID: UUID?
    let messageID: UUID?
    let turnID: UUID?
    let text: String
    let references: [String]
    enum CodingKeys: String, CodingKey {
        case kind, source, text, references, taskID = "task_id", messageID = "message_id", turnID = "turn_id"
    }
}

struct CollaborationTaskSummary: Encodable {
    struct Message: Encodable {
        let messageID: UUID
        let direction: String
        let text: String
        enum CodingKeys: String, CodingKey { case messageID = "message_id", direction, text }
    }

    let taskID: UUID
    let role: String
    let goal: String
    let state: CollaborationWork.State
    let latestMessage: Message?
    enum CodingKeys: String, CodingKey { case taskID = "task_id", role, goal, state, latestMessage = "latest_message" }
}

@MainActor final class CollaborationService {
    private struct UpdateRequest {
        let session: UUID
        let turn: UUID?
        let sources: Set<UUID>

        func isWaitingForSender(of message: CollaborationWork) -> Bool {
            session == message.recipient && turn == message.receivedInTurn &&
                (sources.isEmpty || sources.contains(message.sender) || sources.contains(message.senderTurn)
                 || message.taskID.map(sources.contains) == true)
        }
    }
    private let file: URL?
    private var records: [CollaborationWork]?
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var pendingRequests: [UUID: UpdateRequest] = [:]
    var sessionExists: ((UUID) -> Bool)?
    var isTurnActive: ((UUID, UUID) -> Bool)?
    var workspaceDirectory: ((UUID) throws -> URL)?
    var onQueued: (() -> Void)?

    init(file: URL? = nil) { self.file = file }

    func items() throws -> [CollaborationWork] {
        if let records { return records }
        let loaded: [CollaborationWork]
        if let file, FileManager.default.fileExists(atPath: file.path) {
            loaded = try JSONDecoder().decode([CollaborationWork].self, from: Data(contentsOf: file)).map { record in
                var work = record
                work.text = AppFileReference.portable(work.text)
                work.references = work.references.map { AppFileReference.shared($0, from: nil) }
                work.result = work.result.map(AppFileReference.portable)
                return work
            }
        } else { loaded = [] }
        records = loaded
        return loaded
    }

    func listTasks(in session: UUID, taskID: UUID? = nil) throws -> [CollaborationTaskSummary] {
        let visible = try items().enumerated().filter { _, work in
            (work.sender == session || work.recipient == session) && (taskID == nil || (work.taskID ?? work.id) == taskID)
        }
        let grouped = Dictionary(grouping: visible) { $0.element.taskID ?? $0.element.id }
        typealias History = (assignment: CollaborationWork, work: [CollaborationWork], activity: Date, order: Int)
        let histories = grouped.values.compactMap { entries -> History? in
            guard let first = entries.first, first.element.kind == .assignment else { return nil }
            let assignment = first.element
            // A turn can also message a third conversation. Only the two task participants share this exchange.
            let exchange = entries.filter { _, work in
                (work.sender == assignment.sender && work.recipient == assignment.recipient) ||
                (work.sender == assignment.recipient && work.recipient == assignment.sender)
            }
            let activity = exchange.lazy.compactMap { $0.element.updatedAt }.max() ?? .distantPast
            return (assignment, exchange.map(\.element), activity, exchange.last?.offset ?? first.offset)
        }
        // Older collaboration files have submission order but no activity timestamps.
        let recent = histories.sorted { ($0.activity, $0.order) > ($1.activity, $1.order) }
        func summaryText(_ value: String) -> String {
            let preview = value.prefix(512)
            return taskID == nil && preview.endIndex != value.endIndex ? String(preview) + "…" : value
        }
        return recent.prefix(20).map { history in
            let assignment = history.assignment
            // A follow-up can queue while an earlier request on this task is still running.
            let requests = history.work.filter { $0.recipient == assignment.recipient }
            let request = requests.first { $0.state == .running }
                ?? requests.first { $0.state == .queued }
                ?? requests.last ?? assignment
            var state = request.state
            if state == .delivered, let turn = request.receivedInTurn {
                state = history.work.first { $0.id == turn }?.state ?? .delivered
            }
            let message = history.work.last { $0.kind == .message }.map {
                CollaborationTaskSummary.Message(messageID: $0.id, direction: $0.sender == session ? "sent" : "received",
                                                  text: summaryText($0.text))
            }
            return CollaborationTaskSummary(taskID: assignment.id, role: assignment.sender == session ? "assigner" : "assignee",
                                            goal: summaryText(assignment.text), state: state, latestMessage: message)
        }
    }

    private func save(_ next: [CollaborationWork]) throws {
        do {
            if let file {
                try SessionStorageLayout.createProtectedDirectory(file.deletingLastPathComponent())
                try JSONEncoder().encode(next).write(to: file, options: [.atomic, .completeFileProtection])
            }
        } catch {
            for continuation in waiters.values { continuation.resume(throwing: error) }
            waiters.removeAll()
            throw error
        }
        records = next
        wakeWaiters()
    }

    func wakeWaiters() {
        for continuation in waiters.values { continuation.resume() }
        waiters.removeAll()
    }

    func submit(_ kind: CollaborationWork.Kind, id: UUID, sender: UUID, turn: UUID,
                to: UUID?, name: String?, text: String, references: [String]) throws -> CollaborationWork {
        var next = try items()
        if let previous = next.first(where: { $0.id == id }) { return previous }
        let recipient: UUID
        var relatedTask: UUID?
        if let to {
            if let task = next.first(where: { $0.kind == .assignment && $0.id == to && ($0.sender == sender || $0.recipient == sender) }) {
                recipient = task.sender == sender ? task.recipient : task.sender
                relatedTask = task.id
            } else {
                let pendingSession = next.contains { $0.createsSession && $0.recipient == to && $0.state == .queued }
                guard pendingSession || sessionExists?(to) == true else { throw Self.unknownRecipient }
                recipient = to
            }
        } else {
            guard kind == .assignment else { throw Self.unknownRecipient }
            recipient = UUID()
        }
        if relatedTask == nil, let current = next.first(where: { $0.id == turn && $0.recipient == sender }) {
            relatedTask = current.taskID
        }
        if kind == .message && relatedTask == nil {
            relatedTask = next.last {
                $0.kind == .assignment && (($0.sender == sender && $0.recipient == recipient)
                                          || ($0.recipient == sender && $0.sender == recipient))
            }?.id
        }
        let shared = try references.map { try AppFileReference.shared($0, from: try workspaceDirectory?(sender)) }
        let work = CollaborationWork(id: id, kind: kind, sender: sender, recipient: recipient, senderTurn: turn,
                                     taskID: kind == .assignment ? id : relatedTask, createsSession: to == nil,
                                     name: name, text: AppFileReference.portable(text), references: shared, updatedAt: Date())
        next.append(work)
        try save(next)
        onQueued?()
        return work
    }

    static var unknownRecipient: AppError {
        .invalid(String(localized: "Choose an existing conversation or a task you participate in."))
    }

    func origin(for work: CollaborationWork, agentType: String) throws -> SubagentOrigin? {
        if work.kind == .message {
            guard let id = work.taskID, try items().contains(where: { $0.id == id && $0.recipient == work.recipient }) else { return nil }
        }
        return .init(parentSessionID: work.sender, parentTurnID: work.senderTurn, agentType: agentType)
    }

    func mark(_ id: UUID, state: CollaborationWork.State, result: String? = nil) throws {
        var next = try items()
        guard let index = next.firstIndex(where: { $0.id == id }), !next[index].state.hasResult else { return }
        next[index].state = state
        next[index].updatedAt = Date()
        next[index].result = result.map(AppFileReference.portable)
        next[index].pendingAttention = nil
        try save(next)
    }

    func reportAttention(_ message: String?, for id: UUID) throws {
        var next = try items()
        guard let index = next.firstIndex(where: { $0.id == id }), next[index].state == .running,
              next[index].pendingAttention != message else { return }
        next[index].pendingAttention = message
        next[index].updatedAt = Date()
        try save(next)
    }

    func removeSession(_ id: UUID) throws {
        let previous = try items()
        let next = previous.filter { $0.sender != id && $0.recipient != id }
        if next.count != previous.count { try save(next) }
    }

    func wait(in session: UUID, turnID: UUID? = nil, sources: Set<UUID>, all: Bool, includeResult: Bool) async throws -> [CollaborationUpdate] {
        let token = UUID()
        defer { pendingRequests.removeValue(forKey: token) }
        while true {
            try Task.checkCancellation()
            var next = try items()
            let mine = next.indices.filter { next[$0].sender == session || next[$0].recipient == session }
            let known = Set(mine.flatMap { [next[$0].id, next[$0].sender, next[$0].recipient] })
            for source in sources where !known.contains(source) && sessionExists?(source) != true { throw Self.unknownRecipient }
            var expected = sources
            if all && expected.isEmpty {
                expected = Set(mine.map { next[$0] }.filter { $0.kind == .assignment && $0.sender == session && !$0.resultRead }.map(\.id))
            }
            var ready: [Int] = [], covered = Set<UUID>()
            var recipientStatus: [Int: String] = [:]
            var needsAttention = false
            // Inline delivery has no separate recipient turn. Its message handle follows the turn that received it.
            var handlesByTurn: [UUID: Set<UUID>] = [:]
            for index in mine where expected.contains(next[index].id) && next[index].sender == session {
                if let turn = next[index].receivedInTurn { handlesByTurn[turn, default: []].insert(next[index].id) }
            }
            let followups = Set(mine.map { next[$0] }.filter {
                $0.kind == .message && $0.sender == session && !$0.resultRead && $0.state != .delivered
            }.compactMap(\.taskID))
            let outgoing = Set(mine.filter { next[$0].sender == session }.map { next[$0].id })
            let incomingTurns = Set(mine.filter { next[$0].recipient == session && next[$0].kind == .message && next[$0].state == .queued }
                .map { next[$0].senderTurn })
            for index in mine {
                let work = next[index]
                let incoming = work.kind == .message && work.recipient == session && work.state == .queued
                let result = work.sender == session && work.state.hasResult
                let attention = work.sender == session && work.pendingAttention != nil
                // An inline message may be consumed in a user turn with no task result addressed to its sender.
                // Prefer an actual reply or the result of the receiving work whenever one is available.
                if work.state == .delivered, work.sender == session, let turn = work.receivedInTurn,
                   !incomingTurns.contains(turn) {
                    if !outgoing.contains(turn), isTurnActive?(work.recipient, turn) == false { recipientStatus[index] = "recipient_finished" }
                    else if pendingRequests.values.contains(where: { $0.isWaitingForSender(of: work) }) {
                        recipientStatus[index] = "recipient_waiting"
                    }
                }
                guard incoming || result || attention || recipientStatus[index] != nil else { continue }
                let peer = incoming ? work.sender : work.recipient
                let handles = handlesByTurn[incoming ? work.senderTurn : work.id] ?? []
                let matches = Set([work.id, peer, work.taskID].compactMap { $0 }).intersection(expected).union(handles)
                guard expected.isEmpty || !matches.isEmpty else { continue }
                // A task handle can retrieve its original result until a newer reply is pending.
                guard incoming || !work.resultRead || !handles.isEmpty || (expected.contains(work.id) && !followups.contains(work.id)) else { continue }
                ready.append(index)
                covered.formUnion(matches)
                let failed = result && !work.resultRead && work.state != .completed
                if incoming || attention || failed || recipientStatus[index] == "recipient_waiting" { needsAttention = true }
            }
            if !ready.isEmpty && (!all || needsAttention || expected.isSubset(of: covered)) {
                var changed = false
                let updates = ready.map { index -> CollaborationUpdate in
                    let work = next[index]
                    let incoming = work.state == .queued
                    if let attention = work.pendingAttention {
                        next[index].pendingAttention = nil
                        changed = true
                        return CollaborationUpdate(kind: "needs_attention", source: work.recipient, taskID: work.taskID,
                            messageID: work.kind == .message ? work.id : nil, turnID: work.id, text: attention, references: [])
                    }
                    if incoming {
                        next[index].state = .delivered
                        next[index].receivedInTurn = turnID
                        next[index].updatedAt = Date()
                        changed = true
                    }
                    else if !work.resultRead && recipientStatus[index] != "recipient_waiting" { next[index].resultRead = true; changed = true }
                    if let status = recipientStatus[index] {
                        return CollaborationUpdate(kind: status, source: work.recipient, taskID: work.taskID,
                            messageID: work.id, turnID: work.receivedInTurn, text: "", references: [])
                    }
                    let output = work.result ?? ""
                    return CollaborationUpdate(kind: incoming ? "message" : work.state.rawValue,
                        source: incoming ? work.sender : work.recipient, taskID: work.taskID,
                        messageID: work.kind == .message ? work.id : nil, turnID: incoming ? nil : work.id,
                        text: incoming ? work.text : (includeResult ? output : String(output.prefix(512))),
                        references: incoming ? work.references : [])
                }
                if changed { try save(next) }
                return updates
            }
            // The state inspection and waiter registration run on the same actor. No polling or timer.
            if pendingRequests[token] == nil {
                pendingRequests[token] = UpdateRequest(session: session, turn: turnID, sources: expected.union(handlesByTurn.keys))
                // Notify existing waiters once when this call first blocks, including a peer waiting for this turn.
                wakeWaiters()
            }
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                    else { waiters[token] = continuation }
                }
            } onCancel: {
                Task { @MainActor in self.waiters.removeValue(forKey: token)?.resume(throwing: CancellationError()) }
            }
        }
    }
}
