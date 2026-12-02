import XCTest
import AgentKit
import ProviderCore
import CommandKit
import Network
@testable import PhoneAgent

final class ExecutionToolTests: XCTestCase {
    func testCatalogIncludesBundledCommandsBeyondOriginalSubset() {
        let names = Set(ShellRuntime.availableCommands)
        for command in ["pwd", "cp", "mv", "rm", "mkdir", "sed", "sort", "uniq", "base64", "sh", "sleep"] {
            XCTAssertTrue(names.contains(command), command)
        }
        XCTAssertTrue(names.contains("python"))
        XCTAssertTrue(names.contains("python3"))
        XCTAssertTrue(names.contains("curl"))
        XCTAssertFalse(names.contains("ping"))
        XCTAssertFalse(names.contains("nc"))
    }

    func testCurlVersionAndLoopbackDownload() async throws {
        let workspace = try workspace()
        let version = try await ShellRuntime.shared.run(command: "curl --version", workspace: workspace.root)
        XCTAssertEqual(version.exitCode, 0, version.stderr)
        XCTAssertTrue(version.stdout.contains("libcurl/"), version.stdout)
        XCTAssertTrue(version.stdout.contains("https"), version.stdout)
        let listener = try await curlListener(parameters: .tcp)
        defer { listener.cancel() }
        let port = try XCTUnwrap(listener.port).rawValue
        let result = try await ShellRuntime.shared.run(
            command: "curl --noproxy '*' --fail --silent --show-error --max-time 5 http://127.0.0.1:\(port)/fixture -o downloaded.txt",
            workspace: workspace.root)
        XCTAssertEqual(result.exitCode, 0, result.stderr)
        XCTAssertEqual(try String(contentsOf: workspace.root.appendingPathComponent("downloaded.txt"), encoding: .utf8), "fixture")
        let failed = try await ShellRuntime.shared.run(
            command: "curl --noproxy '*' --fail --silent --show-error --max-time 5 http://127.0.0.1:\(port)/missing",
            workspace: workspace.root)
        XCTAssertEqual(failed.exitCode, 22, failed.stderr)
        XCTAssertEqual(failed.stdout, "")
        // Verify bundled CURL_CA_BUNDLE is visible to curl (including inside sh -c subshells)
        // without leaving CURL_CA_BUNDLE in the host process environment afterward.
        let httpsDirect = try await ShellRuntime.shared.run(
            command: "curl --noproxy '*' --fail --silent --show-error --max-time 5 https://127.0.0.1:\(port)/fixture",
            workspace: workspace.root)
        XCTAssertNotEqual(httpsDirect.exitCode, 77, httpsDirect.stderr)
        XCTAssertEqual(httpsDirect.exitCode, 35, httpsDirect.stderr)
        let httpsSubshell = try await ShellRuntime.shared.run(
            command: "sh -c \"echo \\\"\\$(curl --noproxy '*' --fail --silent --show-error --max-time 5 https://127.0.0.1:\(port)/fixture)\\\"\"",
            workspace: workspace.root)
        XCTAssertFalse(httpsSubshell.stderr.contains("(77)"), httpsSubshell.stderr)
        XCTAssertNil(ProcessInfo.processInfo.environment["CURL_CA_BUNDLE"])
    }

