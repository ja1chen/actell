// ActivityKit's reference type predates Sendable. All mutations below are
// serialized by tail; no Activity reference is exposed to another owner.
@preconcurrency import ActivityKit
import Foundation
import OSLog

/// Request return, system content change and widget evaluation are separate
/// events. None of them alone acknowledges pixels displayed in the island.
@MainActor private enum AgentActivityTrace {
    private static let logger = Logger(subsystem: "com.ja1chen.PhoneAgent", category: "ActivityLifecycle")
    static func record(_ event: String) {
        if BusinessConsoleLog.enabled { logger.info("\(event, privacy: .public)") }
        BackgroundExecutionTrace.record(event)
    }
}

struct AgentActivitySnapshot: Equatable {
    let attributes: AgentActivityAttributes
    let state: AgentActivityAttributes.ContentState
    let staleDate: Date
    var refreshOnForeground = false
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.attributes.sessionID == rhs.attributes.sessionID && lhs.attributes.runID == rhs.attributes.runID &&
        lhs.attributes.isDemo == rhs.attributes.isDemo && lhs.state == rhs.state && lhs.staleDate == rhs.staleDate &&
        lhs.refreshOnForeground == rhs.refreshOnForeground
    }
}

@MainActor protocol AgentActivityHandle: AnyObject {
    var isActive: Bool { get }
    func update(_ content: ActivityContent<AgentActivityAttributes.ContentState>, alert: AlertConfiguration?) async
    func end(_ content: ActivityContent<AgentActivityAttributes.ContentState>, dismissAt: Date?) async
}

@MainActor private final class SystemAgentActivity: AgentActivityHandle {
    let activity: Activity<AgentActivityAttributes>
    private var serial = 0
    private var contentObservation: Task<Void, Never>?
    private var stateObservation: Task<Void, Never>?
    init(_ activity: Activity<AgentActivityAttributes>) {
        self.activity = activity
        AgentActivityTrace.record("activity.handle id=\(activity.id) run=\(activity.attributes.runID)")
        contentObservation = Task { [weak self, activity] in
            for await content in activity.contentUpdates {
                guard self != nil else { return }
                AgentActivityTrace.record("activity.contentObserved id=\(activity.id) run=\(activity.attributes.runID) phase=\(content.state.phase) operation=\(content.state.operation?.rawValue ?? "none") tools=\(content.state.completedTools) contentTime=\(content.state.updatedAt.timeIntervalSince1970)")
            }
        }
        stateObservation = Task { [weak self, activity] in
            for await state in activity.activityStateUpdates {
                guard self != nil else { return }
                AgentActivityTrace.record("activity.stateObserved id=\(activity.id) run=\(activity.attributes.runID) state=\(state)")
            }
        }
    }
    deinit { contentObservation?.cancel(); stateObservation?.cancel() }
    var isActive: Bool { activity.activityState == .active || activity.activityState == .stale }
    func update(_ content: ActivityContent<AgentActivityAttributes.ContentState>, alert: AlertConfiguration?) async {
        serial += 1
        let write = serial
        AgentActivityTrace.record("activity.writeBegin id=\(activity.id) run=\(activity.attributes.runID) serial=\(write) method=update phase=\(content.state.phase) operation=\(content.state.operation?.rawValue ?? "none") tools=\(content.state.completedTools) alert=\(alert != nil) contentTime=\(content.state.updatedAt.timeIntervalSince1970)")
        await activity.update(content, alertConfiguration: alert)
        AgentActivityTrace.record("activity.systemUpdateReturned id=\(activity.id) run=\(activity.attributes.runID) serial=\(write) requested=\(content.state.phase) observed=\(activity.content.state.phase) state=\(activity.activityState)")
    }
    func end(_ content: ActivityContent<AgentActivityAttributes.ContentState>, dismissAt: Date?) async {
        serial += 1
        let write = serial
        AgentActivityTrace.record("activity.writeBegin id=\(activity.id) run=\(activity.attributes.runID) serial=\(write) method=end phase=\(content.state.phase) contentTime=\(content.state.updatedAt.timeIntervalSince1970)")
        await activity.end(content, dismissalPolicy: dismissAt.map(ActivityUIDismissalPolicy.after) ?? .immediate)
        AgentActivityTrace.record("activity.systemEndReturned id=\(activity.id) run=\(activity.attributes.runID) serial=\(write) requested=\(content.state.phase) observed=\(activity.content.state.phase) state=\(activity.activityState)")
    }
}

