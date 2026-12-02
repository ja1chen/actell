import SwiftUI
import MarkdownUI
import AgentKit

struct ConversationView: View {
    @State private var browsingModels = false
    @State private var showingContext = false
    @State private var contextTokens: Int?
    @State private var showingModelSettings = false
    @StateObject private var presentation: AgentPresentationAdapter
    private let sidebarVisible: Bool
    private let onToggleSidebar: (() -> Void)?
    private let onRecovered: (UUID) -> Void
    private let onDeleted: () -> Void
    init(
        model: AgentViewModel,
        conversationID: UUID,
        sidebarVisible: Bool = false,
        onToggleSidebar: (() -> Void)? = nil,
        onRecovered: @escaping (UUID) -> Void = { _ in },
        onDeleted: @escaping () -> Void = {}
    ) {
        self.sidebarVisible = sidebarVisible
        self.onToggleSidebar = onToggleSidebar
        self.onRecovered = onRecovered
        self.onDeleted = onDeleted
        _presentation = StateObject(wrappedValue: AgentPresentationAdapter(model: model, sessionID: conversationID))
    }
    @State private var draft = ""
    @State private var recoveringHistory = false
    @State private var followLatest = true
    @State private var userScrolling = false
    @State private var lastMessageVisible = false
    @State private var focused = false
    @State private var scrollPosition = ScrollPosition()
    @State private var deferredViewportShift: CGFloat = 0
    @State private var viewportDiagnostic = ""
    @State private var importingAttachments = false
    @State private var pickingPhotos = false
    @State private var pickingFiles = false
    @State private var sendingAttachments = false
    @State private var attachmentFailure: String?
    @State private var sendingTask: Task<Void, Never>?
    @State private var pendingImports: [String?] = []
    @State private var messageSelection: MessageSelection?
    @State private var workspacePreview: WorkspacePreviewTarget?
    @State private var renaming = false
    @State private var renameDraft = ""
    @State private var confirmingDeletion = false
    private var session: AgentConversation? { presentation.session }
    private var running: Bool { presentation.running }
    private var canSend: Bool {
        !running && !presentation.stopping && !recoveringHistory && !presentation.canRecoverHistory && !importingAttachments && !sendingAttachments &&
        (!draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || session?.draftAttachments?.isEmpty == false)
    }
    var body: some View {
        let pluginToolbar = presentation.pluginToolbar
        Group {
            if let session {
                VStack(spacing: 0) {
                    Group {
                        ScrollView {
                            messageStack(session)
                                .padding(.horizontal, 16).padding(.vertical, 12).frame(maxWidth: 780).frame(maxWidth: .infinity)
                        }
                        .accessibilityIdentifier("conversationMessages")
                        .accessibilityValue(scrollDiagnostic)
                        .scrollDismissesKeyboard(.interactively)
                        .simultaneousGesture(TapGesture().onEnded { focused = false })
                        .scrollEdgeEffectStyle(.soft, for: .bottom)
                        .scrollEdgeEffectStyle(pluginToolbar?.scrollEdgeStyle, for: .top)
                        .defaultScrollAnchor(.bottom, for: .initialOffset)
                        .scrollPosition($scrollPosition, anchor: .top)
                        .onScrollPhaseChange { old, phase, context in
                            userScrolling = phase == .tracking || phase == .interacting || phase == .decelerating
                            if phase == .idle && (old == .interacting || old == .decelerating) {
                                followLatest = lastMessageVisible || session.messages.isEmpty
                                if deferredViewportShift != 0 {
                                    let geometry = context.geometry
                                    scrollPosition.scrollTo(y: max(0, geometry.contentOffset.y + geometry.contentInsets.top + deferredViewportShift))
                                    deferredViewportShift = 0
                                }
                            }
                        }
                        .onScrollGeometryChange(for: ScrollGeometry.self) { $0 } action: { old, new in
                            let shift = old.containerSize.height - new.containerSize.height
                            if ProcessInfo.processInfo.arguments.contains("--ui-test-composer-history") {
                                viewportDiagnostic = "offset=\(new.contentOffset.y) height=\(new.containerSize.height) bottomInset=\(new.contentInsets.bottom) topInset=\(new.contentInsets.top) shift=\(shift)"
                            }
                            if shift != 0 {
                                if userScrolling {
                                    deferredViewportShift += shift
                                } else if followLatest {
                                    scrollPosition.scrollTo(edge: .bottom)
                                } else {
                                    scrollPosition.scrollTo(y: max(0, old.contentOffset.y + new.contentInsets.top + shift))
                                }
                            } else if followLatest && !userScrolling && old.contentSize != new.contentSize {
                                scrollPosition.scrollTo(edge: .bottom)
                            }
                        }
                        .onChange(of: session.messages) { _, _ in if followLatest && !userScrolling { scrollPosition.scrollTo(edge: .bottom) } }
                        .onChange(of: presentation.activeTurnID) { old, new in
                            guard old != nil, new == nil else { return }
                            userScrolling = false
                            deferredViewportShift = 0
                            followLatest = true
                            scrollPosition = ScrollPosition()
                            scrollPosition.scrollTo(edge: .bottom)
                        }
                        .onChange(of: presentation.approvalID) { _, _ in if followLatest && !userScrolling { scrollPosition.scrollTo(edge: .bottom) } }
                        .onChange(of: followLatest) { _, follows in
                            // Drop a programmatic target when reading history,
                            // leaving layout changes and bounce under user control.
                            if !follows { scrollPosition = ScrollPosition() }
                        }
                        .task(id: presentation.activityNavigation?.id) {
                            // Every entry and repeated deep link targets the tail.
                            // Use the scroll view's bound edge, which remains
                            // addressable when LazyVStack has unloaded the tail.
                            followLatest = true
                            deferredViewportShift = 0
                            await Task.yield()
                            guard !Task.isCancelled else { return }
                            scrollPosition.scrollTo(edge: .bottom)
                        }

                    }
                }
                .safeAreaBar(edge: .bottom, spacing: 0) { composer }
                .alert(String(localized: "Rename conversation"), isPresented: $renaming) {
                    TextField(String(localized: "Name"), text: $renameDraft)
                    Button(String(localized: "Rename")) { presentation.rename(renameDraft) }
                        .disabled(renameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button(String(localized: "Cancel"), role: .cancel) {}
                }
                .confirmationDialog(String(localized: "Delete this conversation?"), isPresented: $confirmingDeletion, titleVisibility: .visible) {
                    Button(String(localized: "Delete"), role: .destructive) {
                        if presentation.delete() { onDeleted() }
                    }
                    Button(String(localized: "Cancel"), role: .cancel) {}
                } message: {
                    Text(String(localized: "The conversation and its saved files will be deleted. This cannot be undone."))
                }
                .task(id: presentation.usageRevision) {
                    guard session.mode == .live else { return }
                    let result = try? await presentation.usageStatistics()
                    if !Task.isCancelled { contextTokens = result?.contextTokens }
                }
                .sheet(isPresented: $showingContext) {
                    contextUsage.details { showingContext = false }
                }
                .sheet(isPresented: $browsingModels) {
                    if let profile = presentation.selectedProvider {
                        ProviderModelPicker(profile: profile) { presentation.selectModel($0) }
                    }
                }
                .sheet(item: $messageSelection) { selection in
                    SelectableTextSheet(text: selection.text) {
                        messageSelection = nil
                    }
                }
                .sheet(item: $workspacePreview) { target in
                    if let root = target.root {
                        WorkspaceFilePreview(path: target.path, root: root)
                    } else {
                        NavigationStack { ContentUnavailableView(String(localized: "Could not read the file"), systemImage: "exclamationmark.triangle") }
                    }
                }
                .onAppear { presentation.open(); draft = session.draft }
                .onDisappear { sendingTask?.cancel(); presentation.close() }
                .onChange(of: draft) { _, text in presentation.saveDraft(text) }
            } else { ContentUnavailableView(String(localized: "Conversation deleted"), systemImage: "bubble.left") }
        }
        .navigationTitle(session?.title ?? String(localized: "New conversation"))
        .navigationSubtitle(presentation.agentSubtitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let pluginToolbar, let session {
                ToolbarItem(placement: .principal) {
                    pluginToolbar.title(presentation.toolbarContext(for: session))
                }
                .sharedBackgroundVisibility(.hidden)
            }
            if let onToggleSidebar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(action: onToggleSidebar) {
                        Image(systemName: "line.3.horizontal")
                    }
                    .accessibilityLabel(sidebarVisible ? String(localized: "Hide sidebar") : String(localized: "Show sidebar"))
                    .accessibilityIdentifier("toggleSidebar")
                }
            }
            if session != nil && !presentation.isDraft && (!presentation.isPinned || (!running && !presentation.stopping)) {
                ToolbarItem(placement: .topBarTrailing) {
                    sessionMenu
                }
            }
        }
        .environment(\.conversationDisclosureChanged, {
            followLatest = false
        })
    }
    @ViewBuilder private func messageStack(_ session: AgentConversation) -> some View {
        if presentation.activeTurnID != nil {
            LazyVStack(alignment: .leading, spacing: 12) { messageRows(session) }
        } else {
            // Completed turns are folded and short. Eager layout avoids keeping
            // an expanded lazy stack's stale geometry after foreground cleanup.
            VStack(alignment: .leading, spacing: 12) { messageRows(session) }
        }
    }
    @ViewBuilder private func messageRows(_ session: AgentConversation) -> some View {
        if presentation.awaitingTaskConfirmation {
            VStack(alignment: .leading, spacing: 12) {
                Label(String(localized: "Siri · Awaiting confirmation"), systemImage: "waveform").font(.headline)
                Text(String(localized: "Review or edit the text below, then choose “Confirm and start”."))
                    .foregroundStyle(.secondary)
                Text(session.draft).textSelection(.enabled).accessibilityIdentifier("siriRecognizedTask")
                Button(String(localized: "Discard this draft"), role: .cancel) {
                    presentation.dismissPreparedTask()
                    if !presentation.awaitingTaskConfirmation { draft = "" }
                }.accessibilityIdentifier("dismissSiriTask")
            }.padding(.vertical, 20)
        } else if session.messages.isEmpty { welcome(session.mode) }
        ForEach(ConversationTurn.group(session.messages)) { turn in
            if let runID = turn.runID, runID == presentation.activeTurnID {
                ForEach(turn.messages) { message in messageView(message).id(message.id) }
            } else {
                completedTurn(turn)
            }
        }
        if running && presentation.pendingApproval == nil { ProgressView().controlSize(.small).accessibilityLabel(String(localized: "Processing")) }
        Color.clear.frame(height: 1).id("latest")
            .onScrollVisibilityChange(threshold: 0.01) { visible in
                lastMessageVisible = visible
                if userScrolling { followLatest = visible }
            }
    }
    private var scrollDiagnostic: String {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--ui-test-conversation-navigation"),
           let session, let runID = session.messages.first(where: { $0.runID != nil })?.runID {
            return AgentActivityRoute(sessionID: session.id, runID: runID).url.absoluteString
        }
        #endif
        return viewportDiagnostic
    }
    private var modelMenuOptions: [String] {
        var models = Array(presentation.availableModels.prefix(12))
        let selected = presentation.selectedModel
        if !selected.isEmpty, !models.contains(selected) { models.append(selected) }
        return models
    }
    private var sessionMenu: some View {
        Menu {
            if !presentation.isPinned {
                Button {
                    renameDraft = session?.title ?? ""
                    renaming = true
                } label: { Label(String(localized: "Rename"), systemImage: "pencil") }
                    .accessibilityIdentifier("renameConversation")
            }
            // Deleting is offered only when the store can actually remove the
            // session; a run or stop keeps it in place.
            if !running && !presentation.stopping {
                Button(role: .destructive) { confirmingDeletion = true } label: {
                    Label(String(localized: "Delete"), systemImage: "trash")
                }.accessibilityIdentifier("deleteConversation")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .accessibilityLabel(String(localized: "Conversation options"))
        .accessibilityIdentifier("conversationMenu")
    }
    private var modelPicker: some View {
        Button { showingModelSettings = true } label: {
            HStack(spacing: 4) {
                Text(presentation.modelName).lineLimit(1)
                if let effort = presentation.reasoningEffort { Text(ReasoningEffortLabel.title(effort)).foregroundStyle(.secondary) }
                Image(systemName: "chevron.down").imageScale(.small).accessibilityHidden(true)
            }
        }
        .disabled(running || presentation.stopping)
        .accessibilityIdentifier("conversationModelPicker")
        .popover(isPresented: $showingModelSettings, arrowEdge: .bottom) {
            modelSettingsPanel
                .presentationCompactAdaptation(.popover)
        }
    }
    private var modelSettingsPanel: some View {
        VStack(spacing: 0) {
            Menu {
                ForEach(presentation.providers) { provider in
                    Button { presentation.selectProvider(provider.id) } label: {
                        Text(provider.name + (provider.id == presentation.providerID ? "  ✓" : ""))
                    }
                }
            } label: {
                modelSettingRow(String(localized: "Provider"), value: presentation.selectedProvider?.name ?? String(localized: "Not selected"))
            }.accessibilityIdentifier("conversationProviderRow")
                .accessibilityLabel(String(localized: "Provider"))
                .accessibilityValue(presentation.selectedProvider?.name ?? String(localized: "Not selected"))
            Divider()
            Menu {
                ForEach(modelMenuOptions, id: \.self) { name in
                    Button { presentation.selectModel(name) } label: {
                        Text(name + (name == presentation.selectedModel ? "  ✓" : ""))
                    }
                }
                Button(String(localized: "Browse all models")) {
                    showingModelSettings = false
                    browsingModels = true
                }
            } label: {
                modelSettingRow(String(localized: "Model"), value: presentation.modelName)
            }.disabled(presentation.providerID == nil)
                .accessibilityIdentifier("conversationModelRow")
                .accessibilityLabel(String(localized: "Model"))
                .accessibilityValue(presentation.modelName)
            Divider()
            Menu {
                Button(reasoningDefaultLabel) { presentation.selectReasoningEffort(nil) }
                ForEach(presentation.reasoningMetadata?.reasoningEfforts ?? [], id: \.self) { effort in
                    Button { presentation.selectReasoningEffort(effort) } label: {
                        Text(ReasoningEffortLabel.title(effort) + (effort == presentation.reasoningEffort ? "  ✓" : ""))
                    }
                }
            } label: {
                modelSettingRow(String(localized: "Reasoning effort"), value: presentation.reasoningEffort.map(ReasoningEffortLabel.title) ?? reasoningDefaultLabel)
            }.disabled(!presentation.canChangeReasoningEffort || presentation.providerID == nil)
                .accessibilityIdentifier("conversationReasoningEffort")
                .accessibilityLabel(String(localized: "Reasoning effort"))
                .accessibilityValue(presentation.reasoningEffort.map(ReasoningEffortLabel.title) ?? reasoningDefaultLabel)
        }
        .menuOrder(.fixed)
        .buttonStyle(.plain)
        .font(.subheadline)
        .padding(.horizontal, 16)
        .frame(width: 340)
        .disabled(running || presentation.stopping)
    }
    private var reasoningDefaultLabel: String {
        presentation.reasoningMetadata?.defaultReasoningEffort.map { String(localized: "Provider default (\(ReasoningEffortLabel.title($0)))") } ?? String(localized: "Provider default")
    }
    private func modelSettingRow(_ title: String, value: String) -> some View {
        HStack(spacing: 16) {
            Text(title).foregroundStyle(.primary)
            Spacer(minLength: 8)
            Text(value).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
            Image(systemName: "chevron.up.chevron.down")
                .font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
        .padding(.vertical, 16)
        .contentShape(Rectangle())
    }
    private func welcome(_ mode: RunMode) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            Image(systemName: "sparkles").font(.largeTitle).foregroundStyle(.blue).padding(.top, 34)
            Text(String(localized: "What can we accomplish together?")).font(.title2.bold())
            if mode == .demo {
                Text(String(localized: "This conversation uses a fixed script to demonstrate viewing the screen, approving a tap, and checking the result."))
                    .foregroundStyle(.secondary)
                Button(String(localized: "Try a complete demo")) {
                    draft = String(localized: "View the demo screen, tap the counter once, then check the result")
                    focused = true
                }.buttonStyle(.bordered).accessibilityIdentifier("suggestedPrompt")
            }
        }.padding(.bottom, 24)
    }
    private func completedTurn(_ turn: ConversationTurn) -> some View {
        let folded = turn.foldedMessages
        let foldedIDs = Set(folded.map(\.id))
        return VStack(alignment: .leading, spacing: 12) {
            ForEach(turn.messages) { message in
                if message.id == folded.first?.id {
                    ConversationDisclosureGroup {
                        VStack(alignment: .leading, spacing: 12) {
                            ForEach(folded) { item in
                                if let reasoning = item.reasoning, !reasoning.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    ReasoningMessageView(reasoning: reasoning, messageID: item.id)
                                }
                                if item.role != .assistant || item.id != folded.last?.id {
                                    messageView(item, includeReasoning: false).id(item.id)
                                }
                            }
                        }.padding(.top, 8)
                    } label: {
                        Text(turn.summaryLabel)
                    }
                }
                if !foldedIDs.contains(message.id) || (message.id == folded.last?.id && message.role == .assistant) {
                    if message.role != .tool && (message.role != .assistant || !message.text.isEmpty || message.attachments?.isEmpty == false || message.state == .interrupted || message.state == .failed) {
                        messageView(message, includeReasoning: false).id(message.id)
                    }
                }            }
        }
    }
    @ViewBuilder private func messageView(_ message: ChatMessage, includeReasoning: Bool = true) -> some View {
        switch message.role {
        case .user:
            VStack(alignment: .trailing, spacing: 8) {
                HStack { Spacer(minLength: 36); Text(message.text).textSelection(.enabled).padding(12).background(.blue.opacity(0.10), in: RoundedRectangle(cornerRadius: 18)).foregroundStyle(.primary)
                    .contextMenu { messageActions(message.text) } }
                MessageAttachmentsView(message: message, presentation: presentation, contentAlignment: .trailing)
            }
        case .assistant:
            // Keep reasoning at the same row level as tools. A reasoning-only
            // message must not leave an empty reply stack in the completed fold.
            if includeReasoning, let reasoning = message.reasoning, !reasoning.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ReasoningMessageView(reasoning: reasoning, messageID: message.id)
            }
            if !message.text.isEmpty || message.attachments?.isEmpty == false || message.state == .interrupted || message.state == .failed {
                assistantReply(message)
            }
        case .tool:
            if let item = presentation.presentation(for: message) {
                ToolInvocationView(configuration: ToolInvocationConfiguration(tool: item.tool, hasPreview: hasPreviewContent(item))) { toolPreview(item) }
            }
        case .notice:
            Text(message.text)
                .font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
                .padding(.vertical, 2).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
    private func assistantReply(_ message: ChatMessage) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if !message.text.isEmpty {
                Markdown(message.text).markdownTheme(.basic)
                    .markdownImageProvider(RemoteMarkdownImages(message: message, presentation: presentation))
                    .markdownInlineImageProvider(NoRemoteInlineImages())
                    .textSelection(.enabled)
                    .contextMenu { messageActions(message.text) }
                    .environment(\.openURL, OpenURLAction { url in
                        let scheme = url.scheme?.lowercased()
                        if scheme == "https", url.host?.isEmpty == false { return .systemAction }
                        // Relative paths and file URLs point at conversation
                        // workspace files; preview them like message cards.
                        let path: String?
                        switch scheme {
                        case nil: path = url.absoluteString
                        case "file": path = url.path
                        default: path = nil
                        }
                        guard let path, !path.isEmpty else { return .discarded }
                        workspacePreview = WorkspacePreviewTarget(path: path, root: presentation.workspaceRoot)
                        return .handled
                    })
            }
            if message.state == .interrupted { Text(message.text.isEmpty && message.reasoning != nil ? String(localized: "Reasoning interrupted") : String(localized: "Reply interrupted")).font(.caption).foregroundStyle(.secondary) }
            if message.state == .failed { Text(String(localized: "Reply incomplete")).font(.caption).foregroundStyle(.secondary) }
            MessageAttachmentsView(message: message, presentation: presentation, showsRemoteImages: false)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    private var composer: some View {
        VStack(spacing: 10) {
            if let item = presentation.pendingApproval, let request = item.approval {
                ToolApprovalCard(configuration: ToolInvocationConfiguration(tool: item.tool,
                    hasPreview: hasPreviewContent(item),
                    onApprove: { _ = presentation.dispatch(.approve(step: item.identity, approvalID: request.id)) },
                    onDeny: { _ = presentation.dispatch(.deny(step: item.identity, approvalID: request.id)) })) {
                    toolPreview(item)
                }.id(request.id)
            }
            if let warning = presentation.warning { Text(warning).font(.caption).foregroundStyle(.orange) }
            if presentation.stopping {
                Text(String(localized: "Stopping the previous task. You can send when it finishes."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if recoveringHistory {
                ProgressView(String(localized: "Recovering readable messages. Wait for the new conversation to open before sending."))
                    .font(.caption)
            }
            if presentation.canRecoverHistory {
                VStack(alignment: .leading, spacing: 8) {
                    Text(String(localized: "Only part of this history could be read. Continue with the readable messages in a new conversation; the original is kept."))
                        .font(.caption).foregroundStyle(.secondary)
                    Button(String(localized: "Continue in a new conversation")) {
                        recoveringHistory = true
                        Task {
                            if let id = await presentation.recoverHistory() { onRecovered(id) }
                            recoveringHistory = false
                        }
                    }
                    .disabled(recoveringHistory)
                    .accessibilityIdentifier("recoverConversationHistory")
                }
            }

            if let attachmentFailure { Text(attachmentFailure).font(.caption).foregroundStyle(.orange).accessibilityIdentifier("attachmentFailure") }
            if sendingAttachments {
                HStack {
                    ProgressView(String(localized: "Preparing attachments…"))
                    Button(String(localized: "Cancel")) { sendingTask?.cancel() }
                }.font(.caption)
            }
            VStack(spacing: 0) {
                if session?.draftAttachments?.isEmpty == false || !pendingImports.isEmpty {
                    ScrollView(.horizontal) {
                        HStack(alignment: .top, spacing: 8) {
                            ForEach(pendingImports.indices, id: \.self) { index in
                                PendingAttachmentCard(name: pendingImports[index])
                            }
                            if let assets = session?.draftAttachments {
                                ForEach(assets) { asset in
                                    AttachmentCard(attachment: asset, store: presentation.attachments,
                                        conversationID: presentation.sessionID, showsRemove: true,
                                        removeDisabled: running || sendingAttachments) { presentation.removeAttachment(asset.id) }
                                }
                            }
                        }
                        .padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 6)
                    }.accessibilityIdentifier("draftAttachments")
                }
                HStack(alignment: .center, spacing: 4) {
                    if !focused { Color.clear.frame(width: 44, height: 44).accessibilityHidden(true) }
                    messageField
                    if !focused { contextRingSpace; sendButton }
                }
                .padding(.leading, focused ? 10 : 4)
                .padding(.trailing, focused ? 10 : 9)
                if focused {
                    HStack(spacing: 8) {
                        Color.clear.frame(width: 44, height: 44).accessibilityHidden(true)
                        Spacer(minLength: 0)
                        contextRingSpace
                        if session?.mode != .demo { modelPicker.font(.caption).foregroundStyle(.secondary) }
                        sendButton
                    }.padding(.leading, 4).padding(.trailing, 8)
                }
            }.padding(.vertical, 6)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24))
                .overlay(alignment: .bottomLeading) {
                    attachmentButton.padding(.leading, 4).padding(.bottom, 6)
                }
                .overlayPreferenceValue(ContextRingBounds.self) { anchor in
                    if let anchor {
                        GeometryReader { geometry in
                            let bounds = geometry[anchor]
                            contextUsage.button { focused = false; showingContext = true }
                                .position(x: bounds.midX, y: bounds.midY)
                        }
                    }
                }
        }.padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 8)
            .modifier(AttachmentImportModifier(presentation: presentation, busy: $importingAttachments,
                failure: $attachmentFailure, pending: $pendingImports,
                photos: $pickingPhotos, files: $pickingFiles))
    }
    private var contextUsage: ContextWindowUsage {
        let typed = draft.isEmpty ? 0 : ContextEstimator.itemTokens([.message(role: .user, content: [.text(draft)])])
        let used = contextTokens.map { tokens in
            let (sum, overflow) = tokens.addingReportingOverflow(typed)
            return overflow ? Int.max : sum
        }
        return ContextWindowUsage(used: used, budget: presentation.contextBudget.effectivePlanning)
    }
    @ViewBuilder private var contextRingSpace: some View {
        if session?.mode == .live {
            Color.clear.frame(width: 44, height: 44)
                .anchorPreference(key: ContextRingBounds.self, value: .bounds) { $0 }
                .accessibilityHidden(true)
        }
    }
    private var attachmentButton: some View {
        AttachmentPicker(presentation: presentation, busy: $importingAttachments, photos: $pickingPhotos, files: $pickingFiles)
            .disabled(sendingAttachments)
    }
    private var messageField: some View {
        ZStack(alignment: .topLeading) {
            if draft.isEmpty {
                Text(String(localized: "Type anything")).foregroundStyle(.tertiary).padding(.vertical, 10)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
            MessageInput(text: $draft, focused: $focused, disabled: running || presentation.stopping || sendingAttachments, onSubmit: send)
        }
    }
    @ViewBuilder private var sendButton: some View {
        if running {
            Button { if let run = presentation.activeRun { presentation.dispatch(.stop(run: run)) } } label: { Image(systemName: "stop.fill").font(.body.bold()).frame(width: 38, height: 38).background(Color(uiColor: .label), in: Circle()).foregroundStyle(Color(uiColor: .systemBackground)) }
                .accessibilityLabel(String(localized: "Stop execution")).accessibilityIdentifier("stopRun")
        } else if presentation.awaitingTaskConfirmation {
            Button(String(localized: "Confirm and start")) { sendConfirmedTask() }
                .buttonStyle(.borderedProminent).disabled(!canSend)
                .accessibilityIdentifier("confirmSiriTask")
        } else {
            Button { send() } label: { Image(systemName: "arrow.up").font(.body.bold()).frame(width: 38, height: 38).background(.blue, in: Circle()).foregroundStyle(.white) }
                .disabled(!canSend)
                .accessibilityLabel(String(localized: "Send")).accessibilityIdentifier("sendMessage")
        }
    }
    // Mirrors the branches of toolPreview(_:); empty previews leave the card
    // header-only instead of drawing an empty result box.
    private func hasPreviewContent(_ item: ToolPresentation) -> Bool {
        (!item.attachments.isEmpty && item.approval == nil) || item.image != nil
    }
    @ViewBuilder private func toolPreview(_ item: ToolPresentation) -> some View {
        if !item.attachments.isEmpty, item.approval == nil {
            ForEach(item.attachments) { attachment in
                AttachmentThumbnail(attachment: attachment, store: presentation.attachments, conversationID: presentation.sessionID, showsName: false)
            }
        } else if let image = item.image, let uiImage = UIImage(data: image.png) {
            let fitted = uiImage.size.fitted(maxWidth: 320, maxHeight: 280)
            Image(uiImage: uiImage).resizable()
                .frame(width: fitted.width, height: fitted.height)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .accessibilityLabel(image.isDemo ? String(localized: "Synthetic demo screen, not a device screenshot") : String(localized: "Device screenshot for the current step"))

        }
    }
    @ViewBuilder private func messageActions(_ text: String) -> some View {
        Button { UIPasteboard.general.string = text } label: { Label(String(localized: "Copy"), systemImage: "doc.on.doc") }
            .accessibilityIdentifier("copyMessage")
        Button { messageSelection = MessageSelection(text: text) } label: { Label(String(localized: "Select Text"), systemImage: "text.cursor") }
            .accessibilityIdentifier("selectMessageText")
    }
    private func send() {
        sendConfirmedTask()
    }
    private func sendConfirmedTask() {
        guard canSend else {
            if !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || session?.draftAttachments?.isEmpty == false {
                attachmentFailure = String(localized: "This message was not sent. Wait for the current task, attachment preparation, or history recovery to finish, then try again.")
            }
            return
        }
        attachmentFailure = nil
        // The Send button and keyboard submission both authorize this request.
        if session?.draftAttachments?.isEmpty != false {
            if presentation.dispatch(.send(sessionID: presentation.sessionID, text: draft, cloudConsent: true)) {
                draft = ""; focused = false; followLatest = true
            }
            return
        }
        sendingAttachments = true; attachmentFailure = nil
        let text = draft
        sendingTask = Task { @MainActor in
            defer { sendingAttachments = false }
            do {
                if try await presentation.sendDraft(text) { draft = ""; focused = false; followLatest = true }
            } catch { if !Task.isCancelled { attachmentFailure = error.localizedDescription } }
        }
    }
}

