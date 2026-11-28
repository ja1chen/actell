import Foundation

/// A single in-process host tool invocation routed from `actell <tool> <json>`
/// or embedded Python's virtual subprocess interceptor.
public struct CommandHostRequest: Sendable, Equatable {
    public let tool: String
    public let payloadJSON: String
    public let timeoutSeconds: TimeInterval?

    public init(tool: String, payloadJSON: String, timeoutSeconds: TimeInterval? = nil) {
        self.tool = tool
        self.payloadJSON = payloadJSON
        self.timeoutSeconds = timeoutSeconds
    }
}

/// Deterministic CLI-style result envelope returned across the CommandKit bridge.
public struct CommandHostResponse: Sendable, Equatable {
    public enum ExitCode: Int, Sendable {
        case success = 0
        case validationFailed = 2
        case denied = 3
        case budgetExceeded = 4
        case infrastructureFailure = 5
        case outcomeUnknown = 6
        case cancelled = 130
    }

    public let exitCode: Int
    public let stdoutJSON: String
    public let stderr: String
    public let timedOut: Bool
    public let cancelled: Bool

    public init(exitCode: Int, stdoutJSON: String, stderr: String = "", timedOut: Bool = false, cancelled: Bool = false) {
        self.exitCode = exitCode
        self.stdoutJSON = stdoutJSON
        self.stderr = stderr
        self.timedOut = timedOut
        self.cancelled = cancelled
    }

    public static func success(tool: String, data: Any) -> CommandHostResponse {
        let envelope: [String: Any] = ["ok": true, "tool": tool, "data": data]
        return CommandHostResponse(exitCode: ExitCode.success.rawValue, stdoutJSON: encodeJSON(envelope))
    }

    public static func failure(tool: String, code: String, outcomeKind: String, message: String,
                               exitCode: ExitCode, retryable: Bool = false,
                               timedOut: Bool = false, cancelled: Bool = false) -> CommandHostResponse {
        let envelope: [String: Any] = [
            "ok": false,
            "tool": tool,
            "error": [
                "code": code,
                "outcome_kind": outcomeKind,
                "message": message,
                "retryable": retryable
            ]
        ]
        return CommandHostResponse(
            exitCode: exitCode.rawValue,
            stdoutJSON: encodeJSON(envelope),
            stderr: "",
            timedOut: timedOut,
            cancelled: cancelled
        )
    }

    private static func encodeJSON(_ object: [String: Any]) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            return #"{"ok":false,"error":{"code":"encoding_failed","outcome_kind":"infrastructure_failure","message":"Host response could not be encoded.","retryable":false}}"#
        }
        return String(decoding: data, as: UTF8.self)
    }
}

/// Decoupled host capability bridge injected by the App into CommandKit per invocation.
public protocol CommandHostBridge: Sendable {
    var availableTools: [String] { get }
    func invoke(_ request: CommandHostRequest) async -> CommandHostResponse
}
