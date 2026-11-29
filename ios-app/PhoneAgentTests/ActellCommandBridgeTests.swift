import Foundation
import XCTest
import AgentKit
import ProviderCore
import CommandKit
@testable import PhoneAgent

final class ActellCommandBridgeTests: XCTestCase {
    func testCommandDictionaryIncludesActellCLI() {
        XCTAssertTrue(Set(ShellRuntime.availableCommands).contains("actell"))
    }

    func testBashParameterizedTimeoutDefaultsToFiveMinuteCeilingAndSupportsAdjustment() async throws {
        let workspace = try makeWorkspace()
        let context = makeContext()
        let tool = ExecutionTool(kind: .bash, workspace: workspace, canExecute: { true }, authorizeMutation: { _, _ in true })

        let withinDefaultCap = try await tool.execute(
            makeCall("bash", #"{"description":"Run with 5m timeout","command":"echo ok","timeoutMs":300000}"#, context: context),
            context: context
        )
        XCTAssertEqual(withinDefaultCap.kind, .returned, withinDefaultCap.content)

        let overDefaultCap = try await tool.execute(
            makeCall("bash", #"{"description":"Exceed default 5m ceiling","command":"echo ok","timeoutMs":300001}"#, context: context),
            context: context
        )
        XCTAssertEqual(overDefaultCap.kind, .validationFailed)

        let raisedCapExplicit = try await tool.execute(
            makeCall("bash", #"{"description":"Raise ceiling to 10m","command":"echo ok","timeoutMs":600000,"maxTimeoutMs":600000}"#, context: context),
            context: context
        )
        XCTAssertEqual(raisedCapExplicit.kind, .returned, raisedCapExplicit.content)

        let raisedCapImplicit = try await tool.execute(
            makeCall("bash", #"{"description":"Use maxTimeoutMs directly","command":"echo ok","maxTimeoutMs":420000}"#, context: context),
            context: context
        )
        XCTAssertEqual(raisedCapImplicit.kind, .returned, raisedCapImplicit.content)
    }

    func testPythonVirtualSubprocessRoutesActellLargePayloadAndRejectsExternalCommands() async throws {
        let workspace = try makeWorkspace()
        let largeText = String(repeating: "A", count: 120_000)
        let bridge = SyntheticHostBridge(largePayload: largeText)
        let script = """
        import errno, json, subprocess

        listed = subprocess.run(["actell", "--list"], capture_output=True, text=True, check=True)
        assert json.loads(listed.stdout)["tools"] == ["echo_large", "fail_unknown", "ping"]

        ping = subprocess.run(["actell", "ping"], input=json.dumps({"n": 42}), capture_output=True, text=True, check=True)
        assert json.loads(ping.stdout)["data"]["echo"] == {"n": 42}

        # Bypass outer 64 KiB stdout pipe limit for large structured payloads returned into Python.
        big = subprocess.run(["actell", "echo_large", "{}"], capture_output=True, text=True, check=True)
        big_data = json.loads(big.stdout)["data"]["blob"]
        assert len(big_data) == 120000, len(big_data)

        # Popen.communicate works identically.
        with subprocess.Popen(["actell", "ping", "-"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as proc:
            out, err = proc.communicate(json.dumps({"via": "popen"}))
            assert proc.returncode == 0
            assert json.loads(out)["data"]["echo"] == {"via": "popen"}

        # Deterministic exit code 6 for outcome_unknown.
        unk = subprocess.run(["actell", "fail_unknown", "{}"], capture_output=True, text=True)
        assert unk.returncode == 6
        assert json.loads(unk.stdout)["error"]["outcome_kind"] == "outcome_unknown"

        # Non-actell external process spawning fails explicitly without reentering ios_system.
        rejected = False
        try:
            subprocess.run(["ls"], capture_output=True, text=True)
        except OSError as exc:
            rejected = (exc.errno == errno.ENOSYS)
        assert rejected

        print("virtual_subprocess_ok")
        """
        try script.write(to: workspace.root.appendingPathComponent("check_subproc.py"), atomically: true, encoding: .utf8)
        let result = try await ShellRuntime.shared.run(
            command: "python3 check_subproc.py",
            workspace: workspace.root,
            timeout: 15,
            hostBridge: bridge
        )
        XCTAssertEqual(result.exitCode, 0, result.stderr)
        XCTAssertEqual(result.stdout, "virtual_subprocess_ok\n")
    }

    func testDirectActellCLISharesHostBridgeAndExitCodes() async throws {
        let workspace = try makeWorkspace()
        let bridge = SyntheticHostBridge(largePayload: "short")

        let listed = try await ShellRuntime.shared.run(command: "actell --list", workspace: workspace.root, hostBridge: bridge)
        XCTAssertEqual(listed.exitCode, 0, listed.stderr)
        let listObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(listed.stdout.utf8)) as? [String: Any])
        XCTAssertEqual(listObj["tools"] as? [String], ["echo_large", "fail_unknown", "ping"])

        let piped = try await ShellRuntime.shared.run(
            command: #"echo '{"hello":"cli"}' | actell ping -"#,
            workspace: workspace.root,
            hostBridge: bridge
        )
        XCTAssertEqual(piped.exitCode, 0, piped.stderr)
        let pipedObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(piped.stdout.utf8)) as? [String: Any])
        XCTAssertEqual(((pipedObj["data"] as? [String: Any])?["echo"] as? [String: Any])?["hello"] as? String, "cli")

        let unknown = try await ShellRuntime.shared.run(command: "actell fail_unknown '{}'", workspace: workspace.root, hostBridge: bridge)
        XCTAssertEqual(unknown.exitCode, 6)
    }

