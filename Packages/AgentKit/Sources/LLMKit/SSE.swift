import Foundation

/// 极简 SSE 行解析器。Anthropic 与 OpenAI 都使用 `data: {...}` 帧。
public struct SSEFrame: Sendable {
    public var event: String?
    public var data: String
}

public enum SSEParser {
    /// 从 URLSession.AsyncBytes 产出的行序列中提取 data 帧
    public static func frames<S: AsyncSequence>(_ lines: S) -> AsyncThrowingStream<SSEFrame, Error>
    where S.Element == String {
        AsyncThrowingStream { continuation in
            let task = Task {
                var currentEvent: String?
                var dataLines: [String] = []
                do {
                    for try await line in lines {
                        if line.isEmpty {
                            if !dataLines.isEmpty {
                                continuation.yield(SSEFrame(event: currentEvent,
                                                            data: dataLines.joined(separator: "\n")))
                            }
                            currentEvent = nil
                            dataLines.removeAll()
                            continue
                        }
                        if line.hasPrefix("event:") {
                            currentEvent = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                        } else if line.hasPrefix("data:") {
                            dataLines.append(String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces))
                        }
                    }
                    if !dataLines.isEmpty {
                        continuation.yield(SSEFrame(event: currentEvent,
                                                    data: dataLines.joined(separator: "\n")))
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

public enum LLMError: LocalizedError, Sendable {
    case missingAPIKey
    case invalidURL(String)
    case http(status: Int, body: String)
    case decoding(String)
    case stream(String)

    public var errorDescription: String? {
        switch self {
        case .missingAPIKey: return "未配置 API Key"
        case .invalidURL(let u): return "无效的接口地址：\(u)"
        case .http(let status, let body):
            let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
            return "接口返回 \(status)：\(trimmed.prefix(400))"
        case .decoding(let m): return "响应解析失败：\(m)"
        case .stream(let m): return "流式响应中断：\(m)"
        }
    }
}