/// Single FIFO owns ActivityKit writes, including launch reconciliation. Neither
/// suspension nor a Live Activity grants the executor background time.
@MainActor final class AgentLiveActivityController: ObservableObject {
    @Published private(set) var notice: String?
    private var foreground = true
    private let enabled: Bool
    private var activities: [UUID: any AgentActivityHandle] = [:]
    private let createActivity: ((AgentActivitySnapshot) throws -> any AgentActivityHandle)?
    private var terminalPresented: Set<UUID> = []
    private var executionPresented: Set<UUID> = []
    private var backgroundStartedRuns: Set<UUID> = []
    private var writtenContent: [ObjectIdentifier: ActivityContent<AgentActivityAttributes.ContentState>] = [:]
    private var tail: Task<Void, Never>?
    private var submissionRevision = 0
    private var latest: [UUID: AgentActivitySnapshot] = [:]
    private var backgroundResident = false
    private var residentActivity: (any AgentActivityHandle)?
    private var residentRunID: UUID?
    private let residentAttributes = AgentActivityAttributes(sessionID: UUID(), runID: UUID(), isDemo: false)

    struct ExistingActivity {
        let handle: any AgentActivityHandle
        let state: AgentActivityAttributes.ContentState
    }

    init(enabled: Bool = true, createActivity: ((AgentActivitySnapshot) throws -> any AgentActivityHandle)? = nil,
         existingActivities: [ExistingActivity]? = nil) {
        self.enabled = enabled
        self.createActivity = createActivity
        BackgroundExecutionTrace.record("activity.init enabled=\(enabled)")
        guard enabled else { return }
        // A new process has no resumable continuation. Never adopt an old run.
        let orphans = existingActivities ?? (createActivity == nil
            ? Activity<AgentActivityAttributes>.activities.map {
                ExistingActivity(handle: SystemAgentActivity($0), state: $0.content.state)
            } : [])
        tail = Task {
            for orphan in orphans {
                var state = orphan.state
                if !state.phase.isTerminal { state.phase = .interrupted }
                state.approvalID = nil; state.operation = nil; state.awaitingReply = nil; state.updatedAt = Date()
                await orphan.handle.end(ActivityContent(state: state, staleDate: nil), dismissAt: nil)
                BackgroundExecutionTrace.record("activity.recovered phase=\(state.phase)")
            }
        }
    }

    #if DEBUG
    var activeCountForProbe: Int {
        activities.values.filter(\.isActive).count + (residentActivity?.isActive == true ? 1 : 0)
    }
    #endif

    func setForeground(_ active: Bool) {
        let changed = foreground != active
        if changed { AgentActivityTrace.record("activity.scene foreground=\(active)") }
        foreground = active
        guard active else { return }
        // Returning to the App acknowledges the terminal presentation.
        for snapshot in latest.values where snapshot.state.phase.isTerminal { submit(snapshot) }
        // The system can delay or drop background updates. Refresh every live
        // run's presentation so the island catches up as soon as the user
        // opens the App instead of waiting for the next event.
        let now = Date()
        for snapshot in latest.values where changed && !snapshot.state.phase.isTerminal {
            guard snapshot.state.phase != .awaitingApproval else { continue }
            var state = snapshot.state
            state.updatedAt = now
            let staleDate = snapshot.staleDate == .distantFuture ? snapshot.staleDate : now.addingTimeInterval(30)
            submit(AgentActivitySnapshot(attributes: snapshot.attributes, state: state,
                staleDate: staleDate, refreshOnForeground: true))
        }
        if backgroundResident || residentActivity != nil { enqueueResidentReconciliation() }
    }