    func testDeviceCommandAdapterObserveSavesImageSupportsConsecutiveTapsAndStopsOnUnknownOutcome() async throws {
        let workspace = try makeWorkspace()
        let bridge = SyntheticAXDeviceBridge()
        let coordinator = ActionCoordinator(
            bridge: bridge,
            limits: AgentLimits(),
            approve: { _ in true },
            onImage: { _, _ in },
            onReceipt: { _ in },
            authorizationMode: .task,
            screenInformationMode: .screenshot
        )
        let adapter = DeviceCommandAdapter(
            coordinator: coordinator,
            workspaceRoot: workspace.root,
            parentCallID: "bash-1",
            maxActions: 10
        )

        // Pure AX observe returns logical bounds and enables consecutive fractional taps.
        let axResp = await adapter.handle(tool: "observe", payloadJSON: #"{"mode":"accessibility"}"#)
        XCTAssertEqual(axResp.exitCode, 0, axResp.stdoutJSON)
        let axObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(axResp.stdoutJSON.utf8)) as? [String: Any])
        let axData = try XCTUnwrap(axObj["data"] as? [String: Any])
        XCTAssertEqual((axData["accessibility"] as? [String: Any])?["status"] as? String, "available")
        XCTAssertNil(axData["image_path"])

        // Optional explicit pid forwards directly to explicit-PID observation and preserves logical tap coordinates.
        let pidResp = await adapter.handle(tool: "observe", payloadJSON: #"{"mode":"accessibility","pid":4242}"#)
        XCTAssertEqual(pidResp.exitCode, 0, pidResp.stdoutJSON)
        let recordedPIDs = await bridge.recordedAccessibilityPIDs
        XCTAssertEqual(recordedPIDs, [nil, 4242])

        // Consecutive taps without re-observing.
        let tap1 = await adapter.handle(tool: "tap", payloadJSON: #"{"x":100.5,"y":200.5,"description":"Tap tile 1"}"#)
        let tap2 = await adapter.handle(tool: "tap", payloadJSON: #"{"x":220.5,"y":200.5,"description":"Tap tile 2"}"#)
        XCTAssertEqual(tap1.exitCode, 0, tap1.stdoutJSON)
        XCTAssertEqual(tap2.exitCode, 0, tap2.stdoutJSON)
        let tapCount = await bridge.recordedTaps.count
        XCTAssertEqual(tapCount, 2)

        // Invalid pid values fail validation cleanly.
        let badPID = await adapter.handle(tool: "observe", payloadJSON: #"{"mode":"accessibility","pid":0}"#)
        XCTAssertEqual(badPID.exitCode, 2, badPID.stdoutJSON)
        let boolPID = await adapter.handle(tool: "observe", payloadJSON: #"{"mode":"accessibility","pid":true}"#)
        XCTAssertEqual(boolPID.exitCode, 2, boolPID.stdoutJSON)

        // Screenshot observe saves image to workspace file and returns image_path.
        let imgResp = await adapter.handle(tool: "observe", payloadJSON: #"{"mode":"screenshot","save_image_path":"shot.png"}"#)
        XCTAssertEqual(imgResp.exitCode, 0, imgResp.stdoutJSON)
        let imgObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(imgResp.stdoutJSON.utf8)) as? [String: Any])
        let imgData = try XCTUnwrap(imgObj["data"] as? [String: Any])
        XCTAssertEqual(imgData["image_path"] as? String, "shot.png")
        XCTAssertTrue(FileManager.default.fileExists(atPath: workspace.root.appendingPathComponent("shot.png").path))

        // Post-dispatch failure surfaces deterministic exit code 6 (outcome_unknown) and invalidates reference.
        await bridge.setFailNextTap(true)
        let failedTap = await adapter.handle(tool: "tap", payloadJSON: #"{"x":50,"y":60,"description":"Tap check"}"#)
        XCTAssertEqual(failedTap.exitCode, 6, failedTap.stdoutJSON)
        let failObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(failedTap.stdoutJSON.utf8)) as? [String: Any])
        XCTAssertEqual((failObj["error"] as? [String: Any])?["outcome_kind"] as? String, "outcome_unknown")
    }

    func testModelCommandAdapterProxiesStatelessJSONAndImageAndEnforcesBudget() async throws {
        let workspace = try makeWorkspace()
        // Write minimal valid PNG header + data
        let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D])
        try pngBytes.write(to: workspace.root.appendingPathComponent("frame.png"))

        let provider = CapturingStatelessProvider(replyText: "```json\n{\"tiles\":[\"I\",\"like\",\"apples\"]}\n```")
        let tokenCounter = TokenCounter()
        let adapter = ModelCommandAdapter(
            provider: provider,
            fallbackModel: "fixture-model",
            workspaceRoot: workspace.root,
            maxCalls: 1,
            canExecute: { true },
            onUsage: { usage in await tokenCounter.add(usage.totalTokens ?? 0) }
        )

        let req = #"{"system":"Translate accurately.","messages":[{"role":"user","content":"Translate","image_paths":["frame.png"]}],"response_format":"json"}"#
        let resp = await adapter.handle(payloadJSON: req)
        XCTAssertEqual(resp.exitCode, 0, resp.stdoutJSON)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(resp.stdoutJSON.utf8)) as? [String: Any])
        let data = try XCTUnwrap(obj["data"] as? [String: Any])
        let parsed = try XCTUnwrap(data["json"] as? [String: Any])
        XCTAssertEqual(parsed["tiles"] as? [String], ["I", "like", "apples"])

        let rawCaptured = await provider.lastRequest
        let captured = try XCTUnwrap(rawCaptured)
        XCTAssertEqual(captured.storage, StoragePolicy.none)
        XCTAssertEqual(captured.context, .stateless)
        XCTAssertEqual(captured.execution, .foreground)
        XCTAssertTrue(captured.tools.isEmpty)
        XCTAssertEqual(captured.messages.last?.images.first?.mimeType, "image/png")
        let totalTokens = await tokenCounter.total
        XCTAssertEqual(totalTokens, 42)

        // Second call exceeds maxCalls == 1.
        let overBudget = await adapter.handle(payloadJSON: #"{"prompt":"again"}"#)
        XCTAssertEqual(overBudget.exitCode, 4)
    }

    @MainActor func testEndToEndAgentRunWithBashPythonCallingActellObserveLLMAndConsecutiveTaps() async throws {
        let store = ConversationStore(inMemory: true)
        let deviceBridge = SyntheticAXDeviceBridge()
        let script = """
        import json, subprocess

        def call(tool, payload):
            res = subprocess.run(["actell", tool], input=json.dumps(payload), capture_output=True, text=True)
            assert res.returncode == 0, f"{tool} failed: {res.returncode} {res.stdout} {res.stderr}"
            return json.loads(res.stdout)["data"]

        obs = call("observe", {"mode": "accessibility"})
        assert obs["accessibility"]["status"] == "available"
        plan = call("llm", {"prompt": "Choose two tiles", "response_format": "json"})
        tiles = plan["json"]["tiles"]
        assert tiles == ["I", "apples"]
        call("tap", {"x": 80.0, "y": 500.0, "description": "Tap tile I"})
        call("tap", {"x": 180.0, "y": 500.0, "description": "Tap tile apples"})
        print(json.dumps({"status": "completed", "taps": len(tiles)}))
        """

        let provider = ScriptWorkflowFixtureProvider()
        let model = AgentViewModel(
            sessions: store,
            loadPersistentState: false,
            runServices: .init(provider: provider, bridge: deviceBridge)
        )
        let conversationID = model.createConversation(mode: .live)
        let workspaceDir = try store.workspaceDirectory(conversationID)
        addTeardownBlock { try? FileManager.default.removeItem(at: workspaceDir) }
        try script.write(to: workspaceDir.appendingPathComponent("run_duo.py"), atomically: true, encoding: .utf8)

        XCTAssertTrue(model.send("Run the scripted workflow", in: conversationID, cloudConsent: true))
        for _ in 0..<250 {
            if !model.running && !model.stopping { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(model.running)
        XCTAssertEqual(store.conversation(conversationID)?.phase, .completed)

        let tapCount = await deviceBridge.recordedTaps.count
        XCTAssertEqual(tapCount, 2)
        // Main chat timeline contains only the single top-level bash tool card, not orphan child taps.
        let toolNames = store.conversation(conversationID)?.messages.compactMap(\.tool).map(\.name) ?? []
        XCTAssertEqual(toolNames, ["bash"])
        // All approval records (outer bash + 2 nested taps) are recorded and cleanly finished.
        XCTAssertEqual(model.approvalRecords.records.count, 3)
        XCTAssertTrue(model.approvalRecords.records.allSatisfy { $0.state == .finished })
    }

    func testBlockedPythonActellCallCancelsImmediatelyOnTimeout() async throws {
        let workspace = try makeWorkspace()
        let bridge = BlockingHostBridge()
        let start = Date()
        let result = try await ShellRuntime.shared.run(
            command: #"python3 -c "import subprocess; subprocess.run(['actell', 'slow', '{}'], capture_output=True, text=True)""#,
            workspace: workspace.root,
            timeout: 0.25,
            hostBridge: bridge
        )
        XCTAssertTrue(result.timedOut)
        XCTAssertEqual(result.exitCode, 124)
        XCTAssertLessThan(Date().timeIntervalSince(start), 3.0)
        // Runtime remains healthy and reusable immediately after cooperative cancellation.
        let next = try await ShellRuntime.shared.run(
            command: #"python3 -c "print('recovered')""#,
            workspace: workspace.root
        )
        XCTAssertEqual(next.exitCode, 0, next.stderr)
        XCTAssertEqual(next.stdout, "recovered\n")
    }

    private func makeWorkspace() throws -> FileWorkspace {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return try FileWorkspace(root: root)
    }

    private func makeContext() -> ToolExecutionContext {
        .init(sessionID: UUID(), turnID: UUID(), generation: UUID(), fence: ExecutionFence())
    }

    private func makeCall(_ name: String, _ args: String, context: ToolExecutionContext) -> ToolInvocation {
        .init(sessionID: context.sessionID, turnID: context.turnID, call: .init(id: UUID().uuidString, name: name, arguments: args))
    }
}

private struct BlockingHostBridge: CommandHostBridge {
    var availableTools: [String] { ["slow"] }
    func invoke(_ request: CommandHostRequest) async -> CommandHostResponse {
        do {
            try await Task.sleep(for: .seconds(15))
            return .success(tool: request.tool, data: ["done": true])
        } catch {
            return .failure(tool: request.tool, code: "cancelled", outcomeKind: "cancelled",
                            message: "Cancelled.", exitCode: .cancelled, cancelled: true)
        }
    }
}

private struct SyntheticHostBridge: CommandHostBridge {
    let largePayload: String
    var availableTools: [String] { ["echo_large", "fail_unknown", "ping"] }
    func invoke(_ request: CommandHostRequest) async -> CommandHostResponse {
        switch request.tool {
        case "ping":
            let parsed = (try? JSONSerialization.jsonObject(with: Data(request.payloadJSON.utf8))) ?? [:]
            return .success(tool: "ping", data: ["echo": parsed])
        case "echo_large":
            return .success(tool: "echo_large", data: ["blob": largePayload])
        case "fail_unknown":
            return .failure(tool: "fail_unknown", code: "outcome_unknown", outcomeKind: "outcome_unknown",
                            message: "Delivery unknown.", exitCode: .outcomeUnknown)
        default:
            return .failure(tool: request.tool, code: "unknown_tool", outcomeKind: "validation_failed",
                            message: "Unknown tool", exitCode: .validationFailed)
        }
    }
}

private actor SyntheticAXDeviceBridge: DeviceBridge {
    var recordedTaps: [(Int, Int)] = []
    var recordedAccessibilityPIDs: [Int32?] = []
    private var failNextTap = false
    private let snapshot = InputDisplaySnapshot(
        context: "synthetic:1",
        token: "geom-v1",
        sampledAt: Date(),
        logicalBounds: NativeDisplayBounds(x: 0, y: 0, width: 390, height: 844)
    )
    private let demo = DemoBridge()

    func setFailNextTap(_ value: Bool) { failNextTap = value }
    func supportsBackgroundExecution(tool: String) async -> Bool { true }
    func inputDisplaySnapshot() async throws -> InputDisplaySnapshot { snapshot }
    func authorizeIndependentInput(_ snapshot: InputDisplaySnapshot, authorizationID: String) async throws {}
    func independentInput(name: String, coordinates: [Int], durationMS: Int, snapshot: InputDisplaySnapshot, authorizationID: String) async throws {
        if failNextTap { failNextTap = false; throw AppError.unknownOutcome }
        if name == "tap", coordinates.count == 2 { recordedTaps.append((coordinates[0], coordinates[1])) }
    }
    func screenshot() async throws -> FrameImage { try await demo.screenshot() }
    func accessibilityObservation() async throws -> Data? {
        try await accessibilityObservation(pid: nil)
    }
    func accessibilityObservation(pid: Int32?) async throws -> Data? {
        recordedAccessibilityPIDs.append(pid)
        let payload: [String: Any] = [
            "status": "available",
            "application": ["bundleId": "com.duolingo.DuolingoMobile", "pid": Int(pid ?? 1234)],
            "nodes": [
                ["nodeId": "n1", "label": "I", "visible": true, "traits": "1", "frame": ["x": 40, "y": 480, "width": 80, "height": 40]]
            ]
        ]
        return try JSONSerialization.data(withJSONObject: payload)
    }
    func approvalContext(imageID: String) async throws -> String { "synthetic:1" }
    func systemActionContext() async throws -> String { "synthetic:1" }
    func acceptApproval(imageID: String) async throws {}
    func authorizeTaskInput(imageID: String) async throws {}
    func authorizeSystemAction(authorizationID: String, taskScoped: Bool) async throws {}
    func tap(x: Int, y: Int, imageID: String) async throws {
        if failNextTap { failNextTap = false; throw AppError.unknownOutcome }
        recordedTaps.append((x, y))
    }
    func drag(fromX: Int, fromY: Int, toX: Int, toY: Int, durationMS: Int, imageID: String) async throws {}
    func stop() async {}
}

private actor TokenCounter {
    private(set) var total = 0
    func add(_ value: Int) { total += value }
}

private actor CapturingStatelessProvider: ModelProvider {
    static let name = "capturing-stateless"
    let replyText: String
    nonisolated let configuration = ProviderConfiguration(
        name: name,
        baseURL: URL(string: "https://fixture.invalid/v1")!,
        defaultModel: "fixture-model"
    )
    private(set) var lastRequest: ModelRequest?

    init(replyText: String) { self.replyText = replyText }

    nonisolated func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
        AsyncThrowingStream { continuation in
            Task {
                await self.record(request)
                let usage = ModelUsage(promptTokens: 30, completionTokens: 12, totalTokens: 42)
                let response = ModelResponse(
                    text: self.replyText,
                    finishReason: .stop,
                    usage: usage,
                    request: request,
                    providerName: self.configuration.name
                )
                continuation.yield(.text(self.replyText))
                continuation.yield(.terminal(response))
                continuation.finish()
            }
        }
    }

    nonisolated func complete(_ request: ModelRequest) async throws -> ModelResponse {
        await record(request)
        return ModelResponse(text: replyText, finishReason: .stop, request: request, providerName: configuration.name)
    }

    private func record(_ request: ModelRequest) { lastRequest = request }
}