/// A multiline composer whose Return key submits while preserving multiline
/// text insertion and input-method composition.
private struct MessageInput: UIViewRepresentable {
    @Binding var text: String
    @Binding var focused: Bool
    let disabled: Bool
    let onSubmit: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.delegate = context.coordinator
        view.backgroundColor = .clear
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.textColor = .label
        view.textContainerInset = UIEdgeInsets(top: 10, left: 0, bottom: 10, right: 0)
        view.textContainer.lineFragmentPadding = 0
        view.returnKeyType = .send
        view.enablesReturnKeyAutomatically = true
        view.accessibilityLabel = String(localized: "Type anything")
        view.accessibilityIdentifier = "messageInput"
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }
    func updateUIView(_ view: UITextView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        if view.text != text, view.markedTextRange == nil { view.text = text }
        if view.isFirstResponder && (!focused || disabled) {
            // Disabling an editing UITextView synchronously resigns its focus.
            // Finish the SwiftUI update before UIKit changes the responder chain.
            DispatchQueue.main.async { [weak view] in
                guard let view, !coordinator.parent.focused || coordinator.parent.disabled else { return }
                if view.isFirstResponder { view.resignFirstResponder() }
                coordinator.parent.applyEditability(to: view)
            }
            return
        }
        applyEditability(to: view)
        if focused && !disabled && !view.isFirstResponder {
            DispatchQueue.main.async { [weak view] in
                guard coordinator.parent.focused, !coordinator.parent.disabled, view?.window != nil else { return }
                view?.becomeFirstResponder()
            }
        }
    }
    private func applyEditability(to view: UITextView) {
        view.isEditable = !disabled
        view.isUserInteractionEnabled = !disabled
    }
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0 else { return nil }
        let lineHeight = uiView.font?.lineHeight ?? 20
        let insets = uiView.textContainerInset.top + uiView.textContainerInset.bottom
        let height = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        return CGSize(width: width, height: min(max(height, lineHeight + insets), lineHeight * 5 + insets))
    }
    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: MessageInput
        init(_ parent: MessageInput) { self.parent = parent }
        func textViewDidChange(_ textView: UITextView) { parent.text = textView.text }
        func textViewDidBeginEditing(_ textView: UITextView) {
            if !parent.focused { parent.focused = true }
        }
        func textViewDidEndEditing(_ textView: UITextView) {
            if parent.focused { parent.focused = false }
        }
        func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
            guard text == "\n", textView.markedTextRange == nil else { return true }
            if !parent.disabled { parent.onSubmit() }
            return false
        }
    }
}

