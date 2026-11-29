import XCTest
import UIKit
import AgentKit
import ProviderCore
@testable import PhoneAgent

@MainActor final class AgentPresentationTests: XCTestCase {
    func testTerminalDetailPreservesCommandAndSeparatesOutput() throws {
        let command = String(repeating: "echo hello; ", count: 100)
        let data = try JSONSerialization.data(withJSONObject: ["command": command, "description": "Inspect files"])
        let call = ToolInvocation(sessionID: UUID(), turnID: UUID(), call: .init(id: "terminal", name: "bash", arguments: String(decoding: data, as: UTF8.self)))
        let tool = ToolStep(callID: "terminal", name: "bash", state: .succeeded, detail: "",
            result: #"{"stdout":"hello\n","stderr":"missing","exitCode":127,"truncated":true,"timedOut":true}"#,
            arguments: AgentEventProjection.arguments(for: call))
        let content = TerminalToolContent(tool: tool)
        XCTAssertEqual(tool.symbol, "apple.terminal")
        XCTAssertNotNil(UIImage(systemName: tool.symbol))
        XCTAssertEqual(ToolDetailStyle.registered(for: "bash"), .terminal)
        XCTAssertEqual(ToolDetailStyle.registered(for: "read"), .document)
        XCTAssertEqual(ToolDetailStyle.registered(for: "write"), .document)
        XCTAssertEqual(ToolDetailStyle.registered(for: "edit"), .document)
        XCTAssertEqual(ToolDetailStyle.registered(for: "load_skill"), .document)
        XCTAssertEqual(content.command, command)
        XCTAssertEqual(content.result?.stdout, "hello\n")
        XCTAssertEqual(content.result?.stderr, "missing")
        XCTAssertEqual(content.result?.exitCode, 127)
        XCTAssertEqual(content.result?.timedOut, true)
        XCTAssertEqual(content.result?.truncated, true)
        XCTAssertTrue(content.fallback.isEmpty)
        let copied = try XCTUnwrap(content.copyableText(displayArguments: tool.displayArguments))
        XCTAssertTrue(copied.contains("$ " + command))
        XCTAssertTrue(copied.contains("hello\n"))
        XCTAssertTrue(copied.contains("missing"))
    }

    func testTerminalDetailKeepsUnstructuredAndUnknownResults() {
        let failed = ToolStep(callID: "error", name: "bash", state: .failed, detail: "", result: "Command was not dispatched")
        XCTAssertNil(TerminalToolContent(tool: failed).result)
        XCTAssertEqual(TerminalToolContent(tool: failed).fallback, failed.result)
        XCTAssertEqual(TerminalToolContent(tool: failed).copyableText(displayArguments: failed.displayArguments), failed.result)
        let unknown = ToolStep(callID: "unknown", name: "bash", state: .outcomeUnknown, detail: "")
        XCTAssertEqual(TerminalToolContent(tool: unknown).fallback, unknown.displayResult)
        XCTAssertFalse(TerminalToolContent(tool: unknown).fallback.isEmpty)
    }

