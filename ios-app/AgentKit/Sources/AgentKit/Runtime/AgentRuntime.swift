import Foundation
import ProviderCore

/// A registry of independent, single-writer session engines. Hosts inject models and authorized tools.
public actor AgentRuntime {
    private let store: any SessionStore
    private let provider: any ModelProvider
    private let configuration: AgentConfiguration
    private let tools: [any AgentTool]
    private let generatePluginText: CommittedAgentTurn.GenerateText?
    private let plugins: AgentPluginHost
    private let sessionAgents: [UUID: String]
    private let preparePluginTool: @Sendable (any AgentTool) -> (any AgentTool)?
    private var sessions: [UUID: SessionEngine] = [:]
    public init(store: any SessionStore, provider: any ModelProvider, configuration: AgentConfiguration,
                tools: [any AgentTool] = [], plugins: AgentPluginHost = AgentPluginHost(),
                sessionAgents: [UUID: String] = [:], generatePluginText: CommittedAgentTurn.GenerateText? = nil,
                preparePluginTool: @escaping @Sendable (any AgentTool) -> (any AgentTool)? = { $0 }) {
        self.store = store; self.provider = provider; self.configuration = configuration
        self.tools = tools
        self.sessionAgents = sessionAgents
        self.preparePluginTool = preparePluginTool
        self.generatePluginText = generatePluginText
        self.plugins = plugins
    }
    public func createSession(id: UUID = UUID()) async throws -> UUID {
        let engine = engine(id)
        try await engine.create()
        return id
    }
    public func loadSession(_ id: UUID) async throws -> SessionHandle { try await engine(id).load() }
    public func startTurn(in session: UUID, input: TurnInput, turnID: UUID = UUID()) async throws -> TurnHandle {
        try await engine(session).start(input: input, turnID: turnID, subagent: nil)
    }
    /// Runs a delegated turn in its own session using the runtime's ordinary storage, tools and cancellation.
    public func startSubagentTurn(in session: UUID, origin: SubagentOrigin, input: TurnInput, turnID: UUID = UUID()) async throws -> TurnHandle {
        try await engine(session).start(input: input, turnID: turnID, subagent: origin)
    }
    public func cancelTurn(_ turn: UUID, reason: StopReason = .user) async {
        for engine in sessions.values { await engine.cancel(turn: turn, reason: reason) }
    }
    public func compactSession(_ session: UUID, strategy: CompactionStrategy = .automatic) async throws -> CompactionOutcome {
        try await engine(session).compact(strategy: strategy)
    }
    private func engine(_ id: UUID) -> SessionEngine {
        if let value = sessions[id] { return value }
        let definition = sessionAgents[id].flatMap { selected in plugins.agents.first { $0.id == selected } }
        let register: @Sendable (SubagentOrigin?) -> [any AgentTool] = { [tools, plugins, preparePluginTool] origin in
            var names = Set(tools.map { $0.descriptor.name })
            let contributions = plugins.tools + (definition?.tools(origin) ?? [])
            return tools + contributions.compactMap(preparePluginTool).filter { names.insert($0.descriptor.name).inserted }
        }
        let instructions = [configuration.instructions, definition?.instructions].compactMap { $0 }
            .filter { !$0.isEmpty }.joined(separator: "\n\n")
        let value = SessionEngine(id: id, store: store, provider: provider, configuration: configuration,
                                  instructions: instructions, registerTools: register, plugins: plugins, generatePluginText: generatePluginText)
        sessions[id] = value
        return value
    }
}

