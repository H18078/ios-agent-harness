import Foundation
import AgentCore

/// OpenAI Chat Completions 兼容适配器。
/// 覆盖 OpenAI / DeepSeek / OpenRouter / Ollama / 各类中转站（改 baseURL 即可）。
public struct OpenAICompatibleProvider: LLMProvider {
    public let id = "openai-compatible"
    private let apiKey: String
    private let baseURL: URL
    private let session: URLSession
    private let extraHeaders: [String: String]

    public init(apiKey: String, baseURL: URL,
                session: URLSession = .shared, extraHeaders: [String: String] = [:]) {
        self.apiKey = apiKey
        self.baseURL = baseURL
        self.session = session
        self.extraHeaders = extraHeaders
    }

    private var endpoint: URL {
        if baseURL.path.hasSuffix("/chat/completions") { return baseURL }
        return baseURL.appendingPathComponent("chat/completions")
    }

    public func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var urlRequest = URLRequest(url: endpoint)
                    urlRequest.httpMethod = "POST"
                    urlRequest.timeoutInterval = 180
                    urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    if !apiKey.isEmpty {
                        urlRequest.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
                    }
                    for (key, value) in extraHeaders { urlRequest.setValue(value, forHTTPHeaderField: key) }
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

                    var text = ""
                    var thinking = ""
                    var calls: [Int: CallBuilder] = [:]
                    var finish: String?
                    var usage = Usage()

                    for try await frame in SSEParser.frames(bytes.lines) {
                        if frame.data == "[DONE]" { break }
                        guard let data = frame.data.data(using: .utf8),
                              let chunk = try? JSONDecoder().decode(Chunk.self, from: data) else { continue }

                        if let u = chunk.usage {
                            usage.inputTokens = u.prompt_tokens ?? usage.inputTokens
                            usage.outputTokens = u.completion_tokens ?? usage.outputTokens
                        }
                        guard let choice = chunk.choices?.first else { continue }
                        if let delta = choice.delta {
                            if let content = delta.content, !content.isEmpty {
                                text += content
                                continuation.yield(.textDelta(content))
                            }
                            if let reasoning = delta.reasoning_content, !reasoning.isEmpty {
                                thinking += reasoning
                                continuation.yield(.thinkingDelta(reasoning))
                            }
                            for call in delta.tool_calls ?? [] {
                                var builder = calls[call.index] ?? CallBuilder()
                                if let id = call.id, !id.isEmpty { builder.id = id }
                                if let name = call.function?.name, !name.isEmpty { builder.name = name }
                                builder.arguments += call.function?.arguments ?? ""
                                let isNew = calls[call.index] == nil
                                calls[call.index] = builder
                                if isNew, !builder.name.isEmpty {
                                    continuation.yield(.toolUseStarted(index: call.index,
                                                                       id: builder.id,
                                                                       name: builder.name))
                                }
                            }
                        }
                        if let reason = choice.finish_reason { finish = reason }
                    }

                    var blocks: [ContentBlock] = []
                    if !text.isEmpty { blocks.append(.text(text)) }
                    if !thinking.isEmpty { blocks.append(.thinking(thinking)) }
                    for (index, call) in calls.sorted(by: { $0.key < $1.key }) {
                        guard !call.name.isEmpty else { continue }
                        let input = (try? JSONDecoder().decode(JSONValue.self, from: Data(call.arguments.utf8)))
                            ?? .object([:])
                        blocks.append(.toolUse(ToolUse(id: call.id, name: call.name, input: input)))
                        _ = index
                    }
                    let stop: StopReason = (finish == "tool_calls") ? .toolUse
                        : (finish == "length" ? .maxTokens : .endTurn)
                    continuation.yield(.completed(AssistantTurn(blocks: blocks, stopReason: stop, usage: usage)))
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
        var messages: [JSONValue] = [.object([
            "role": .string("system"),
            "content": .string(request.system),
        ])]

        for message in request.messages {
            switch message.role {
            case .system:
                continue
            case .assistant:
                let text = message.blocks.compactMap { block -> String? in
                    if case .text(let t) = block { return t }
                    return nil
                }.joined()
                let calls: [JSONValue] = message.toolUses.map { use in
                    .object([
                        "id": .string(use.id),
                        "type": .string("function"),
                        "function": .object([
                            "name": .string(use.name),
                            "arguments": .string(use.input.compactString),
                        ]),
                    ])
                }
                var object: [String: JSONValue] = [
                    "role": .string("assistant"),
                    "content": text.isEmpty ? .null : .string(text),
                ]
                if !calls.isEmpty { object["tool_calls"] = .array(calls) }
                messages.append(.object(object))
            case .user:
                let results = message.toolResults
                for result in results {
                    var object: [String: JSONValue] = [
                        "role": .string("tool"),
                        "tool_call_id": .string(result.toolUseID),
                        "content": .string(result.content),
                    ]
                    if result.isError { object["content"] = .string("[错误] " + result.content) }
                    messages.append(.object(object))
                }
                let content = message.blocks.compactMap { block -> JSONValue? in
                    switch block {
                    case .text(let t):
                        return t.isEmpty ? nil : .object(["type": .string("text"), "text": .string(t)])
                    case .image(let mediaType, let base64):
                        return .object([
                            "type": .string("image_url"),
                            "image_url": .object(["url": .string("data:\(mediaType);base64,\(base64)")]),
                        ])
                    default:
                        return nil
                    }
                }
                guard !content.isEmpty else { continue }
                messages.append(.object(["role": .string("user"), "content": .array(content)]))
            }
        }

        var body: [String: JSONValue] = [
            "model": .string(request.model),
            "messages": .array(messages),
            "stream": .bool(true),
            "stream_options": .object(["include_usage": .bool(true)]),
            "max_tokens": .number(Double(request.maxTokens)),
        ]
        if !request.tools.isEmpty {
            body["tools"] = .array(request.tools.map { spec in
                .object([
                    "type": .string("function"),
                    "function": .object([
                        "name": .string(spec.name),
                        "description": .string(spec.description),
                        "parameters": spec.inputSchema,
                    ]),
                ])
            })
        }
        if let temperature = request.temperature { body["temperature"] = .number(temperature) }
        if !request.stopSequences.isEmpty {
            body["stop"] = .array(request.stopSequences.map(JSONValue.string))
        }
        if let forced = request.forcedTool {
            body["tool_choice"] = .object([
                "type": .string("function"),
                "function": .object(["name": .string(forced)]),
            ])
        }
        return .object(body)
    }

    // MARK: - 流结构

    private struct UsagePayload: Decodable {
        var prompt_tokens: Int?
        var completion_tokens: Int?
    }

    private struct FunctionDelta: Decodable {
        var name: String?
        var arguments: String?
    }

    private struct ToolCallDelta: Decodable {
        var index: Int
        var id: String?
        var function: FunctionDelta?
    }

    private struct Delta: Decodable {
        var content: String?
        var reasoning_content: String?
        var tool_calls: [ToolCallDelta]?
    }

    private struct Choice: Decodable {
        var delta: Delta?
        var finish_reason: String?
    }

    private struct Chunk: Decodable {
        var choices: [Choice]?
        var usage: UsagePayload?
    }

    private struct CallBuilder {
        var id: String = "call_" + UUID().uuidString.prefix(8)
        var name: String = ""
        var arguments: String = ""
    }
}
