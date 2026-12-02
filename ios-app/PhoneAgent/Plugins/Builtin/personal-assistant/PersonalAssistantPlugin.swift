import AgentKit
import Foundation

struct PersonalAssistantPlugin: AgentPlugin {
    let collaboration: CollaborationService
    private static let agentID = "personal-assistant/assistant"
    private static var name: String { String(localized: "Personal Assistant") }
    private static var summary: String { String(localized: "Assign tasks to collaborators and collect their results.") }

    var agents: [AgentDefinition] {
        guard let url = Bundle.main.url(forResource: "AGENT", withExtension: "md", subdirectory: "PersonalAssistant.bundle"),
              let instructions = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return [AgentDefinition(id: Self.agentID, name: Self.name, summary: Self.summary,
                                instructions: instructions) { origin in
            origin == nil ? [CollaborationTool(action: .assign, service: collaboration)] : []
        }]
    }

    static func registration(collaboration: CollaborationService) -> NativePlugin {
        NativePlugin(id: "personal-assistant", name: name, description: summary,
                     implementation: Self(collaboration: collaboration),
                     pinnedConversation: PinnedConversation(agentDefinitionID: agentID, title: name))
    }

    var tools: [any AgentTool] {
        [CollaborationTool(action: .list, service: collaboration), CollaborationTool(action: .send, service: collaboration),
         CollaborationTool(action: .wait, service: collaboration)]
    }
}
