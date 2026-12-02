import SwiftUI
import UIKit

struct ContentView: View {
    private static let minimumConversationRowHeight: CGFloat = 44

    @ObservedObject var model: AgentViewModel
    @ObservedObject var statusPiP: StatusPiPController
    @ObservedObject private var sessions: ConversationStore
    @ObservedObject private var plugins: PluginStore
    let commands: SessionCommandService
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var activeConversationID: UUID?
    @State private var consumedActivityNavigationID: UUID?
    @State private var search = ""
    @State private var editing = false
    @State private var selectedConversations: Set<UUID> = []
    private enum DrawerDragMode { case none, opening, closing }
    @State private var compactSidebarOpen = false
    @State private var sidebarMounted = false
    @State private var regularSidebarVisible = true
    @State private var drawerDragOffset: CGFloat = 0
    @State private var dragMode: DrawerDragMode = .none
    private enum Panel: String, Identifiable { case settings; var id: String { rawValue } }
    @State private var panel: Panel?

    init(model: AgentViewModel, statusPiP: StatusPiPController, commands: SessionCommandService) {
        self.commands = commands
        self.model = model; self.statusPiP = statusPiP; self.sessions = model.sessions; self.plugins = model.pluginStore
    }

    private var isRegularLayout: Bool { horizontalSizeClass == .regular }
    private var isSidebarVisible: Bool { isRegularLayout ? regularSidebarVisible : compactSidebarOpen }
    private var activeConversationMissing: Bool {
        guard !sessions.migrationRequired else { return false }
        guard let activeConversationID else { return true }
        return sessions.conversation(activeConversationID) == nil
    }