private struct MessageSelection: Identifiable {
    let id = UUID()
    let text: String
}
/// A workspace file linked in a reply, opened by tapping a relative or file
/// URL that has no web destination.
private struct WorkspacePreviewTarget: Identifiable {
    let path: String
    let root: URL?
    var id: String { path }
}

/// Renders assistant Markdown images in place: valid HTTPS sources go through
/// the same download-and-cache flow as message images, so an image appears at
/// its position once cached instead of being displaced to the message bottom.
private struct RemoteMarkdownImages: MarkdownUI.ImageProvider {
    let message: ChatMessage
    let presentation: AgentPresentationAdapter

    func makeImage(url: URL?) -> some View {
        if let url, url.scheme?.lowercased() == "https", url.host?.isEmpty == false {
            RemoteMarkdownImageSlot(url: url, message: message, presentation: presentation)
        } else {
            Text(String(localized: "Image link is unavailable"))
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
private struct RemoteMarkdownImageSlot: View {
    let url: URL
    let message: ChatMessage
    let presentation: AgentPresentationAdapter
    nonisolated init(url: URL, message: ChatMessage, presentation: AgentPresentationAdapter) {
        self.url = url; self.message = message; self.presentation = presentation
    }
    var body: some View {
        RemoteMessageImage(url: url, message: message, presentation: presentation)
    }
}
private struct NoRemoteInlineImages: MarkdownUI.InlineImageProvider {
    func image(with url: URL, label: String) async throws -> Image { Image(systemName: "photo") }
}


private struct ContextRingBounds: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}
