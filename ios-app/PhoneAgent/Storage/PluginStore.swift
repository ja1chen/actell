import AgentKit
import Foundation
import SwiftUI

struct PinnedConversation: Identifiable {
    var id = UUID()
    let agentDefinitionID: String
    let title: String
    var toolbar: PluginConversationToolbar? = nil
}

struct PluginConversationToolbarContext {
    let phase: RunPhase
    let activity: AgentActivityAttributes.ContentState?
    let awaitingConfirmation: Bool
}

struct PluginConversationToolbar {
    var scrollEdgeStyle: ScrollEdgeEffectStyle? = nil
    let title: @MainActor @Sendable (PluginConversationToolbarContext) -> AnyView
}

struct NativePlugin: Identifiable {
    let id: String
    let name: String
    let description: String
    let implementation: any AgentPlugin
    var pinnedConversation: PinnedConversation? = nil
    var settingsPages: [PluginSettingsPage] = []
}

struct PluginSettingsPage: Identifiable {
    let id: String
    let title: String
    let systemImage: String
    let destination: @MainActor () -> any View
}

@MainActor final class PluginStore: ObservableObject {
    let installed: [NativePlugin]
    let collaboration: CollaborationService
    @Published private(set) var enabledIDs: Set<String>
    private(set) var host: AgentPluginHost
    private let base: AgentPluginHost
    private let defaults: UserDefaults?
    private var active: [String: AgentPluginHost] = [:]
    private weak var sessions: ConversationStore?
    @Published private var entries: [String: PinnedConversation] = [:]
    private static let key = "enabledNativePluginIDs"
    var collaborationEnabled: Bool { host.tools.contains { $0 is CollaborationTool } }
    var pinnedConversations: [PinnedConversation] {
        installed.filter { enabledIDs.contains($0.id) }.compactMap { entries[$0.id] }
    }
    var pluginsWithSettings: [NativePlugin] {
        installed.filter { enabledIDs.contains($0.id) && !$0.settingsPages.isEmpty }
    }

    init(installed: [NativePlugin], defaults: UserDefaults?, base: AgentPluginHost = .init(), collaboration: CollaborationService = .init()) {
        self.installed = installed
        self.collaboration = collaboration
        self.defaults = defaults
        self.base = base
        self.host = base
        enabledIDs = Set(defaults?.stringArray(forKey: Self.key) ?? [])
        rebuildHost()
    }

    static func builtIn(persistent: Bool, base: AgentPluginHost) -> PluginStore {
        let root = persistent ? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            : FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let collaboration = CollaborationService(file: root.appendingPathComponent("collaboration/work.json"))
        return PluginStore(installed: [MemoryPlugin.registration(in: root), PersonalAssistantPlugin.registration(collaboration: collaboration)],
                           defaults: persistent ? .standard : nil, base: base, collaboration: collaboration)
    }

    func registerConversations(in sessions: ConversationStore) {
        self.sessions = sessions
        let history = sessions.conversations
        for plugin in installed {
            guard var entry = plugin.pinnedConversation else { continue }
            // Reuse the most recently used conversation that already had this identity.
            let key = "pinnedConversation." + plugin.id
            if let saved = defaults?.string(forKey: key).flatMap(UUID.init(uuidString:)) {
                entry.id = saved
            } else {
                let previous = history.filter { $0.agentDefinitionID == entry.agentDefinitionID }
                    .max { ($0.updatedAt, $0.id.uuidString) < ($1.updatedAt, $1.id.uuidString) }
                entry.id = previous?.id ?? entry.id
                defaults?.set(entry.id.uuidString, forKey: key)
            }
            entries[plugin.id] = entry
        }
        sessions.registerPinnedConversations(Array(entries.values))
        if sessions.storageReady {
            for entry in pinnedConversations { _ = sessions.openPinnedConversation(entry.id) }
        }
    }

    func conversationDeleted(_ id: UUID) {
        guard let (pluginID, current) = entries.first(where: { $0.value.id == id }) else { return }
        var next = current
        next.id = UUID()
        defaults?.set(next.id.uuidString, forKey: "pinnedConversation." + pluginID)
        entries[pluginID] = next
        sessions?.registerPinnedConversations(Array(entries.values))
    }

    func setEnabled(_ enabled: Bool, id: String) {
        let wasCollaborating = collaborationEnabled
        if enabled { enabledIDs.insert(id) } else { enabledIDs.remove(id) }
        defaults?.set(enabledIDs.sorted(), forKey: Self.key)
        rebuildHost()
        if enabled, let entry = entries[id], let sessions, sessions.storageReady { _ = sessions.openPinnedConversation(entry.id) }
        if !wasCollaborating && collaborationEnabled { collaboration.onQueued?() }
    }

    private func rebuildHost() {
        active = active.filter { enabledIDs.contains($0.key) }
        for plugin in installed where enabledIDs.contains(plugin.id) && active[plugin.id] == nil {
            active[plugin.id] = AgentPluginHost(plugins: [plugin.implementation])
        }
        host = AgentPluginHost(combining: [base] + installed.compactMap { active[$0.id] })
    }
}
