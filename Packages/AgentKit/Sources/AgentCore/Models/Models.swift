import Foundation

// MARK: - 消息

public struct ToolUse: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var input: JSONValue

    public init(id: String, name: String, input: JSONValue) {
        self.id = id
        self.name = name
        self.input = input
    }
}

public struct ToolResult: Codable, Sendable, Hashable {
    public var toolUseID: String
    public var content: String
    public var isError: Bool
    public var imageBase64: String?
    public var mediaType: String?

    public init(toolUseID: String, content: String, isError: Bool = false,
                imageBase64: String? = nil, mediaType: String? = nil) {
        self.toolUseID = toolUseID
        self.content = content
        self.isError = isError
        self.imageBase64 = imageBase64
        self.mediaType = mediaType
    }
}

/// 与 Claude API 的 content block 一一对应
public enum ContentBlock: Codable, Sendable, Hashable {
    case text(String)
    case thinking(String)
    case image(mediaType: String, base64: String)
    case toolUse(ToolUse)
    case toolResult(ToolResult)

    private enum CodingKeys: String, CodingKey {
        case type, text, thinking, mediaType, base64, toolUse, toolResult
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "text": self = .text(try c.decode(String.self, forKey: .text))
        case "thinking": self = .thinking(try c.decode(String.self, forKey: .thinking))
        case "image":
            self = .image(mediaType: try c.decode(String.self, forKey: .mediaType),
                          base64: try c.decode(String.self, forKey: .base64))
        case "tool_use": self = .toolUse(try c.decode(ToolUse.self, forKey: .toolUse))
        case "tool_result": self = .toolResult(try c.decode(ToolResult.self, forKey: .toolResult))
        case let other:
            throw DecodingError.dataCorruptedError(forKey: .type, in: c, debugDescription: "未知 block: \(other)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .text(let v):
            try c.encode("text", forKey: .type); try c.encode(v, forKey: .text)
        case .thinking(let v):
            try c.encode("thinking", forKey: .type); try c.encode(v, forKey: .thinking)
        case .image(let mediaType, let base64):
            try c.encode("image", forKey: .type)
            try c.encode(mediaType, forKey: .mediaType)
            try c.encode(base64, forKey: .base64)
        case .toolUse(let v):
            try c.encode("tool_use", forKey: .type); try c.encode(v, forKey: .toolUse)
        case .toolResult(let v):
            try c.encode("tool_result", forKey: .type); try c.encode(v, forKey: .toolResult)
        }
    }
}

public struct ChatMessage: Codable, Sendable, Identifiable, Hashable {
    public enum Role: String, Codable, Sendable { case system, user, assistant }

    public var id: UUID
    public var role: Role
    public var blocks: [ContentBlock]
    public var createdAt: Date
    /// 上下文压缩生成的摘要消息打上标记，UI 可折叠
    public var isCompactionSummary: Bool

    public init(id: UUID = UUID(), role: Role, blocks: [ContentBlock],
                createdAt: Date = .now, isCompactionSummary: Bool = false) {
        self.id = id
        self.role = role
        self.blocks = blocks
        self.createdAt = createdAt
        self.isCompactionSummary = isCompactionSummary
    }

    public init(role: Role, text: String) {
        self.init(role: role, blocks: [.text(text)])
    }

    public var plainText: String {
        blocks.compactMap {
            switch $0 {
            case .text(let t): return t
            case .thinking(let t): return t
            default: return nil
            }
        }.joined()
    }

    public var toolUses: [ToolUse] {
        blocks.compactMap { if case .toolUse(let u) = $0 { return u }; return nil }
    }

    public var toolResults: [ToolResult] {
        blocks.compactMap { if case .toolResult(let r) = $0 { return r }; return nil }
    }
}

// MARK: - 用量与结束原因

public struct Usage: Codable, Sendable, Hashable {
    public var inputTokens: Int
    public var outputTokens: Int
    public var cacheReadTokens: Int
    public var cacheWriteTokens: Int

    public init(inputTokens: Int = 0, outputTokens: Int = 0,
                cacheReadTokens: Int = 0, cacheWriteTokens: Int = 0) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
    }

    public var total: Int { inputTokens + outputTokens }

    public static func + (lhs: Usage, rhs: Usage) -> Usage {
        Usage(inputTokens: lhs.inputTokens + rhs.inputTokens,
              outputTokens: lhs.outputTokens + rhs.outputTokens,
              cacheReadTokens: lhs.cacheReadTokens + rhs.cacheReadTokens,
              cacheWriteTokens: lhs.cacheWriteTokens + rhs.cacheWriteTokens)
    }

    public static let zero = Usage()
}

public enum StopReason: String, Codable, Sendable {
    case endTurn = "end_turn"
    case toolUse = "tool_use"
    case maxTokens = "max_tokens"
    case stopSequence = "stop_sequence"
    case refusal = "refusal"
    case maxRounds = "max_rounds"
    case cancelled = "cancelled"
    case goalBlocked = "goal_blocked"
}

public struct AssistantTurn: Sendable {
    public var blocks: [ContentBlock]
    public var stopReason: StopReason
    public var usage: Usage

    public init(blocks: [ContentBlock] = [], stopReason: StopReason = .endTurn, usage: Usage = .zero) {
        self.blocks = blocks
        self.stopReason = stopReason
        self.usage = usage
    }

    public var text: String {
        blocks.compactMap { if case .text(let t) = $0 { return t }; return nil }.joined()
    }
}

// MARK: - 工具描述

public struct ToolSpec: Codable, Sendable, Hashable {
    public var name: String
    public var description: String
    public var inputSchema: JSONValue

    public init(name: String, description: String, inputSchema: JSONValue) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
    }
}

// MARK: - 目标

public struct AgentGoal: Codable, Sendable, Hashable {
    public var title: String
    public var successCriteria: [String]
    public var maxContinuations: Int

    public init(title: String, successCriteria: [String], maxContinuations: Int = 3) {
        self.title = title
        self.successCriteria = successCriteria
        self.maxContinuations = maxContinuations
    }
}

public struct GoalVerdict: Sendable {
    public var isSatisfied: Bool
    public var reason: String
    public var nextStep: String?

    public init(isSatisfied: Bool, reason: String, nextStep: String? = nil) {
        self.isSatisfied = isSatisfied
        self.reason = reason
        self.nextStep = nextStep
    }
}
