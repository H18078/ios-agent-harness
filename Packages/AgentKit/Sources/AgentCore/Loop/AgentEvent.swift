import Foundation

// MARK: - 配置

public struct AgentConfig: Codable, Sendable {
    public var model: String
    public var maxRounds: Int
    public var maxTokens: Int
    public var maxConcurrentTools: Int
    public var maxToolOutputChars: Int
    public var contextWindow: Int
    /// 超过 budget 的这个比例就开始压缩
    public var compactThreshold: Double
    public var subagentDepthLimit: Int
    public var temperature: Double?

    public init(model: String = "claude-sonnet-4-5",
                maxRounds: Int = 24,
                maxTokens: Int = 4_096,
                maxConcurrentTools: Int = 3,
                maxToolOutputChars: Int = 24_000,
                contextWindow: Int = 200_000,
                compactThreshold: Double = 0.82,
                subagentDepthLimit: Int = 2,
                temperature: Double? = nil) {
        self.model = model
        self.maxRounds = maxRounds
        self.maxTokens = maxTokens
        self.maxConcurrentTools = maxConcurrentTools
        self.maxToolOutputChars = maxToolOutputChars
        self.contextWindow = contextWindow
        self.compactThreshold = compactThreshold
        self.subagentDepthLimit = subagentDepthLimit
        self.temperature = temperature
    }
}

// MARK: - 运行时输入

public struct RunInput: Sendable {
    public var sessionID: UUID
    public var runID: UUID
    public var systemPrompt: String
    public var messages: [ChatMessage]
    public var model: String
    public var goal: AgentGoal?
    /// 子 agent 深度，0 = 顶层
    public var depth: Int

    public init(sessionID: UUID, runID: UUID = UUID(), systemPrompt: String,
                messages: [ChatMessage], model: String,
                goal: AgentGoal? = nil, depth: Int = 0) {
        self.sessionID = sessionID
        self.runID = runID
        self.systemPrompt = systemPrompt
        self.messages = messages
        self.model = model
        self.goal = goal
        self.depth = depth
    }
}

public struct SubagentSpec: Sendable {
    public var role: String
    public var task: String
    public var allowedTools: [String]?
    public var maxRounds: Int
    public var depth: Int

    public init(role: String, task: String, allowedTools: [String]? = nil,
                maxRounds: Int = 12, depth: Int = 1) {
        self.role = role
        self.task = task
        self.allowedTools = allowedTools
        self.maxRounds = maxRounds
        self.depth = depth
    }
}

// MARK: - 事件流（UI 的唯一数据源）

public indirect enum AgentEvent: Sendable {
    case runStarted(runID: UUID)
    case turnStarted(Int)
    case assistantDelta(String)
    case thinkingDelta(String)
    case assistantMessage(AssistantTurn)
    /// 每次消息数组变化后推送完整快照，UI 无需自己拼装
    case transcript([ChatMessage])
    case toolCallStarted(ToolUse)
    case toolCallAwaitingApproval(ApprovalRequest)
    case toolCallResolved(requestID: UUID, resolution: ApprovalResolution)
    case toolCallFinished(ToolUse, ToolResult)
    case todosUpdated([TodoItem])
    case contextStats(ContextStats)
    case usageUpdated(Usage)
    case compactions(Int)
    case goalVerdict(GoalVerdict)
    case subagentStarted(id: UUID, role: String)
    case subagentEvent(id: UUID, event: AgentEvent)
    case subagentFinished(id: UUID, summary: String)
    case finished(StopReason)
    case failed(AgentFailure)
}

public struct AgentFailure: Sendable, Error, LocalizedError {
    public var message: String
    public var isCancellation: Bool

    public init(message: String, isCancellation: Bool = false) {
        self.message = message
        self.isCancellation = isCancellation
    }

    public var errorDescription: String? { message }
}

// MARK: - 待办（s05）

public struct TodoItem: Codable, Sendable, Identifiable, Hashable {
    public enum Status: String, Codable, Sendable {
        case pending, inProgress, completed
    }

    public var id: UUID
    public var content: String
    public var status: Status

    public init(id: UUID = UUID(), content: String, status: Status = .pending) {
        self.id = id
        self.content = content
        self.status = status
    }
}

public actor TodoStore {
    private var items: [TodoItem] = []

    public init() {}

    public var all: [TodoItem] { items }

    /// 模型传入完整列表（对应 s05：先写计划，后执行）
    public func replace(with newItems: [TodoItem]) {
        // 保留已有 id，方便 UI 做差异动画
        var byContent = Dictionary(uniqueKeysWithValues: items.map { ($0.content, $0) })
        items = newItems.map { item in
            var copy = item
            if let existing = byContent.removeValue(forKey: item.content) { copy.id = existing.id }
            return copy
        }
    }

    public func clear() { items.removeAll() }

    public var summary: String {
        guard !items.isEmpty else { return "" }
        let done = items.filter { $0.status == .completed }.count
        return "\(done)/\(items.count) 已完成\n" + items.map { "\($0.status == .completed ? "[x]" : "[ ]") \($0.content)" }.joined(separator: "\n")
    }
}
