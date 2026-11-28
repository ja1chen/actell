import Foundation
import CommandKit

/// Thin command router dispatching `actell <tool> <json>` calls to domain-owned adapters.
/// Holds no business logic for device control or model inference.
struct CommandHostRouter: CommandHostBridge {
    private let device: DeviceCommandAdapter?
    private let model: ModelCommandAdapter?
    private let canExecute: @Sendable () async -> Bool

    init(device: DeviceCommandAdapter? = nil,
         model: ModelCommandAdapter? = nil,
         canExecute: @escaping @Sendable () async -> Bool = { true }) {
        self.device = device
        self.model = model
        self.canExecute = canExecute
    }

    var availableTools: [String] {
        var tools: [String] = []
        if device != nil { tools += DeviceCommandAdapter.supportedTools }
        if model != nil { tools += ModelCommandAdapter.supportedTools }
        return tools.sorted()
    }

    func invoke(_ request: CommandHostRequest) async -> CommandHostResponse {
        if Task.isCancelled {
            return .failure(tool: request.tool, code: "cancelled", outcomeKind: "cancelled",
                            message: "Cancelled.", exitCode: .cancelled, cancelled: true)
        }
        guard await canExecute() else {
            return .failure(tool: request.tool, code: "cancelled", outcomeKind: "cancelled",
                            message: "Cancelled.", exitCode: .cancelled, cancelled: true)
        }
        if DeviceCommandAdapter.supportedTools.contains(request.tool) {
            guard let device else {
                return .failure(tool: request.tool, code: "device_unavailable", outcomeKind: "denied",
                                message: "Device control is unavailable for this task.", exitCode: .denied)
            }
            return await device.handle(tool: request.tool, payloadJSON: request.payloadJSON)
        }
        if ModelCommandAdapter.supportedTools.contains(request.tool) {
            guard let model else {
                return .failure(tool: request.tool, code: "model_unavailable", outcomeKind: "denied",
                                message: "Model invocation is unavailable for this task.", exitCode: .denied)
            }
            return await model.handle(payloadJSON: request.payloadJSON)
        }
        return .failure(tool: request.tool, code: "unknown_tool", outcomeKind: "validation_failed",
                        message: "Unknown actell host tool '\(request.tool)'. Run 'actell --list' for available tools.",
                        exitCode: .validationFailed)
    }
}
