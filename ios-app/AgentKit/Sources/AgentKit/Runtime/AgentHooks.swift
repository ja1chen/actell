import Foundation
import ProviderCore

/// A compiled-in extension. The host installs plugin instances in the desired execution order.
public protocol AgentPlugin: Sendable {
    func registerHooks(in hooks: inout AgentHooks)
}

public struct SubagentOrigin: Sendable, Equatable {
    public let parentSessionID: UUID
    public let parentTurnID: UUID
    public let agentType: String

    public init(parentSessionID: UUID, parentTurnID: UUID, agentType: String) {
        self.parentSessionID = parentSessionID
        self.parentTurnID = parentTurnID
        self.agentType = agentType
    }
}

public struct AgentHookContext: Sendable {
    public let sessionID: UUID
    public let turnID: UUID?
    public let subagent: SubagentOrigin?

    public init(sessionID: UUID, turnID: UUID? = nil, subagent: SubagentOrigin? = nil) {
        self.sessionID = sessionID
        self.turnID = turnID
        self.subagent = subagent
    }
}

public enum SessionStartSource: String, Sendable { case startup, resume }
public enum SessionEndReason: String, Sendable { case closed, deleted }
public enum CompactionTrigger: String, Sendable { case manual, auto }
public enum PreToolUseDecision: Sendable { case proceed, deny(reason: String) }
public enum PermissionHookDecision: Sendable { case useHost, allow, deny }

public struct PermissionHookInput: Sendable {
    public let toolName: String
    public let callID: String
    public let toolInput: JSONValue
    public let detail: String

    public init(toolName: String, callID: String, toolInput: JSONValue, detail: String) {
        self.toolName = toolName
        self.callID = callID
        self.toolInput = toolInput
        self.detail = detail
    }
}

public struct StopHookInput: Sendable {
    public let lastAssistantMessage: String
    public let stopHookActive: Bool
    /// A host tool can explicitly finish a turn. Plugins can observe that finish.
    public let finishedByTool: Bool
}

public struct PostCompactInput: Sendable {
    public let trigger: CompactionTrigger
    public let outcome: CompactionOutcome
    /// Portable compaction supplies a summary. A native provider can return only opaque replay items.
    public let summary: String?
}

public struct AgentHook<Input: Sendable, Output: Sendable>: Sendable {
    public let name: String
    public typealias Matcher = @Sendable (AgentHookContext, Input) -> Bool
    public typealias Handler = @Sendable (AgentHookContext, Input) async -> Output
    private var registrations: [(matches: Matcher, handle: Handler)] = []

    fileprivate init(_ name: String) { self.name = name }

    public mutating func register(matching predicate: @escaping Matcher = { _, _ in true }, _ handler: @escaping Handler) {
        registrations.append((predicate, handler))
    }

    var isEmpty: Bool { registrations.isEmpty }

    func dispatch(_ context: AgentHookContext, _ input: Input) async -> [Output] {
        var results: [Output] = []
        for registration in registrations where registration.matches(context, input) {
            results.append(await registration.handle(context, input))
        }
        return results
    }
}

enum HookContextMessage {
    private static let prefix = "[Agent hook] "

    static func items(_ feedback: [String], event: String) -> [ModelInputItem] {
        feedback.map { .message(role: .user, content: [.text(prefix + event + "\n"), .text($0)]) }
    }

    /// The runtime puts the submitted prompt in a single text part, optionally followed by images.
    /// A separate origin part distinguishes plugin feedback even when the user types the same label.
    static func isFeedback(_ parts: [ModelInputContent]) -> Bool {
        guard parts.count == 2, case .text(let origin) = parts[0], case .text = parts[1] else { return false }
        return origin.hasPrefix(prefix)
    }
}

extension AgentHook where Output == String? {
    func feedback(_ context: AgentHookContext, _ input: Input) async -> [String] {
        await dispatch(context, input).compactMap { $0 }.filter { !$0.isEmpty }
    }
}

public struct AgentHooks: Sendable {
    public var sessionStart = AgentHook<SessionStartSource, String?>("SessionStart")
    public var sessionEnd = AgentHook<SessionEndReason, Void>("SessionEnd")
    public var userPromptSubmit = AgentHook<String, String?>("UserPromptSubmit")
    public var preToolUse = AgentHook<ToolInvocation, PreToolUseDecision>("PreToolUse")
    public var permissionRequest = AgentHook<PermissionHookInput, PermissionHookDecision>("PermissionRequest")
    public var postToolUse = AgentHook<(invocation: ToolInvocation, outcome: ToolOutcome), String?>("PostToolUse")
    public var subagentStart = AgentHook<String, String?>("SubagentStart")
    public var subagentStop = AgentHook<StopHookInput, String?>("SubagentStop")
    public var preCompact = AgentHook<CompactionTrigger, String?>("PreCompact")
    public var postCompact = AgentHook<PostCompactInput, Void>("PostCompact")
    public var stop = AgentHook<StopHookInput, String?>("Stop")
}

/// Share one host across runners that serve the same conversations, even when their providers change.
public actor AgentPluginHost {
    public nonisolated let hooks: AgentHooks
    private enum SessionState {
        case opening(Task<[String], Never>)
        case active
    }
    private var sessions: [UUID: SessionState] = [:]

    public init(plugins: [any AgentPlugin] = []) {
        var hooks = AgentHooks()
        for plugin in plugins { plugin.registerHooks(in: &hooks) }
        self.hooks = hooks
    }

    func openingContext(for id: UUID, source: SessionStartSource) async -> [String] {
        guard !hooks.sessionStart.isEmpty || !hooks.sessionEnd.isEmpty else { return [] }
        switch sessions[id] {
        case .active: return []
        case .opening(let task): return await task.value
        case nil:
            let task = Task { await hooks.sessionStart.feedback(.init(sessionID: id), source) }
            sessions[id] = .opening(task)
            return await task.value
        }
    }

    /// Keep the opening context available for a retry until the session writer has committed it.
    func didOpen(_ id: UUID) {
        if case .opening = sessions[id] { sessions[id] = .active }
    }

    public func endSession(_ id: UUID, reason: SessionEndReason = .closed) async {
        guard let state = sessions.removeValue(forKey: id) else { return }
        if case .opening(let task) = state { _ = await task.value }
        _ = await hooks.sessionEnd.dispatch(.init(sessionID: id), reason)
    }

    /// The host calls this only when its own policy would ask for confirmation.
    public nonisolated func permissionDecision(_ context: AgentHookContext, for input: PermissionHookInput) async -> PermissionHookDecision {
        let decisions = await hooks.permissionRequest.dispatch(context, input)
        if decisions.contains(.deny) { return .deny }
        return decisions.contains(.allow) ? .allow : .useHost
    }
}
