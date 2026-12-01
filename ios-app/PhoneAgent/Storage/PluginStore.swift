import AgentKit
import Combine
import Foundation

struct NativePlugin: Identifiable {
    let id: String
    let name: String
    let description: String
    let implementation: any AgentPlugin
}

@MainActor final class PluginStore: ObservableObject {
    let installed: [NativePlugin]
    @Published private(set) var enabledIDs: Set<String>
    private(set) var host: AgentPluginHost
    private let base: AgentPluginHost
    private let defaults: UserDefaults?
    private var active: [String: AgentPluginHost] = [:]
    private static let key = "enabledNativePluginIDs"

    init(installed: [NativePlugin], defaults: UserDefaults?, base: AgentPluginHost = .init()) {
        self.installed = installed
        self.defaults = defaults
        self.base = base
        self.host = base
        enabledIDs = Set(defaults?.stringArray(forKey: Self.key) ?? [])
        rebuildHost()
    }

    static func builtIn(persistent: Bool, base: AgentPluginHost) -> PluginStore {
        let root = persistent ? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            : FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        return PluginStore(installed: [MemoryPlugin.registration(in: root)], defaults: persistent ? .standard : nil, base: base)
    }

    func setEnabled(_ enabled: Bool, id: String) {
        if enabled { enabledIDs.insert(id) } else { enabledIDs.remove(id) }
        defaults?.set(enabledIDs.sorted(), forKey: Self.key)
        rebuildHost()
    }

    private func rebuildHost() {
        active = active.filter { enabledIDs.contains($0.key) }
        for plugin in installed where enabledIDs.contains(plugin.id) && active[plugin.id] == nil {
            active[plugin.id] = AgentPluginHost(plugins: [plugin.implementation])
        }
        host = AgentPluginHost(combining: [base] + installed.compactMap { active[$0.id] })
    }
}