    func setBackgroundResident(_ enabled: Bool) {
        backgroundResident = enabled
        enqueueResidentReconciliation()
    }

    private func enqueueResidentReconciliation() {
        guard enabled else { return }
        let previous = tail
        submissionRevision += 1
        tail = Task { [weak self] in
            await previous?.value
            await self?.reconcileResident()
        }
    }

    private func projectedState(_ snapshot: AgentActivitySnapshot) -> AgentActivityAttributes.ContentState {
        var state = snapshot.state
        state.sessionID = snapshot.attributes.sessionID
        state.runID = snapshot.attributes.runID
        state.isDemo = snapshot.attributes.isDemo
        return state
    }

    private var residentCandidate: AgentActivitySnapshot? {
        latest.values.filter { !$0.state.phase.isTerminal && activities[$0.attributes.runID] == nil }
            .max { $0.state.updatedAt < $1.state.updatedAt }
    }

    private func executionAlert(_ snapshot: AgentActivitySnapshot) -> AlertConfiguration? {
        let run = snapshot.attributes.runID
        guard !foreground, backgroundStartedRuns.contains(run),
              snapshot.state.phase != .standby, !snapshot.state.phase.isTerminal,
              executionPresented.insert(run).inserted else { return nil }
        // An alerting update requests a brief expanded presentation. The system
        // owns its duration; progress updates must not repeatedly interrupt it.
        return AlertConfiguration(title: "Task started", body: "\(snapshot.state.title)", sound: .default)
    }

    private func completionAlert(_ snapshot: AgentActivitySnapshot) -> AlertConfiguration? {
        let run = snapshot.attributes.runID
        guard !foreground, backgroundStartedRuns.contains(run),
              snapshot.state.phase == .completed, !terminalPresented.contains(run) else { return nil }
        return AlertConfiguration(title: "Task completed", body: "Tap to view the result", sound: .default)
    }

    private func forgetRun(_ run: UUID) {
        latest.removeValue(forKey: run)
        terminalPresented.remove(run)
        executionPresented.remove(run)
        backgroundStartedRuns.remove(run)
    }

    private func update(_ activity: any AgentActivityHandle,
                        content: ActivityContent<AgentActivityAttributes.ContentState>, alert: AlertConfiguration?,
                        force: Bool = false) async {
        let key = ObjectIdentifier(activity)
        if !force, alert == nil, !content.state.phase.isTerminal, let previous = writtenContent[key] {
            var previousState = previous.state
            previousState.updatedAt = content.state.updatedAt
            let sameExpiry = previous.staleDate == content.staleDate
            let deferredHeartbeat: Bool
            if content.state.phase != .awaitingApproval, let old = previous.staleDate, let new = content.staleDate {
                let extensionInterval = new.timeIntervalSince(old)
                deferredHeartbeat = extensionInterval >= 0 && extensionInterval < 15
            } else { deferredHeartbeat = false }
            if previousState == content.state && (sameExpiry || deferredHeartbeat) {
                AgentActivityTrace.record("activity.updateSkipped reason=unchanged phase=\(content.state.phase)")
                return
            }
        }
        await activity.update(content, alert: alert)
        writtenContent[key] = content
    }

