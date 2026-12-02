import Foundation
import ProviderCore

/// A compiled-in extension. The host installs plugin instances in the desired execution order.
public protocol AgentPlugin: Sendable {
    func registerHooks(in hooks: inout AgentHooks)
    var tools: [any AgentTool] { get }
    var agents: [AgentDefinition] { get }
    /// Each directory contains a SKILL.md entry point and its resources.
    var skillDirectories: [URL] { get }
}

public extension AgentPlugin {
    func registerHooks(in hooks: inout AgentHooks) {}
    var tools: [any AgentTool] { [] }
    var agents: [AgentDefinition] { [] }
    var skillDirectories: [URL] { [] }
}

/// A conversation identity. The host binds sessions to definitions and their tools.
public struct AgentDefinition: Sendable, Identifiable {
    public let id: String
    public let name: String
    public let summary: String
    public let instructions: String
    public let tools: @Sendable (SubagentOrigin?) -> [any AgentTool]

    public init(id: String, name: String, summary: String, instructions: String,
                tools: @escaping @Sendable (SubagentOrigin?) -> [any AgentTool] = { _ in [] }) {
        self.id = id
        self.name = name
        self.summary = summary
        self.instructions = instructions
        self.tools = tools
    }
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

    public let availableTools: Set<String>
    private let turnInstructions: TurnInstructions?

    /// Add guidance to this turn's requests without putting it in session history.
    public func addTurnInstructions(_ text: String) async {
        await turnInstructions?.append(text)
    }

    public init(sessionID: UUID, turnID: UUID? = nil, subagent: SubagentOrigin? = nil) {
        self.init(sessionID: sessionID, turnID: turnID, subagent: subagent, availableTools: [], turnInstructions: nil)
    }

    init(sessionID: UUID, turnID: UUID?, subagent: SubagentOrigin?, availableTools: Set<String>, turnInstructions: TurnInstructions?) {
        self.availableTools = availableTools
        self.turnInstructions = turnInstructions
        self.sessionID = sessionID
        self.turnID = turnID
        self.subagent = subagent
    }
}

