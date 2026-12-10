import Foundation
import AgentCore

/// Anthropic Messages API 适配器（流式）。
public struct AnthropicProvider: LLMProvider {
    public let id = "anthropic"
    private let apiKey: String
    private let baseURL: URL
    private let session: URLSession
    private let anthropicVersion: String

    public init(apiKey: String, baseURL: URL = URL(string: "https://api.anthropic.com")!,
                session: URLSession = .shared, anthropicVersion: String = "2023-06-01") {
        self.apiKey = apiKey
        self.baseURL = baseURL
        self.session = session
        self.anthropicVersion = anthropicVersion
    }

    public func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var urlRequest = URLRequest(url: baseURL.appendingPathComponent("v1/messages"))
                    urlRequest.httpMethod = "POST"
                    urlRequest.timeoutInterval = 180
                    urlRequest.setValue("application/json", forHTTPHeaderField: "content-type")
                    urlRequest.setValue(apiKey, forHTTPHeaderField: "x-api-key")
                    urlRequest.setValue(anthropicVersion, forHTTPHeaderField: "anthropic-version")
                    urlRequest.httpBody = try JSONEncoder().encode(Self.body(for: request))

                    let (bytes, response) = try await session.bytes(for: urlRequest)
                    guard let http = response as? HTTPURLResponse else {
                        throw LLMError.stream("无 HTTP 响应")
                    }
                    guard (200..<300).contains(http.statusCode) else {
                        var body = ""
                        for try await line in bytes.lines { body += line; if body.count > 2_000 { break } }
                        throw LLMError.http(status: http.statusCode, body: body)
                    }

                    var builders: [Int: BlockBuilder] = [:]
                    var stopReason: StopReason = .endTurn
                    var usage = Usage()
                    var startedThinking = false

                    for try await frame in SSEParser.frames(bytes.lines) {
                        if frame.data == "[DONE]" { break }
                        guard let data = frame.data.data(using: .utf8),
                              let event = try? JSONDecoder().decode(StreamEvent.self, from: data) else { continue }

                        switch event.type {
                        case "message_start":
                            if let u = event.message?.usage {
                                usage.inputTokens = u.input_tokens ?? 0
                                usage.cacheReadTokens = u.cache_read_input_tokens ?? 0
                                usage.cacheWriteTokens = u.cache_creation_input_tokens ?? 0
                            }
                        case "content_block_start":
                            guard let index = event.index, let block = event.content_block else { break }
                            var builder = BlockBuilder(kind: block.type)
                            builder.toolID = block.id
                            builder.toolName = block.name
                            builders[index] = builder
                            if block.type == "tool_use", let id = block.id, let name = block.name {
                                continuation.yield(.toolUseStarted(index: index, id: id, name: name))
                            }
                        case "content_block_delta":
                            guard let index = event.index, let delta = event.delta else { break }
                            var builder = builders[index] ?? BlockBuilder(kind: "text")
                            switch delta.type {
                            case "text_delta":
                                builder.text += delta.text ?? ""
                                continuation.yield(.textDelta(delta.text ?? ""))
                            case "thinking_delta":
                                builder.thinking += delta.thinking ?? ""
                                if !startedThinking { startedThinking = true }
                                continuation.yield(.thinkingDelta(delta.thinking ?? ""))
                            case "input_json_delta":
                                builder.json += delta.partial_json ?? ""
                                continuation.yield(.toolUseInputDelta(index: index, json: delta.partial_json ?? ""))
                            default: break
                            }
                            builders[index] = builder
                        case "content_block_stop":
                            break
                        case "message_delta":
                            if let raw = event.delta?.stop_reason, let parsed = StopReason(rawValue: raw) {
                                stopReason = parsed
                            }
                            if let u = event.usage {
                                usage.outputTokens = u.output_tokens ?? usage.outputTokens
                                usage.inputTokens = max(usage.inputTokens, u.input_tokens ?? 0)
                            }
                        case "message_stop":
                            let blocks = builders.sorted { $0.key < $1.key }.flatMap { $0.value.build() }
                            continuation.yield(.completed(AssistantTurn(blocks: blocks,
                                                                        stopReason: stopReason,
                                                                        usage: usage)))
                            continuation.finish()
                            return
                        case "error":
                            throw LLMError.stream(event.error?.message ?? "unknown")
                        default:
                            break
                        }
                    }
                    let blocks = builders.sorted { $0.key < $1.key }.flatMap { $0.value.build() }
                    continuation.yield(.completed(AssistantTurn(blocks: blocks, stopReason: stopReason, usage: usage)))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - 请求体

