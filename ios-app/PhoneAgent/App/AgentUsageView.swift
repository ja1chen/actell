import AgentKit
import SwiftUI

@MainActor struct ContextWindowUsage {
    let used: Int?
    let budget: Int
    private var fraction: Double? { used.map { Double($0) / Double(budget) } }
    private var value: String {
        fraction?.formatted(.percent.precision(.fractionLength(0...1))) ?? String(localized: "Unavailable")
    }

    func button(open: @escaping () -> Void) -> some View {
        Button(action: open) {
            ZStack {
                Circle().stroke(.secondary.opacity(0.3), lineWidth: 3)
                if let fraction {
                    Circle().trim(from: 0, to: min(1, fraction))
                        .stroke(.tint, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                } else {
                    Image(systemName: "questionmark").font(.system(size: 10, weight: .semibold))
                }
            }
            .frame(width: 17, height: 17).frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(String(localized: "Context window"))
        .accessibilityValue(value)
    }

    func details(close: @escaping () -> Void) -> some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent(String(localized: "Percentage used"), value: value)
                    LabeledContent(String(localized: "Used"), value: tokenCount(used))
                    LabeledContent(String(localized: "Window size"), value: tokenCount(budget))
                }
            }
            .navigationTitle(String(localized: "Context window"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button(String(localized: "Close")) { close() } }
        }
        .presentationDetents([.medium, .large])
    }
}

struct AgentUsageView: View {
    @ObservedObject var store: ConversationStore
    private struct Version: Hashable {
        let id: UUID
        let revision: Int
    }
    private struct Entry {
        let revision: Int
        let totals: ReportedTokenTotals?
    }
    @State private var entries: [UUID: Entry] = [:]

    var body: some View {
        let conversations = store.conversations.filter { $0.mode == .live }
        let versions = conversations.map { Version(id: $0.id, revision: store.usageRevisions[$0.id, default: 0]) }
        let overview = conversations.reduce(into: ReportedTokenTotals()) { totals, session in
            if let value = entries[session.id]?.totals { totals.merge(value) }
        }
        List {
            Section {
                if conversations.contains(where: { entries[$0.id] == nil }) {
                    ProgressView()
                } else {
                    TokenUsageRows(totals: overview)
                    if conversations.contains(where: { entries[$0.id]?.totals == nil }) {
                        Text(String(localized: "Some conversations could not be included in the overview."))
                            .foregroundStyle(.secondary)
                    }
                }
            } header: { Text(String(localized: "Overview")) }
            Section(String(localized: "By conversation")) {
                if conversations.isEmpty { Text(String(localized: "No model conversations yet.")).foregroundStyle(.secondary) }
                ForEach(conversations) { conversation in
                    NavigationLink {
                        Form {
                            if let entry = entries[conversation.id] {
                                if let totals = entry.totals { TokenUsageRows(totals: totals) }
                                else { Text(String(localized: "Usage could not be read.")) }
                            } else { ProgressView() }
                        }
                        .navigationTitle(conversation.title)
                    } label: {
                        HStack(spacing: 8) {
                            Text(verbatim: conversation.title)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Text(verbatim: tokenCount(entries[conversation.id]?.totals?.total))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                }
            }
        }
        .navigationTitle(String(localized: "Usage"))
        .task(id: versions) {
            for version in versions where entries[version.id]?.revision != version.revision {
                let stats = try? await store.usageStatistics(for: version.id)
                guard !Task.isCancelled else { return }
                entries[version.id] = Entry(revision: version.revision, totals: stats?.totals)
            }
        }
    }
}

private struct TokenUsageRows: View {
    let totals: ReportedTokenTotals
    var body: some View {
        LabeledContent(String(localized: "Total"), value: tokenCount(totals.total))
        LabeledContent(String(localized: "Input"), value: tokenCount(totals.input))
        LabeledContent(String(localized: "Output"), value: tokenCount(totals.output))
        LabeledContent(String(localized: "Cached"), value: tokenCount(totals.cached))
        LabeledContent(String(localized: "Cache hit rate"),
                       value: totals.cacheHitRate?.formatted(.percent.precision(.fractionLength(0...1))) ?? "—")
    }
}


private func tokenCount(_ count: Int?) -> String {
    guard let count else { return "—" }
    guard count >= 1_000 else { return count.formatted() }
    var scaled = Double(count)
    var suffix = ""
    for unit in ["K", "M", "B"] {
        scaled /= 1_000
        suffix = unit
        if (scaled * 10).rounded() < 10_000 { break }
    }
    return scaled.formatted(.number.grouping(.never).precision(.fractionLength(0...1))) + suffix
}
