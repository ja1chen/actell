import AgentKit
import Foundation
import ProviderCore

struct CollaborationTool: AgentTool {
    enum Action: String { case assign = "assign_task", send = "send_message", wait = "wait_for_updates" }
    let action: Action
    let service: CollaborationService

    var descriptor: ToolDescriptor {
        let address = Self.property("string", "A conversation ID or a task ID you participate in.")
        let references: ProviderCore.JSONValue = .object(["type": .string("array"), "items": .object(["type": .string("string")]),
            "description": .string("Files or result handles to share. Give workspace files relative to your own working directory, e.g. ./report.md. The host makes these paths usable by the recipient. Preserve ~/ and bundle:/ references.")])
        switch action {
        case .assign:
            return .init(name: action.rawValue, description: "Start a worker to carry out the user's task, including a single short action or lookup. Return task_id and session_id immediately. Omit to for a new collaborator. Work for the same recipient runs in order.",
                parameters: Self.schema(["prompt": Self.property("string", "The goal, scope and expected deliverable."),
                    "to": address, "name": Self.property("string", "Name for a new collaborator."), "references": references],
                    required: ["prompt"]), effect: .localMutation)
        case .send:
            return .init(name: action.rawValue, description: "Send a question, progress update or follow-up to an existing collaborator and continue immediately. A receipt needs no acknowledgement. When finished, return your result in your final answer.",
                parameters: Self.schema(["to": address, "message": Self.property("string", "Question, reply, feedback or handoff."),
                    "references": references], required: ["to", "message"]), effect: .localMutation)
        case .wait:
            return .init(name: action.rawValue, description: "Wait only when your next step needs a reply or an outstanding result. A worker's final answer is delivered automatically. Any returns available updates. All waits for each source but returns early for messages, approval requests or failures. recipient_finished means the receiving turn ended. recipient_waiting means the recipient needs your result. Finish with the result or explain any missing input.",
                parameters: Self.schema(["from": .object(["type": .string("array"), "items": .object(["type": .string("string")]),
                    "description": .string("Task, conversation or message IDs. Use the new message_id for a follow-up reply. Omit to receive pending updates.")]),
                    "mode": .object(["type": .string("string"), "enum": .array([.string("any"), .string("all")])]),
                    "include_result": Self.property("boolean", "Return complete final answers instead of short excerpts.")]))
        }
    }

    private struct Arguments: Decodable {
        let prompt: String?
        let to: UUID?
        let name: String?
        let references: [String]?
        let message: String?
        let from: Set<UUID>?
        enum Mode: String, Decodable { case any, all }
        let mode: Mode?
        let include_result: Bool?
    }

    func execute(_ invocation: ToolInvocation, context: ToolExecutionContext) async throws -> ToolOutcome {
        let args: Arguments
        do { args = try JSONDecoder().decode(Arguments.self, from: Data(invocation.rawArguments.utf8)) }
        catch { return .init(kind: .validationFailed, content: String(localized: "Check the collaboration details and try again.")) }
        try await context.checkCancellation()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        do {
            let data: Data
            if action == .wait {
                let updates = try await service.wait(in: invocation.sessionID, turnID: invocation.turnID, sources: args.from ?? [],
                                                     all: args.mode == .all, includeResult: args.include_result ?? false)
                data = try encoder.encode(updates)
            } else {
                let text = (action == .assign ? args.prompt : args.message)?.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let text, !text.isEmpty else { throw AppError.invalid(String(localized: "Enter a task or message.")) }
                let work = try await service.submit(action == .assign ? .assignment : .message, id: invocation.displayItemID,
                    sender: invocation.sessionID, turn: invocation.turnID, to: args.to, name: args.name, text: text,
                    references: args.references ?? [])
                var receipt = ["session_id": work.recipient.uuidString, "state": work.state.rawValue]
                receipt[action == .assign ? "task_id" : "message_id"] = work.id.uuidString
                data = try encoder.encode(receipt)
            }
            return .init(content: String(decoding: data, as: UTF8.self))
        } catch let error as AppError {
            return .init(kind: .validationFailed, content: error.localizedDescription)
        }
    }
}
