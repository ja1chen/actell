import XCTest
import Combine
import AgentKit
import ProviderCore
import SwiftUI
@testable import PhoneAgent

@MainActor final class PluginTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func send(_ text: String, using model: AgentViewModel) async throws -> AgentConversation {
        let id = model.createConversation(mode: .live)
        return try await send(text, in: id, using: model)
    }

    private func send(_ text: String, in id: UUID, using model: AgentViewModel) async throws -> AgentConversation {
        let worker = model.executionModel(for: id)
        XCTAssertTrue(model.send(text, in: id, cloudConsent: true))
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while worker.running || worker.stopping {
            if ContinuousClock.now >= deadline { throw AppError.timeout }
            try await Task.sleep(for: .milliseconds(20))
        }
        let conversation = try XCTUnwrap(model.sessions.conversation(id))
        XCTAssertEqual(conversation.phase, .completed, "\(text): \(worker.errorMessage ?? conversation.messages.last?.text ?? "")")
        return conversation
    }

    func testPersonalAssistantMascotReflectsConversationAndCurrentOperation() {
        func state(_ phase: RunPhase, activity: AgentActivityAttributes.Phase? = nil,
                   operation: AgentActivityAttributes.Operation? = nil, confirmation: Bool = false,
                   scene: ScenePhase = .active) -> MascotState {
            let activity = activity.map {
                AgentActivityAttributes.ContentState(phase: $0, completedTools: 0, updatedAt: .now, operation: operation)
            }
            let context = PluginConversationToolbarContext(phase: phase, activity: activity, awaitingConfirmation: confirmation)
            return PersonalAssistantToolbarTitle.mascotState(for: context, scenePhase: scene)
        }

        let outcomes: [(RunPhase, MascotState)] = [
            (.idle, .idle), (.running, .thinking), (.awaitingApproval, .confirming),
            (.completed, .idle), (.stopped, .standby), (.interrupted, .error), (.blocked, .error)
        ]
        for (phase, expected) in outcomes {
            XCTAssertEqual(state(phase), expected, phase.rawValue)
        }
        XCTAssertEqual(state(.running, activity: .working), .thinking)
        XCTAssertEqual(state(.running, activity: .working, operation: .processing), .acting)
        XCTAssertEqual(state(.running, activity: .approved, operation: .tap), .thinking)
        XCTAssertEqual(state(.running, activity: .executing, operation: .tap), .acting)
        XCTAssertEqual(state(.running, activity: .working, operation: .tap, confirmation: true), .confirming)
        XCTAssertEqual(state(.running, activity: .completed), .idle)
        XCTAssertEqual(state(.running, activity: .blocked), .error)
        XCTAssertEqual(state(.idle, confirmation: true), .confirming)
        XCTAssertEqual(state(.running, activity: .executing, scene: .background), .standby)
    }

    func testAssistantAssignsWorkAndAnswersAWaitingCollaborator() async throws {
        let documents = try directory()
        let service = CollaborationService(file: documents.appendingPathComponent("collaboration.json"))
        let plugins = PluginStore(installed: [PersonalAssistantPlugin.registration(collaboration: service)],
                                  defaults: nil, collaboration: service)
        plugins.setEnabled(true, id: "personal-assistant")
        XCTAssertEqual(Set(plugins.host.tools.map { $0.descriptor.name }), ["list_tasks", "send_message", "wait_for_updates"])
        let definition = try XCTUnwrap(plugins.host.agents.first)
        let localRequest = "附录这次在当前会话处理，写入 appendix.md。"
        let provider = PluginFixtureProvider { request in
            let names = Set(request.tools.map(\.name))
            let messages = fixtureMessages(request)
            let user = try XCTUnwrap(messages.lastIndex { $0.role == .user })
            let prompt = messages[user].content
            let results = messages.suffix(from: user).filter { $0.role == .tool }.map(\.content)
            if prompt == "Check disabled plugin" {
                XCTAssertTrue(names.isDisjoint(with: ["assign_task", "list_tasks", "send_message", "wait_for_updates"]))
                XCTAssertFalse(request.instructions?.contains(definition.instructions) == true)
                return []
            }
            func call(_ name: String, _ arguments: [String: Any]) throws -> [ModelToolCall] {
                let data = try JSONSerialization.data(withJSONObject: arguments)
                return [.init(id: request.id.uuidString, name: name, arguments: String(decoding: data, as: UTF8.self))]
            }
            XCTAssertTrue(names.isSuperset(of: ["list_tasks", "send_message", "wait_for_updates"]))
            if prompt == localRequest {
                XCTAssertTrue(request.instructions?.contains(definition.instructions) == true)
                XCTAssertTrue(names.contains("write"))
                if results.isEmpty { return try call("write", ["file_path": "appendix.md", "content": "Revised appendix"]) }
                return []
            }
            if prompt == "Find the library hours" {
                if results.isEmpty { return try call("assign_task", ["prompt": "Look up the library hours"]) }
                let receipt = try JSONDecoder().decode([String: String].self, from: Data(results[0].utf8))
                if results.count == 1 { return try call("wait_for_updates", ["from": [try XCTUnwrap(receipt["task_id"])]]) }
                return []
            }
            if prompt == "Shorten the appendix" {
                switch results.count {
                case 0: return try call("list_tasks", [:])
                case 1:
                    let tasks = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(results[0].utf8)) as? [[String: Any]])
                    XCTAssertEqual(tasks.compactMap { $0["goal"] as? String }, ["Look up the library hours", "Check the edition"])
                    let review = try XCTUnwrap(tasks.first { $0["goal"] as? String == "Check the edition" })
                    XCTAssertEqual((review["latest_message"] as? [String: String])?["text"], "Check the new appendix")
                    return try call("send_message", ["to": try XCTUnwrap(review["task_id"] as? String), "message": prompt])
                case 2:
                    let receipt = try JSONDecoder().decode([String: String].self, from: Data(results[1].utf8))
                    return try call("wait_for_updates", ["from": [try XCTUnwrap(receipt["message_id"])]])
                default: XCTAssertTrue(results.last?.contains("completed") == true)
                }
                return []
            }
            if prompt.contains("Another assistant acting as a reviewer") || prompt.contains("Revise as the reviewer") {
                XCTAssertTrue(request.instructions?.contains(definition.instructions) == true)
                XCTAssertFalse(names.contains("assign_task"))
                return []
            }
            if prompt == "Coordinate the review" {
                XCTAssertTrue(names.contains("assign_task"))
                XCTAssertTrue(request.instructions?.contains(definition.instructions) == true)
                if results.isEmpty { return try call("assign_task", ["name": "Reviewer", "prompt": "Check the edition"]) }
                let receipt = try JSONDecoder().decode([String: String].self, from: Data(results[0].utf8))
                let task = try XCTUnwrap(receipt["task_id"])
                XCTAssertEqual(receipt["state"], "queued")
                switch results.count {
                case 1: return try call("list_tasks", ["task_id": task])
                case 2:
                    let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(results[1].utf8)) as? [[String: Any]])
                    XCTAssertEqual(rows.compactMap { $0["task_id"] as? String }, [task])
                    return try call("wait_for_updates", ["from": [task]])
                case 3:
                    XCTAssertTrue(results[2].contains("Which edition?"))
                    return try call("send_message", ["to": task, "message": "Use the second edition"])
                case 4:
                    let receipt = try JSONDecoder().decode([String: String].self, from: Data(results[3].utf8))
                    return try call("wait_for_updates", ["from": [try XCTUnwrap(receipt["message_id"])], "mode": "all", "include_result": true])
                default:
                    XCTAssertTrue(results.last?.contains("completed") == true)
                    XCTAssertTrue(results.last?.contains("Done") == true)
                    return []
                }
            }
            XCTAssertFalse(names.contains("assign_task"))
            XCTAssertFalse(request.instructions?.contains(definition.instructions) == true)
            if prompt.contains("Shorten the appendix") {
                XCTAssertTrue(messages[..<user].contains { $0.role == .user && $0.content.contains("Check the new appendix") })
                return []
            }
            if prompt == "Ordinary chat" || prompt.contains("Check the new appendix") || prompt.contains("Look up the library hours") { return [] }
            let line = try XCTUnwrap(prompt.components(separatedBy: "\n").first { $0.hasPrefix("Task ID: ") })
            let task = String(line.dropFirst("Task ID: ".count).dropLast())
            switch results.count {
            case 0: return try call("assign_task", ["prompt": "Try to delegate again"])
            case 1:
                XCTAssertTrue(results[0].contains("No registered tool named assign_task"))
                return try call("send_message", ["to": task, "message": "Which edition?"])
            case 2: return try call("wait_for_updates", ["from": [task]])
            default:
                XCTAssertTrue(results.last?.contains("Use the second edition") == true)
                return []
            }
        }
        let sessions = ConversationStore(directory: documents)
        let model = AgentViewModel(sessions: sessions, loadPersistentState: false,
            runServices: .init(provider: provider, bridge: UnavailableBridge()), pluginStore: plugins)
        _ = try await send("Ordinary chat", using: model)
        let assistant = try XCTUnwrap(plugins.pinnedConversations.first?.id)
        model.selectConversation(assistant)
        _ = try await send("Coordinate the review", in: assistant, using: model)
        XCTAssertEqual(model.selectedConversationID, assistant)
        let assignments = try service.items().filter { $0.kind == .assignment }
        XCTAssertEqual(assignments.count, 1)
        let assignment = try XCTUnwrap(assignments.first)
        XCTAssertEqual(assignment.state, .completed)
        XCTAssertEqual(try service.listTasks(in: assistant, taskID: assignment.id).first?.state, .completed)
        XCTAssertEqual(sessions.conversation(assignment.recipient)?.title, "Reviewer")
        sessions.setDraft("Unsent note", in: assignment.recipient)
        let followup = try service.submit(.message, id: UUID(), sender: assistant, turn: UUID(), to: assignment.id,
                                          name: nil, text: "Check the new appendix", references: [])
        let reply = try await service.wait(in: assistant, sources: [assignment.id], all: false, includeResult: true)
        XCTAssertEqual(reply.map(\.messageID), [followup.id])
        XCTAssertEqual(reply.first?.text, "Done")
        XCTAssertEqual(sessions.conversation(assignment.recipient)?.draft, "Unsent note")
        _ = try await send("Find the library hours", in: assistant, using: model)
        _ = try await send("Shorten the appendix", in: assistant, using: model)
        let outgoing = try service.items().filter { $0.sender == assistant }
        let tasks = outgoing.filter { $0.kind == .assignment }
        XCTAssertEqual(tasks.count, 2)
        XCTAssertEqual(Set(tasks.map(\.recipient)).count, 2)
        let edit = try XCTUnwrap(outgoing.last)
        XCTAssertEqual(edit.kind, .message)
        XCTAssertEqual(edit.taskID, assignment.id)
        XCTAssertEqual(edit.recipient, assignment.recipient)
        XCTAssertEqual(edit.state, .completed)
        let reopened = CollaborationService(file: documents.appendingPathComponent("collaboration.json"))
        let recent = try reopened.listTasks(in: assistant)
        XCTAssertEqual(recent.map(\.taskID), tasks.map(\.id))
        XCTAssertEqual(recent.first?.latestMessage?.messageID, edit.id)
        let accepted = try service.items().map(\.id)
        _ = try await send(localRequest, in: assistant, using: model)
        let localFile = try sessions.workspaceDirectory(assistant).appendingPathComponent("appendix.md")
        XCTAssertEqual(try String(contentsOf: localFile, encoding: .utf8), "Revised appendix")
        XCTAssertEqual(try service.items().map(\.id), accepted)
        plugins.setEnabled(false, id: "personal-assistant")
        _ = try await send("Check disabled plugin", in: assistant, using: model)
        plugins.setEnabled(true, id: "personal-assistant")
        let requester = assignment.recipient
        let delegated = try service.submit(.assignment, id: UUID(), sender: requester, turn: UUID(), to: assistant,
                                           name: nil, text: "Another assistant acting as a reviewer", references: [])
        let review = try await service.wait(in: requester, sources: [delegated.id], all: false, includeResult: true)
        XCTAssertEqual(review.map(\.kind), ["completed"])
        let revision = try service.submit(.message, id: UUID(), sender: requester, turn: UUID(), to: delegated.id,
                                          name: nil, text: "Revise as the reviewer", references: [])
        let revised = try await service.wait(in: requester, sources: [revision.id], all: false, includeResult: true)
        XCTAssertEqual(revised.map(\.messageID), [revision.id])
        let restored = ConversationStore(directory: documents)
        XCTAssertEqual(restored.conversation(assistant)?.agentDefinitionID, definition.id)
        XCTAssertNil(restored.conversation(assignment.recipient)?.agentDefinitionID)
    }

    func testPinnedAssistantKeepsOneIdentityAcrossTogglesAndRestarts() throws {
        let documents = try directory()
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let agent = "personal-assistant/assistant"
        var older = AgentConversation(title: "Earlier chat", mode: .live, agentDefinitionID: agent)
        older.messages = [ChatMessage(role: .user, text: "Earlier history")]
        var latest = AgentConversation(title: "Last request", mode: .live, agentDefinitionID: agent)
        latest.updatedAt = older.updatedAt.addingTimeInterval(1)
        latest.messages = [ChatMessage(role: .user, text: "Recent history")]
        try ConversationJournal.install([older, latest], in: documents)
        func load() -> AgentViewModel {
            let collaboration = CollaborationService()
            let plugins = PluginStore(installed: [PersonalAssistantPlugin.registration(collaboration: collaboration)],
                                      defaults: defaults, collaboration: collaboration)
            return AgentViewModel(sessions: .init(directory: documents), loadPersistentState: false, pluginStore: plugins)
        }
        let model = load(), sessions = model.sessions, plugins = model.pluginStore
        XCTAssertTrue(plugins.pinnedConversations.isEmpty)
        plugins.setEnabled(true, id: "personal-assistant")
        let entry = try XCTUnwrap(plugins.pinnedConversations.first)
        XCTAssertEqual(entry.id, latest.id)
        XCTAssertEqual(sessions.openPinnedConversation(entry.id), latest.id)
        XCTAssertEqual(sessions.conversation(latest.id)?.messages.first?.text, "Recent history")
        let earlier = try XCTUnwrap(sessions.conversation(older.id))
        XCTAssertNil(earlier.agentDefinitionID)
        XCTAssertEqual(earlier.title, "Earlier chat")
        XCTAssertEqual(earlier.messages.first?.text, "Earlier history")
        sessions.rename("Changed", in: latest.id)
        XCTAssertEqual(sessions.conversation(latest.id)?.title, entry.title)
        XCTAssertNil(sessions.conversation(model.createConversationDraft(mode: .live))?.agentDefinitionID)
        plugins.setEnabled(false, id: "personal-assistant")
        XCTAssertTrue(plugins.pinnedConversations.isEmpty)
        plugins.setEnabled(true, id: "personal-assistant")
        let reopened = load()
        XCTAssertEqual(reopened.pluginStore.pinnedConversations.map(\.id), [latest.id])
        XCTAssertEqual(reopened.sessions.conversations.filter { $0.agentDefinitionID == agent }.map(\.id), [latest.id])
        reopened.sessions.delete(latest.id)
        let empty = try XCTUnwrap(reopened.pluginStore.pinnedConversations.first)
        XCTAssertNotEqual(empty.id, latest.id)
        XCTAssertEqual(reopened.sessions.openPinnedConversation(empty.id), empty.id)
        XCTAssertEqual(reopened.sessions.openPinnedConversation(empty.id), empty.id)
        XCTAssertEqual(reopened.sessions.conversation(empty.id)?.messages.count, 0)
        _ = reopened.sessions.begin(in: empty.id, query: "First request")
        XCTAssertEqual(reopened.sessions.conversation(empty.id)?.title, entry.title)
        XCTAssertNil(reopened.sessions.conversation(older.id)?.agentDefinitionID)
    }

    func testWorkerReportingToAUserTurnCanFinishWithoutAnAcknowledgement() async throws {
        for waitForFinal in [false, true] {
            try await verifyReportedFeedback(waitForFinal: waitForFinal)
        }
    }

    private func verifyReportedFeedback(waitForFinal: Bool) async throws {
        let documents = try directory()
        let sessions = ConversationStore(directory: documents)
        let file = documents.appendingPathComponent("collaboration.json")
        let service = CollaborationService(file: file)
        let plugins = PluginStore(installed: [PersonalAssistantPlugin.registration(collaboration: service)],
                                  defaults: nil, collaboration: service)
        plugins.setEnabled(true, id: "personal-assistant")
        plugins.registerConversations(in: sessions)
        let assistant = try XCTUnwrap(plugins.pinnedConversations.first?.id)
        let source = try sessions.workspaceDirectory(assistant).appendingPathComponent("my report.md")
        try "Reviewed draft".write(to: source, atomically: true, encoding: .utf8)
        let sharedPath = AppFileReference.portable(source.path)
        let previousID = UUID().uuidString
        let previousPath = "/var/mobile/Containers/Data/Application/" + previousID + "/Documents/memories/MEMORY.md"
        let memoryPath = "~/Documents/memories/MEMORY.md"
        let link = "https://example.invalid/reports/current"
        let provider = PluginFixtureProvider { request in
            let messages = fixtureMessages(request)
            let prompt = try XCTUnwrap(messages.last { $0.role == .user }?.content)
            let results = messages.filter { $0.role == .tool }.map(\.content)
            func call(_ name: String, _ args: [String: Any]) throws -> [ModelToolCall] {
                let data = try JSONSerialization.data(withJSONObject: args)
                return [.init(id: "step-\(results.count)", name: name, arguments: String(decoding: data, as: UTF8.self))]
            }
            func receipt(_ key: String) throws -> String {
                let last = try XCTUnwrap(results.last)
                return try XCTUnwrap(JSONDecoder().decode([String: String].self, from: Data(last.utf8))[key])
            }
            if request.tools.contains(where: { $0.name == "assign_task" }) {
                switch results.count {
                case 0: return try call("assign_task", ["prompt": "Review the draft. Index: " + previousPath,
                                                       "references": ["./my report.md"]])
                case 1: return try call("wait_for_updates", ["from": [try receipt("task_id")]])
                case 2:
                    XCTAssertTrue(results.last?.contains("Review complete") == true)
                    XCTAssertTrue(results.last?.contains(memoryPath) == true)
                    if waitForFinal {
                        let assignment = try JSONDecoder().decode([String: String].self, from: Data(results[0].utf8))
                        return try call("wait_for_updates", ["from": [try XCTUnwrap(assignment["task_id"])]])
                    }
                    return []
                default:
                    XCTAssertTrue(results.last?.contains("completed") == true)
                    return []
                }
            }
            XCTAssertFalse(prompt.contains(previousID))
            XCTAssertTrue(prompt.contains(memoryPath))
            XCTAssertTrue(prompt.contains(sharedPath))
            switch results.count {
            case 0: return try call("read", ["file_path": sharedPath])
            case 1:
                XCTAssertTrue(results[0].contains("Reviewed draft"))
                return try call("send_message", ["to": assistant.uuidString, "message": "Review complete. /private" + previousPath,
                                                 "references": [source.absoluteString, link, "result:summary"]])
            case 2: return try call("wait_for_updates", ["from": [try receipt("message_id")]])
            default:
                XCTAssertTrue(results.last?.contains(waitForFinal ? "recipient_waiting" : "recipient_finished") == true)
                return []
            }
        }
        let model = AgentViewModel(sessions: sessions, loadPersistentState: false,
            runServices: .init(provider: provider, bridge: UnavailableBridge()), pluginStore: plugins)
        model.selectConversation(assistant)
        let visitWorker = sessions.$activeRuns
            .compactMap { runs in runs.keys.first { $0 != assistant } }
            .first()
            .sink { model.selectConversation($0) }
        var destinations: [UUID] = []
        let navigation = model.$activityNavigation.compactMap { $0?.route.sessionID }
            .sink { destinations.append($0) }
        defer { visitWorker.cancel(); navigation.cancel() }
        _ = try await send("Review the draft", in: assistant, using: model)
        let work = try XCTUnwrap(service.items().first { $0.kind == .assignment })
        let worker = model.executionModel(for: work.recipient)
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while worker.running || worker.stopping {
            if ContinuousClock.now >= deadline { worker.stop(); throw AppError.timeout }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(sessions.conversation(work.recipient)?.phase, .completed)
        XCTAssertEqual(model.selectedConversationID, work.recipient)
        XCTAssertTrue(destinations.isEmpty, "Feedback and completion must preserve the open worker conversation")
        let records = try CollaborationService(file: file).items()
        XCTAssertEqual(records.first { $0.id == work.id }?.state, .completed)
        let report = try XCTUnwrap(records.first { $0.kind == .message })
        XCTAssertEqual(report.state, .delivered)
        XCTAssertEqual(report.references, [sharedPath, link, "result:summary"])
        XCTAssertEqual(work.references, [sharedPath])
        XCTAssertTrue(sharedPath.hasPrefix("~/"))
        let persisted = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(persisted.contains(previousID))
    }

    func testCollaborationRecoversQueuedWorkAndNeverReplaysClaimedWork() async throws {
        let root = try directory()
        let file = root.appendingPathComponent("collaboration.json")
        let sessions = ConversationStore(directory: root)
        let sender = sessions.create(mode: .live)
        let firstStore = CollaborationService(file: file)
        let interrupted = try firstStore.submit(.assignment, id: UUID(), sender: sender, turn: UUID(), to: nil,
                                                name: nil, text: "Already dispatched", references: [])
        try firstStore.mark(interrupted.id, state: .running)
        try firstStore.reportAttention("Review the action", for: interrupted.id)
        let attention = try await firstStore.wait(in: sender, sources: [interrupted.id], all: true, includeResult: false)
        XCTAssertEqual(attention.map(\.kind), ["needs_attention"])
        let finishedSession = sessions.create(mode: .live)
        firstStore.sessionExists = { sessions.conversation($0) != nil }
        let finished = try firstStore.submit(.assignment, id: UUID(), sender: sender, turn: UUID(), to: finishedSession,
                                             name: nil, text: "Finished before process exit", references: [])
        try firstStore.mark(finished.id, state: .running)
        let journal = try sessions.usageStore(for: finishedSession)
        let revision = try journal.loadContextSync(finishedSession).revision
        let output = try journal.appendSync(.init(sessionID: finishedSession, turnID: finished.id, kind: .modelOutput,
            displayItems: [.init(turnID: finished.id, role: "assistant", text: "Saved answer")]), expecting: revision)
        _ = try journal.appendSync(.init(sessionID: finishedSession, turnID: finished.id, kind: .turnEnded), expecting: output.revision)
        let queued = try firstStore.submit(.assignment, id: UUID(), sender: sender, turn: UUID(), to: nil,
                                           name: nil, text: "Queued work", references: [])
        let duplicate = try firstStore.submit(.assignment, id: queued.id, sender: sender, turn: queued.senderTurn,
                                              to: nil, name: nil, text: queued.text, references: [])
        XCTAssertEqual(duplicate.recipient, queued.recipient)
        let next = try firstStore.submit(.message, id: UUID(), sender: sender, turn: UUID(), to: queued.recipient,
                                         name: nil, text: "Follow-up in order", references: [])
        // A queue written by a previous installation may still contain its data container ID.
        var saved = try JSONDecoder().decode([CollaborationWork].self, from: Data(contentsOf: file))
        for index in saved.indices { saved[index].updatedAt = nil }
        let legacy = "/private/var/mobile/Containers/Data/Application/" + UUID().uuidString + "/Documents/memories/MEMORY.md"
        let position = try XCTUnwrap(saved.firstIndex { $0.id == queued.id })
        saved[position].text += " " + legacy
        saved[position].references = [legacy]
        try JSONEncoder().encode(saved).write(to: file)
        let service = CollaborationService(file: file)
        XCTAssertEqual(try service.listTasks(in: sender).map(\.taskID), [queued.id, finished.id, interrupted.id])
        let plugins = PluginStore(installed: [PersonalAssistantPlugin.registration(collaboration: service)],
                                  defaults: nil, collaboration: service)
        let provider = PluginFixtureProvider { request in
            let inputs = fixtureMessages(request).filter { $0.role == .user }.map(\.content)
            XCTAssertTrue(inputs.first?.contains("Queued work") == true)
            XCTAssertTrue(inputs.first?.contains("Shared references:\n~/Documents/memories/MEMORY.md") == true)
            XCTAssertFalse(inputs.contains { $0.contains(legacy) })
            if inputs.count == 2 { XCTAssertTrue(inputs.last?.contains("Follow-up in order") == true) }
            XCTAssertFalse(request.tools.contains { $0.name == "assign_task" })
            return []
        }
        let model = AgentViewModel(sessions: sessions, loadPersistentState: false,
            runServices: .init(provider: provider, bridge: UnavailableBridge()), pluginStore: plugins)
        model.setForeground(true)
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while try service.items().contains(where: { $0.id == interrupted.id && $0.state == .running }) {
            if ContinuousClock.now >= deadline { throw AppError.timeout }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(sessions.conversation(queued.recipient))
        plugins.setEnabled(true, id: "personal-assistant")
        while try service.items().contains(where: { !$0.state.hasResult }) {
            if ContinuousClock.now >= deadline { throw AppError.timeout }
            try await Task.sleep(for: .milliseconds(20))
        }
        let outcomes = try await service.wait(in: sender, sources: [interrupted.id, queued.id, finished.id, next.id], all: true, includeResult: true)
        XCTAssertEqual(Set(outcomes.map(\.kind)), ["completed", "interrupted"])
        XCTAssertEqual(outcomes.first { $0.turnID == finished.id }?.text, "Saved answer")
        XCTAssertNil(sessions.conversation(interrupted.recipient))
        XCTAssertEqual(sessions.conversation(queued.recipient)?.messages.filter { $0.role == .user }.count, 2)
        XCTAssertEqual(try service.listTasks(in: sender, taskID: interrupted.id).first?.state, .interrupted)
        XCTAssertEqual(try service.listTasks(in: queued.recipient).map(\.taskID), [queued.id])
        sessions.delete(finishedSession)
        XCTAssertTrue(try service.listTasks(in: sender, taskID: finished.id).isEmpty)
    }

    func testTaskQueriesKeepAssignmentsSeparateAndFeedbackUnread() async throws {
        let file = try directory().appendingPathComponent("collaboration.json")
        let service = CollaborationService(file: file)
        let sender = UUID(), other = UUID()
        let goal = "Review the appendix. " + String(repeating: "Reference material. ", count: 40)
        let first = try service.submit(.assignment, id: UUID(), sender: sender, turn: UUID(), to: nil,
                                       name: nil, text: goal, references: [])
        let recipient = first.recipient
        service.sessionExists = { $0 == recipient || $0 == other }
        let second = try service.submit(.assignment, id: UUID(), sender: sender, turn: UUID(), to: recipient,
                                        name: nil, text: "Check the bibliography", references: [])
        XCTAssertEqual(try service.listTasks(in: sender).map(\.taskID), [second.id, first.id])
        XCTAssertNotEqual(try service.listTasks(in: sender).last?.goal, goal)
        try service.mark(first.id, state: .running)
        XCTAssertEqual(try service.listTasks(in: sender).map(\.taskID), [first.id, second.id])
        let followUp = try service.submit(.message, id: UUID(), sender: sender, turn: UUID(), to: first.id,
                                          name: nil, text: "Revise the appendix", references: [])
        XCTAssertEqual(try service.listTasks(in: sender, taskID: first.id).first?.state, .running)
        try service.mark(first.id, state: .completed, result: "Reviewed")
        XCTAssertEqual(try service.listTasks(in: sender, taskID: first.id).first?.state, .queued)
        try service.mark(followUp.id, state: .running)
        let progress = try service.submit(.message, id: UUID(), sender: recipient, turn: followUp.id, to: first.id,
                                          name: nil, text: "Checking the figures", references: [])
        _ = try service.submit(.message, id: UUID(), sender: recipient, turn: followUp.id, to: other,
                               name: nil, text: "A separate conversation", references: [])

        let before = try Data(contentsOf: file)
        let reopened = CollaborationService(file: file)
        let task = try XCTUnwrap(reopened.listTasks(in: sender, taskID: first.id).first)
        XCTAssertEqual(task.role, "assigner")
        XCTAssertEqual(task.goal, first.text)
        XCTAssertEqual(task.state, .running)
        XCTAssertEqual(task.latestMessage?.messageID, progress.id)
        XCTAssertEqual(task.latestMessage?.direction, "received")
        let received = try XCTUnwrap(reopened.listTasks(in: recipient, taskID: first.id).first)
        XCTAssertEqual(received.role, "assignee")
        XCTAssertEqual(received.latestMessage?.direction, "sent")
        XCTAssertEqual(received.latestMessage?.text, progress.text)
        XCTAssertTrue(try reopened.listTasks(in: other).isEmpty)
        XCTAssertTrue(try reopened.listTasks(in: other, taskID: first.id).isEmpty)
        XCTAssertEqual(try Data(contentsOf: file), before)
        _ = try XCTUnwrap(reopened.items().first { $0.id == progress.id && $0.state == .queued })
        let feedback = try await reopened.wait(in: sender, sources: [progress.id], all: false, includeResult: false)
        XCTAssertEqual(feedback.map(\.text), [progress.text])
        for index in 1...20 {
            _ = try reopened.submit(.assignment, id: UUID(), sender: sender, turn: UUID(), to: nil,
                                    name: nil, text: "Later task \(index)", references: [])
        }
        XCTAssertFalse(try reopened.listTasks(in: sender).contains { $0.taskID == first.id })
        XCTAssertEqual(try reopened.listTasks(in: sender, taskID: first.id).first?.goal, goal)
    }

    func testEnabledPluginsSupplySkillsToolsAndHooksToTheSameTurn() async throws {
        let skill = try directory()
        try "---\nname: Fixture Guide\ndescription: Plugin resource\n---\nFixture instructions".write(
            to: skill.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        let suite = UUID().uuidString, defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let tool = ClosureTool(descriptor: .init(name: "fixture_tool", description: "Return the fixture value",
            parameters: DeviceTool.schema([:], required: []), effect: .localMutation)) { _, context in
            try await context.checkCancellation()
            return .init(content: "plugin result")
        }
        let duplicate = ClosureTool(descriptor: .init(name: "load_skill", description: "Duplicate name",
            parameters: DeviceTool.schema([:], required: []))) { _, _ in
            XCTFail("A plugin replaced the host's skill loader")
            return .init(content: "")
        }
        let installed = [
            NativePlugin(id: "fixture", name: "Fixture", description: "", implementation:
                FixturePlugin(tools: [tool, duplicate], skillDirectories: [skill], instructions: "Fixture guidance")),
            NativePlugin(id: "other", name: "Other", description: "", implementation:
                FixturePlugin(instructions: "Independent guidance"))
        ]
        let store = PluginStore(installed: installed, defaults: defaults)
        XCTAssertTrue(store.enabledIDs.isEmpty)
        store.setEnabled(true, id: "fixture")
        store.setEnabled(true, id: "other")
        let restored = PluginStore(installed: installed, defaults: defaults)
        XCTAssertEqual(restored.enabledIDs, ["fixture", "other"])
        let provider = PluginFixtureProvider { request in
            let instructions = request.instructions ?? ""
            XCTAssertTrue(instructions.contains("Independent guidance"))
            let enabled = request.tools.contains { $0.name == "fixture_tool" }
            XCTAssertEqual(instructions.contains("Fixture guidance"), enabled)
            XCTAssertEqual(instructions.contains("Fixture Guide"), enabled)
            if enabled && !fixtureMessages(request).contains(where: { $0.role == .tool }) {
                return [.init(id: "load", name: "load_skill", arguments: #"{"name":"Fixture Guide"}"#),
                        .init(id: "invoke", name: "fixture_tool", arguments: "{}")]
            }
            return []
        }
        let model = AgentViewModel(sessions: .init(inMemory: true), loadPersistentState: false,
            runServices: .init(provider: provider, bridge: UnavailableBridge()), pluginStore: restored)
        let first = try await send("Run the plugin", using: model)
        let results = first.messages.compactMap(\.tool)
        XCTAssertEqual(results.map(\.name), ["load_skill", "fixture_tool"])
        XCTAssertTrue(results.first?.result.contains("Fixture instructions") == true)
        XCTAssertEqual(results.last?.result, "plugin result")
        XCTAssertTrue(model.approvalRecords.records.contains { $0.callID == "invoke" && $0.state == .finished })
        restored.setEnabled(false, id: "fixture")
        XCTAssertThrowsError(try SkillCatalog(store: model.skills, pluginDirectories: restored.host.skillDirectories).load(named: "Fixture Guide"))
        let next = try await send("Another turn", using: model)
        XCTAssertTrue(next.messages.compactMap(\.tool).isEmpty)
        XCTAssertEqual(PluginStore(installed: installed, defaults: defaults).enabledIDs, ["other"])
    }

    func testMemoryConsolidatesCompletedTurnsAndReadsMarkdownAcrossConversations() async throws {
        let documents = try directory()
        let registration = MemoryPlugin.registration(in: documents)
        let implementation = try XCTUnwrap(registration.implementation as? MemoryPlugin)
        let collaboration = CollaborationService()
        let store = PluginStore(installed: [registration, PersonalAssistantPlugin.registration(collaboration: collaboration)],
                                defaults: nil, collaboration: collaboration)
        let root = documents.appendingPathComponent("memories", isDirectory: true)
        let index = root.appendingPathComponent("MEMORY.md")
        let memoryPath = AppFileReference.portable(index.path)
        XCTAssertTrue(memoryPath.hasPrefix("~/"))
        let provider = PluginFixtureProvider(calls: { request in
            let messages = fixtureMessages(request)
            let prompt = messages.last { $0.role == .user }?.content.components(separatedBy: "\n\n").last
            XCTAssertFalse(request.tools.contains { $0.name.hasPrefix("memory_") })
            XCTAssertFalse(request.instructions?.contains(index.path) == true)
            if prompt == "Disabled" { XCTAssertFalse(request.instructions?.contains(memoryPath) == true) }
            guard prompt == "Recall" || prompt == "Inspect memory" else { return [] }
            guard request.instructions?.contains(memoryPath) == true else {
                XCTFail("Memory lookup needs a readable index in this turn")
                return []
            }
            let results = messages.filter { $0.role == .tool }
            if results.count > 1 {
                XCTAssertTrue(results[1].content.contains("I prefer green ink"))
                return []
            }
            var path = memoryPath
            if let summary = results.first {
                let content = try XCTUnwrap((try JSONSerialization.jsonObject(with: Data(summary.content.utf8)) as? [String: Any])?["content"] as? String)
                if prompt == "Inspect memory" {
                    XCTAssertFalse(content.contains("](entries/"))
                    return []
                }
                let reference = try XCTUnwrap(content.range(of: #"entries/[a-f0-9]+\.md"#, options: .regularExpression))
                path = (memoryPath as NSString).deletingLastPathComponent + "/" + String(content[reference])
            }
            let args = try JSONEncoder().encode(["file_path": path])
            return [.init(id: "read-\(results.count)", name: "read", arguments: String(decoding: args, as: UTF8.self))]
        }, summary: { request in
            XCTAssertTrue(request.tools.isEmpty)
            let input = try XCTUnwrap(fixtureMessages(request).last?.content)
            let source = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: Any])
            switch source["user"] as? String {
            case "Green, temporary extra text":
                return #"{"updates":[{"topic":"Ink","summary":"Green ink","detail":"I prefer green ink for drawings."}]}"#
            case "Change to blue":
                XCTAssertTrue((source["existing"] as? String)?.contains("[Ink]") == true)
                return "```json\n" + #"{"updates":[{"topic":"Ink","summary":"Blue ink","detail":"I now prefer blue ink for drawings."}]}"# + "\n```"
            case "Inspect memory", "Recall": return #"{"updates":[]}"#
            case "Malformed response": return "invalid"
            default: XCTFail("Disabled memory made an inference"); return ""
            }
        })
        let model = AgentViewModel(sessions: .init(directory: documents), loadPersistentState: false,
            runServices: .init(provider: provider, bridge: UnavailableBridge()), pluginStore: store)
        XCTAssertTrue(store.pluginsWithSettings.isEmpty)
        store.setEnabled(true, id: "memory")
        XCTAssertEqual(store.pluginsWithSettings.flatMap(\.settingsPages).map(\.id), ["files"])
        let initialFiles = try await implementation.memory.files()
        XCTAssertTrue(initialFiles.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        let empty = try await send("Inspect memory", using: model)
        XCTAssertEqual(empty.messages.compactMap(\.tool).map(\.name), ["read"])
        _ = try await send("Green, temporary extra text", using: model)
        await implementation.memory.waitForPendingWrites()
        let original = try String(contentsOf: index, encoding: .utf8)
        XCTAssertTrue(original.contains("Green ink"))
        XCTAssertFalse(original.contains("temporary extra text"))
        let files = try await implementation.memory.files()
        XCTAssertEqual(files.map(\.title), [String(localized: "Index"), "Ink"])
        let indexFile = try XCTUnwrap(files.first)
        let topicFile = try XCTUnwrap(files.last)
        let displayedIndex = try await implementation.memory.contents(of: indexFile)
        XCTAssertEqual(displayedIndex, original)
        let displayedTopic = try await implementation.memory.contents(of: topicFile)
        XCTAssertEqual(displayedTopic, "# Ink\n\nGreen ink\n\nI prefer green ink for drawings.\n")
        let previous = root.appendingPathComponent("memory_summary.md")
        try FileManager.default.moveItem(at: index, to: previous)
        let reopened = MarkdownMemory(directory: root)
        let migrated = await reopened.indexForReading()
        XCTAssertEqual(migrated, index)
        XCTAssertFalse(FileManager.default.fileExists(atPath: previous.path))
        XCTAssertEqual(try String(contentsOf: index, encoding: .utf8), original)
        // The summary is derived from the detailed files and can be recovered.
        try FileManager.default.removeItem(at: index)
        let recalled = try await send("Recall", using: model)
        XCTAssertEqual(recalled.messages.compactMap(\.tool).map(\.name), ["read", "read"])
        store.setEnabled(true, id: "personal-assistant")
        let work = try collaboration.submit(.assignment, id: UUID(), sender: recalled.id, turn: UUID(), to: nil,
                                            name: nil, text: "Recall", references: [])
        let feedback = try await collaboration.wait(in: recalled.id, sources: [work.id], all: false, includeResult: false)
        XCTAssertEqual(feedback.map(\.kind), ["completed"])
        XCTAssertEqual(model.sessions.conversation(work.recipient)?.messages.compactMap(\.tool).map(\.name), ["read", "read"])
        _ = try await send("Change to blue", using: model)
        await implementation.memory.waitForPendingWrites()
        let updated = try String(contentsOf: index, encoding: .utf8)
        XCTAssertTrue(updated.contains("Blue ink"))
        XCTAssertFalse(updated.contains("Green ink"))
        let revisedTopic = try await implementation.memory.contents(of: topicFile)
        XCTAssertTrue(revisedTopic.contains("I now prefer blue ink for drawings."))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("entries").path).count, 1)
        _ = try await send("Malformed response", using: model)
        await implementation.memory.waitForPendingWrites()
        store.setEnabled(false, id: "memory")
        XCTAssertTrue(store.pluginsWithSettings.isEmpty)
        _ = try await send("Disabled", using: model)
        await implementation.memory.waitForPendingWrites()
        XCTAssertEqual(try String(contentsOf: index, encoding: .utf8), updated)
    }
}

private struct FixturePlugin: AgentPlugin {
    var tools: [any AgentTool] = []
    var skillDirectories: [URL] = []
    let instructions: String
    func registerHooks(in hooks: inout AgentHooks) {
        hooks.userPromptSubmit.register { context, _ in
            await context.addTurnInstructions(instructions)
            return nil
        }
    }
}

private struct PluginFixtureProvider: ModelProvider {
    static let name = "plugin-fixture"
    let configuration = ProviderConfiguration(name: name, baseURL: URL(string: "https://fixture.invalid")!, defaultModel: "fixture")
    let calls: @Sendable (ModelRequest) throws -> [ModelToolCall]
    var summary: @Sendable (ModelRequest) throws -> String = { _ in throw ModelError.interrupted }

    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
        AsyncThrowingStream { continuation in
            do {
                let calls = try calls(request)
                continuation.yield(.terminal(.init(text: calls.isEmpty ? "Done" : "", toolCalls: calls, request: request, providerName: Self.name)))
                continuation.finish()
            } catch { continuation.finish(throwing: error) }
        }
    }
    func complete(_ request: ModelRequest) async throws -> ModelResponse {
        .init(text: try summary(request), request: request, providerName: Self.name)
    }
}
