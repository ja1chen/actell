import AgentKit
import Foundation
import SwiftUI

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
        let toolbar = PluginConversationToolbar(scrollEdgeStyle: .soft) { context in
            AnyView(PersonalAssistantToolbarTitle(context: context))
        }
        return NativePlugin(id: "personal-assistant", name: name, description: summary,
                            implementation: Self(collaboration: collaboration),
                            pinnedConversation: PinnedConversation(agentDefinitionID: agentID, title: name, toolbar: toolbar))
    }

    var tools: [any AgentTool] {
        [CollaborationTool(action: .list, service: collaboration), CollaborationTool(action: .send, service: collaboration),
         CollaborationTool(action: .wait, service: collaboration)]
    }
}

struct PersonalAssistantToolbarTitle: View {
    let context: PluginConversationToolbarContext
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    var body: some View {
        let compact = verticalSizeClass == .compact
        MascotView(state: Self.mascotState(for: context, scenePhase: scenePhase),
                   size: compact ? 36 : 60)
            .frame(height: compact ? 32 : 44, alignment: .top)
            .accessibilityLabel("Personal Assistant")
            .accessibilityIdentifier("personalAssistantMascot")
    }

    static func mascotState(for context: PluginConversationToolbarContext, scenePhase: ScenePhase) -> MascotState {
        if scenePhase != .active { return .standby }
        if context.awaitingConfirmation { return .confirming }
        if let activity = context.activity {
            switch activity.phase {
            case .working: return activity.operation == nil ? .thinking : .acting
            case .thinking, .approved: return .thinking
            case .executing: return .acting
            case .awaitingApproval: return .confirming
            case .completed: return .idle
            case .blocked, .interrupted: return .error
            case .stopped, .standby: return .standby
            }
        }
        switch context.phase {
        case .idle, .completed: return .idle
        case .running: return .thinking
        case .awaitingApproval: return .confirming
        case .blocked, .interrupted: return .error
        case .stopped: return .standby
        }
    }
}
