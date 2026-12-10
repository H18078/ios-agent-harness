import Foundation

// MARK: - 模型接入协议

/// AgentCore 只依赖这个协议；具体是 Anthropic 还是 OpenAI 兼容，
/// 由 LLMKit 的适配器决定（也方便测试里塞一个假 provider）。
public protocol LLMProvider: Sendable {
    var id: String { get }
    func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMEvent, Error>
}

public struct LLMRequest: Sendable {
    public var model: String
    public var system: String
    public var messages: [ChatMessage]
    public var tools: [ToolSpec]
    public var maxTokens: Int
    public var temperature: Double?
    public var stopSequences: [String]
    /// 是否强制调用某个工具（Anthropic tool_choice / OpenAI tool_choice）
    public var forcedTool: String?

    public init(model: String, system: String, messages: [ChatMessage],
                tools: [ToolSpec], maxTokens: Int, temperature: Double? = nil,
                stopSequences: [String] = [], forcedTool: String? = nil) {
        self.model = model
        self.system = system
        self.messages = messages
        self.tools = tools
        self.maxTokens = maxTokens
        self.temperature = temperature
        self.stopSequences = stopSequences
        self.forcedTool = forcedTool
    }
}

public enum LLMEvent: Sendable {
    case textDelta(String)
    case thinkingDelta(String)
    /// 工具调用开始（id/name 已确定）
    case toolUseStarted(index: Int, id: String, name: String)
    /// 参数 JSON 片段，provider 内部已累积，这里主要用于调试
    case toolUseInputDelta(index: Int, json: String)
    /// 一次模型响应结束，blocks 已组装完成
    case completed(AssistantTurn)
}

// MARK: - Journal（s11 / s16 的续跑依据）

/// RuntimeKit 提供文件实现；AgentCore 只依赖协议，保持可测试。
public protocol RunJournaling: Sendable {
    func begin(runID: UUID, sessionID: UUID, goal: String?) async
    func record(runID: UUID, kind: String, detail: String) async
    func finish(runID: UUID, status: String, summary: String?) async
}
