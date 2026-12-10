import Foundation

// MARK: - 工具协议

/// 一个工具 = 一份 JSON Schema 描述 + 一个异步执行体。
/// 对应教程 s02：模型只看到 spec，真正执行发生在宿主进程。
public protocol Tool: Sendable {
    var spec: ToolSpec { get }
    func call(_ input: JSONValue, context: ToolContext) async throws -> ToolOutput
}

public struct ToolOutput: Sendable {
    public var text: String
    public var isError: Bool
    public var imageBase64: String?
    public var mediaType: String?

    public init(text: String, isError: Bool = false,
                imageBase64: String? = nil, mediaType: String? = nil) {
        self.text = text
        self.isError = isError
        self.imageBase64 = imageBase64
        self.mediaType = mediaType
    }

    public static func ok(_ text: String) -> ToolOutput { .init(text: text) }
    public static func error(_ text: String) -> ToolOutput { .init(text: text, isError: true) }
}

public enum ToolError: LocalizedError, Sendable {
    case notFound(String)
    case invalidInput(String)
    case permissionDenied(String)
    case pathEscapesWorkspace(String)
    case executionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .notFound(let n): return "工具不存在：\(n)"
        case .invalidInput(let m): return "参数不合法：\(m)"
        case .permissionDenied(let m): return "权限被拒绝：\(m)"
        case .pathEscapesWorkspace(let p): return "路径超出工作区：\(p)"
        case .executionFailed(let m): return "执行失败：\(m)"
        }
    }
}

// MARK: - 工具上下文

/// 一次 agent run 的运行时环境。工具通过它拿到工作区、事件出口、递归深度。
public struct ToolContext: Sendable {
    public var sessionID: UUID
    public var runID: UUID
    public var workspace: Workspace
    /// 子 agent 嵌套深度，用于阻止无限递归
    public var depth: Int
    /// 向 UI 推送事件（例如子 agent 流、进度）
    public var emit: @Sendable (AgentEvent) -> Void

    public init(sessionID: UUID, runID: UUID, workspace: Workspace,
                depth: Int = 0, emit: @escaping @Sendable (AgentEvent) -> Void) {
        self.sessionID = sessionID
        self.runID = runID
        self.workspace = workspace
        self.depth = depth
        self.emit = emit
    }
}

/// App 沙盒内的工作区。所有文件工具只能用这里解析后的 URL，
/// 防止模型用 `../../` 跳出容器。
public struct Workspace: Sendable {
    public let root: URL

    public init(root: URL) {
        self.root = root.standardizedFileURL
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    public func resolve(_ path: String, mustExist: Bool = true) throws -> URL {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate: URL
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~") {
            candidate = URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath)
        } else {
            candidate = root.appendingPathComponent(trimmed)
        }
        let standardized = candidate.standardizedFileURL
        let rootPath = root.path.hasSuffix("/") ? root.path : root.path + "/"
        guard standardized.path == root.path || standardized.path.hasPrefix(rootPath) else {
            throw ToolError.pathEscapesWorkspace(path)
        }
        if mustExist, !FileManager.default.fileExists(atPath: standardized.path) {
            throw ToolError.invalidInput("文件不存在：\(trimmed)")
        }
        return standardized
    }

    /// 相对工作区的展示路径
    public func displayPath(_ url: URL) -> String {
        url.path.replacingOccurrences(of: root.path + "/", with: "")
    }
}

// MARK: - 类型擦除

public struct AnyTool: Tool, @unchecked Sendable {
    public let spec: ToolSpec
    private let handler: @Sendable (JSONValue, ToolContext) async throws -> ToolOutput

    public init<T: Tool>(_ tool: T) {
        self.spec = tool.spec
        self.handler = { input, context in try await tool.call(input, context: context) }
    }

    public init(spec: ToolSpec,
                handler: @escaping @Sendable (JSONValue, ToolContext) async throws -> ToolOutput) {
        self.spec = spec
        self.handler = handler
    }

    public func call(_ input: JSONValue, context: ToolContext) async throws -> ToolOutput {
        try await handler(input, context)
    }
}

// MARK: - 注册表 / 分发器（s02）

public actor ToolRegistry {
    private var tools: [String: AnyTool] = [:]
    private var order: [String] = []

    public init(tools: [AnyTool] = []) {
        for tool in tools {
            if self.tools[tool.spec.name] == nil { order.append(tool.spec.name) }
            self.tools[tool.spec.name] = tool
        }
    }

    public func register(_ tool: AnyTool) {
        if tools[tool.spec.name] == nil { order.append(tool.spec.name) }
        tools[tool.spec.name] = tool
    }

    public func registerAll(_ list: [AnyTool]) {
        list.forEach { register($0) }
    }

    public func unregister(_ name: String) {
        tools[name] = nil
        order.removeAll { $0 == name }
    }

    public func tool(named name: String) -> AnyTool? { tools[name] }

    /// 顺序稳定，利于 prompt cache
    public var specs: [ToolSpec] { order.compactMap { tools[$0]?.spec } }

    public var names: [String] { order }
}
