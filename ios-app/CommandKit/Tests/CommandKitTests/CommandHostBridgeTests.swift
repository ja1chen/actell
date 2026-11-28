import Foundation
import XCTest
@testable import CommandKit
import CPythonBridge

final class CommandHostBridgeTests: XCTestCase {
    func testSuccessAndFailureEnvelopesProduceDeterministicJSONAndExitCodes() throws {
        let ok = CommandHostResponse.success(tool: "tap", data: ["status": "acknowledged"])
        XCTAssertEqual(ok.exitCode, 0)
        XCTAssertFalse(ok.timedOut)
        XCTAssertFalse(ok.cancelled)
        let okObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(ok.stdoutJSON.utf8)) as? [String: Any])
        XCTAssertEqual(okObj["ok"] as? Bool, true)
        XCTAssertEqual(okObj["tool"] as? String, "tap")
        XCTAssertEqual((okObj["data"] as? [String: Any])?["status"] as? String, "acknowledged")

        let unknown = CommandHostResponse.failure(
            tool: "tap",
            code: "outcome_unknown",
            outcomeKind: "outcome_unknown",
            message: "Unknown delivery",
            exitCode: .outcomeUnknown
        )
        XCTAssertEqual(unknown.exitCode, 6)
        let errObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(unknown.stdoutJSON.utf8)) as? [String: Any])
        XCTAssertEqual(errObj["ok"] as? Bool, false)
        let error = try XCTUnwrap(errObj["error"] as? [String: Any])
        XCTAssertEqual(error["code"] as? String, "outcome_unknown")
        XCTAssertEqual(error["outcome_kind"] as? String, "outcome_unknown")
        XCTAssertEqual(error["retryable"] as? Bool, false)
    }

    func testCancellationTokenNotifiesRegisteredAndLateHandlersExactlyOnce() {
        let token = ActellCancellationToken()
        XCTAssertFalse(token.isCancelled)
        var calls = 0
        let removedID = token.addCancellationHandler { calls += 100 }
        token.removeCancellationHandler(removedID)
        _ = token.addCancellationHandler { calls += 1 }
        token.cancel()
        token.cancel()
        XCTAssertTrue(token.isCancelled)
        XCTAssertEqual(calls, 1)
        _ = token.addCancellationHandler { calls += 10 }
        XCTAssertEqual(calls, 11)
    }

    func testHostInvokerCancelsBlockedSwiftTaskImmediately() {
        actor Gate {
            var cancelled = false
            func waitUntilCancelled() async -> CommandHostResponse {
                do {
                    try await Task.sleep(for: .seconds(10))
                    return .success(tool: "wait", data: ["status": "completed"])
                } catch {
                    cancelled = true
                    return .failure(tool: "wait", code: "cancelled", outcomeKind: "cancelled",
                                    message: "Cancelled.", exitCode: .cancelled, cancelled: true)
                }
            }
        }
        struct BlockingBridge: CommandHostBridge {
            let gate: Gate
            var availableTools: [String] { ["wait"] }
            func invoke(_ request: CommandHostRequest) async -> CommandHostResponse {
                await gate.waitUntilCancelled()
            }
        }
        let gate = Gate()
        let invoker = ShellRuntime.makeHostInvoker(BlockingBridge(gate: gate))!
        let token = ActellCancellationToken()
        let start = Date()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) {
            token.cancel()
        }
        let raw = invoker("wait", "{}", 0.0, token)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2.0)
        XCTAssertEqual((raw["exitCode"] as? NSNumber)?.intValue, 130)
        XCTAssertEqual((raw["cancelled"] as? NSNumber)?.boolValue, true)
    }
}
