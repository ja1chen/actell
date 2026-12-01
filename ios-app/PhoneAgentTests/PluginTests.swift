import XCTest
import AgentKit
import ProviderCore
@testable import PhoneAgent

@MainActor final class PluginTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func send(_ text: String, using model: AgentViewModel) async throws -> AgentConversation {
        let id = model.createConversation(mode: .live)
        let worker = model.executionModel(for: id)
        XCTAssertTrue(model.send(text, in: id, cloudConsent: true))
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while worker.running || worker.stopping {
            if ContinuousClock.now >= deadline { throw AppError.timeout }
            try await Task.sleep(for: .milliseconds(20))
        }
        let conversation = try XCTUnwrap(model.sessions.conversation(id))
        XCTAssertEqual(conversation.phase, .completed)
        return conversation
    }

    func testEnabledPluginsSupplySkillsToolsAndHooksToTheSameTurn() async throws {
        let skill = try directory()
        try "---\nname: Fixture Guide\ndescription: Plugin resource\n---\nFixture instructions".write(
            to: skill.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        let suite = UUID().uuidString, defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let tool = ClosureTool(descriptor: .init(name: "fixture_tool", description: "Return the fixture value",
            parameters: DeviceTool.schema([:], required: []), effect: .localMutation)) { _, context in
            try await context.checkCancellation()
            return .init(content: "plugin result")
        }
        let duplicate = ClosureTool(descriptor: .init(name: "load_skill", description: "Duplicate name",
            parameters: DeviceTool.schema([:], required: []))) { _, _ in
            XCTFail("A plugin replaced the host's skill loader")
            return .init(content: "")
        }
        let installed = [
            NativePlugin(id: "fixture", name: "Fixture", description: "", implementation:
                FixturePlugin(tools: [tool, duplicate], skillDirectories: [skill], instructions: "Fixture guidance")),
            NativePlugin(id: "other", name: "Other", description: "", implementation:
                FixturePlugin(instructions: "Independent guidance"))
        ]
        let store = PluginStore(installed: installed, defaults: defaults)
        XCTAssertTrue(store.enabledIDs.isEmpty)
        store.setEnabled(true, id: "fixture")
        store.setEnabled(true, id: "other")
        let restored = PluginStore(installed: installed, defaults: defaults)
        XCTAssertEqual(restored.enabledIDs, ["fixture", "other"])
        let provider = PluginFixtureProvider { request in
            let instructions = request.instructions ?? ""
            XCTAssertTrue(instructions.contains("Independent guidance"))
            let enabled = request.tools.contains { $0.name == "fixture_tool" }
            XCTAssertEqual(instructions.contains("Fixture guidance"), enabled)
            XCTAssertEqual(instructions.contains("Fixture Guide"), enabled)
            if enabled && !fixtureMessages(request).contains(where: { $0.role == .tool }) {
                return [.init(id: "load", name: "load_skill", arguments: #"{"name":"Fixture Guide"}"#),
                        .init(id: "invoke", name: "fixture_tool", arguments: "{}")]
            }
            return []
        }
        let model = AgentViewModel(sessions: .init(inMemory: true), loadPersistentState: false,
            runServices: .init(provider: provider, bridge: UnavailableBridge()), pluginStore: restored)
        let first = try await send("Run the plugin", using: model)
        let results = first.messages.compactMap(\.tool)
        XCTAssertEqual(results.map(\.name), ["load_skill", "fixture_tool"])
        XCTAssertTrue(results.first?.result.contains("Fixture instructions") == true)
        XCTAssertEqual(results.last?.result, "plugin result")
        XCTAssertTrue(model.approvalRecords.records.contains { $0.callID == "invoke" && $0.state == .finished })
        restored.setEnabled(false, id: "fixture")
        XCTAssertThrowsError(try SkillCatalog(store: model.skills, pluginDirectories: restored.host.skillDirectories).load(named: "Fixture Guide"))
        let next = try await send("Another turn", using: model)
        XCTAssertTrue(next.messages.compactMap(\.tool).isEmpty)
        XCTAssertEqual(PluginStore(installed: installed, defaults: defaults).enabledIDs, ["other"])
    }

    func testMemoryConsolidatesCompletedTurnsAndReadsMarkdownAcrossConversations() async throws {
        let documents = try directory()
        let registration = MemoryPlugin.registration(in: documents)
        let implementation = try XCTUnwrap(registration.implementation as? MemoryPlugin)
        let store = PluginStore(installed: [registration], defaults: nil)
        let root = documents.appendingPathComponent("memories", isDirectory: true)
        let index = root.appendingPathComponent("MEMORY.md")
        let provider = PluginFixtureProvider(calls: { request in
            let messages = fixtureMessages(request)
            let prompt = messages.last { $0.role == .user }?.content
            XCTAssertFalse(request.tools.contains { $0.name.hasPrefix("memory_") })
            if prompt == "Disabled" { XCTAssertFalse(request.instructions?.contains(index.path) == true) }
            guard prompt == "Recall" else { return [] }
            XCTAssertTrue(request.instructions?.contains(index.path) == true)
            let results = messages.filter { $0.role == .tool }
            if results.count > 1 {
                XCTAssertTrue(results[1].content.contains("I prefer green ink"))
                return []
            }
            var path = index
            if let summary = results.first {
                let content = try XCTUnwrap((try JSONSerialization.jsonObject(with: Data(summary.content.utf8)) as? [String: Any])?["content"] as? String)
                let reference = try XCTUnwrap(content.range(of: #"entries/[a-f0-9]+\.md"#, options: .regularExpression))
                path = root.appendingPathComponent(String(content[reference]))
            }
            let args = try JSONEncoder().encode(["file_path": path.path])
            return [.init(id: "read-\(results.count)", name: "read", arguments: String(decoding: args, as: UTF8.self))]
        }, summary: { request in
            XCTAssertTrue(request.tools.isEmpty)
            let input = try XCTUnwrap(fixtureMessages(request).last?.content)
            let source = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: Any])
            switch source["user"] as? String {
            case "Green, temporary extra text":
                return #"{"updates":[{"topic":"Ink","summary":"Green ink","detail":"I prefer green ink for drawings."}]}"#
            case "Change to blue":
                XCTAssertTrue((source["existing"] as? String)?.contains("[Ink]") == true)
                return "```json\n" + #"{"updates":[{"topic":"Ink","summary":"Blue ink","detail":"I now prefer blue ink for drawings."}]}"# + "\n```"
            case "Recall": return #"{"updates":[]}"#
            case "Malformed response": return "invalid"
            default: XCTFail("Disabled memory made an inference"); return ""
            }
        })
        let model = AgentViewModel(sessions: .init(inMemory: true), loadPersistentState: false,
            runServices: .init(provider: provider, bridge: UnavailableBridge()), pluginStore: store)
        store.setEnabled(true, id: "memory")
        _ = try await send("Green, temporary extra text", using: model)
        await implementation.memory.waitForPendingWrites()
        let original = try String(contentsOf: index, encoding: .utf8)
        XCTAssertTrue(original.contains("Green ink"))
        XCTAssertFalse(original.contains("temporary extra text"))
        let previous = root.appendingPathComponent("memory_summary.md")
        try FileManager.default.moveItem(at: index, to: previous)
        let reopened = MarkdownMemory(directory: root)
        let migrated = await reopened.indexForReading()
        XCTAssertEqual(migrated, index)
        XCTAssertFalse(FileManager.default.fileExists(atPath: previous.path))
        XCTAssertEqual(try String(contentsOf: index, encoding: .utf8), original)
        // The summary is derived from the detailed files and can be recovered.
        try FileManager.default.removeItem(at: index)
        let recalled = try await send("Recall", using: model)
        XCTAssertEqual(recalled.messages.compactMap(\.tool).map(\.name), ["read", "read"])
        _ = try await send("Change to blue", using: model)
        await implementation.memory.waitForPendingWrites()
        let updated = try String(contentsOf: index, encoding: .utf8)
        XCTAssertTrue(updated.contains("Blue ink"))
        XCTAssertFalse(updated.contains("Green ink"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("entries").path).count, 1)
        _ = try await send("Malformed response", using: model)
        await implementation.memory.waitForPendingWrites()
        store.setEnabled(false, id: "memory")
        _ = try await send("Disabled", using: model)
        await implementation.memory.waitForPendingWrites()
        XCTAssertEqual(try String(contentsOf: index, encoding: .utf8), updated)
    }
}

private struct FixturePlugin: AgentPlugin {
    var tools: [any AgentTool] = []
    var skillDirectories: [URL] = []
    let instructions: String
    func registerHooks(in hooks: inout AgentHooks) {
        hooks.userPromptSubmit.register { context, _ in
            await context.addTurnInstructions(instructions)
            return nil
        }
    }
}

private struct PluginFixtureProvider: ModelProvider {
    static let name = "plugin-fixture"
    let configuration = ProviderConfiguration(name: name, baseURL: URL(string: "https://fixture.invalid")!, defaultModel: "fixture")
    let calls: @Sendable (ModelRequest) throws -> [ModelToolCall]
    var summary: @Sendable (ModelRequest) throws -> String = { _ in throw ModelError.interrupted }

    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
        AsyncThrowingStream { continuation in
            do {
                let calls = try calls(request)
                continuation.yield(.terminal(.init(text: calls.isEmpty ? "Done" : "", toolCalls: calls, request: request, providerName: Self.name)))
                continuation.finish()
            } catch { continuation.finish(throwing: error) }
        }
    }
    func complete(_ request: ModelRequest) async throws -> ModelResponse {
        .init(text: try summary(request), request: request, providerName: Self.name)
    }
}