    func testFileToolDetailCopyableTextExtractsContentAndDiffs() {
        let readTool = ToolStep(callID: "r1", name: "read", state: .succeeded, detail: "",
            result: #"{"file_path":"notes.md","content":"hello\nworld"}"#,
            arguments: #"{"file_path":"notes.md"}"#)
        XCTAssertEqual(FileToolDetailContent.copyableText(for: readTool), "hello\nworld")

        let writeTool = ToolStep(callID: "w1", name: "write", state: .succeeded, detail: "",
            result: #"{"written":true}"#,
            arguments: #"{"file_path":"a.txt","content":"line1\nline2"}"#)
        XCTAssertEqual(FileToolDetailContent.copyableText(for: writeTool), "+ line1\n+ line2")

        let editTool = ToolStep(callID: "e1", name: "edit", state: .succeeded, detail: "",
            result: #"{"edited":true}"#,
            arguments: #"{"file_path":"a.txt","old_string":"old","new_string":"new"}"#)
        XCTAssertEqual(FileToolDetailContent.copyableText(for: editTool), "- old\n+ new")

        let skillTool = ToolStep(callID: "s1", name: "load_skill", state: .succeeded, detail: "",
            result: ##"{"content":"# Skill Guide"}"##)
        XCTAssertEqual(FileToolDetailContent.copyableText(for: skillTool), "# Skill Guide")
    }

    func testScreenshotSummaryIsDisplayOnlyAndHistoryPreservesFullResult() throws {
        let input = #"{"image_id":"frame","width":100,"height":200,"accessibility":{"status":"available","nodes":[{"label":"PRIVATE_FIXTURE"}],"atomic":false}}"#
        let tool = ToolStep(callID: "screen", name: "screenshot", state: .succeeded, detail: "", result: input)
        let receipt = tool.displayResult
        XCTAssertEqual(tool.result, input)
        XCTAssertFalse(receipt.contains("PRIVATE_FIXTURE"))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(receipt.utf8)) as? [String: Any])
        let summary = try XCTUnwrap(object["accessibility"] as? [String: Any])
        XCTAssertEqual(summary["status"] as? String, "available")
        XCTAssertEqual(summary["nodeCount"] as? Int, 1)
        XCTAssertEqual(object["image_id"] as? String, "frame")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ConversationStore(directory: directory), id = store.create(mode: .live)
        let run = try XCTUnwrap(store.begin(in: id, query: "screen"))
        let call = ToolInvocation(sessionID: id, turnID: run.runID, call: .init(id: "screen", name: "screenshot", arguments: "{}"))
        AgentEventProjection.record(.toolCompleted(call, .init(content: input)), run: run, frame: nil, in: store)
        store.finish(run, phase: .completed, summary: ""); store.saveNow()
        let restored = ConversationStore(directory: directory)
        let saved = try XCTUnwrap(restored.conversation(id)?.messages.compactMap(\.tool).first)
        XCTAssertEqual(saved.result, input)
        XCTAssertEqual(saved.displayResult, receipt)
    }
    func testConversationReasoningChoicePersistsAndValidatesModelScope() throws {
        let defaults = UserDefaults(suiteName: "conversation-effort-\(UUID())")!
        defer { defaults.removeObject(forKey: ProviderStore.storageKey) }
        let providers = ProviderStore(defaults: defaults)
        var profile = ProviderProfile(settings: .init(baseURL: "https://fixture.invalid/v1", model: "thinking"), models: ["plain"])
        var metadata = DiscoveredModel(id: "thinking", name: "Thinking")
        metadata.reasoningEfforts = ["low", "high"]
        profile.catalog = ModelCatalog(endpoint: try profile.catalogEndpoint(), fetchedAt: Date(), models: [metadata])
        var parameters = ModelParameters(); parameters.values["temperature"] = "0.2"
        profile.modelParameters = ["thinking": parameters]
        try providers.save(profile)
        let model = AgentViewModel(sessions: ConversationStore(inMemory: true), loadPersistentState: false, providers: providers)
        let id = model.createConversation(mode: .live)
        let presentation = AgentPresentationAdapter(model: model, sessionID: id)
        presentation.selectReasoningEffort("high")
        let saved = try XCTUnwrap(ProviderStore(defaults: defaults).profile(profile.id))
        XCTAssertEqual(saved.parameters(for: "thinking").values["temperature"], "0.2")
        XCTAssertEqual(try saved.parameters(for: "thinking").requestFields(providerKind: saved.providerKind, model: saved.metadata(for: "thinking"))["reasoning_effort"] as? String, "high")
        presentation.selectReasoningEffort("unsupported")
        XCTAssertEqual(presentation.reasoningEffort, "high")
        presentation.selectModel("plain")
        XCTAssertNil(presentation.reasoningEffort)
        presentation.selectReasoningEffort("high")
        XCTAssertNil(presentation.reasoningEffort)
        presentation.selectModel("thinking")
        XCTAssertEqual(presentation.reasoningEffort, "high")
        let run = try XCTUnwrap(model.sessions.begin(in: id, query: "busy"))
        presentation.selectReasoningEffort("low")
        XCTAssertEqual(presentation.reasoningEffort, "high")
        model.sessions.finish(run, phase: .completed, summary: "")
        presentation.selectReasoningEffort(nil)
        XCTAssertNil(ProviderStore(defaults: defaults).profile(profile.id)?.parameters(for: "thinking").reasoningEffort)
    }
    func testConversationDraftInheritsChoiceAndCanBeDiscardedWithoutHistory() throws {
        let providers = ProviderStore(defaults: nil)
        let profile = ProviderProfile(settings: .init(model: "default"))
        try providers.save(profile)
        try providers.rememberSelection(providerID: profile.id, model: "last-selected")
        let model = AgentViewModel(sessions: ConversationStore(inMemory: true), loadPersistentState: false, providers: providers)
        for _ in 0..<3 {
            let draft = model.createConversationDraft(mode: .live)
            XCTAssertEqual(model.selectedModel(in: draft), "last-selected")
            XCTAssertTrue(model.sessions.conversations.isEmpty)
            model.discardConversationDraft(draft)
            XCTAssertNil(model.sessions.conversation(draft))
            XCTAssertNil(model.existingExecutionModel(for: draft))
        }
        let saved = model.createConversation(mode: .live)
        model.discardConversationDraft(saved)
        XCTAssertEqual(model.sessions.conversations.map(\.id), [saved])

        let initialDraft = model.createConversationDraft(mode: .live)
        _ = model.executionModel(for: initialDraft)
        let workerBeforeDiscard = model.executionModel(for: saved)
        model.discardConversationDraft(initialDraft)
        XCTAssertTrue(model.executionModel(for: saved) === workerBeforeDiscard)
        XCTAssertTrue(model.existingExecutionModel(for: saved) === workerBeforeDiscard)
    }
    func testLastModelChoiceDefaultsNewSessionsWithoutChangingExistingSessions() throws {
        let providers = ProviderStore(defaults: nil)
        let first = ProviderProfile(name: "First", settings: .init(model: "first"))
        let second = ProviderProfile(name: "Second", settings: .init(model: "second"))
        try providers.save(first); try providers.save(second)
        let sessions = ConversationStore(inMemory: true)
        let model = AgentViewModel(sessions: sessions, loadPersistentState: false, providers: providers)
        let old = model.createConversation(mode: .live)
        XCTAssertEqual(model.selectedProvider(in: old)?.id, first.id)
        let chosen = model.createConversation(mode: .live)
        model.selectProvider(second.id, in: chosen)
        model.selectModel("custom-model", in: chosen)
        model.selectConversation(old)
        XCTAssertEqual(model.selectedModel(in: old), "first")
        let fresh = model.createConversation(mode: .live)
        XCTAssertEqual(model.selectedProvider(in: fresh)?.id, second.id)
        XCTAssertEqual(model.selectedModel(in: fresh), "custom-model")
        XCTAssertEqual(providers.profile(second.id)?.settings.model, "second")
        model.selectModel("ignored", in: UUID())
        let run = try XCTUnwrap(sessions.begin(in: fresh, query: "busy"))
        model.selectProvider(first.id, in: fresh)
        model.selectModel("ignored", in: fresh)
        XCTAssertEqual(providers.lastSelection, .init(providerID: second.id, model: "custom-model"))
        sessions.finish(run, phase: .completed, summary: "")
    }
    func testLastSelectionSurvivesReloadAndRemovedProviderFallsBack() throws {
        let defaults = UserDefaults(suiteName: "last-selection-\(UUID())")!
        defer { defaults.removeObject(forKey: ProviderStore.storageKey) }
        let store = ProviderStore(defaults: defaults)
        let first = ProviderProfile(settings: .init(model: "first"))
        let second = ProviderProfile(settings: .init(model: "second"))
        try store.save(first); try store.save(second)
        try store.rememberSelection(providerID: second.id, model: "outside-catalog")
        let restored = ProviderStore(defaults: defaults)
        let model = AgentViewModel(sessions: ConversationStore(inMemory: true), loadPersistentState: false, providers: restored)
        let session = model.createConversation(mode: .live)
        XCTAssertEqual(model.selectedProvider(in: session)?.id, second.id)
        XCTAssertEqual(model.selectedModel(in: session), "outside-catalog")
        try restored.remove(second.id)
        XCTAssertEqual(restored.defaultSelection?.profile.id, first.id)
        try restored.restore(second.id)
        XCTAssertEqual(restored.defaultSelection?.model, "outside-catalog")
        try restored.rememberSelection(providerID: second.id, model: "")
        XCTAssertEqual(restored.defaultSelection?.model, "second")
        try restored.remove(first.id); try restored.remove(second.id)
        XCTAssertNil(restored.defaultSelection)
    }
    func testSavedProviderKeyPresenceIsScopedAndEmptySavePreservesSyntheticKey() throws {
        var keys: [String: String] = [:]
        let model = AgentViewModel(sessions: ConversationStore(inMemory: true), loadPersistentState: false,
            writeProviderKey: { keys[$1] = $0 }, containsProviderKey: { keys[$0] != nil })
        let draft = ProviderProfile(settings: .init(baseURL: "https://key-fixture.invalid/v1", model: "fixture"))
        XCTAssertFalse(model.hasSavedProviderKey(for: draft))
        XCTAssertTrue(model.saveProvider(draft, key: "UI_TEST_KEY_A"))
        let saved = try XCTUnwrap(model.providers.profile(draft.id))
        XCTAssertTrue(model.hasSavedProviderKey(for: saved))
        var changed = saved
        changed.settings.baseURL = " https://key-fixture.invalid/v1/ "
        XCTAssertTrue(model.hasSavedProviderKey(for: changed))
        changed.settings.baseURL = "https://different.invalid/v1"
        XCTAssertFalse(model.hasSavedProviderKey(for: changed))
        changed = saved; changed.protocolKind = .openRouter
        XCTAssertFalse(model.hasSavedProviderKey(for: changed))
        changed = saved; changed.id = UUID()
        XCTAssertFalse(model.hasSavedProviderKey(for: changed))
        XCTAssertTrue(model.saveProvider(saved, key: ""))
        XCTAssertEqual(keys[saved.keyAccount], "UI_TEST_KEY_A")
        XCTAssertTrue(model.saveProvider(saved, key: "UI_TEST_KEY_B"))
        XCTAssertEqual(keys[saved.keyAccount], "UI_TEST_KEY_B")
        keys.removeValue(forKey: saved.keyAccount)
        XCTAssertFalse(model.hasSavedProviderKey(for: saved))
    }
    func testLongToolResultsSurviveProjectionUpdateAndHistoryRestore() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ConversationStore(directory: directory), id = store.create(mode: .live)
        let run = try XCTUnwrap(store.begin(in: id, query: "long result"))
        let call = ToolInvocation(sessionID: id, turnID: run.runID, call: ModelToolCall(id: "apps", name: "list_apps", arguments: "{}"))
        let text = String(repeating: "完整结果\n", count: 2_000) + "RESULT_END"
        AgentEventProjection.record(.toolPrepared(call), run: run, frame: nil, in: store)
        AgentEventProjection.record(.toolCompleted(call, .init(content: text)), run: run, frame: nil, in: store)
        XCTAssertEqual(store.conversation(id)?.messages.last?.tool?.result, text)
        store.updateTool(callID: "new", name: "load_skill", state: .succeeded, result: text, identity: run)
        store.finish(run, phase: .completed, summary: "")
        store.saveNow()
        let restored = ConversationStore(directory: directory)
        XCTAssertEqual(restored.conversation(id)?.messages.compactMap(\.tool).map(\.result), [text, text])
    }
    private func waitUntil(_ condition: @escaping () -> Bool) async throws {
        for _ in 0..<150 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 40_000_000)
        }
        XCTFail("Offline runtime did not reach expected state")
        throw AppError.timeout
    }
    private func pendingDemo() async throws -> (AgentViewModel, AgentPresentationAdapter, ToolPresentation) {
        let model = AgentViewModel(sessions: ConversationStore(inMemory: true), loadPersistentState: false, toolAuthorizationPolicy: .userConfirmation)
        let id = model.createConversation(mode: .demo)
        let ui = AgentPresentationAdapter(model: model, sessionID: id)
        XCTAssertTrue(ui.dispatch(.send(sessionID: id, text: "演示", cloudConsent: false)))
        try await waitUntil { ui.approvalID != nil }
        let message = try XCTUnwrap(ui.session?.messages.last { $0.tool?.name == "tap" })
        return (model, ui, try XCTUnwrap(ui.presentation(for: message)))
    }
    func testNoArgumentToolsHaveNoParameterPreview() {
        for name in ["screenshot", "list_apps"] {
            XCTAssertNil(AgentEventProjection.arguments(for: ToolInvocation(sessionID: UUID(), turnID: UUID(), call: .init(id: "empty", name: name, arguments: "{}"))))
        }
    }
    func testFileToolArgumentsKeepContentUntruncated() throws {
        let content = String(repeating: "行内容\n", count: 200)
        let data = try JSONSerialization.data(withJSONObject: ["file_path": "todo.md", "content": content])
        let call = ToolInvocation(sessionID: UUID(), turnID: UUID(), call: .init(id: "write", name: "write", arguments: String(decoding: data, as: UTF8.self)))
        let arguments = try XCTUnwrap(AgentEventProjection.arguments(for: call))
        let stored = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? [String: Any])
        XCTAssertEqual(stored["content"] as? String, content, "File tool content must survive in the stored arguments for the detail panel")
        let other = ToolInvocation(sessionID: UUID(), turnID: UUID(), call: .init(id: "t", name: "tap", arguments: "{\"x\":1,\"description\":\"\(String(repeating: "述", count: 300))\"}"))
        let truncated = try XCTUnwrap(AgentEventProjection.arguments(for: other))
        XCTAssertLessThanOrEqual((truncated as NSString).length, 1_024 + 1_024, "Non-file tool strings keep the display budget")
    }
    func testApprovalUsesSessionRunStepAndRequestIdentityAndConsumesOnce() async throws {
        let (model, ui, item) = try await pendingDemo()
        defer { model.stop() }
        let approval = try XCTUnwrap(item.approval)
        XCTAssertEqual(ui.pendingApproval?.identity, item.identity)
        XCTAssertEqual(ui.pendingApproval?.approval?.id, approval.id)
        XCTAssertEqual(ui.pendingApproval?.image?.id, approval.imageID)
        XCTAssertFalse(ui.dispatch(.approve(step: StepIdentity(run: RunIdentity(conversationID: UUID(), runID: item.identity.run.runID), stepID: item.identity.stepID), approvalID: approval.id)))
        XCTAssertFalse(ui.dispatch(.approve(step: StepIdentity(run: RunIdentity(conversationID: ui.sessionID, runID: UUID()), stepID: item.identity.stepID), approvalID: approval.id)))
        XCTAssertFalse(ui.dispatch(.approve(step: StepIdentity(run: item.identity.run, stepID: "other-step"), approvalID: approval.id)))
        XCTAssertFalse(ui.dispatch(.approve(step: item.identity, approvalID: UUID())))
        XCTAssertTrue(ui.dispatch(.approve(step: item.identity, approvalID: approval.id)))
        XCTAssertNil(ui.pendingApproval)
        XCTAssertFalse(ui.dispatch(.approve(step: item.identity, approvalID: approval.id)))
        try await waitUntil { !model.running }
        XCTAssertEqual(ui.session?.messages.compactMap(\.tool).filter { $0.name == "tap" && $0.state == .succeeded }.count, 1)
    }
    func testDenyIsDistinctFromStopAndReleasesPendingApproval() async throws {
        let (model, ui, item) = try await pendingDemo()
        let approval = try XCTUnwrap(item.approval)
        XCTAssertTrue(ui.dispatch(.deny(step: item.identity, approvalID: approval.id)))
        XCTAssertFalse(ui.dispatch(.approve(step: item.identity, approvalID: approval.id)))
        try await waitUntil { !model.stopping }
        XCTAssertNil(model.approval); XCTAssertNil(ui.activeRun)
        XCTAssertNil(ui.pendingApproval)
        XCTAssertEqual(ui.session?.phase, .blocked)
        XCTAssertEqual(ui.session?.messages.compactMap(\.tool).last?.state, .denied)
        XCTAssertFalse(ui.session?.messages.compactMap(\.tool).contains { $0.name == "tap" && $0.state == .succeeded } ?? true)
        // A new, explicit send is possible after cleanup; nothing resumes itself.
        XCTAssertTrue(ui.dispatch(.send(sessionID: ui.sessionID, text: "新一轮", cloudConsent: false)))
        model.stop()
        try await waitUntil { !model.stopping }
    }
    func testStopReleasesApprovalAndStaleStopCannotCancelNextRun() async throws {
        let (model, ui, item) = try await pendingDemo()
        XCTAssertTrue(ui.dispatch(.stop(run: item.identity.run)))
        XCTAssertFalse(ui.dispatch(.stop(run: item.identity.run)))
        try await waitUntil { !model.stopping }
        XCTAssertEqual(ui.session?.phase, .stopped)
        XCTAssertEqual(ui.session?.messages.compactMap(\.tool).last?.state, .cancelled)
        XCTAssertNil(model.approval)
        XCTAssertNil(ui.pendingApproval)
        XCTAssertTrue(ui.dispatch(.send(sessionID: ui.sessionID, text: "下一轮", cloudConsent: false)))
        XCTAssertFalse(ui.dispatch(.stop(run: item.identity.run)))
        XCTAssertTrue(model.running)
        model.stop(); try await waitUntil { !model.stopping }
    }
    func testScreenshotAndApprovalCannotAttachToHistoryOrOtherSession() async throws {
        let (model, ui, item) = try await pendingDemo()
        XCTAssertEqual(item.image?.id, item.approval?.imageID)
        let realMessage = try XCTUnwrap(ui.session?.messages.last { $0.tool?.name == "tap" })
        var historical = realMessage; historical.runID = UUID()
        XCTAssertNil(ui.presentation(for: historical)?.image)
        XCTAssertNil(ui.presentation(for: historical)?.approval)
        let otherID = model.createConversation(mode: .demo)
        let other = AgentPresentationAdapter(model: model, sessionID: otherID)
        XCTAssertNil(other.presentation(for: realMessage)?.image)
        XCTAssertNil(other.presentation(for: realMessage)?.approval)
        XCTAssertNil(other.pendingApproval)
        XCTAssertNotNil(ui.pendingApproval)
        model.stop()
        XCTAssertFalse(ui.dispatch(.send(sessionID: ui.sessionID, text: "过期窗口", cloudConsent: false)))
        try await waitUntil { !model.stopping }
    }
    func testRealEventsKeepProviderReasoningSeparateFromAnswerAndToolParameters() throws {
        let store = ConversationStore(inMemory: true), id = store.create(mode: .demo)
        let run = try XCTUnwrap(store.begin(in: id, query: "test"))
        let assistantID = UUID()
        AgentEventProjection.record(.inferenceStarted(1), run: run, frame: nil, in: store)
        AgentEventProjection.record(.assistantDelta(itemID: assistantID, text: "公开"), run: run, frame: nil, in: store)
        AgentEventProjection.record(.reasoningDelta(itemID: assistantID, text: "服务商提供的可读摘要"), run: run, frame: nil, in: store)
        AgentEventProjection.record(.assistantDelta(itemID: assistantID, text: "回复"), run: run, frame: nil, in: store)
        XCTAssertEqual(store.conversation(id)?.messages.last?.text, "公开回复")
        XCTAssertEqual(store.conversation(id)?.messages.last?.reasoning?.text, "服务商提供的可读摘要")
        let call = ToolInvocation(sessionID: id, turnID: run.runID, call: .init(id: "t", name: "tap", arguments: "{\"x\":100,\"y\":200,\"description\":\"点击演示\",\"api_key\":\"never-display\"}"))
        AgentEventProjection.record(.toolPrepared(call), run: run, frame: nil, in: store)
        let tool = try XCTUnwrap(store.conversation(id)?.messages.last?.tool)
        XCTAssertEqual(tool.state, .requested)
        let data = try XCTUnwrap(tool.arguments?.data(using: .utf8))
        let args = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(args["x"] as? Int, 100); XCTAssertEqual(args["api_key"] as? String, "never-display")
        store.finish(run, phase: .interrupted, summary: "")
        let before = store.conversation(id)?.messages
        AgentEventProjection.record(.assistantDelta(itemID: assistantID, text: "late"), run: run, frame: nil, in: store)
        AgentEventProjection.record(.toolStarted(call), run: run, frame: nil, in: store)
        XCTAssertEqual(store.conversation(id)?.messages, before)
    }
    func testDeniedStepCannotBeRevivedByQueuedEvents() throws {
        let store = ConversationStore(inMemory: true), id = store.create(mode: .demo)
        let run = try XCTUnwrap(store.begin(in: id, query: "test"))
        store.updateTool(callID: "t", name: "tap", state: .denied, result: "拒绝", identity: run)
        store.updateTool(callID: "t", name: "tap", state: .succeeded, result: "错误成功", identity: run)
        XCTAssertEqual(store.conversation(id)?.messages.last?.tool?.state, .denied)
        XCTAssertEqual(store.conversation(id)?.messages.last?.tool?.result, "拒绝")
    }
    func testSavingProviderIsBlockedDuringRunAndCleanup() async throws {
        let (model, ui, item) = try await pendingDemo()
        // This deliberately invalid configuration would fail before any secret
        // access even if the guard regressed. No real credential is read/written.
        let profile = ProviderProfile(settings: ProviderSettings(baseURL: "invalid", model: ""))
        XCTAssertFalse(model.saveProvider(profile, key: ""))
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(ui.dispatch(.stop(run: item.identity.run)))
        XCTAssertFalse(model.saveProvider(profile, key: ""))
        XCTAssertNil(model.errorMessage)
        try await waitUntil { !model.stopping }
    }
}
