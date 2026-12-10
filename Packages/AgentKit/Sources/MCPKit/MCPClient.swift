import Foundation
import AgentCore
import LLMKit

// MARK: - MCP 配置

public struct MCPServerConfig: Codable, Sendable, Identifiable, Hashable {
    public var id: UUID
    public var name: String
    public var urlString: String
    public var headers: [String: String]
    public var isEnabled: Bool

    public init(id: UUID = UUID(), name: String, urlString: String,
                headers: [String: String] = [:], isEnabled: Bool = true) {
        self.id = id
        self.name = name
        self.urlString = urlString
        self.headers = headers
        self.isEnabled = isEnabled
    }

    public var slug: String {
        name.lowercased().replacingOccurrences(of: " ", with: "-")
    }
}

// MARK: - 客户端（s14）

/// iOS 上无法 spawn 本地 stdio 进程，所以只支持远程 MCP：
/// Streamable HTTP / SSE 传输，JSON-RPC 2.0。
public actor MCPClient {
    private let config: MCPServerConfig
    private let session: URLSession
    private var nextID = 1
    private var mcpSessionID: String?
    private var initialized = false

    public init(config: MCPServerConfig, session: URLSession = .shared) {
        self.config = config
        self.session = session
    }

    public func connect() async throws -> [ToolSpec] {
        _ = try await request(method: "initialize", params: .object([
            "protocolVersion": .string("2025-03-26"),
            "capabilities": .object([:]),
            "clientInfo": .object([
                "name": .string("AgentApp"),
                "version": .string("1.0"),
            ]),
        ]))
        initialized = true
        // 通知没有 id，不需要等响应
        try? await notify(method: "notifications/initialized")
        return try await listTools()
    }

    public func listTools() async throws -> [ToolSpec] {
        let result = try await request(method: "tools/list", params: .object([:]))
        let tools = result["tools"]?.arrayValue ?? []
        return tools.compactMap { tool -> ToolSpec? in
            guard let name = tool["name"]?.stringValue else { return nil }
            return ToolSpec(name: name,
                            description: tool["description"]?.stringValue ?? "",
                            inputSchema: tool["inputSchema"] ?? .object(["type": .string("object")]))
        }
    }

    public func callTool(_ name: String, arguments: JSONValue) async throws -> String {
        let result = try await request(method: "tools/call", params: .object([
            "name": .string(name),
            "arguments": arguments,
        ]))
        if let isError = result["isError"]?.boolValue, isError {
            let text = text(from: result["content"])
            throw ToolError.executionFailed(text.isEmpty ? "MCP 工具返回错误" : text)
        }
        let output = text(from: result["content"])
        return output.isEmpty ? result.compactString : output
    }

    private func text(from content: JSONValue?) -> String {
        guard let items = content?.arrayValue else { return "" }
        return items.compactMap { item -> String? in
            if item["type"]?.stringValue == "text" { return item["text"]?.stringValue }
            if let resource = item["resource"]?["text"]?.stringValue { return resource }
            return nil
        }.joined(separator: "\n")
    }

    // MARK: - JSON-RPC

    private func notify(method: String) async throws {
        try await send(body: .object([
            "jsonrpc": .string("2.0"),
            "method": .string(method),
        ]))
    }

    private func request(method: String, params: JSONValue?) async throws -> JSONValue {
        let id = nextID
        nextID += 1
        var body: [String: JSONValue] = [
            "jsonrpc": .string("2.0"),
            "id": .number(Double(id)),
            "method": .string(method),
        ]
        if let params { body["params"] = params }
        let response = try await send(body: .object(body))
        if let error = response["error"] {
            let message = error["message"]?.stringValue ?? error.compactString
            throw ToolError.executionFailed("MCP \(method) 失败：\(message)")
        }
        return response["result"] ?? .null
    }

    @discardableResult
    private func send(body: JSONValue) async throws -> JSONValue {
        guard let url = URL(string: config.urlString) else {
            throw ToolError.invalidInput("MCP 地址非法：\(config.urlString)")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 90
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        for (key, value) in config.headers { request.setValue(value, forHTTPHeaderField: key) }
        if let mcpSessionID { request.setValue(mcpSessionID, forHTTPHeaderField: "Mcp-Session-Id") }
        request.httpBody = try JSONEncoder().encode(body)

        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ToolError.executionFailed("MCP 无 HTTP 响应")
        }
        if let sessionID = http.value(forHTTPHeaderField: "Mcp-Session-Id") {
            mcpSessionID = sessionID
        }
        guard (200..<300).contains(http.statusCode) else {
            var text = ""
            for try await line in bytes.lines { text += line; if text.count > 1_000 { break } }
            throw ToolError.executionFailed("MCP HTTP \(http.statusCode)：\(text)")
        }

        let contentType = http.value(forHTTPHeaderField: "Content-Type") ?? ""
        if contentType.contains("text/event-stream") {
            for try await frame in SSEParser.frames(bytes.lines) {
                guard frame.data != "[DONE]",
                      let decoded = try? JSONDecoder().decode(JSONValue.self,
                                                              from: Data(frame.data.utf8)) else { continue }
                if decoded["id"] != nil { return decoded }
            }
            return .null
        } else {
            var data = Data()
            for try await byte in bytes { data.append(byte) }
            do { return try JSONDecoder().decode(JSONValue.self, from: data) }
            catch { throw ToolError.executionFailed("MCP 响应解析失败") }
        }
    }
}

// MARK: - 多服务器管理

public actor MCPManager {
    private var clients: [UUID: MCPClient] = [:]
    private var configs: [MCPServerConfig] = []
    private var specsByServer: [UUID: [ToolSpec]] = [:]

    public init() {}

    /// 连接所有启用的服务器，返回每个服务器的错误（若有）
    public func connect(_ configs: [MCPServerConfig]) async -> [String: String] {
        self.configs = configs.filter(\.isEnabled)
        var errors: [String: String] = [:]
        for config in self.configs {
            let client = MCPClient(config: config)
            do {
                specsByServer[config.id] = try await client.connect()
                clients[config.id] = client
            } catch {
                errors[config.name] = error.localizedDescription
            }
        }
        return errors
    }

    public func serverLists() -> [(MCPServerConfig, [ToolSpec])] {
        configs.compactMap { config in
            guard let specs = specsByServer[config.id] else { return nil }
            return (config, specs)
        }
    }

    /// 把 MCP 工具合成普通工具，命名空间隔离：mcp__server__tool
    public func tools() -> [AnyTool] {
        var result: [AnyTool] = []
        for config in configs {
            guard let client = clients[config.id], let specs = specsByServer[config.id] else { continue }
            for spec in specs {
                let namespaced = "mcp__\(config.slug)__\(spec.name)"
                let toolSpec = ToolSpec(
                    name: namespaced,
                    description: "[MCP:\(config.name)] \(spec.description)",
                    inputSchema: spec.inputSchema)
                result.append(AnyTool(spec: toolSpec) { input, _ in
                    let text = try await client.callTool(spec.name, arguments: input)
                    return ToolOutput(text: text)
                })
            }
        }
        return result
    }
}