    private func curlListener(parameters: NWParameters) async throws -> NWListener {
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let ready = expectation(description: "curl loopback listener ready")
        let queue = DispatchQueue(label: "actell.tests.curl")
        listener.stateUpdateHandler = { state in if case .ready = state { ready.fulfill() } }
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
                guard let data else { connection.cancel(); return }
                let missing = String(decoding: data, as: UTF8.self).contains(" /missing ")
                let status = missing ? "404 Not Found" : "200 OK"
                let response = Data("HTTP/1.1 \(status)\r\nContent-Length: 7\r\nConnection: close\r\n\r\nfixture".utf8)
                connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: queue)
        await fulfillment(of: [ready], timeout: 3)
        return listener
    }

    func testEmbeddedPythonScriptArgumentsAndFiles() async throws {
        let workspace = try workspace()
        let script = """
        import sys
        assert sys.modules['__main__'].__dict__ is globals()
        assert sys.argv[1:] == ['hello world', '中文']
        with open('script-result.txt', 'w') as output:
            output.write('done')
        print('done', flush=True)
        """
        try script.write(to: workspace.root.appendingPathComponent("script.py"), atomically: true, encoding: .utf8)
        let result = try await ShellRuntime.shared.run(command: "python3 script.py 'hello world' 中文", workspace: workspace.root)
        XCTAssertEqual(result.exitCode, 0, result.stderr)
        XCTAssertEqual(result.stdout, "done\n")
        XCTAssertEqual(try String(contentsOf: workspace.root.appendingPathComponent("script-result.txt"), encoding: .utf8), "done")
    }

    func testEmbeddedPythonNativePackagesAndExceptionRecovery() async throws {
        let workspace = try workspace()
        let script = """
        import io, numpy as np
        from PIL import Image
        image = Image.fromarray(np.zeros((24, 32, 3), dtype=np.uint8))
        for fmt in ['PNG', 'JPEG']:
            stream = io.BytesIO()
            image.save(stream, format=fmt)
            stream.seek(0)
            assert Image.open(stream).size == (32, 24)
        image.save('preview.png')
        print('native packages passed')
        """
        try script.write(to: workspace.root.appendingPathComponent("image.py"), atomically: true, encoding: .utf8)
        let native = try await ShellRuntime.shared.run(command: "python3 image.py", workspace: workspace.root)
        XCTAssertEqual(native.exitCode, 0, native.stderr)
        XCTAssertEqual(native.stdout, "native packages passed\n")
        XCTAssertTrue(FileManager.default.fileExists(atPath: workspace.root.appendingPathComponent("preview.png").path))
        let failed = try await ShellRuntime.shared.run(command: #"python3 -c "raise ValueError('synthetic')""#, workspace: workspace.root)
        XCTAssertEqual(failed.exitCode, 1)
        XCTAssertTrue(failed.stderr.contains("ValueError: synthetic"), failed.stderr)
        let next = try await ShellRuntime.shared.run(command: #"python -c "print('ready')""#, workspace: workspace.root)
        XCTAssertEqual(next.stdout, "ready\n")
        XCTAssertEqual(next.exitCode, 0, next.stderr)
    }

    func testEmbeddedPythonStreamsModulesAndEnvironmentRestoration() async throws {
        let workspace = try workspace()
        let piped = try await ShellRuntime.shared.run(command: #"echo hello | python3 -c "import sys; print(sys.stdin.read().upper(), end='')""#, workspace: workspace.root)
        XCTAssertEqual(piped.exitCode, 0, piped.stderr)
        XCTAssertEqual(piped.stdout, "HELLO\n")
        let redirected = try await ShellRuntime.shared.run(command: #"python3 -c "print('redirected')" > output.txt"#, workspace: workspace.root)
        XCTAssertEqual(redirected.exitCode, 0, redirected.stderr)
        XCTAssertEqual(try String(contentsOf: workspace.root.appendingPathComponent("output.txt"), encoding: .utf8), "redirected\n")
        let module = try await ShellRuntime.shared.run(command: #"python3 -m json.tool output.txt"#, workspace: workspace.root)
        XCTAssertNotEqual(module.exitCode, 0) // Invalid JSON, but the module actually ran.
        XCTAssertFalse(module.stderr.contains("command not found"))
        let changed = try await ShellRuntime.shared.run(command: #"python3 -c "import os, sys; os.environ['ACTELL_PYTHON_TEST']='value'; sys.path.append('leak'); sys.exit(7)""#, workspace: workspace.root)
        XCTAssertEqual(changed.exitCode, 7, changed.stderr)
        let restored = try await ShellRuntime.shared.run(command: #"python3 -c "import os, sys; assert 'ACTELL_PYTHON_TEST' not in os.environ; assert 'leak' not in sys.path; print('restored')""#, workspace: workspace.root)
        XCTAssertEqual(restored.stdout, "restored\n")
        XCTAssertEqual(restored.exitCode, 0, restored.stderr)
    }

    func testEmbeddedPythonTimeoutAndOutputBudget() async throws {
        let workspace = try workspace()
        try "while True:\n    pass\n".write(to: workspace.root.appendingPathComponent("loop.py"), atomically: true, encoding: .utf8)
        let timeout = try await ShellRuntime.shared.run(command: "python3 loop.py", workspace: workspace.root, timeout: 0.2)
        XCTAssertTrue(timeout.timedOut)
        XCTAssertEqual(timeout.exitCode, 124)
        let next = try await ShellRuntime.shared.run(command: #"python3 -c "print('ready')""#, workspace: workspace.root)
        XCTAssertEqual(next.stdout, "ready\n")
        let large = try await ShellRuntime.shared.run(command: #"python3 -c "import sys; sys.stdout.buffer.write(b'x' * 200000)""#, workspace: workspace.root)
        XCTAssertEqual(large.exitCode, 0, large.stderr)
        XCTAssertTrue(large.truncated)
        XCTAssertEqual(large.stdout.utf8.count, 65536)
    }

    func testEmbeddedPythonRepeatedCommandsReleasePipelineDescriptors() async throws {
        guard ProcessInfo.processInfo.environment["RUN_COMMAND_STRESS_TESTS"] == "1" else {
            throw XCTSkip("Explicit command-runtime stress test; set RUN_COMMAND_STRESS_TESTS=1 and select this method")
        }
        let workspace = try workspace()
        _ = try await ShellRuntime.shared.run(command: "python3 -V", workspace: workspace.root)
        let before = try FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count
        for _ in 0..<100 {
            let result = try await ShellRuntime.shared.run(command: #"echo data | python3 -c "import sys; print(sys.stdin.read().strip())""#, workspace: workspace.root)
            XCTAssertEqual(result.exitCode, 0, result.stderr)
            XCTAssertEqual(result.stdout, "data\n")
        }
        let after = try FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count
        XCTAssertLessThanOrEqual(after - before, 8, "Python pipeline input descriptors must be released")
    }

    func testEmbeddedPythonNativeTimeoutRetainsExecutionLaneUntilReturn() async throws {
        let workspace = try workspace()
        let start = Date()
        let result = try await ShellRuntime.shared.run(command: #"python3 -c "import time; time.sleep(0.6)""#, workspace: workspace.root, timeout: 0.1)
        XCTAssertTrue(result.timedOut)
        XCTAssertEqual(result.exitCode, 124)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), 0.5)
        let next = try await ShellRuntime.shared.run(command: #"python3 -c "print('after native')""#, workspace: workspace.root)
        XCTAssertEqual(next.stdout, "after native\n")
    }

    func testMissingCommandReturnsNativeExit127() async throws {
        let workspace = try workspace()
        let result = try await ShellRuntime.shared.run(command: "actell_command_that_does_not_exist --anything", workspace: workspace.root)
        XCTAssertEqual(result.exitCode, 127)
        XCTAssertTrue(result.stderr.contains("command not found"), result.stderr)
        XCTAssertFalse(result.timedOut)
    }

    func testNativeMutationPipesAndPreviouslyFilteredFlags() async throws {
        let workspace = try workspace()
        let commands = ["mkdir -p nested", "echo hello > nested/source.txt", "cp -p nested/source.txt nested/copy.txt",
                        "grep -r hello nested", "cat nested/copy.txt | tr a-z A-Z", "rm nested/copy.txt"]
        for command in commands {
            let result = try await ShellRuntime.shared.run(command: command, workspace: workspace.root)
            XCTAssertEqual(result.exitCode, 0, "\(command): \(result.stderr)")
            if command.contains(" | ") { XCTAssertEqual(result.stdout, "HELLO\n") }
        }
        XCTAssertEqual(try String(contentsOf: workspace.root.appendingPathComponent("nested/source.txt"), encoding: .utf8), "hello\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.root.appendingPathComponent("nested/copy.txt").path))
    }

    func testWorkingDirectoryAndEnvironmentDoNotLeakAcrossCalls() async throws {
        let a = try workspace(), b = try workspace()
        let originalDirectory = FileManager.default.currentDirectoryPath
        let changed = try await ShellRuntime.shared.run(command: "env ACTELL_COMMAND_TEST_MARKER=sample printenv ACTELL_COMMAND_TEST_MARKER", workspace: a.root)
        XCTAssertEqual(changed.stdout, "sample\n")
        let absent = try await ShellRuntime.shared.run(command: "printenv ACTELL_COMMAND_TEST_MARKER", workspace: b.root)
        XCTAssertEqual(absent.stdout, "")
        let pwd = try await ShellRuntime.shared.run(command: "pwd", workspace: b.root)
        let reported = (pwd.stdout.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
        XCTAssertEqual(reported, b.root.path)
        XCTAssertEqual(FileManager.default.currentDirectoryPath, originalDirectory)
    }

    func testWorkingDirectoryAliasesAllowRelativeWrites() async throws {
        // Simulator app containers live under /Users; use /tmp to also exercise
        // Darwin's /tmp versus /private/tmp spelling. Device temp is sandboxed.
        #if targetEnvironment(simulator)
        let parent = URL(fileURLWithPath: "/tmp", isDirectory: true)
        #else
        let parent = FileManager.default.temporaryDirectory
        #endif
        let root = parent.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let originalDirectory = FileManager.default.currentDirectoryPath
        for directory in [root, URL(fileURLWithPath: "/private" + root.path, isDirectory: true)] {
            // The explicit /private alias is only applicable to /tmp or /var.
            guard FileManager.default.fileExists(atPath: directory.path) else { continue }
            let result = try await ShellRuntime.shared.run(command: "echo workspace > marker.txt", workspace: directory)
            XCTAssertEqual(result.exitCode, 0, result.stderr)
            XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("marker.txt"), encoding: .utf8), "workspace\n")
            XCTAssertEqual(FileManager.default.currentDirectoryPath, originalDirectory)
        }
    }

    func testUnavailableWorkingDirectoryDoesNotDispatchCommand() async throws {
        let workspace = try workspace()
        let originalDirectory = FileManager.default.currentDirectoryPath
        for target in [workspace.root.appendingPathComponent("missing"), workspace.root.appendingPathComponent("file")] {
            if target.lastPathComponent == "file" { try Data().write(to: target) }
            let result = try await ShellRuntime.shared.run(command: "echo must-not-run", workspace: target)
            XCTAssertEqual(result.exitCode, 1)
            XCTAssertEqual(result.stdout, "")
            XCTAssertEqual(result.stderr, "Cannot enter command working directory\n")
            XCTAssertEqual(FileManager.default.currentDirectoryPath, originalDirectory)
        }
    }

    func testCommandCanUseParentAbsoluteWorkdirAndChangeDirectories() async throws {
        let base = try workspace(), context = context()
        let conversation = try FileWorkspace(root: base.root.appendingPathComponent("conversation"))
        let tool = ExecutionTool(kind: .bash, workspace: conversation, canExecute: { true }, authorizeMutation: { _, _ in true })
        func run(_ command: String, workdir: String = ".") async throws -> [String: Any] {
            let args = ["description": "Use sibling directory", "workdir": workdir, "command": command]
            let result = try await tool.execute(call("bash", String(decoding: try JSONEncoder().encode(args), as: UTF8.self), context: context), context: context)
            XCTAssertEqual(result.kind, .returned, result.content)
            let output = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.content.utf8)) as? [String: Any])
            XCTAssertEqual(output["exitCode"] as? Int, 0, result.content)
            XCTAssertEqual(output["stderr"] as? String, "", result.content)
            return output
        }
        _ = try await run("mkdir -p skills/created", workdir: base.root.path)
        _ = try await run("echo native > reference.txt", workdir: "../skills/created")
        XCTAssertEqual(try String(contentsOf: base.root.appendingPathComponent("skills/created/reference.txt"), encoding: .utf8), "native\n")
        _ = try await run("cd ../skills/created")
        let reset = try await run("pwd")
        let reported = try XCTUnwrap(reset["stdout"] as? String).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual((reported as NSString).expandingTildeInPath, conversation.root.path)
    }

    func testNativeTimeoutWaitsForCommandBeforeReusingRuntime() async throws {
        let workspace = try workspace()
        let start = Date()
        let result = try await ShellRuntime.shared.run(command: "sleep 5", workspace: workspace.root, timeout: 0.2)
        XCTAssertTrue(result.timedOut)
        XCTAssertEqual(result.exitCode, 124)
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
        let next = try await ShellRuntime.shared.run(command: "echo ready", workspace: workspace.root)
        XCTAssertEqual(next.stdout, "ready\n")
    }

    func testDeniedCommandDoesNotDispatchMutation() async throws {
        let workspace = try workspace(), context = context()
        let tool = ExecutionTool(kind: .bash, workspace: workspace, canExecute: { true }, authorizeMutation: { _, _ in false })
        let result = try await tool.execute(call("bash", #"{"description":"Create test file","command":"touch denied.txt"}"#, context: context), context: context)
        XCTAssertEqual(result.kind, .denied)
        XCTAssertEqual(tool.descriptor.effect, .localMutation)
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.root.appendingPathComponent("denied.txt").path))
    }

    func testApprovedCommandAndMissingProgramAreReturnedAsToolResults() async throws {
        let workspace = try workspace(), context = context()
        let tool = ExecutionTool(kind: .bash, workspace: workspace, canExecute: { true }, authorizeMutation: { _, _ in true })
        let result = try await tool.execute(call("bash", #"{"description":"Create test file","command":"touch created.txt"}"#, context: context), context: context)
        XCTAssertEqual(result.kind, .returned)
        XCTAssertTrue(FileManager.default.fileExists(atPath: workspace.root.appendingPathComponent("created.txt").path))
        let missing = try await tool.execute(call("bash", #"{"description":"Check missing program","command":"actell_missing_program"}"#, context: context), context: context)
        XCTAssertEqual(missing.kind, .returned)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(missing.content.utf8)) as? [String: Any])
        XCTAssertEqual(object["exitCode"] as? Int, 127)
    }

    func testCommandFenceIsRecheckedAfterApproval() async throws {
        let workspace = try workspace(), context = context()
        let tool = ExecutionTool(kind: .bash, workspace: workspace, canExecute: { true }, authorizeMutation: { _, _ in
            await context.fence.invalidate()
            return true
        })
        do {
            _ = try await tool.execute(call("bash", #"{"description":"Create test file","command":"touch fenced.txt"}"#, context: context), context: context)
            XCTFail("A stale command must not dispatch")
        } catch is CancellationError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.root.appendingPathComponent("fenced.txt").path))
    }

    func testTimedOutCommandReportsUnknownEffects() async throws {
        let workspace = try workspace(), context = context()
        let tool = ExecutionTool(kind: .bash, workspace: workspace, canExecute: { true }, authorizeMutation: { _, _ in true })
        let result = try await tool.execute(call("bash", #"{"description":"Wait briefly","command":"sleep 5","timeoutMs":200}"#, context: context), context: context)
        XCTAssertEqual(result.kind, .outcomeUnknown)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.content.utf8)) as? [String: Any])
        XCTAssertEqual(object["exitCode"] as? Int, 124)
    }

    func testNativeReadOnlyCommandsLoadAndExecute() async throws {
        let workspace = try workspace()
        _ = try await workspace.write(filePath: "sample.txt", content: "hello\nworld\n")
        for (command, expected) in [
            ("pwd", workspace.root.path), ("ls", "sample.txt"),
            ("find . -type f", "sample.txt"), ("grep hello sample.txt", "hello"),
            ("cat sample.txt", "hello\nworld"), ("head -n 1 sample.txt", "hello"),
            ("tail -n 1 sample.txt", "world"), ("wc -l sample.txt", "2")
        ] {
            let result = try await ShellRuntime.shared.run(command: command, workspace: workspace.root)
            XCTAssertEqual(result.exitCode, 0, "\(command): \(result.stderr)")
            let output = command == "pwd" ? (result.stdout as NSString).expandingTildeInPath : result.stdout
            XCTAssertTrue(output.contains(expected), "\(command): \(result.stdout)")
            XCTAssertFalse(result.timedOut, command)
        }
        let noMatch = try await ShellRuntime.shared.run(command: "grep absent sample.txt", workspace: workspace.root)
        XCTAssertEqual(noMatch.exitCode, 1)
    }

    func testNativeOutputLimitDrainsChineseText() async throws {
        let workspace = try workspace()
        _ = try await workspace.write(filePath: "large.txt", content: String(repeating: "中", count: 40_000))
        let result = try await ShellRuntime.shared.run(command: "cat large.txt", workspace: workspace.root)
        XCTAssertEqual(result.exitCode, 0, result.stderr)
        XCTAssertTrue(result.truncated)
        XCTAssertFalse(result.timedOut)
        XCTAssertEqual(result.stdout, String(repeating: "中", count: 21_845) + "\u{FFFD}")
    }

    private func workspace() throws -> FileWorkspace {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return try FileWorkspace(root: root)
    }
    private func context() -> ToolExecutionContext {
        .init(sessionID: UUID(), turnID: UUID(), generation: UUID(), fence: ExecutionFence())
    }
    private func call(_ name: String, _ args: String, context: ToolExecutionContext) -> ToolInvocation {
        .init(sessionID: context.sessionID, turnID: context.turnID, call: .init(id: UUID().uuidString, name: name, arguments: args))
    }
    func testDeniedWriteDoesNotCreateFile() async throws {
        let workspace = try workspace(), context = context()
        let tool = ExecutionTool(kind: .write, workspace: workspace, canExecute: { true }, authorizeMutation: { _, _ in false })
        let result = try await tool.execute(call("write", #"{"file_path":"a.txt","content":"hello"}"#, context: context), context: context)
        XCTAssertEqual(result.kind, .denied)
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.root.appendingPathComponent("a.txt").path))
    }
    func testApprovedWriteAndReadShareWorkspace() async throws {
        let workspace = try workspace(), context = context()
        let write = ExecutionTool(kind: .write, workspace: workspace, canExecute: { true }, authorizeMutation: { _, _ in true })
        let result = try await write.execute(call("write", #"{"file_path":"a.txt","content":"hello"}"#, context: context), context: context)
        XCTAssertEqual(result.kind, .returned)
        let read = ExecutionTool(kind: .read, workspace: workspace, canExecute: { true }, authorizeMutation: { _, _ in false })
        let output = try await read.execute(call("read", #"{"file_path":"a.txt"}"#, context: context), context: context)
        XCTAssertTrue(output.content.contains("hello"))
    }
    func testUnknownFieldsIgnoredAndBooleanNumbersRejected() async throws {
        let workspace = try workspace(), context = context()
        _ = try await workspace.write(filePath: "a", content: "hello")
        let tool = ExecutionTool(kind: .read, workspace: workspace, canExecute: { true }, authorizeMutation: { _, _ in true })
        let output = try await tool.execute(call("read", #"{"file_path":"a","description":"Read the file","sandbox_permissions":"danger-full-access","unknown":{"value":true}}"#, context: context), context: context)
        XCTAssertEqual(output.kind, .returned)
        XCTAssertTrue(output.content.contains("hello"))
        let invalid = try await tool.execute(call("read", #"{"file_path":"a","offset":true}"#, context: context), context: context)
        XCTAssertEqual(invalid.kind, .validationFailed)
    }
    func testInvalidatedFencePreventsDispatch() async throws {
        let workspace = try workspace(), context = context()
        await context.fence.invalidate()
        let tool = ExecutionTool(kind: .write, workspace: workspace, canExecute: { true }, authorizeMutation: { _, _ in true })
        do {
            _ = try await tool.execute(call("write", #"{"file_path":"a","content":"x"}"#, context: context), context: context)
            XCTFail("Invalidated execution should cancel")
        } catch is CancellationError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.root.appendingPathComponent("a").path))
    }
}

@MainActor private func waitForAuthorizationRun(_ model: AgentViewModel) async throws {
    for _ in 0..<250 {
        if !model.running && !model.stopping { return }
        try await Task.sleep(for: .milliseconds(20))
    }
    throw AppError.timeout
}

extension ExecutionToolTests {
    @MainActor func testFullAccessDefaultRunsFileEffectsWithoutPromptsInEveryRunMode() async throws {
        for mode in RunMode.allCases {
            let calls: [ModelToolCall] = [
                .init(id: "write-auto", name: "write", arguments: #"{"file_path":"automatic.txt","content":"first"}"#),
                .init(id: "edit-auto", name: "edit", arguments: #"{"file_path":"automatic.txt","old_string":"first","new_string":"second"}"#),
                .init(id: "bash-auto", name: "bash", arguments: #"{"description":"Read the test file","command":"cat automatic.txt"}"#),
                .init(id: "read-auto", name: "read", arguments: #"{"file_path":"automatic.txt"}"#)
            ]
            let store = ConversationStore(inMemory: true)
            let model = AgentViewModel(sessions: store, loadPersistentState: false,
                runServices: .init(provider: AuthorizationFixtureProvider(calls: calls), bridge: UnavailableBridge()))
            let id = model.createConversation(mode: mode), workspace = try store.workspaceDirectory(id)
            addTeardownBlock { try? FileManager.default.removeItem(at: workspace) }
            XCTAssertTrue(model.send("Run the synthetic file workflow", in: id, cloudConsent: true))
            try await waitForAuthorizationRun(model)
            XCTAssertNil(model.approval)
            XCTAssertEqual(store.conversation(id)?.phase, .completed)
            XCTAssertEqual(try String(contentsOf: workspace.appendingPathComponent("automatic.txt"), encoding: .utf8), "second")
            let tools = store.conversation(id)?.messages.compactMap(\.tool) ?? []
            XCTAssertEqual(tools.map(\.name), calls.map(\.name))
            XCTAssertTrue(tools.allSatisfy { $0.state == .succeeded })
            XCTAssertEqual(model.approvalRecords.records.map(\.callID), ["write-auto", "edit-auto", "bash-auto"])
            XCTAssertTrue(model.approvalRecords.records.allSatisfy { $0.state == .finished && $0.authorizationMode == .task })
        }
    }
    @MainActor func testFullAccessDefaultRunsDeviceEffectsWithoutBackendOrRunModeBranches() async throws {
        for mode in RunMode.allCases {
            let calls: [ModelToolCall] = [
                .init(id: "screen-auto", name: "screenshot", arguments: "{}"),
                .init(id: "tap-auto", name: "tap", arguments: #"{"x":100,"y":200,"description":"Tap the synthetic counter"}"#)
            ]
            let store = ConversationStore(inMemory: true)
            let model = AgentViewModel(sessions: store, loadPersistentState: false,
                runServices: .init(provider: AuthorizationFixtureProvider(calls: calls), bridge: DemoBridge()))
            let id = model.createConversation(mode: mode)
            XCTAssertTrue(model.send("Tap the synthetic counter", in: id, cloudConsent: true))
            try await waitForAuthorizationRun(model)
            XCTAssertNil(model.approval)
            XCTAssertEqual(store.conversation(id)?.phase, .completed)
            XCTAssertTrue(store.conversation(id)?.messages.compactMap(\.tool).allSatisfy { $0.state == .succeeded } == true)
            XCTAssertEqual(model.approvalRecords.records.map(\.callID), ["tap-auto"])
            XCTAssertEqual(model.approvalRecords.records.first?.state, .finished)
        }
    }
    @MainActor func testInjectedPolicyDenialPreventsFileDispatch() async throws {
        let store = ConversationStore(inMemory: true)
        let call = ModelToolCall(id: "denied-auto", name: "write", arguments: #"{"file_path":"denied.txt","content":"must not appear"}"#)
        let model = AgentViewModel(sessions: store, loadPersistentState: false,
            runServices: .init(provider: AuthorizationFixtureProvider(calls: [call]), bridge: UnavailableBridge()),
            toolAuthorizationPolicy: .init(evaluate: { _ in .deny }), plugins: .init(plugins: [AuthorizationHookPlugin { hooks in
                hooks.permissionRequest.register { _, _ in XCTFail("A host denial reached the confirmation hook"); return .allow }
            }]))
        let id = model.createConversation(mode: .live), workspace = try store.workspaceDirectory(id)
        addTeardownBlock { try? FileManager.default.removeItem(at: workspace) }
        XCTAssertTrue(model.send("Try the denied synthetic write", in: id, cloudConsent: true))
        try await waitForAuthorizationRun(model)
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.appendingPathComponent("denied.txt").path))
        XCTAssertNil(model.approval)
        XCTAssertEqual(model.approvalRecords.records.first?.state, .denied)
        XCTAssertEqual(store.conversation(id)?.phase, .blocked)
    }

    @MainActor func testPermissionHookUsesTheConversationRunnerAndSingleActionGrant() async throws {
        let store = ConversationStore(inMemory: true)
        let first = store.create(mode: .live), session = store.create(mode: .live)
        let opened = expectation(description: "One start across both turns")
        let permission = expectation(description: "Actual file permission request")
        let ended = expectation(description: "Deleted session ended")
        let call = ModelToolCall(id: "plugin-write", name: "write", arguments: #"{"file_path":"hook.txt","content":"approved"}"#)
        let plugin = AuthorizationHookPlugin { hooks in
            hooks.sessionStart.register(matching: { context, _ in context.sessionID == session }) { context, source in
                XCTAssertEqual(context.sessionID, session)
                XCTAssertEqual(source, .startup)
                opened.fulfill()
                return nil
            }
            hooks.permissionRequest.register { context, request in
                XCTAssertNotNil(context.turnID)
                XCTAssertEqual(request.callID, call.id)
                XCTAssertEqual(request.toolName, "write")
                XCTAssertEqual(request.toolInput, .object(["file_path": .string("hook.txt"), "content": .string("approved")]))
                if context.sessionID == session { permission.fulfill() }
                return .allow
            }
            hooks.permissionRequest.register(matching: { context, _ in context.sessionID == first }) { _, _ in .deny }
            hooks.sessionEnd.register { context, reason in
                XCTAssertEqual(context.sessionID, session)
                XCTAssertEqual(reason, .deleted)
                ended.fulfill()
            }
        }
        let model = AgentViewModel(sessions: store, loadPersistentState: false,
            runServices: .init(provider: AuthorizationFixtureProvider(calls: [call]), bridge: UnavailableBridge()),
            toolAuthorizationPolicy: .userConfirmation, plugins: .init(plugins: [plugin]))
        model.selectConversation(first)
        let worker = model.executionModel(for: session), workspace = try store.workspaceDirectory(session)
        addTeardownBlock { try? FileManager.default.removeItem(at: workspace) }
        for prompt in ["write the file", "follow up"] {
            XCTAssertTrue(model.send(prompt, in: session, cloudConsent: true))
            try await waitForAuthorizationRun(worker)
            XCTAssertEqual(store.conversation(session)?.phase, .completed)
        }
        XCTAssertEqual(try String(contentsOf: workspace.appendingPathComponent("hook.txt"), encoding: .utf8), "approved")
        XCTAssertEqual(worker.approvalRecords.records.map(\.state), [.finished])
        XCTAssertEqual(worker.approvalRecords.records.first?.authorizationMode, .perAction)
        store.delete(session)
        await fulfillment(of: [opened, permission, ended], timeout: 3, enforceOrder: true)

        let deniedWorkspace = try store.workspaceDirectory(first)
        addTeardownBlock { try? FileManager.default.removeItem(at: deniedWorkspace) }
        XCTAssertTrue(model.send("try the write", in: first, cloudConsent: true))
        try await waitForAuthorizationRun(model)
        XCTAssertEqual(store.conversation(first)?.phase, .blocked)
        XCTAssertFalse(FileManager.default.fileExists(atPath: deniedWorkspace.appendingPathComponent("hook.txt").path))
        XCTAssertEqual(model.approvalRecords.records.last?.state, .denied)
    }
    @MainActor func testStopWhileAsyncPolicyWaitsFencesItsLateAllowDecision() async throws {
        for waitsInHook in [false, true] {
            let gate = AuthorizationDecisionGate(), store = ConversationStore(inMemory: true)
            let call = ModelToolCall(id: "late-auto", name: "write", arguments: #"{"file_path":"late.txt","content":"must not appear"}"#)
            let policy: ToolAuthorizationPolicy = waitsInHook ? .userConfirmation : .init(evaluate: { _ in await gate.decide() })
            let plugin = AuthorizationHookPlugin { hooks in
                hooks.permissionRequest.register { _, _ in await gate.decide() == .allow ? .allow : .deny }
            }
            let model = AgentViewModel(sessions: store, loadPersistentState: false,
                runServices: .init(provider: AuthorizationFixtureProvider(calls: [call]), bridge: UnavailableBridge()),
                toolAuthorizationPolicy: policy, plugins: .init(plugins: [plugin]))
            let id = model.createConversation(mode: .live), workspace = try store.workspaceDirectory(id)
            addTeardownBlock { try? FileManager.default.removeItem(at: workspace) }
            XCTAssertTrue(model.send("Wait for a synthetic policy decision", in: id, cloudConsent: true))
            for _ in 0..<250 {
                if await gate.waiting { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            let waiting = await gate.waiting
            XCTAssertTrue(waiting)
            model.stop()
            await gate.allow()
            try await waitForAuthorizationRun(model)
            XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.appendingPathComponent("late.txt").path))
            XCTAssertTrue(model.approvalRecords.records.isEmpty)
            XCTAssertNil(model.approval)
        }
    }
}

private struct AuthorizationHookPlugin: AgentPlugin {
    let configure: @Sendable (inout AgentHooks) -> Void
    nonisolated func registerHooks(in hooks: inout AgentHooks) { configure(&hooks) }
}

private actor AuthorizationDecisionGate {
    private var continuation: CheckedContinuation<ToolAuthorizationPolicy.Decision, Never>?
    var waiting: Bool { continuation != nil }
    func decide() async -> ToolAuthorizationPolicy.Decision {
        await withCheckedContinuation { continuation = $0 }
    }
    func allow() { continuation?.resume(returning: .allow); continuation = nil }
}

private struct AuthorizationFixtureProvider: ModelProvider {
    static let name = "authorization-fixture"
    let calls: [ModelToolCall]
    let configuration = ProviderConfiguration(name: name, baseURL: URL(string: "https://fixture.invalid")!, defaultModel: "fixture")
    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
        AsyncThrowingStream { continuation in
            let response = respond(request)
            for call in response.toolCalls { continuation.yield(.toolCall(call)) }
            if !response.text.isEmpty { continuation.yield(.text(response.text)) }
            continuation.yield(.terminal(response)); continuation.finish()
        }
    }
    func complete(_ request: ModelRequest) async throws -> ModelResponse { respond(request) }
    private func respond(_ request: ModelRequest) -> ModelResponse {
        let stage = fixtureMessages(request).filter { $0.role == .tool }.count
        if stage < calls.count {
            return ModelResponse(text: "", finishReason: .toolCalls, toolCalls: [calls[stage]], request: request, providerName: Self.name)
        }
        return ModelResponse(text: "done", finishReason: .stop, request: request, providerName: Self.name)
    }
}