private actor SessionEngine {
    let id: UUID
    let store: any SessionStore
    let provider: any ModelProvider
    let configuration: AgentConfiguration
    let registerTools: @Sendable (SubagentOrigin?) -> [any AgentTool]
    var tools: [any AgentTool] = []
    let generatePluginText: CommittedAgentTurn.GenerateText?
    let baseInstructions: String
    var instructions: String
    let plugins: AgentPluginHost
    var restored = RestoredContext()
    var active: UUID?
    var generation = UUID()
    var fence: ExecutionFence?
    var task: Task<TurnResult, Never>?
    var continuation: AsyncStream<AgentRuntimeEvent>.Continuation?
    var stopReason: StopReason?
    var lastFailedCompactionRevision: Int?
    init(id: UUID, store: any SessionStore, provider: any ModelProvider, configuration: AgentConfiguration, instructions: String,
         registerTools: @escaping @Sendable (SubagentOrigin?) -> [any AgentTool], plugins: AgentPluginHost, generatePluginText: CommittedAgentTurn.GenerateText?) {
        self.id = id; self.store = store; self.provider = provider; self.configuration = configuration
        self.registerTools = registerTools
        self.plugins = plugins
        self.generatePluginText = generatePluginText
        self.baseInstructions = instructions
        self.instructions = instructions
    }
    var scope: ProviderReplayScope {
        configuration.scope ?? .init(provider: provider.identity.implementation, endpoint: provider.identity.endpoint.absoluteString,
                                     account: "default", model: configuration.model, session: id)
    }
    func create() async throws {
        guard active == nil else { throw AgentRuntimeError.busy }
        active = UUID()
        defer { active = nil }
        restored = try await store.loadContext(id)
        if restored.sequence == 0 {
            let feedback = await plugins.openingContext(for: id, source: .startup)
            try Task.checkCancellation()
            try await commit(.init(sessionID: id, kind: .sessionCreated,
                                   contextItems: HookContextMessage.items(feedback, event: plugins.hooks.sessionStart.name)))
            await plugins.didOpen(id)
        }
    }
    func load() async throws -> SessionHandle {
        guard active == nil else { return .init(id: id, revision: restored.revision, context: restored.items) }
        let operation = UUID(); active = operation
        defer { active = nil }
        restored = try await store.loadContext(id)
        try await recoverMissingCompaction()
        try await closePendingCalls()
        return .init(id: id, revision: restored.revision, context: restored.items)
    }
    func start(input: TurnInput, turnID: UUID, subagent: SubagentOrigin?) async throws -> TurnHandle {
        guard active == nil else { throw AgentRuntimeError.busy }
        tools = registerTools(subagent)
        active = turnID; generation = UUID(); stopReason = nil
        let currentGeneration = generation, currentFence = ExecutionFence()
        fence = currentFence
        let (stream, sink) = AsyncStream<AgentRuntimeEvent>.makeStream(bufferingPolicy: .bufferingNewest(128))
        continuation = sink
        let currentTask = Task { await self.run(input: input, turnID: turnID, subagent: subagent, generation: currentGeneration, fence: currentFence) }
        task = currentTask
        return .init(id: turnID, events: stream, task: currentTask)
    }
    func cancel(turn: UUID, reason: StopReason) async {
        guard active == turn else { return }
        // Fence first: cancellation is effective even if a network or host operation ignores Task cancellation.
        generation = UUID(); stopReason = reason
        await fence?.invalidate()
        task?.cancel()
    }
    func compact(strategy: CompactionStrategy) async throws -> CompactionOutcome {
        guard active == nil else { throw AgentRuntimeError.busy }
        tools = registerTools(nil)
        active = UUID(); generation = UUID()
        let token = generation
        defer { active = nil }
        restored = try await store.loadContext(id)
        try await recoverMissingCompaction()
        try await closePendingCalls()
        try await ensureCompatibleScope()
        try await openPluginSession(generation: token)
        return try await performCompaction(strategy: strategy, generation: token, context: .init(sessionID: id))
    }

    func run(input: TurnInput, turnID: UUID, subagent: SubagentOrigin?, generation token: UUID, fence currentFence: ExecutionFence) async -> TurnResult {
        var finalText = ""
        var assistantID = UUID(), previewText = "", previewReasoning = ""
        let supplements = TurnInstructions()
        let context = AgentHookContext(sessionID: id, turnID: turnID, subagent: subagent,
                                       availableTools: Set(tools.map { $0.descriptor.name }), turnInstructions: nil)
        defer { instructions = baseInstructions }
        do {
            var names = Set<String>()
            for tool in tools { guard names.insert(tool.descriptor.name).inserted else { throw AgentRuntimeError.duplicateToolName(tool.descriptor.name) } }
            restored = try await store.loadContext(id)
            try await recoverMissingCompaction()
            try check(token)
            try await closePendingCalls()
            try await ensureCompatibleScope()
            try check(token)
            let images = try input.images.map(materialize)
            if subagent == nil { try await openPluginSession(generation: token) }
            try check(token)
            let inputHook = subagent == nil ? plugins.hooks.userPromptSubmit : plugins.hooks.subagentStart
            let submission = AgentHookContext(sessionID: id, turnID: turnID, subagent: subagent,
                                              availableTools: context.availableTools, turnInstructions: supplements)
            let feedback = await inputHook.feedback(submission, input.submittedPrompt)
            instructions = await ([baseInstructions] + supplements.parts).filter { !$0.isEmpty }.joined(separator: "\n\n")
            try check(token)
            let userItem = ModelInputItem.message(role: .user, content: [.text(input.text)] + images.map(ModelInputContent.image))
            try await commit(.init(sessionID: id, turnID: turnID, kind: .turnStarted,
                                   contextItems: HookContextMessage.items(feedback, event: inputHook.name) + [userItem],
                                   displayItems: [.init(id: input.itemID, turnID: turnID, role: "user", text: input.text)]))
            emit(.turnStarted(turnID))
            var inferences = 0, performedRejectionRecovery = false, hasCommittedToolResult = false
            var stopHookActive = false
            while true {
                try check(token)
                if let limit = configuration.maximumInferences, inferences >= limit { throw AgentRuntimeError.invalidTerminal("host inference budget exhausted") }
                inferences += 1
                let estimate = estimate()
                if estimate.tokens + configuration.budget.outputReserve + configuration.budget.toolResultReserve >= configuration.budget.softThreshold,
                   lastFailedCompactionRevision != restored.revision {
                    do { _ = try await performCompaction(strategy: .automatic, generation: token, context: context) }
                    catch is CancellationError { throw CancellationError() }
                    catch { try check(token); lastFailedCompactionRevision = restored.revision }
                }
                try ContextProjection.validateClosedTools(restored.items)
                let capabilities = try await provider.capabilities(for: configuration.model)
                guard configuration.storage != .responseChain || capabilities.responseChain else { throw AgentRuntimeError.unsupportedCapability("response chain") }
                guard configuration.storage == .responseChain || capabilities.stateless else { throw AgentRuntimeError.unsupportedCapability("stateless requests") }
                let contextEpoch = restored.snapshot?.epoch ?? UUID()
                let requestEstimatedTokens = conservativeEstimate().tokens
                let inferenceID = UUID()
                var request = ModelRequest(model: configuration.model, messages: [], temperature: configuration.temperature,
                                           maxTokens: configuration.maxOutputTokens, tools: tools.map(\.descriptor).sorted { $0.name < $1.name }.map(\.modelDefinition),
                                           reasoningEffort: configuration.reasoningEffort, id: inferenceID)
                request.instructions = instructions; request.storage = configuration.storage
                request.ownership = .init(turn: turnID, inference: inferenceID, attempt: UUID())
                request.input = restored.items
                if configuration.storage == .responseChain, let snapshot = restored.snapshot, snapshot.scope == scope,
                   let head = snapshot.head, snapshot.headCoveredItemCount <= restored.items.count {
                    request.context = .previousResponse(.init(head, scope: scope))
                    request.input = Array(restored.items.dropFirst(snapshot.headCoveredItemCount))
                }
                request.cachePolicy = configuration.cacheKey.map { .init(key: $0) }
                try await commit(.init(sessionID: id, turnID: turnID, kind: .requestPrepared,
                                       metadata: .object(["requestEstimateTokens": .number(Double(requestEstimatedTokens)), "inferenceID": .string(inferenceID.uuidString), "sourceRevision": .number(Double(restored.revision))])))
                try check(token)
                emit(.inferenceStarted(inferences))
                assistantID = UUID(); previewText = ""; previewReasoning = ""; finalText = ""
                var terminal: ModelResponse?
                let events = StageDeadline.stream(provider.stream(request), idleSeconds: configuration.streamIdleTimeout)
                do {
                for try await event in events {
                    try check(token)
                    switch event {
                    case .text(let text): previewText += text; emit(.assistantDelta(itemID: assistantID, text: text))
                    case .reasoning(let text): previewReasoning += text; emit(.reasoningDelta(itemID: assistantID, text: text))
                    case .terminal(let response):
                        guard terminal == nil else { throw AgentRuntimeError.invalidTerminal("multiple terminals") }
                        terminal = response
                    case .toolCall, .progress: break
                    case .finish: throw AgentRuntimeError.invalidTerminal("legacy finish is not authoritative")
                    case .error(let error): throw error
                    }
                }
                } catch ModelError.rejectedBeforeAcceptance(let reason) {
                    await events.cancel()
                    guard !performedRejectionRecovery else { throw ModelError.rejectedBeforeAcceptance(reason: reason) }
                    performedRejectionRecovery = true
                    switch reason {
                    case .invalidResponseHead:
                        guard case .previousResponse = request.context else { throw ModelError.rejectedBeforeAcceptance(reason: reason) }
                        try await commit(.init(sessionID: id, turnID: turnID, kind: .recovery, contextHead: .init(epoch: UUID(), scope: scope, responseID: nil, coveredItemCount: 0)))
                    case .contextCapacity:
                        let outcome = try await performCompaction(strategy: .automatic, generation: token, context: context)
                        guard outcome.method != .unchanged else { throw AgentRuntimeError.contextCapacity }
                    }
                    continue
                } catch { await events.cancel(); throw error }
                await events.cancel()
                try check(token)
                guard let response = terminal, response.status == .completed else { throw AgentRuntimeError.invalidTerminal("missing completed terminal") }
                guard !response.text.isEmpty || !response.toolCalls.isEmpty || hasCommittedToolResult else { throw AgentRuntimeError.invalidTerminal("empty response") }
                let contextIDs = Set(restored.items.compactMap { item -> String? in if case .replay(.functionCall(let call)) = item { return call.id }; return nil })
                let previousIDs = contextIDs.union(restored.callIDsByTurn[turnID] ?? [])
                try ToolBatchValidator.validate(response.toolCalls, previousCallIDs: previousIDs)
                var replay = try response.output.map { try $0.asReplayInput(scope: scope) }
                if let state = response.replayState {
                    _ = try state.reasoningDetailsForReplay(scope: scope)
                    replay.append(.chatReplayState(state))
                }
                let newItemCount = restored.items.count + replay.count
                var display: [DisplayItem] = []
                if !response.text.isEmpty || response.reasoning?.isEmpty == false {
                    display.append(.init(id: assistantID, turnID: turnID, role: "assistant", text: response.text,
                                         metadata: response.reasoning.map { .object(["reasoning": .string($0)]) }))
                }
                for call in response.toolCalls {
                    let invocation = ToolInvocation(sessionID: id, turnID: turnID, call: call)
                    display.append(.init(id: invocation.displayItemID, turnID: turnID, role: "tool", text: call.name, state: "prepared", metadata: .object(["callID": .string(call.id), "name": .string(call.name), "rawArguments": .string(call.arguments)])))
                }
                let head = ContextHead(epoch: contextEpoch, scope: scope,
                                       responseID: configuration.storage == .responseChain ? response.id : nil,
                                       coveredItemCount: configuration.storage == .responseChain ? newItemCount : 0)
                try await commit(.init(sessionID: id, turnID: turnID, kind: .modelOutput, contextItems: replay,
                                       displayItems: display, usage: response.usage, contextHead: head,
                                       metadata: .object(["requestEstimateTokens": .number(Double(requestEstimatedTokens)), "contextEpoch": .string(contextEpoch.uuidString)])))
                try check(token)
                for item in display where item.role != "tool" { emit(.assistantCommitted(item)) }
                emit(.responseCommitted(response))
                for call in response.toolCalls { emit(.toolPrepared(.init(sessionID: id, turnID: turnID, call: call))) }
                finalText = response.text
                if !response.toolCalls.isEmpty {
                    let finishText = try await executeTools(response.toolCalls, turnID: turnID, context: context, generation: token, fence: currentFence)
                    hasCommittedToolResult = true
                    guard let finishText else { continue }
                    finalText = finishText
                }
                try check(token)
                let stopHook = subagent == nil ? plugins.hooks.stop : plugins.hooks.subagentStop
                let attempt = StopHookInput(lastAssistantMessage: finalText, stopHookActive: stopHookActive, finishedByTool: !response.toolCalls.isEmpty)
                let guidance = await stopHook.feedback(context, attempt)
                try check(token)
                if attempt.finishedByTool || guidance.isEmpty { break }
                try await appendHookContext(guidance, event: stopHook.name, turnID: turnID)
                stopHookActive = true
            }
            try check(token)
            try await commit(.init(sessionID: id, turnID: turnID, kind: .turnEnded))
            let stopHook = subagent == nil ? plugins.hooks.stop : plugins.hooks.subagentStop
            await stopHook.didCommit(context, .init(userPrompt: input.submittedPrompt, assistantMessage: finalText, generateText: generatePluginText))
            return finish(.init(turnID: turnID, status: .completed, text: finalText))
        } catch {
            let cancelled = error is CancellationError || token != generation || stopReason != nil
            // Recovery closes all committed calls; it never invokes the host executor.
            try? await closePendingCalls()
            if restored.snapshot?.head != nil {
                try? await commit(.init(sessionID: id, turnID: turnID, kind: .recovery, contextHead: .init(epoch: UUID(), scope: scope, responseID: nil, coveredItemCount: 0)))
            }
            var interrupted: [DisplayItem] = []
            if !previewText.isEmpty || !previewReasoning.isEmpty {
                interrupted.append(.init(id: assistantID, turnID: turnID, role: "assistant", text: previewText, state: cancelled ? "interrupted" : "failed",
                                         metadata: previewReasoning.isEmpty ? nil : .object(["reasoning": .string(previewReasoning)])))
            }
            try? await commit(.init(sessionID: id, turnID: turnID, kind: .turnInterrupted, displayItems: interrupted))
            return finish(.init(turnID: turnID, status: cancelled ? .interrupted : .failed, text: finalText, error: error.localizedDescription, failure: classify(error, cancelled: cancelled)))
        }
    }

    private func executeTools(_ calls: [ModelToolCall], turnID: UUID, context: AgentHookContext,
                              generation token: UUID, fence: ExecutionFence) async throws -> String? {
        var stopBatch = false, finishText: String?
        var feedback: [String] = []
        for call in calls {
            try check(token)
            let invocation = ToolInvocation(sessionID: id, turnID: turnID, call: call)
            if stopBatch {
                try await record(invocation, outcome: .init(kind: .cancelledBeforeDispatch, content: "The preceding tool ended this batch."))
                continue
            }
            let decisions = await plugins.hooks.preToolUse.dispatch(context, invocation)
            try check(token)
            let reasons = decisions.compactMap { if case .deny(let reason) = $0 { return reason }; return nil }
            if !reasons.isEmpty {
                try await record(invocation, outcome: .init(kind: .denied, content: reasons.joined(separator: "\n")))
                continue
            }
            // Claim is durable before the host gets authorization or any chance to send an effect.
            try await commit(.init(sessionID: id, turnID: turnID, kind: .toolClaimed, toolClaims: [call.id]))
            try check(token)
            emit(.toolStarted(invocation))
            let outcome: ToolOutcome
            var hostCancelled = false
            if let tool = tools.first(where: { $0.descriptor.name == call.name }) {
                do {
                    let execution = ToolExecutionContext(sessionID: id, turnID: turnID, generation: token, fence: fence)
                    try await execution.checkCancellation()
                    outcome = try await tool.execute(invocation, context: execution)
                } catch is CancellationError {
                    hostCancelled = true
                    await fence.invalidate()
                    outcome = .init(kind: .outcomeUnknown, content: "Execution was interrupted after the runtime claim; delivery must be established by the host checkpoint.")
                } catch { outcome = .init(kind: .infrastructureFailure, content: error.localizedDescription) }
            } else { outcome = .init(kind: .validationFailed, content: "No registered tool named \(call.name).") }
            // Known results stay authoritative even if cancellation arrived during the effect.
            try await record(invocation, outcome: outcome)
            if hostCancelled { throw CancellationError() }
            if outcome.kind == .returned {
                feedback += await plugins.hooks.postToolUse.feedback(context, (invocation, outcome))
            }
            stopBatch = outcome.stopsBatch || outcome.finishTurn
            if outcome.finishTurn { finishText = outcome.content }
        }
        try check(token)
        // Chat providers require every call in the batch to have its result before another message.
        try await appendHookContext(feedback, event: plugins.hooks.postToolUse.name, turnID: turnID)
        if stopBatch && finishText == nil { throw CancellationError() }
        return finishText
    }

    private func openPluginSession(generation token: UUID) async throws {
        let source: SessionStartSource = restored.items.isEmpty ? .startup : .resume
        let feedback = await plugins.openingContext(for: id, source: source)
        try check(token)
        try await appendHookContext(feedback, event: plugins.hooks.sessionStart.name, turnID: nil)
        await plugins.didOpen(id)
    }

    private func appendHookContext(_ values: [String], event: String, turnID: UUID?) async throws {
        guard !values.isEmpty else { return }
        try await commit(.init(sessionID: id, turnID: turnID, kind: .sessionUpdated,
                               contextItems: HookContextMessage.items(values, event: event)))
    }

    func recoverMissingCompaction() async throws {
        guard restored.recoveredCompactionMissing else { return }
        try await commit(.init(sessionID: id, kind: .recovery, snapshot: .init(scope: restored.snapshot?.scope, items: restored.items, preservedNativeItemCount: restored.snapshot?.preservedNativeItemCount ?? 0)))
        restored.recoveredCompactionMissing = false
    }
    func ensureCompatibleScope() async throws {
        if let existing = restored.snapshot?.scope, existing != scope {
            let facts = try await store.readContextFacts(id)
            let portable = ContextProjection.portableItems(from: facts)
            try ContextProjection.validateClosedTools(portable)
            try await commit(.init(sessionID: id, kind: .recovery, snapshot: .init(scope: scope, items: portable)))
        }
    }
    func conservativeEstimate() -> TokenEstimate {
        ContextEstimator.estimate(items: restored.items, instructions: instructions,
                                  tools: tools.map(\.descriptor).sorted { $0.name < $1.name }.map(\.modelDefinition), revision: restored.revision)
    }
    func estimate() -> TokenEstimate {
        let coarse = conservativeEstimate()
        guard let measured = restored.lastInputTokens, let baseline = restored.lastInputEstimate,
              restored.calibrationEpoch == restored.snapshot?.epoch else { return coarse }
        let growth = max(0, coarse.tokens - baseline)
        let (calibrated, overflow) = measured.addingReportingOverflow(growth)
        guard !overflow, calibrated <= Int.max / 2 else { return coarse }
        let margin = max(coarse.safetyMargin, calibrated / 10)
        return .init(tokens: calibrated + margin, method: .usageCalibrated, revision: restored.revision, safetyMargin: margin)
    }
    func performCompaction(strategy: CompactionStrategy, generation token: UUID, context: AgentHookContext) async throws -> CompactionOutcome {
        try check(token)
        let sourceRevision = restored.revision, before = estimate().tokens
        let compactionID = UUID()
        guard restored.pendingCalls.isEmpty else { throw AgentRuntimeError.invalidSummary("pending tool calls") }
        let trigger: CompactionTrigger = context.turnID == nil ? .manual : .auto
        let guidance = await plugins.hooks.preCompact.feedback(context, trigger)
        try check(token)
        emit(.compactionStarted)
        try await commit(.init(sessionID: id, turnID: active, kind: .compactionStarted,
                               metadata: .object(["sourceRevision": .number(Double(sourceRevision)), "strategy": .string(strategy.rawValue), "compactionID": .string(compactionID.uuidString), "coveredThroughSequence": .number(Double(restored.sequence))])))
        let needsPublicRebuild = restored.items.contains { if case .replay(.compaction) = $0 { return true }; return false }
        let facts = needsPublicRebuild ? try await store.readContextFacts(id) : []
        let candidate = try await ContextCompressor.candidate(items: restored.items, transactions: facts, scope: scope,
                                                              provider: provider, configuration: configuration, strategy: strategy, guidance: guidance)
        try check(token)
        guard restored.revision == sourceRevision else { throw AgentRuntimeError.invalidSummary("source revision changed") }
        guard let candidate else {
            let unchanged = CompactionOutcome(method: .unchanged, sourceRevision: sourceRevision, targetRevision: sourceRevision, beforeTokens: before, afterTokens: before)
            emit(.compactionCompleted(unchanged)); return unchanged
        }
        let after = ContextEstimator.estimate(items: candidate.items, instructions: instructions, tools: tools.map(\.descriptor).map(\.modelDefinition)).tokens
        guard after < before else { throw AgentRuntimeError.invalidSummary("candidate does not reduce the request") }
        try await commit(.init(sessionID: id, turnID: active, kind: .contextCompacted, usage: candidate.usage,
                               snapshot: .init(scope: scope, items: candidate.items, preservedNativeItemCount: candidate.method == .native ? candidate.items.count : 0),
                               metadata: .object(["sourceRevision": .number(Double(sourceRevision)), "method": .string(candidate.method.rawValue), "compactionID": .string(compactionID.uuidString)])))
        let outcome = CompactionOutcome(method: candidate.method, sourceRevision: sourceRevision, targetRevision: restored.revision, beforeTokens: before, afterTokens: after)
        _ = await plugins.hooks.postCompact.dispatch(context, .init(trigger: trigger, outcome: outcome, summary: candidate.summary))
        emit(.compactionCompleted(outcome)); return outcome
    }
    func closePendingCalls() async throws {
        let calls = restored.pendingCalls
        for pending in calls {
            let invocation = ToolInvocation(sessionID: id, turnID: pending.turnID, call: pending.call)
            let outcome = ToolOutcome(kind: pending.claimed ? .outcomeUnknown : .cancelledBeforeDispatch,
                                      content: pending.claimed ? "Recovered a claimed call without a durable result. It was not replayed; consult the host delivery checkpoint." : "Recovered a prepared call that was never dispatched. It was not replayed.")
            try await record(invocation, outcome: outcome, recovery: true)
        }
    }
    func record(_ invocation: ToolInvocation, outcome: ToolOutcome, recovery: Bool = false) async throws {
        // A tool result is a complete protocol value, including structured JSON.
        // Context budgeting may compact history, but must never clip this value.
        var context: [ModelInputItem] = [.functionResult(callID: invocation.callID, output: outcome.modelContent)]
        let images = try outcome.images.map(materialize)
        let durableOutcome = ToolOutcome(kind: outcome.kind, content: outcome.content, images: images, finishTurn: outcome.finishTurn)
        if !images.isEmpty { context.append(.message(role: .user, content: images.map(ModelInputContent.image))) }
        let item = DisplayItem(id: invocation.displayItemID, turnID: invocation.turnID, role: "tool", text: outcome.content,
                               state: outcome.kind.rawValue, metadata: .object(["callID": .string(invocation.callID), "name": .string(invocation.name), "rawArguments": .string(invocation.rawArguments), "outcome": .string(outcome.kind.rawValue)]))
        try await commit(.init(sessionID: id, turnID: invocation.turnID, kind: recovery ? .recovery : .toolResult,
                               contextItems: context, displayItems: [item], toolResults: [.init(turnID: invocation.turnID, callID: invocation.callID, outcome: durableOutcome)]))
        if !recovery { emit(.toolCompleted(invocation, durableOutcome)) }
    }
    func commit(_ transaction: SessionTransaction) async throws {
        let receipt = try await store.append(transaction, expecting: restored.revision)
        restored.revision = receipt.revision; restored.sequence = receipt.sequence
        if let snapshot = transaction.snapshot { restored.snapshot = snapshot; restored.items = snapshot.items }
        else { restored.items += transaction.contextItems }
        if let head = transaction.contextHead {
            restored.snapshot = .init(epoch: head.epoch, scope: head.scope, items: restored.snapshot?.items ?? [], head: head.responseID, headCoveredItemCount: head.coveredItemCount, preservedNativeItemCount: restored.snapshot?.preservedNativeItemCount ?? 0)
        }
        if restored.calibrationEpoch != restored.snapshot?.epoch {
            restored.lastInputTokens = nil; restored.lastInputEstimate = nil; restored.calibrationEpoch = nil
        }
        if transaction.kind == .modelOutput, let inputTokens = transaction.usage?.promptTokens,
           case .object(let metadata) = transaction.metadata, case .number(let baseline) = metadata["requestEstimateTokens"],
           case .string(let rawEpoch) = metadata["contextEpoch"], let epoch = UUID(uuidString: rawEpoch),
           baseline.isFinite, baseline >= 0, baseline < Double(Int.max), inputTokens >= 0 {
            restored.lastInputTokens = inputTokens; restored.lastInputEstimate = Int(baseline); restored.calibrationEpoch = epoch
        }
        if let usage = transaction.usage { restored.usage.append(usage) }
        for item in transaction.contextItems { if case .replay(.functionCall(let call)) = item, let turn = transaction.turnID { restored.pendingCalls.append(.init(turnID: turn, call: call, claimed: false)); restored.callIDsByTurn[turn, default: []].insert(call.id) } }
        for callID in transaction.toolClaims {
            if let index = restored.pendingCalls.firstIndex(where: { $0.call.id == callID && $0.turnID == transaction.turnID }) { restored.pendingCalls[index].claimed = true }
        }
        for result in transaction.toolResults { restored.pendingCalls.removeAll { $0.turnID == result.turnID && $0.call.id == result.callID } }
    }
    func classify(_ error: any Error, cancelled: Bool) -> TurnFailure {
        if cancelled { return .cancelled }
        if let provider = error as? ModelError { return .provider(provider) }
        if let timeout = error as? ModelStreamStalled { return .timeout(timeout.seconds) }
        if error is StoreError { return .storage }
        if let error = error as? AgentRuntimeError {
            switch error {
            case .contextCapacity: return .contextCapacity
            case .invalidSummary: return .contextCompression
            case .unsupportedCapability: return .unsupportedCapability
            case .cancelled: return .cancelled
            case .invalidTerminal, .duplicateToolName: return .protocolViolation
            case .busy: return .hostFailure
            }
        }
        return .hostFailure
    }
    func materialize(_ image: ModelImage) throws -> ModelImage {
        var copy = ModelImage(data: try image.bytes(), mimeType: image.mimeType)
        copy.observationID = image.observationID; copy.width = image.width; copy.height = image.height
        return copy
    }
    func check(_ token: UUID) throws { try Task.checkCancellation(); guard token == generation else { throw CancellationError() } }
    func emit(_ event: AgentRuntimeEvent) {
        guard let continuation else { return }
        if case .dropped = continuation.yield(event) { _ = continuation.yield(.resyncRequired(sequence: restored.sequence)) }
    }
    func finish(_ result: TurnResult) -> TurnResult {
        emit(.turnFinished(result)); continuation?.finish(); continuation = nil
        active = nil; task = nil; fence = nil
        return result
    }
}