    private func reconcileResident() async {
        guard enabled else { return }
        if residentActivity?.isActive == false { residentActivity = nil; residentRunID = nil }
        let candidate = residentCandidate
        if residentActivity == nil {
            // Standby requests are made only while foregrounded. Background
            // task submission can update this handle without requesting another.
            guard backgroundResident, foreground else { return }
            let now = Date()
            let standby = AgentActivitySnapshot(attributes: residentAttributes,
                state: .init(phase: .standby, completedTools: 0, updatedAt: now), staleDate: .distantFuture)
            guard createActivity != nil || ActivityAuthorizationInfo().areActivitiesEnabled else { return }
            do {
                if let createActivity { residentActivity = try createActivity(standby) }
                else {
                    residentActivity = SystemAgentActivity(try Activity.request(attributes: standby.attributes,
                        content: ActivityContent(state: standby.state, staleDate: nil, relevanceScore: 0), pushType: nil))
                }
                AgentActivityTrace.record("activity.standbyCreated foreground=\(foreground)")
            } catch {
                let error = error as NSError
                AgentActivityTrace.record("activity.standbyFailed domain=\(error.domain) code=\(error.code)")
                return
            }
            if candidate == nil { return }
        }
        guard let activity = residentActivity else { return }
        if let candidate {
            residentRunID = candidate.attributes.runID
            let needsRefresh = candidate.refreshOnForeground &&
                writtenContent[ObjectIdentifier(activity)]?.state.updatedAt != candidate.state.updatedAt
            await update(activity, content: ActivityContent(state: projectedState(candidate), staleDate: candidate.staleDate, relevanceScore: 100),
                         alert: executionAlert(candidate), force: needsRefresh)
        } else if !backgroundResident {
            let state = residentRunID.flatMap { latest[$0] }.map(projectedState)
                ?? .init(phase: .stopped, completedTools: 0, updatedAt: Date())
            await activity.end(ActivityContent(state: state, staleDate: nil), dismissAt: nil)
            writtenContent.removeValue(forKey: ObjectIdentifier(activity))
            residentActivity = nil; residentRunID = nil
        } else {
            residentRunID = nil
            let state = AgentActivityAttributes.ContentState(phase: .standby, completedTools: 0, updatedAt: Date())
            await update(activity, content: ActivityContent(state: state, staleDate: nil, relevanceScore: 0), alert: nil)
        }
        for snapshot in Array(latest.values) where snapshot.state.phase.isTerminal &&
            activities[snapshot.attributes.runID] == nil && snapshot.attributes.runID != residentRunID {
            forgetRun(snapshot.attributes.runID)
        }
    }

    private func applyToResident(_ snapshot: AgentActivitySnapshot) async {
        let run = snapshot.attributes.runID
        if snapshot.state.phase.isTerminal {
            if residentRunID == run, let activity = residentActivity {
                let alert = completionAlert(snapshot)
                await update(activity, content: ActivityContent(state: projectedState(snapshot), staleDate: nil, relevanceScore: 100), alert: alert)
                terminalPresented.insert(run)
            }
        } else {
            guard latest[run] == snapshot else { return }
        }
        await reconcileResident()
    }

