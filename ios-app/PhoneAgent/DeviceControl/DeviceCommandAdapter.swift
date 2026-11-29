import Foundation
import AgentKit
import CommandKit

/// DeviceControl-domain adapter bridging `actell <tool> <json>` host calls into `ActionCoordinator`.
/// Owns no model/provider state and enforces single-run action budgets and unknown-outcome boundaries.
actor DeviceCommandAdapter {
    static let nestedCallPrefix = "actell-sub:"
    static let supportedTools = ["observe", "tap", "drag", "type_text", "home", "launch_app", "list_apps", "wait"]
    static let mutatingTools: Set<String> = ["tap", "drag", "type_text", "home", "launch_app"]
    static let defaultMaxActions = 300

    private let coordinator: ActionCoordinator
    private let workspaceRoot: URL
    private let parentCallID: String
    private let maxActions: Int
    private let onActionFinished: @Sendable (String) async throws -> Void
    private var sequence = 0
    private var mutatingActionCount = 0

    init(coordinator: ActionCoordinator,
         workspaceRoot: URL,
         parentCallID: String,
         maxActions: Int = DeviceCommandAdapter.defaultMaxActions,
         onActionFinished: @escaping @Sendable (String) async throws -> Void = { _ in }) {
        self.coordinator = coordinator
        self.workspaceRoot = workspaceRoot
        self.parentCallID = parentCallID
        self.maxActions = max(1, maxActions)
        self.onActionFinished = onActionFinished
    }

    func handle(tool: String, payloadJSON: String) async -> CommandHostResponse {
        guard Self.supportedTools.contains(tool) else {
            return .failure(tool: tool, code: "unknown_tool", outcomeKind: "validation_failed",
                            message: "Unknown device tool '\(tool)'.", exitCode: .validationFailed)
        }
        let parameters: [String: Any]
        do {
            parameters = try Self.parseJSONObject(payloadJSON)
        } catch {
            return .failure(tool: tool, code: "invalid_json", outcomeKind: "validation_failed",
                            message: error.localizedDescription, exitCode: .validationFailed)
        }
        if Self.mutatingTools.contains(tool) {
            guard mutatingActionCount < maxActions else {
                return .failure(tool: tool, code: "budget_exceeded", outcomeKind: "budget_exceeded",
                                message: "Device action budget (\(maxActions)) reached for this command.",
                                exitCode: .budgetExceeded)
            }
        }

        sequence += 1
        let childCallID = "\(Self.nestedCallPrefix)\(parentCallID):dev:\(sequence)"

        do {
            try Task.checkCancellation()
            if tool == "observe" {
                return try await handleObserve(parameters: parameters, callID: childCallID)
            }
            if Self.mutatingTools.contains(tool) {
                mutatingActionCount += 1
            }
            let outcome = try await coordinator.execute(name: tool, parameters: parameters, callID: childCallID)
            if Self.mutatingTools.contains(tool) {
                try await onActionFinished(childCallID)
            }
            return try formatSuccess(tool: tool, outcome: outcome)
        } catch {
            return await mapFailure(tool: tool, callID: childCallID, error: error)
        }
    }

    private func handleObserve(parameters: [String: Any], callID: String) async throws -> CommandHostResponse {
        let mode: ScreenInformationMode
        if let rawMode = parameters["mode"] {
            guard let modeString = rawMode as? String else {
                throw AppError.invalid("observe.mode must be a string: accessibility, screenshot, or both.")
            }
            switch modeString {
            case "accessibility": mode = .accessibility
            case "screenshot": mode = .screenshot
            case "both", "screenshot_and_accessibility": mode = .screenshotAndAccessibility
            default:
                throw AppError.invalid("Unsupported observe.mode '\(modeString)'. Use accessibility, screenshot, or both.")
            }
        } else {
            mode = coordinator.screenInformationMode == .automatic ? .accessibility : coordinator.screenInformationMode
        }

        var saveImagePath: String?
        if let rawSave = parameters["save_image_path"] {
            guard let path = rawSave as? String, !path.isEmpty, !path.contains("\0") else {
                throw AppError.invalid("observe.save_image_path must be a nonempty path without NUL bytes.")
            }
            saveImagePath = path
        }

        var explicitPID: Int32?
        if let rawPID = parameters["pid"], !(rawPID is NSNull) {
            guard let number = rawPID as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID(),
                  Double(truncating: number).rounded() == Double(truncating: number) else {
                throw AppError.invalid("observe.pid must be a positive integer.")
            }
            let value = number.int64Value
            guard value >= 1 && value <= Int64(Int32.max) else {
                throw AppError.invalid("observe.pid must be between 1 and \(Int32.max).")
            }
            explicitPID = Int32(value)
        }

        var forwarded: [String: Any] = [:]
        if let description = parameters["description"] as? String {
            forwarded["description"] = description
        }
        let outcome = try await coordinator.execute(
            name: "screenshot",
            parameters: forwarded,
            callID: callID,
            observationModeOverride: mode,
            explicitAccessibilityPID: explicitPID
        )
        var data: [String: Any]
        if let parsed = try? JSONSerialization.jsonObject(with: Data(outcome.content.utf8)) as? [String: Any] {
            data = parsed
        } else {
            data = ["raw": outcome.content]
        }
        if let image = outcome.images.first {
            let ext = Self.fileExtension(for: image.mimeType)
            let frameID = (data["image_id"] as? String) ?? UUID().uuidString
            let relativeDefault = "actell_observations/\(frameID).\(ext)"
            let (targetURL, reportedPath) = try resolveOutputPath(requested: saveImagePath, defaultRelative: relativeDefault)
            try FileManager.default.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try image.data.write(to: targetURL, options: [.atomic])
            data["image_path"] = reportedPath
            data["image_mime_type"] = image.mimeType
        }
        return .success(tool: "observe", data: data)
    }

    private func resolveOutputPath(requested: String?, defaultRelative: String) throws -> (URL, String) {
        if let requested {
            let expanded = (requested as NSString).expandingTildeInPath
            if expanded.hasPrefix("/") {
                let url = URL(fileURLWithPath: expanded).standardizedFileURL
                return (url, url.path)
            }
            let url = workspaceRoot.appendingPathComponent(expanded).standardizedFileURL
            return (url, requested)
        }
        let url = workspaceRoot.appendingPathComponent(defaultRelative).standardizedFileURL
        return (url, defaultRelative)
    }

    private func formatSuccess(tool: String, outcome: ToolOutcome) throws -> CommandHostResponse {
        if tool == "list_apps" {
            let decoded = try JSONSerialization.jsonObject(with: Data(outcome.content.utf8))
            return .success(tool: tool, data: ["apps": decoded])
        }
        if let parsed = try? JSONSerialization.jsonObject(with: Data(outcome.content.utf8)) as? [String: Any] {
            return .success(tool: tool, data: parsed)
        }
        return .success(tool: tool, data: ["status": tool == "wait" ? "completed" : "acknowledged", "message": outcome.content])
    }

    private func mapFailure(tool: String, callID: String, error: Error) async -> CommandHostResponse {
        if error is ToolAuthorizationDenied {
            await coordinator.stop()
            return .failure(tool: tool, code: "denied", outcomeKind: "denied",
                            message: "This action was denied. No input was sent.", exitCode: .denied)
        }
        if Task.isCancelled || error is CancellationError || (error as? AppError) == .stopped {
            return .failure(tool: tool, code: "cancelled", outcomeKind: "cancelled",
                            message: "Cancelled.", exitCode: .cancelled, cancelled: true)
        }
        let message = await coordinator.recordFailure(error)
        await coordinator.toolFailed(callID: callID, message: message)
        if Self.mutatingTools.contains(tool) {
            try? await onActionFinished(callID)
        }
        switch DeviceTool.failureKind(error) {
        case .outcomeUnknown:
            return .failure(tool: tool, code: "outcome_unknown", outcomeKind: "outcome_unknown",
                            message: message, exitCode: .outcomeUnknown)
        case .denied:
            return .failure(tool: tool, code: "denied", outcomeKind: "denied",
                            message: message, exitCode: .denied)
        case .validationFailed:
            return .failure(tool: tool, code: "validation_failed", outcomeKind: "validation_failed",
                            message: message, exitCode: .validationFailed)
        case .cancelledBeforeDispatch:
            return .failure(tool: tool, code: "cancelled", outcomeKind: "cancelled",
                            message: message, exitCode: .cancelled, cancelled: true)
        case .infrastructureFailure, .returned:
            return .failure(tool: tool, code: "infrastructure_failure", outcomeKind: "infrastructure_failure",
                            message: message, exitCode: .infrastructureFailure)
        }
    }

    private static func fileExtension(for mimeType: String) -> String {
        switch mimeType.lowercased() {
        case "image/jpeg", "image/jpg": return "jpg"
        case "image/webp": return "webp"
        default: return "png"
        }
    }

    private static func parseJSONObject(_ text: String) throws -> [String: Any] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return [:] }
        guard let raw = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)),
              let object = raw as? [String: Any] else {
            throw AppError.invalid("Tool payload must be a JSON object.")
        }
        return object
    }
}
