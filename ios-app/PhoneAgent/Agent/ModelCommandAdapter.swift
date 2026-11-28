import Foundation
import CoreFoundation
import ProviderCore
import CommandKit

/// Model-domain adapter proxying stateless `actell llm <json>` calls through the active `ModelProvider`.
/// Keeps credentials strictly inside the host and never exposes keys, tokens, or Decisions APIs.
actor ModelCommandAdapter {
    static let supportedTools = ["llm"]
    static let defaultMaxCalls = 120
    private static let maxImageBytes = 8 * 1024 * 1024
    private static let maxImagesPerRequest = 8

    private let provider: any ModelProvider
    private let fallbackModel: String
    private let workspaceRoot: URL
    private let maxCalls: Int
    private let canExecute: @Sendable () async -> Bool
    private let onUsage: (@Sendable (ModelUsage) async -> Void)?
    private var callCount = 0

    init(provider: any ModelProvider,
         fallbackModel: String,
         workspaceRoot: URL,
         maxCalls: Int = ModelCommandAdapter.defaultMaxCalls,
         canExecute: @escaping @Sendable () async -> Bool,
         onUsage: (@Sendable (ModelUsage) async -> Void)? = nil) {
        self.provider = provider
        self.fallbackModel = fallbackModel
        self.workspaceRoot = workspaceRoot
        self.maxCalls = max(1, maxCalls)
        self.canExecute = canExecute
        self.onUsage = onUsage
    }

    func handle(payloadJSON: String) async -> CommandHostResponse {
        do {
            try Task.checkCancellation()
            guard await canExecute() else {
                return .failure(tool: "llm", code: "cancelled", outcomeKind: "cancelled",
                                message: "Cancelled.", exitCode: .cancelled, cancelled: true)
            }
            guard callCount < maxCalls else {
                return .failure(tool: "llm", code: "budget_exceeded", outcomeKind: "budget_exceeded",
                                message: "LLM call budget (\(maxCalls)) reached for this command.",
                                exitCode: .budgetExceeded)
            }
            let payload = try Self.parseJSONObject(payloadJSON)
            let parsed = try parseRequest(payload)
            callCount += 1

            let modelID = provider.configuration.defaultModel ?? fallbackModel
            guard !modelID.isEmpty else {
                return .failure(tool: "llm", code: "model_unavailable", outcomeKind: "infrastructure_failure",
                                message: "No active model is configured for this conversation.",
                                exitCode: .infrastructureFailure)
            }

            var messages = parsed.messages
            if let system = parsed.system, !system.isEmpty {
                messages.insert(.system(system), at: 0)
            }
            var request = ModelRequest(model: modelID, messages: messages, maxTokens: parsed.maxTokens, tools: [])
            request.instructions = parsed.system
            request.context = .stateless
            request.storage = .none
            request.execution = .foreground

            var streamedText = ""
            var terminalResponse: ModelResponse?
            var finishReason: ModelFinishReason?
            var usage: ModelUsage?

            for try await event in provider.stream(request) {
                try Task.checkCancellation()
                guard await canExecute() else { throw CancellationError() }
                switch event {
                case .text(let chunk):
                    streamedText += chunk
                case .finish(let reason, let reportedUsage):
                    finishReason = reason
                    usage = reportedUsage ?? usage
                case .terminal(let response):
                    terminalResponse = response
                    finishReason = response.finishReason ?? finishReason
                    usage = response.usage ?? usage
                case .error(let error):
                    throw error
                case .reasoning, .toolCall, .progress:
                    break
                }
            }

            try Task.checkCancellation()
            if let usage {
                await onUsage?(usage)
            }

            let finalText = terminalResponse.map { $0.text.isEmpty ? streamedText : $0.text } ?? streamedText
            var data: [String: Any] = [
                "text": finalText,
                "model": terminalResponse?.model ?? modelID,
                "finish_reason": (finishReason ?? .stop).rawValue
            ]
            if let usage {
                var usageDict: [String: Int] = [:]
                if let prompt = usage.promptTokens { usageDict["prompt_tokens"] = prompt }
                if let completion = usage.completionTokens { usageDict["completion_tokens"] = completion }
                if let total = usage.totalTokens { usageDict["total_tokens"] = total }
                if !usageDict.isEmpty { data["usage"] = usageDict }
            }
            if parsed.expectJSON {
                guard let parsedJSON = Self.extractJSON(from: finalText) else {
                    return .failure(tool: "llm", code: "invalid_json_output", outcomeKind: "validation_failed",
                                    message: "Model response was not valid JSON.", exitCode: .validationFailed)
                }
                data["json"] = parsedJSON
            }
            return .success(tool: "llm", data: data)
        } catch is CancellationError {
            return .failure(tool: "llm", code: "cancelled", outcomeKind: "cancelled",
                            message: "Cancelled.", exitCode: .cancelled, cancelled: true)
        } catch let error as ValidationFailure {
            return .failure(tool: "llm", code: "validation_failed", outcomeKind: "validation_failed",
                            message: error.message, exitCode: .validationFailed)
        } catch {
            if Task.isCancelled || (error as? AppError) == .stopped {
                return .failure(tool: "llm", code: "cancelled", outcomeKind: "cancelled",
                                message: "Cancelled.", exitCode: .cancelled, cancelled: true)
            }
            let safeMessage = Self.safeError(error)
            return .failure(tool: "llm", code: "provider_error", outcomeKind: "infrastructure_failure",
                            message: safeMessage, exitCode: .infrastructureFailure)
        }
    }

    private struct ParsedRequest {
        let system: String?
        let messages: [ModelMessage]
        let maxTokens: Int?
        let expectJSON: Bool
    }

    private struct ValidationFailure: Error {
        let message: String
    }

    private func parseRequest(_ payload: [String: Any]) throws -> ParsedRequest {
        var systemParts: [String] = []
        if let rawSystem = payload["system"] {
            guard let text = rawSystem as? String, !text.contains("\0") else {
                throw ValidationFailure(message: "llm.system must be a string without NUL bytes.")
            }
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                systemParts.append(text)
            }
        }

        let expectJSON: Bool
        if let rawFormat = payload["response_format"] {
            guard let format = rawFormat as? String, ["text", "json"].contains(format) else {
                throw ValidationFailure(message: "llm.response_format must be 'text' or 'json'.")
            }
            expectJSON = format == "json"
        } else {
            expectJSON = false
        }

        let maxTokens: Int?
        if let rawMax = payload["max_tokens"] {
            guard let number = rawMax as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite, number.doubleValue.rounded() == number.doubleValue,
                  number.intValue >= 1, number.intValue <= 16_384 else {
                throw ValidationFailure(message: "llm.max_tokens must be an integer between 1 and 16384.")
            }
            maxTokens = number.intValue
        } else {
            maxTokens = nil
        }

        var messages: [ModelMessage] = []
        var totalImages = 0

        if let rawMessages = payload["messages"] {
            guard let entries = rawMessages as? [[String: Any]], !entries.isEmpty else {
                throw ValidationFailure(message: "llm.messages must be a nonempty array of message objects.")
            }
            for entry in entries {
                guard let roleRaw = entry["role"] as? String,
                      let content = entry["content"] as? String, !content.contains("\0") else {
                    throw ValidationFailure(message: "Each llm message requires string 'role' and 'content'.")
                }
                if roleRaw == "system" {
                    if !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        systemParts.append(content)
                    }
                    continue
                }
                let role: ModelMessageRole
                switch roleRaw {
                case "user": role = .user
                case "assistant": role = .assistant
                default: throw ValidationFailure(message: "Unsupported llm message role '\(roleRaw)'.")
                }
                var images: [ModelImage] = []
                if let rawImages = entry["image_paths"] {
                    guard role == .user, let paths = rawImages as? [String] else {
                        throw ValidationFailure(message: "image_paths must be an array of file paths on user messages.")
                    }
                    for path in paths {
                        totalImages += 1
                        guard totalImages <= Self.maxImagesPerRequest else {
                            throw ValidationFailure(message: "At most \(Self.maxImagesPerRequest) images are allowed per llm call.")
                        }
                        images.append(try loadImage(path: path))
                    }
                }
                messages.append(ModelMessage(role: role, content: content, images: images))
            }
        } else if let prompt = payload["prompt"] as? String, !prompt.contains("\0"), !prompt.isEmpty {
            var images: [ModelImage] = []
            if let rawImages = payload["image_paths"] {
                guard let paths = rawImages as? [String] else {
                    throw ValidationFailure(message: "image_paths must be an array of file paths.")
                }
                for path in paths {
                    totalImages += 1
                    guard totalImages <= Self.maxImagesPerRequest else {
                        throw ValidationFailure(message: "At most \(Self.maxImagesPerRequest) images are allowed per llm call.")
                    }
                    images.append(try loadImage(path: path))
                }
            }
            messages.append(.user(prompt, images: images))
        } else {
            throw ValidationFailure(message: "llm requires either a nonempty 'messages' array or 'prompt' string.")
        }

        guard !messages.isEmpty else {
            throw ValidationFailure(message: "llm requires at least one non-system message.")
        }

        if expectJSON {
            systemParts.append("Respond with a single valid JSON value only, without explanatory prose.")
        }
        let system = systemParts.isEmpty ? nil : systemParts.joined(separator: "\n\n")
        return ParsedRequest(system: system, messages: messages, maxTokens: maxTokens, expectJSON: expectJSON)
    }

    private func loadImage(path: String) throws -> ModelImage {
        guard !path.isEmpty, !path.contains("\0") else {
            throw ValidationFailure(message: "Image path must be nonempty without NUL bytes.")
        }
        let expanded = (path as NSString).expandingTildeInPath
        let url = expanded.hasPrefix("/")
            ? URL(fileURLWithPath: expanded).standardizedFileURL
            : workspaceRoot.appendingPathComponent(expanded).standardizedFileURL
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values?.isRegularFile == true else {
            throw ValidationFailure(message: "Image path is not a readable regular file: \(path)")
        }
        guard (values?.fileSize ?? (Self.maxImageBytes + 1)) <= Self.maxImageBytes else {
            throw ValidationFailure(message: "Image exceeds the 8 MiB limit: \(path)")
        }
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch { throw ValidationFailure(message: "Could not read image file: \(path)") }
        guard data.count <= Self.maxImageBytes else {
            throw ValidationFailure(message: "Image exceeds the 8 MiB limit: \(path)")
        }
        guard let mime = Self.detectImageMIME(data: data, pathExtension: url.pathExtension) else {
            throw ValidationFailure(message: "Unsupported image format (PNG, JPEG, or WebP required): \(path)")
        }
        return ModelImage(data: data, mimeType: mime)
    }

    private static func detectImageMIME(data: Data, pathExtension: String) -> String? {
        if data.count >= 8, data.prefix(8) == Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) {
            return "image/png"
        }
        if data.count >= 3, data.prefix(3) == Data([0xFF, 0xD8, 0xFF]) {
            return "image/jpeg"
        }
        if data.count >= 12,
           data.prefix(4) == Data([0x52, 0x49, 0x46, 0x46]),
           data.subdata(in: 8..<12) == Data([0x57, 0x45, 0x42, 0x50]) {
            return "image/webp"
        }
        switch pathExtension.lowercased() {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "webp": return "image/webp"
        default: return nil
        }
    }

    static func extractJSON(from rawText: String) -> Any? {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        if let value = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8), options: [.fragmentsAllowed]) {
            return value
        }
        // Handle markdown fenced blocks such as ```json\n{...}\n```.
        if let start = trimmed.range(of: "```") {
            let afterStart = trimmed[start.upperBound...]
            let contentStart = afterStart.firstIndex(of: "\n").map { afterStart.index(after: $0) } ?? afterStart.startIndex
            if let end = trimmed[contentStart...].range(of: "```") {
                let inner = trimmed[contentStart..<end.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
                if let value = try? JSONSerialization.jsonObject(with: Data(inner.utf8), options: [.fragmentsAllowed]) {
                    return value
                }
            }
        }
        return nil
    }

    private static func parseJSONObject(_ text: String) throws -> [String: Any] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return [:] }
        guard let raw = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)),
              let object = raw as? [String: Any] else {
            throw ValidationFailure(message: "llm payload must be a JSON object.")
        }
        return object
    }

    private static func safeError(_ error: Error) -> String {
        if let appError = error as? AppError { return appError.localizedDescription }
        if let modelError = error as? ModelError { return modelError.localizedDescription }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut: return "The model request timed out."
            case .notConnectedToInternet: return "The device is offline."
            default: return "The model request failed."
            }
        }
        return "The model request failed."
    }
}