    var body: some View {
        rootLayout
            .sheet(isPresented: Binding(get: { sessions.migrationRequired }, set: { _ in })) {
                historyMigration
                    .interactiveDismissDisabled()
            }
            .sheet(item: $panel) { item in
                switch item {
                case .settings: SettingsView(model: model)
                }
            }
            .onAppear { routeInitialConversationIfNeeded() }
            .onOpenURL { url in
                if url == URL(string: "phoneagent://home") {
                    consumedActivityNavigationID = model.activityNavigation?.id
                    panel = nil
                    closeSidebar(animated: false)
                    ensureActiveConversation()
                } else { model.openActivityURL(url) }
            }
            .onChange(of: activeConversationID) { old, new in
                if let old, old != new { model.discardConversationDraft(old) }
            }
            .onChange(of: activeConversationMissing) { _, missing in
                if missing { openNewConversation(closeSidebar: false) }
            }
            .onChange(of: plugins.enabledIDs) { _, _ in
                if let id = activeConversationID, sessions.isPinned(id), !plugins.pinnedConversations.contains(where: { $0.id == id }) {
                    openNewConversation(closeSidebar: false)
                }
            }
            .onChange(of: sessions.migrationRequired) { _, required in
                if !required { ensureActiveConversation() }
            }
            .onChange(of: editing) { _, isEditing in if !isEditing { selectedConversations = [] } }
            .onChange(of: model.activityNavigation, initial: true) { _, _ in
                routeActivityNavigation()
            }
            .alert(String(localized: "Live Activity link"), isPresented: Binding(get: { model.activityLinkError != nil }, set: { if !$0 { model.activityLinkError = nil } })) {
                Button(String(localized: "Got it")) { model.activityLinkError = nil }
            } message: { Text(model.activityLinkError ?? "") }
            .onChange(of: commands.pendingRoute, initial: true) { _, _ in routePreparedTask() }
            .onChange(of: model.running) { _, _ in routePreparedTask() }
            .onChange(of: model.stopping) { _, _ in routePreparedTask() }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { routeActivityNavigation(); routePreparedTask() }
            }
            .onChange(of: panel) { _, value in if value == nil { routePreparedTask() } }
    }

    @ViewBuilder private var rootLayout: some View {
        if isRegularLayout {
            HStack(spacing: 0) {
                if regularSidebarVisible {
                    sidebarPanel
                        .frame(width: 320)
                    Divider()
                }
                mainConversationColumn
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            GeometryReader { geometry in
                let sidebarWidth = min(max(geometry.size.width * 0.85, 290), 360)
                let baseOffset: CGFloat = compactSidebarOpen ? sidebarWidth : 0
                let openAmount = min(max(baseOffset + drawerDragOffset, 0), sidebarWidth)
                let progress = sidebarWidth > 0 ? openAmount / sidebarWidth : 0

                ZStack(alignment: .leading) {
                    if sidebarMounted {
                        sidebarPanel
                            .frame(width: sidebarWidth)
                            .frame(maxHeight: .infinity)
                            .background(Color(uiColor: .systemBackground).ignoresSafeArea())
                            .allowsHitTesting(compactSidebarOpen && dragMode == .none)
                            .accessibilityHidden(!compactSidebarOpen)
                            .offset(x: (progress - 1) * sidebarWidth * 0.25)
                            .transition(.asymmetric(insertion: .offset(x: -sidebarWidth * 0.25), removal: .identity))
                            .zIndex(0)
                    }

                    mainConversationColumn
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color(uiColor: .systemBackground).ignoresSafeArea())
                        .allowsHitTesting(!compactSidebarOpen && dragMode == .none)
                        .accessibilityHidden(compactSidebarOpen)
                        .overlay(alignment: .leading) {
                            if compactSidebarOpen && dragMode == .none {
                                Color.clear
                                    .contentShape(Rectangle())
                                    .ignoresSafeArea()
                                    .onTapGesture { closeSidebar() }
                                    .accessibilityElement()
                                    .accessibilityAddTraits(.isButton)
                                    .accessibilityLabel(String(localized: "Close sidebar"))
                                    .accessibilityIdentifier("sidebarBackdrop")
                                    .frame(width: max(0, geometry.size.width - openAmount))
                                    .frame(maxHeight: .infinity)
                            }
                        }
                        .background(alignment: .leading) {
                            HStack(spacing: 0) {
                                LinearGradient(
                                    colors: [.clear, Color.black.opacity(0.12)],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                                .frame(width: 16)
                                Rectangle()
                                    .fill(Color(uiColor: .separator))
                                    .frame(width: 0.5)
                            }
                            .ignoresSafeArea()
                            .offset(x: -16.5)
                            .opacity(progress)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                        }
                        .offset(x: openAmount)
                        .zIndex(1)
                }
                .gesture(
                    DrawerPanGesture(
                        isOpen: compactSidebarOpen,
                        onBegan: {
                            dismissKeyboard()
                            var transaction = Transaction()
                            transaction.disablesAnimations = true
                            withTransaction(transaction) {
                                sidebarMounted = true
                                dragMode = compactSidebarOpen ? .closing : .opening
                            }
                        },
                        onChanged: { translationX in
                            var transaction = Transaction()
                            transaction.disablesAnimations = true
                            withTransaction(transaction) {
                                switch dragMode {
                                case .opening:
                                    drawerDragOffset = min(max(0, translationX), sidebarWidth)
                                case .closing:
                                    drawerDragOffset = max(-sidebarWidth, min(0, translationX))
                                case .none:
                                    break
                                }
                            }
                        },
                        onEnded: { translationX, velocityX, cancelled in
                            guard dragMode != .none else { return }
                            let shouldOpen: Bool
                            if cancelled {
                                shouldOpen = compactSidebarOpen
                            } else {
                                switch dragMode {
                                case .opening:
                                    shouldOpen = translationX > sidebarWidth * 0.3 ||
                                        (translationX + velocityX * 0.18) > sidebarWidth * 0.35
                                case .closing:
                                    let shouldClose = -translationX > sidebarWidth * 0.28 ||
                                        (-translationX - velocityX * 0.18) > sidebarWidth * 0.35
                                    shouldOpen = !shouldClose
                                case .none:
                                    shouldOpen = compactSidebarOpen
                                }
                            }
                            withAnimation(.spring(duration: 0.28, bounce: 0)) {
                                dragMode = .none
                                drawerDragOffset = 0
                                compactSidebarOpen = shouldOpen
                                if !shouldOpen {
                                    editing = false
                                    selectedConversations = []
                                }
                            } completion: {
                                if !compactSidebarOpen && dragMode == .none {
                                    sidebarMounted = false
                                }
                            }
                        }
                    )
                )
            }
        }
    }

    private var mainConversationColumn: some View {
        NavigationStack {
            if let id = activeConversationID {
                ConversationView(
                    model: model,
                    conversationID: id,
                    sidebarVisible: isSidebarVisible,
                    onToggleSidebar: toggleSidebar,
                    onRecovered: { selectConversation($0) },
                    onDeleted: { openNewConversation(closeSidebar: false) }
                )
                .id(id)
            } else {
                Color(uiColor: .systemBackground).ignoresSafeArea()
            }
        }
    }

    private var sidebarPanel: some View {
        let history = sessions.conversations
        let ordinary = history.filter { !sessions.isPinned($0.id) }
        let pinned = plugins.pinnedConversations
        let visible = ordinary.filter { search.isEmpty || $0.title.localizedCaseInsensitiveContains(search) || $0.preview.localizedCaseInsensitiveContains(search) }
            .sorted { $0.updatedAt > $1.updatedAt }
        let visiblePins = pinned.filter { entry in
            search.isEmpty || entry.title.localizedCaseInsensitiveContains(search)
                || history.first(where: { $0.id == entry.id })?.preview.localizedCaseInsensitiveContains(search) == true
        }
        return NavigationStack {
            Group {
                if ordinary.isEmpty && pinned.isEmpty {
                    emptyLibrary
                } else {
                    List(selection: editing ? $selectedConversations : nil) {
                        ForEach(visiblePins) { entry in
                            conversationRow(title: entry.title, id: entry.id) {
                                if let id = sessions.openPinnedConversation(entry.id) { selectConversation(id) }
                            }
                            .selectionDisabled()
                            .accessibilityIdentifier("pinnedConversation-" + entry.agentDefinitionID)
                        }
                        if let warning = sessions.warning {
                            Label(warning, systemImage: "exclamationmark.triangle")
                                .font(.footnote).foregroundStyle(.orange)
                                .listRowSeparator(.hidden)
                        }
                        ForEach(visible) { session in
                            conversationRow(
                                title: session.title, id: session.id,
                                action: editing ? nil : { selectConversation(session.id) }
                            )
                            .swipeActions {
                                if !model.isRunning(in: session.id) {
                                    Button(String(localized: "Delete"), role: .destructive) { sessions.delete(session.id) }
                                }
                            }
                        }
                        if visible.isEmpty && visiblePins.isEmpty {
                            ContentUnavailableView.search(text: search)
                                .listRowSeparator(.hidden)
                        }
                    }
                    .listStyle(.plain)
                    .listRowSpacing(0)
                    .environment(\.defaultMinListRowHeight, Self.minimumConversationRowHeight)
                    .animation(.default, value: editing)
                    .accessibilityIdentifier("conversationList")
                }
            }
            .navigationTitle(String(localized: "Conversations"))
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $search, prompt: String(localized: "Search conversations"))
            .environment(\.editMode, editModeBinding)
            .toolbar { sidebarToolbar(hasOrdinaryConversations: !ordinary.isEmpty) }
        }
    }

    private var emptyLibrary: some View {
        VStack(spacing: 12) {
            if let warning = sessions.warning {
                Label(warning, systemImage: "exclamationmark.triangle")
                    .font(.footnote).foregroundStyle(.orange)
            }
            Spacer()
            Image(systemName: "sparkle").font(.system(size: 46, weight: .light)).foregroundStyle(.blue)
                .frame(width: 98, height: 98).background(.blue.opacity(0.08), in: RoundedRectangle(cornerRadius: 30))
            Text(String(localized: "No conversations yet")).font(.title3.bold())
            Text(String(localized: "Tap the compose button to start one."))
                .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            Spacer()
            Spacer()
        }.padding(28).frame(maxWidth: .infinity)
    }

    private var historyMigration: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 24) {
                    Text(String(localized: "Convert saved conversations and attachments to the new storage format. Your original data will be kept."))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    if let error = sessions.migrationError {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                    }
                    if sessions.isMigrating {
                        ProgressView(String(localized: "Migrating data…"))
                    } else {
                        Button(String(localized: "Start migration")) {
                            Task { await sessions.migrateLegacyHistory() }
                        }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("migrateConversationHistory")
                    }
                }.frame(maxWidth: .infinity).padding(24)
            }
            .navigationTitle(String(localized: "Data storage format migration"))
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private func routeInitialConversationIfNeeded() {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--task-pip-probe"),
           ProcessInfo.processInfo.arguments.contains("--background-stream-probe"),
           let id = sessions.conversations.first?.id {
            activeConversationID = id
            return
        }
        #endif
        routeActivityNavigation()
        routePreparedTask()
        ensureActiveConversation()
    }

    private func ensureActiveConversation() {
        guard activeConversationID == nil, !sessions.migrationRequired else { return }
        openNewConversation(closeSidebar: false)
    }

    private func routeActivityNavigation() {
        // A completion can arrive while UIKit is still displaying another app.
        // Keep its destination pending until this scene can mount the message UI.
        guard scenePhase == .active, let destination = model.activityNavigation,
              consumedActivityNavigationID != destination.id else { return }
        consumedActivityNavigationID = destination.id
        panel = nil
        closeSidebar(animated: false)
        activeConversationID = destination.route.sessionID
    }

    private func routePreparedTask() {
        guard scenePhase == .active, panel == nil, let id = commands.pendingRoute,
              activeConversationID != id else { return }
        if case .open(let destination) = try? commands.perform(SessionCommand(.open, sessionID: id, source: .app)) {
            closeSidebar(animated: false)
            activeConversationID = destination
        }
    }

    private var editModeBinding: Binding<EditMode> {
        Binding(get: { editing ? .active : .inactive }, set: { editing = $0 == .active })
    }

    private func conversationRow(title: String, id: UUID, action: (() -> Void)?) -> some View {
        let isActive = id == activeConversationID
        let label = HStack(spacing: 6) {
            Text(title)
                .font(isActive ? .headline : .body)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            if isActive && !editing {
                Image(systemName: "checkmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .frame(minHeight: Self.minimumConversationRowHeight)
        .contentShape(Rectangle())
        .accessibilityAddTraits(isActive ? .isSelected : [])

        return Group {
            if let action {
                Button(action: action) { label }
                    .buttonStyle(.plain)
            } else {
                label
            }
        }
        .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
        .listRowBackground(isActive && !editing ? Color.accentColor.opacity(0.12) : Color.clear)
        .listRowSeparator(.hidden)
    }

    @ToolbarContentBuilder private func sidebarToolbar(hasOrdinaryConversations: Bool) -> some ToolbarContent {
        if hasOrdinaryConversations { ToolbarItem(placement: .topBarLeading) { editButton } }
        if !editing {
            ToolbarItem(placement: .bottomBar) { settingsButton }
            ToolbarSpacer(.fixed, placement: .bottomBar)
        }
        DefaultToolbarItem(kind: .search, placement: .bottomBar)
        ToolbarSpacer(.flexible, placement: .bottomBar)
        ToolbarItem(placement: .bottomBar) { bottomTrailingButton }
    }

    @ViewBuilder private var bottomTrailingButton: some View {
        if editing { deleteButton } else { sidebarNewConversationButton }
    }

    private var editButton: some View {
        Button {
            withAnimation { editing.toggle() }
        } label: { Text(editing ? String(localized: "Done") : String(localized: "Edit")) }
            .accessibilityIdentifier("editConversations")
    }

    private var settingsButton: some View {
        Button { panel = .settings } label: { Image(systemName: "gear") }
            .accessibilityLabel(String(localized: "Settings"))
    }

    private var sidebarNewConversationButton: some View {
        Button { openNewConversation() } label: { Image(systemName: "square.and.pencil") }
            .accessibilityLabel(String(localized: "New conversation"))
            .accessibilityIdentifier("sidebarNewConversation")
    }

    private var deleteButton: some View {
        Button(role: .destructive) {
            for id in selectedConversations { sessions.delete(id) }
            withAnimation { editing = false }
            selectedConversations = []
        } label: { Image(systemName: "trash") }
        .disabled(selectedConversations.isEmpty || selectedConversations.contains { model.isRunning(in: $0) })
        .accessibilityLabel(String(localized: "Delete"))
        .accessibilityIdentifier("deleteSelectedConversations")
    }

    private func toggleSidebar() {
        dismissKeyboard()
        if isRegularLayout {
            withAnimation(.spring(duration: 0.28, bounce: 0)) {
                regularSidebarVisible.toggle()
                if !regularSidebarVisible {
                    editing = false
                    selectedConversations = []
                }
            }
        } else if compactSidebarOpen {
            closeSidebar(animated: true)
        } else {
            withAnimation(.spring(duration: 0.28, bounce: 0)) {
                sidebarMounted = true
                compactSidebarOpen = true
                dragMode = .none
                drawerDragOffset = 0
            }
        }
    }

    private func closeSidebar(animated: Bool = true) {
        dismissKeyboard()
        let apply = {
            compactSidebarOpen = false
            dragMode = .none
            drawerDragOffset = 0
            editing = false
            selectedConversations = []
        }
        if animated {
            withAnimation(.spring(duration: 0.28, bounce: 0)) {
                apply()
            } completion: {
                if !compactSidebarOpen && dragMode == .none {
                    sidebarMounted = false
                }
            }
        } else {
            apply()
            sidebarMounted = false
        }
    }

    private func selectConversation(_ id: UUID) {
        dismissKeyboard()
        if let previous = activeConversationID, previous != id {
            model.discardConversationDraft(previous)
        }
        activeConversationID = id
        if !isRegularLayout { closeSidebar() }
    }

    private func openNewConversation(closeSidebar shouldCloseSidebar: Bool = true) {
        dismissKeyboard()
        if shouldCloseSidebar && !isRegularLayout { closeSidebar() }
        let previous = activeConversationID
        let id = model.createConversationDraft(mode: .live)
        if let previous, previous != id {
            model.discardConversationDraft(previous)
        }
        activeConversationID = id
    }

    private func dismissKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
}

#if DEBUG
extension ContentView {
    init(previewingConversationList model: AgentViewModel) {
        self.init(model: model, statusPiP: StatusPiPController(),
                  commands: SessionCommandService(sessions: model.sessions, runner: model))
        _activeConversationID = State(initialValue: model.sessions.conversations.first?.id)
        _compactSidebarOpen = State(initialValue: true)
        _sidebarMounted = State(initialValue: true)
    }
}
#endif

private struct DrawerPanGesture: UIGestureRecognizerRepresentable {
    let isOpen: Bool
    let onBegan: () -> Void
    let onChanged: (CGFloat) -> Void
    let onEnded: (CGFloat, CGFloat, Bool) -> Void

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var isOpen = false

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
            let v = pan.velocity(in: pan.view)
            let t = pan.translation(in: pan.view)
            let dx = (abs(v.x) > 1 || abs(v.y) > 1) ? v.x : t.x
            let dy = (abs(v.x) > 1 || abs(v.y) > 1) ? v.y : t.y
            guard abs(dx) > abs(dy) * 1.25 else { return false }
            return isOpen ? dx < 0 : dx > 0
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            false
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            guard otherGestureRecognizer is UIPanGestureRecognizer else { return false }
            if let textView = otherGestureRecognizer.view as? UITextView,
               otherGestureRecognizer !== textView.panGestureRecognizer {
                return false
            }
            if !isOpen,
               let scrollView = otherGestureRecognizer.view as? UIScrollView,
               otherGestureRecognizer === scrollView.panGestureRecognizer,
               scrollView.contentSize.width > scrollView.bounds.width + 1,
               scrollView.contentOffset.x > -scrollView.adjustedContentInset.left + 1 {
                return false
            }
            return true
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            guard !isOpen,
                  let scrollView = otherGestureRecognizer.view as? UIScrollView,
                  otherGestureRecognizer === scrollView.panGestureRecognizer,
                  scrollView.contentSize.width > scrollView.bounds.width + 1,
                  scrollView.contentOffset.x > -scrollView.adjustedContentInset.left + 1 else {
                return false
            }
            return true
        }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator {
        Coordinator()
    }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let recognizer = UIPanGestureRecognizer()
        recognizer.maximumNumberOfTouches = 1
        recognizer.cancelsTouchesInView = true
        recognizer.delegate = context.coordinator
        context.coordinator.isOpen = isOpen
        return recognizer
    }

    func updateUIGestureRecognizer(_ recognizer: UIPanGestureRecognizer, context: Context) {
        if recognizer.state == .possible {
            context.coordinator.isOpen = isOpen
        }
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        let translation = recognizer.translation(in: recognizer.view).x
        let velocity = recognizer.velocity(in: recognizer.view).x
        switch recognizer.state {
        case .began:
            onBegan()
            onChanged(translation)
        case .changed:
            onChanged(translation)
        case .ended:
            onEnded(translation, velocity, false)
        case .cancelled, .failed:
            onEnded(translation, velocity, true)
        default:
            break
        }
    }
}