    private static func body(for request: LLMRequest) -> JSONValue {
        var messages: [JSONValue] = []
        for message in request.messages {
            guard message.role != .system else { continue }
            let blocks: [JSONValue] = message.blocks.compactMap { block in
                switch block {
                case .text(let text):
                    guard !text.isEmpty else { return nil }
                    return .object(["type": .string("text"), "text": .string(text)])
                case .thinking:
                    // 扩展思考块回放需要签名，这里不重放，避免 400
                    return nil
                case .image(let mediaType, let base64):
                    return .object([
                        "type": .string("image"),
                        "source": .object(["type": .string("base64"),
                                           "media_type": .string(mediaType),
                                           "data": .string(base64)]),
                    ])
                case .toolUse(let use):
                    return .object(["type": .string("tool_use"), "id": .string(use.id),
                                    "name": .string(use.name), "input": use.input])
                case .toolResult(let result):
                    var object: [String: JSONValue] = [
                        "type": .string("tool_result"),
                        "tool_use_id": .string(result.toolUseID),
                        "content": .string(result.content),
                    ]
                    if result.isError { object["is_error"] = .bool(true) }
                    return .object(object)
                }
            }
            guard !blocks.isEmpty else { continue }
            messages.append(.object([
                "role": .string(message.role == .assistant ? "assistant" : "user"),
                "content": .array(blocks),
            ]))
        }

        var body: [String: JSONValue] = [
            "model": .string(request.model),
            "max_tokens": .number(Double(request.maxTokens)),
            "system": .string(request.system),
            "messages": .array(messages),
            "stream": .bool(true),
        ]
        if !request.tools.isEmpty {
            body["tools"] = .array(request.tools.map { spec in
                .object([
                    "name": .string(spec.name),
                    "description": .string(spec.description),
                    "input_schema": spec.inputSchema,
                ])
            })
        }
        if let temperature = request.temperature { body["temperature"] = .number(temperature) }
        if !request.stopSequences.isEmpty {
            body["stop_sequences"] = .array(request.stopSequences.map(JSONValue.string))
        }
        if let forced = request.forcedTool {
            body["tool_choice"] = .object(["type": .string("tool"), "name": .string(forced)])
        }
        return .object(body)
    }

    // MARK: - 流事件结构

    private struct UsagePayload: Decodable {
        var input_tokens: Int?
        var output_tokens: Int?
        var cache_read_input_tokens: Int?
        var cache_creation_input_tokens: Int?
    }

    private struct Delta: Decodable {
        var type: String?
        var text: String?
        var thinking: String?
        var partial_json: String?
        var stop_reason: String?
    }

    private struct BlockStart: Decodable {
        var type: String
        var id: String?
        var name: String?
    }

    private struct ErrorPayload: Decodable { var message: String? }

    private struct StreamEvent: Decodable {
        var type: String
        var index: Int?
        var message: MessageStart?
        var content_block: BlockStart?
        var delta: Delta?
        var usage: UsagePayload?
        var error: ErrorPayload?

        struct MessageStart: Decodable { var usage: UsagePayload? }
    }

    private struct BlockBuilder {
        var kind: String
        var text = ""
        var thinking = ""
        var toolID: String?
        var toolName: String?
        var json = ""

        func build() -> [ContentBlock] {
            switch kind {
            case "text":
                return text.isEmpty ? [] : [.text(text)]
            case "thinking":
                return thinking.isEmpty ? [] : [.thinking(thinking)]
            case "tool_use":
                let parsed = (try? JSONDecoder().decode(JSONValue.self, from: Data(json.utf8)))
                    ?? .object(["_raw": .string(json)])
                return [.toolUse(ToolUse(id: toolID ?? UUID().uuidString,
                                         name: toolName ?? "unknown", input: parsed))]
            default:
                return []
            }
        }
    }
}