private struct ScriptWorkflowFixtureProvider: ModelProvider {
    static let name = "script-workflow-fixture"
    let configuration = ProviderConfiguration(
        name: name,
        baseURL: URL(string: "https://fixture.invalid/v1")!,
        defaultModel: "fixture-model"
    )
    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
        AsyncThrowingStream { continuation in
            let response = respond(request)
            for call in response.toolCalls { continuation.yield(.toolCall(call)) }
            if !response.text.isEmpty { continuation.yield(.text(response.text)) }
            continuation.yield(.terminal(response))
            continuation.finish()
        }
    }
    func complete(_ request: ModelRequest) async throws -> ModelResponse { respond(request) }
    private func respond(_ request: ModelRequest) -> ModelResponse {
        // Nested actell llm call has tools.isEmpty.
        if request.tools.isEmpty {
            let json = #"{"tiles":["I","apples"]}"#
            return ModelResponse(
                text: json,
                finishReason: .stop,
                usage: ModelUsage(promptTokens: 20, completionTokens: 8, totalTokens: 28),
                request: request,
                providerName: configuration.name
            )
        }
        let toolResults = fixtureMessages(request).filter { $0.role == .tool }
        if toolResults.isEmpty {
            let call = ModelToolCall(
                id: "bash-script-1",
                name: "bash",
                arguments: #"{"description":"Run Duolingo script","command":"python3 run_duo.py","timeoutMs":300000}"#
            )
            return ModelResponse(text: "", finishReason: .toolCalls, toolCalls: [call], request: request, providerName: configuration.name)
        }
        return ModelResponse(text: "Script completed.", finishReason: .stop, request: request, providerName: configuration.name)
    }
}