    func submit(_ snapshot: AgentActivitySnapshot) {
        let run = snapshot.attributes.runID
        // The first snapshot is submitted synchronously when the task starts.
        // Capture its origin before queued writes or scene changes can run.
        if latest[run] == nil, !foreground,
           snapshot.state.phase != .standby, !snapshot.state.phase.isTerminal {
            backgroundStartedRuns.insert(run)
        }
        latest[run] = snapshot
        guard enabled else {
            BackgroundExecutionTrace.record("activity.skipped disabled=true")
            return
        }
        let previous = tail
        submissionRevision += 1
        tail = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            await self.apply(snapshot)
        }
    }

    /// Keep the caller's execution capability until its queued update returns.
    func waitForPendingUpdates() async {
        // An initial snapshot can be superseded while an older write is in
        // flight. Drain its replacement too before releasing the intent scope.
        var revision: Int
        repeat {
            revision = submissionRevision
            await tail?.value
        } while revision != submissionRevision
    }

    private func apply(_ snapshot: AgentActivitySnapshot) async {
        let run = snapshot.attributes.runID
        if !snapshot.state.phase.isTerminal {
            guard latest[run] == snapshot else { return }
            if snapshot.state.phase != .awaitingApproval,
               activities[run] != nil || residentRunID == run {
                // Tool and stream events often alternate within milliseconds.
                // Superseded snapshots exit immediately; only the newest one
                // waits out the coalescing window, so an event burst cannot
                // back up the serial write queue and freeze presentations.
                try? await Task.sleep(for: .milliseconds(300))
                guard latest[run] == snapshot else { return }
            }
        }
        if backgroundResident, residentActivity == nil { await reconcileResident() }
        if residentActivity != nil, activities[run] == nil {
            await applyToResident(snapshot)
            return
        }
        if snapshot.state.phase.isTerminal {
            AgentActivityTrace.record("activity.terminalRequested run=\(run) phase=\(snapshot.state.phase) foreground=\(foreground) active=\(activities[run]?.isActive == true)")
            if let current = activities[run] {
                if !foreground, snapshot.state.phase != .stopped {
                    let alert = completionAlert(snapshot)
                    await update(current, content: ActivityContent(state: snapshot.state, staleDate: nil, relevanceScore: 100), alert: alert)
                    terminalPresented.insert(run)
                    BackgroundExecutionTrace.record("activity.terminalUpdateReturned phase=\(snapshot.state.phase) alertRequested=\(alert != nil)")
                }
                // A terminal update alone leaves ActivityKit active, including
                // mirrored presentations. End before releasing the run's lease.
                let final = latest[run].flatMap { $0.state.phase.isTerminal ? $0 : nil } ?? snapshot
                await current.end(ActivityContent(state: final.state, staleDate: nil), dismissAt: nil)
                BackgroundExecutionTrace.record("activity.ended phase=\(snapshot.state.phase) foreground=\(foreground)")
                writtenContent.removeValue(forKey: ObjectIdentifier(current))
                activities.removeValue(forKey: run)
                // Preserve a newer snapshot submitted while end was suspended.
                if latest[run] == final { forgetRun(run) }
            } else {
                BackgroundExecutionTrace.record("activity.terminalSkipped phase=\(snapshot.state.phase) reason=noActivity")
                forgetRun(run)
            }
            return
        }
        // Suppress queued obsolete updates and never start after cancellation.
        guard latest[run] == snapshot else { return }
        if activities[run] == nil {
            for previous in Array(latest.values) where previous.attributes.runID != run && previous.state.phase.isTerminal {
                let previousRun = previous.attributes.runID
                if let activity = activities.removeValue(forKey: previousRun) {
                    await activity.end(ActivityContent(state: previous.state, staleDate: nil), dismissAt: nil)
                    writtenContent.removeValue(forKey: ObjectIdentifier(activity))
                }
                forgetRun(previousRun)
            }
        }
        let content = ActivityContent(state: snapshot.state, staleDate: snapshot.staleDate, relevanceScore: 100)
        if let activity = activities[run] {
            guard activity.isActive else {
                BackgroundExecutionTrace.record("activity.skipped inactive=true")
                return
            }
            await update(activity, content: content, alert: executionAlert(snapshot), force: snapshot.refreshOnForeground)
            BackgroundExecutionTrace.record("activity.updated phase=\(snapshot.state.phase) tools=\(snapshot.state.completedTools) active=\(activity.isActive)")
        } else {
            guard createActivity != nil || ActivityAuthorizationInfo().areActivitiesEnabled else {
                BackgroundExecutionTrace.record("activity.denied authorization=false")
                notice = String(localized: "Live Activities are off. You can still view and confirm in the app."); return
            }
            do {
                let activity: any AgentActivityHandle
                if let createActivity { activity = try createActivity(snapshot) }
                else { activity = SystemAgentActivity(try Activity.request(attributes: snapshot.attributes, content: content, pushType: nil)) }
                activities[run] = activity
                BackgroundExecutionTrace.record("activity.created foreground=\(foreground) active=\(activity.isActive)")
                notice = nil
                if activity.isActive, let alert = executionAlert(snapshot) {
                    await update(activity, content: content, alert: alert)
                }
            } catch {
                // Record system error metadata only, never task text or credentials.
                let systemError = error as NSError
                BackgroundExecutionTrace.record("activity.requestFailed domain=\(systemError.domain) code=\(systemError.code) foreground=\(foreground)")
                notice = String(localized: "Live Activities are unavailable. You can still view and confirm in the app.")
            }
        }
    }
}
