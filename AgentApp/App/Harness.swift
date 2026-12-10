import Foundation
import AgentCore
import LLMKit
import RuntimeKit
import ToolsKit

/// 组装一次会话需要的全部依赖。
/// 「Harness 工程师」的工作基本都在这个文件里：工具池、权限、提示词、压缩策略、恢复机制。
final class Harness: @unchecked Sendable {
    let provider: any LLMProvider
    let config: AgentConfig
    let policy: PermissionPolicy
    let broker: ApprovalBroker
    let hooks: HookBus
    let contextEngine: ContextEngine
    let journal: RunJournaling
    let workspace: URL
    let todos: TodoStore
    let baseTools: [AnyTool]

    init(provider: any LLMProvider,
         config: AgentConfig,
         policy: PermissionPolicy,
         broker: ApprovalBroker,
         hooks: HookBus,
         contextEngine: ContextEngine,
         journal: RunJournaling,
         workspace: URL,
         todos: TodoStore,
         baseTools: [AnyTool]) {
        self.provider = provider
        self.config = config
        self.policy = policy
        self.broker = broker
        self.hooks = hooks
        self.contextEngine = contextEngine
        self.journal = journal
        self.workspace = workspace
        self.todos = todos
        self.baseTools = baseTools
    }

    var toolNames: [String] { baseTools.map(\.spec.name) }

    /// 子 agent 与父 agent 共用 provider / 权限 / 存储，但工具集更窄。
    func runtime(allowedTools: [String]? = nil) -> AgentRuntime {
        var tools = baseTools
        if let allowedTools {
            let allowed = Set(allowedTools)
            tools = tools.filter { allowed.contains($0.spec.name) }
        }
        tools.append(AnyTool(SubagentTool(config: config) { [unowned self] spec in
            self.runtime(allowedTools: spec.allowedTools)
        }))

        let registry = ToolRegistry(tools: tools)
        let deps = AgentRuntime.Dependencies(
            provider: provider,
            config: config,
            tools: registry,
            policy: policy,
            broker: broker,
            hooks: hooks,
            contextEngine: contextEngine,
            journal: journal,
            subagentFactory: { [unowned self] spec in
                self.runtime(allowedTools: spec.allowedTools)
            },
            workspaceRoot: workspace
        )
        return AgentRuntime(dependencies: deps)
    }
}

/// 首次启动没配 Key 时，不崩溃，给用户一个可操作的回复。
struct UnconfiguredProvider: LLMProvider {
    let id = "unconfigured"

    func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMEvent, Error> {
        AsyncThrowingStream { continuation in
            let text = "还没有配置模型。请到「设置 → 模型」填入 API Key 和模型名，然后回来重试。"
            continuation.yield(.textDelta(text))
            continuation.yield(.completed(AssistantTurn(
                blocks: [.text(text)], stopReason: .endTurn, usage: .zero)))
            continuation.finish()
        }
    }
}
