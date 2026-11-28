import Foundation
import CCommandBridge
import CPythonBridge

public struct ShellResult: Codable, Sendable {
    public let stdout: String
    public let stderr: String
    public let exitCode: Int
    public let truncated: Bool
    public let timedOut: Bool
}

public enum ShellError: Error, LocalizedError {
    case invalidCommand(String)
    public var errorDescription: String? {
        switch self { case .invalidCommand(let detail): return detail }
    }
}

private final class CommandHandle: @unchecked Sendable {
    let execution = CommandExecution()
}

private final class HostResponseBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: CommandHostResponse?
    private var didTimeOut = false

    func store(_ response: CommandHostResponse) {
        lock.lock(); defer { lock.unlock() }
        value = response
    }

    func markTimedOut() {
        lock.lock(); defer { lock.unlock() }
        didTimeOut = true
    }

    func read() -> (response: CommandHostResponse?, timedOut: Bool) {
        lock.lock(); defer { lock.unlock() }
        return (value, didTimeOut)
    }
}

/// One process-wide command lane; cancellation never releases the lane early.
public actor ShellRuntime {
    public static let shared = ShellRuntime()
    /// Default upper bound for command execution timeout (5 minutes); callers may raise it explicitly.
    public static let defaultMaxTimeout: TimeInterval = 300
    /// Hard safety ceiling preventing invalid or overflowing timer values (1 hour).
    public static let absoluteMaxTimeout: TimeInterval = 3_600
    private var pending: Task<Void, Never>?
    private init() {}

    public nonisolated static var availableCommands: [String] { CommandExecution.availableCommands() }

    nonisolated static func decodeOutput(_ value: Any?) -> String {
        if let data = value as? Data {
            return String(decoding: data, as: UTF8.self)
        }
        // Bridge setup failures return textual diagnostics rather than bytes.
        return value as? String ?? ""
    }

    nonisolated static func makeHostInvoker(_ bridge: (any CommandHostBridge)?) -> ActellHostInvoker? {
        guard let bridge else { return nil }
        return { tool, payloadJSON, timeoutSeconds, cancellation in
            let request = CommandHostRequest(
                tool: tool,
                payloadJSON: payloadJSON,
                timeoutSeconds: timeoutSeconds > 0 ? timeoutSeconds : nil
            )
            let semaphore = DispatchSemaphore(value: 0)
            let box = HostResponseBox()
            let task = Task {
                let result = await bridge.invoke(request)
                box.store(result)
                semaphore.signal()
            }
            let handlerID = cancellation.addCancellationHandler {
                task.cancel()
            }
            var timeoutItem: DispatchWorkItem?
            if timeoutSeconds > 0, timeoutSeconds.isFinite {
                let item = DispatchWorkItem {
                    box.markTimedOut()
                    task.cancel()
                }
                timeoutItem = item
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeoutSeconds, execute: item)
            }
            semaphore.wait()
            timeoutItem?.cancel()
            cancellation.removeCancellationHandler(handlerID)
            let (stored, localTimeout) = box.read()
            let response: CommandHostResponse
            if let stored {
                if localTimeout && !cancellation.isCancelled && stored.cancelled {
                    response = CommandHostResponse.failure(
                        tool: tool,
                        code: "timeout",
                        outcomeKind: "outcome_unknown",
                        message: "Host tool call timed out; verify state before retrying.",
                        exitCode: .outcomeUnknown,
                        timedOut: true,
                        cancelled: false
                    )
                } else {
                    response = stored
                }
            } else {
                response = CommandHostResponse.failure(
                    tool: tool,
                    code: cancellation.isCancelled ? "cancelled" : "infrastructure_failure",
                    outcomeKind: cancellation.isCancelled ? "cancelled" : "infrastructure_failure",
                    message: cancellation.isCancelled ? "Cancelled." : "Host tool call ended without a response.",
                    exitCode: cancellation.isCancelled ? .cancelled : .infrastructureFailure,
                    timedOut: localTimeout && !cancellation.isCancelled,
                    cancelled: cancellation.isCancelled
                )
            }
            return [
                "exitCode": NSNumber(value: response.exitCode),
                "stdout": response.stdoutJSON,
                "stderr": response.stderr,
                "timedOut": NSNumber(value: response.timedOut || (localTimeout && !cancellation.isCancelled)),
                "cancelled": NSNumber(value: response.cancelled || cancellation.isCancelled)
            ]
        }
    }

    public func run(command: String, workspace: URL, timeout: TimeInterval = 10,
                    maxTimeout: TimeInterval = ShellRuntime.defaultMaxTimeout,
                    hostBridge: (any CommandHostBridge)? = nil,
                    beforeDispatch: @escaping @Sendable () async throws -> Void = {}) async throws -> ShellResult {
        guard maxTimeout.isFinite, maxTimeout > 0, maxTimeout <= Self.absoluteMaxTimeout else {
            throw ShellError.invalidCommand("maxTimeout must be greater than zero and at most \(Int(Self.absoluteMaxTimeout)) seconds")
        }
        guard timeout.isFinite, timeout > 0, timeout <= maxTimeout else {
            throw ShellError.invalidCommand("timeout must be greater than zero and at most \(Int(maxTimeout)) seconds")
        }
        let previous = pending
        let invoker = Self.makeHostInvoker(hostBridge)
        let availableTools = hostBridge?.availableTools
        let job = Task<ShellResult, Error> {
            await previous?.value
            try Task.checkCancellation()
            try await beforeDispatch()
            try Task.checkCancellation()
            try ShellInput.validate(command)
            guard workspace.isFileURL, workspace.path.hasPrefix("/") else {
                throw ShellError.invalidCommand("An absolute file URL is required for the working directory.")
            }
            let handle = CommandHandle()
            let result: ShellResult = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    DispatchQueue.global(qos: .utility).async {
                        let raw = handle.execution.run(
                            command: command,
                            directory: workspace,
                            timeout: timeout,
                            hostInvoker: invoker,
                            availableHostTools: availableTools
                        )
                        continuation.resume(returning: ShellResult(
                            stdout: Self.decodeOutput(raw["stdout"]),
                            stderr: Self.decodeOutput(raw["stderr"]),
                            exitCode: (raw["exitCode"] as? NSNumber)?.intValue ?? 127,
                            truncated: (raw["truncated"] as? NSNumber)?.boolValue ?? false,
                            timedOut: (raw["timedOut"] as? NSNumber)?.boolValue ?? false))
                    }
                }
            } onCancel: { handle.execution.cancel() }
            try Task.checkCancellation()
            return result
        }
        pending = Task { _ = try? await job.value }
        return try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
    }
}
