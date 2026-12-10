import Foundation
import AgentCore

// MARK: - 网络工具

public struct HTTPFetchTool: Tool {
    public init() {}

    public var spec: ToolSpec {
        ToolSpec(name: "http_fetch",
                 description: "抓取一个网页并转成纯文本。用于阅读文档、文章、API 的 GET 响应。",
                 inputSchema: Schema.object([
                    "url": Schema.string("完整 URL，必须 https"),
                    "max_chars": Schema.integer("最多返回多少字符，默认 8000"),
                 ], required: ["url"]))
    }

    private struct Input: Decodable { var url: String; var max_chars: Int? }

    public func call(_ input: JSONValue, context: ToolContext) async throws -> ToolOutput {
        let parsed = try input.decode(Input.self)
        guard let url = URL(string: parsed.url), url.scheme == "https" || url.scheme == "http" else {
            throw ToolError.invalidInput("URL 非法")
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15",
                         forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw ToolError.executionFailed("HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1)")
        }
        let contentType = http.value(forHTTPHeaderField: "Content-Type") ?? ""
        let raw = String(data: data, encoding: .utf8) ?? ""
        let limit = min(parsed.max_chars ?? 8_000, 30_000)

        if contentType.contains("json") {
            return .ok(String(raw.prefix(limit)))
        }
        let title = firstMatch(in: raw, pattern: "<title[^>]*>([^<]*)</title>") ?? ""
        var text = raw
            .replacingOccurrences(of: "(?s)<script[^>]*>.*?</script>", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "(?s)<style[^>]*>.*?</style>", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
        text = decodeEntities(text)
            .replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "\\n{3,}", with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return .ok("页面没有可读正文。") }
        let header = title.isEmpty ? "" : "标题：\(title)\n\n"
        return .ok(header + String(text.prefix(limit)))
    }

    private func firstMatch(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1, let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }

    private func decodeEntities(_ text: String) -> String {
        var result = text
        let map = ["&nbsp;": " ", "&amp;": "&", "&lt;": "<", "&gt;": ">",
                   "&quot;": "\"", "&#39;": "'", "&mdash;": "—", "&hellip;": "…"]
        for (key, value) in map { result = result.replacingOccurrences(of: key, with: value) }
        return result
    }
}

// MARK: - 搜索（需要第三方搜索 API）

public struct WebSearchTool: Tool {
    private let apiKeyProvider: @Sendable () -> String?

    public init(apiKeyProvider: @escaping @Sendable () -> String?) {
        self.apiKeyProvider = apiKeyProvider
    }

    public var spec: ToolSpec {
        ToolSpec(name: "web_search",
                 description: "用 Tavily 搜索网页，返回标题、链接和摘要。需要信息较新或你不确定时使用。",
                 inputSchema: Schema.object([
                    "query": Schema.string("搜索词"),
                    "max_results": Schema.integer("结果数，默认 5"),
                 ], required: ["query"]))
    }

    private struct Input: Decodable { var query: String; var max_results: Int? }

    public func call(_ input: JSONValue, context: ToolContext) async throws -> ToolOutput {
        guard let key = apiKeyProvider(), !key.isEmpty else {
            throw ToolError.executionFailed("未配置搜索 API Key（设置 → 工具）")
        }
        let parsed = try input.decode(Input.self)
        var request = URLRequest(url: URL(string: "https://api.tavily.com/search")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "api_key": key,
            "query": parsed.query,
            "max_results": min(parsed.max_results ?? 5, 10),
            "search_depth": "basic",
        ])
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw ToolError.executionFailed("搜索失败：HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1)")
        }
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        let results = json["results"] as? [[String: Any]] ?? []
        guard !results.isEmpty else { return .ok("没有找到结果。") }
        let lines = results.enumerated().map { index, item -> String in
            let title = item["title"] as? String ?? ""
            let url = item["url"] as? String ?? ""
            let snippet = item["content"] as? String ?? ""
            return "\(index + 1). \(title)\n\(url)\n\(snippet.prefix(300))"
        }
        return .ok(lines.joined(separator: "\n\n"))
    }
}