actor TurnInstructions {
    private(set) var parts: [String] = []
    func append(_ text: String) { if !text.isEmpty { parts.append(text) } }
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

    fileprivate mutating func append(_ other: Self) { registrations += other.registrations }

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

/// A successful turn, available only after its terminal transaction has been saved.
public struct CommittedAgentTurn: Sendable {
    public typealias GenerateText = @Sendable (_ instructions: String, _ input: String) async throws -> String
    public let userPrompt: String
    public let assistantMessage: String
    public let generateText: GenerateText?
    public init(userPrompt: String, assistantMessage: String, generateText: GenerateText? = nil) {
        self.userPrompt = userPrompt
        self.assistantMessage = assistantMessage
        self.generateText = generateText
    }

    /// Use a separate transport so normal turn teardown cannot cancel plugin work.
    public static func textGenerator(model: String, makeProvider: @escaping @Sendable () throws -> any ModelProvider,
                                     onUsage: @escaping @Sendable (ModelUsage) async -> Void) -> GenerateText {
        { instructions, input in
            var request = ModelRequest(model: model, messages: [], tools: [])
            request.instructions = instructions
            request.input = [.message(role: .user, content: [.text(input)])]
            let prepared = request
            let response = try await StageDeadline.perform(seconds: AgentConfiguration.defaultStageTimeout) {
                try await makeProvider().complete(prepared)
            }
            if let usage = response.usage { await onUsage(usage) }
            guard response.status == .completed, response.toolCalls.isEmpty else {
                throw AgentRuntimeError.invalidTerminal("Plugin text generation did not complete")
            }
            return response.text
        }
    }
}

public struct AgentStopHook: Sendable {
    private var attempts: AgentHook<StopHookInput, String?>
    fileprivate var committed: AgentHook<CommittedAgentTurn, Void>
    public var name: String { attempts.name }
    fileprivate init(_ name: String) {
        attempts = .init(name)
        committed = .init(name)
    }
    public mutating func register(matching predicate: @escaping AgentHook<StopHookInput, String?>.Matcher = { _, _ in true },
                                  _ handler: @escaping AgentHook<StopHookInput, String?>.Handler) {
        attempts.register(matching: predicate, handler)
    }
    public mutating func afterCommit(_ handler: @escaping AgentHook<CommittedAgentTurn, Void>.Handler) {
        committed.register(handler)
    }
    func feedback(_ context: AgentHookContext, _ attempt: StopHookInput) async -> [String] {
        await attempts.feedback(context, attempt)
    }
    func didCommit(_ context: AgentHookContext, _ turn: CommittedAgentTurn) async {
        _ = await committed.dispatch(context, turn)
    }
    fileprivate mutating func append(_ other: Self) {
        attempts.append(other.attempts)
        committed.append(other.committed)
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
    public var subagentStop = AgentStopHook("SubagentStop")
    public var preCompact = AgentHook<CompactionTrigger, String?>("PreCompact")
    public var postCompact = AgentHook<PostCompactInput, Void>("PostCompact")
    public var stop = AgentStopHook("Stop")

    fileprivate mutating func append(_ other: Self) {
        sessionStart.append(other.sessionStart)
        sessionEnd.append(other.sessionEnd)
        userPromptSubmit.append(other.userPromptSubmit)
        preToolUse.append(other.preToolUse)
        permissionRequest.append(other.permissionRequest)
        postToolUse.append(other.postToolUse)
        subagentStart.append(other.subagentStart)
        subagentStop.append(other.subagentStop)
        preCompact.append(other.preCompact)
        postCompact.append(other.postCompact)
        stop.append(other.stop)
    }
}

/// An immutable selection. Snapshots can share the session state of individual plugins.
public final class AgentPluginHost: Sendable {
    public let hooks: AgentHooks
    public let tools: [any AgentTool]
    public let agents: [AgentDefinition]
    public let skillDirectories: [URL]
    private let lifecycles: [PluginSessions]

    public init(plugins: [any AgentPlugin] = []) {
        var hooks = AgentHooks()
        var lifecycles: [PluginSessions] = []
        for plugin in plugins {
            var registered = AgentHooks()
            plugin.registerHooks(in: &registered)
            hooks.append(registered)
            if !registered.sessionStart.isEmpty || !registered.sessionEnd.isEmpty {
                lifecycles.append(PluginSessions(hooks: registered))
            }
        }
        self.hooks = hooks
        self.lifecycles = lifecycles
        self.tools = plugins.flatMap(\.tools)
        self.agents = Self.definitions(plugins.flatMap(\.agents))
        self.skillDirectories = plugins.flatMap(\.skillDirectories)
    }

    public init(combining hosts: [AgentPluginHost]) {
        var hooks = AgentHooks()
        for host in hosts { hooks.append(host.hooks) }
        self.hooks = hooks
        self.lifecycles = hosts.flatMap(\.lifecycles)
        self.tools = hosts.flatMap(\.tools)
        self.agents = Self.definitions(hosts.flatMap(\.agents))
        self.skillDirectories = hosts.flatMap(\.skillDirectories)
    }

    private static func definitions(_ candidates: [AgentDefinition]) -> [AgentDefinition] {
        var ids = Set<String>()
        return candidates.filter { ids.insert($0.id).inserted }
    }

    func openingContext(for id: UUID, source: SessionStartSource) async -> [String] {
        var result: [String] = []
        for lifecycle in lifecycles { result += await lifecycle.openingContext(for: id, source: source) }
        return result
    }

    func didOpen(_ id: UUID) async {
        for lifecycle in lifecycles { await lifecycle.didOpen(id) }
    }

    public func endSession(_ id: UUID, reason: SessionEndReason = .closed) async {
        for lifecycle in lifecycles { await lifecycle.endSession(id, reason: reason) }
    }

    /// The host calls this only when its own policy would ask for confirmation.
    public func permissionDecision(_ context: AgentHookContext, for input: PermissionHookInput) async -> PermissionHookDecision {
        let decisions = await hooks.permissionRequest.dispatch(context, input)
        if decisions.contains(.deny) { return .deny }
        return decisions.contains(.allow) ? .allow : .useHost
    }
}

private actor PluginSessions {
    let hooks: AgentHooks
    init(hooks: AgentHooks) { self.hooks = hooks }
    private enum SessionState {
        case opening(Task<[String], Never>)
        case active
    }
    private var sessions: [UUID: SessionState] = [:]

    func openingContext(for id: UUID, source: SessionStartSource) async -> [String] {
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

    func endSession(_ id: UUID, reason: SessionEndReason) async {
        guard let state = sessions.removeValue(forKey: id) else { return }
        if case .opening(let task) = state { _ = await task.value }
        _ = await hooks.sessionEnd.dispatch(.init(sessionID: id), reason)
    }
}
