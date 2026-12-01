import SwiftUI

struct PluginsView: View {
    @ObservedObject var store: PluginStore

    var body: some View {
        Form {
            Section {
                ForEach(store.installed) { plugin in
                    Toggle(isOn: Binding(get: { store.enabledIDs.contains(plugin.id) },
                                         set: { store.setEnabled($0, id: plugin.id) })) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(plugin.name)
                            Text(plugin.description).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("enablePlugin-" + plugin.id)
                }
            } header: {
                Text(String(localized: "Built-in plugins"))
            } footer: {
                Text(String(localized: "Changes apply to new turns."))
            }
        }
        .navigationTitle(String(localized: "Plugins"))
        .navigationBarTitleDisplayMode(.inline)
    }
}
