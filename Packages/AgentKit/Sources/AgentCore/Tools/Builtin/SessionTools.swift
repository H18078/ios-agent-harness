import Foundation

// MARK: - 待办工具（s05）

public struct TodoWriteTool: Tool {
    public let store: TodoStore

    public init(store: TodoStore) { self.store = store }

    public var spec: ToolSpec {
        ToolSpec(
            name: "todo_write",
            description: """
            创建或更新当前任务的待办清单。开始多步骤工作前先调用；每完成一步就更新状态。
            传入完整列表（全量覆盖），不要只传变化项。
            """,
            inputSchema: Schema.object([
                "todos": Schema.array("待办列表", of: Schema.object([
                    "content": Schema.string("一项具体、可验证的任务"),
                    "status": Schema.string("状态", enum: ["pending", "inProgress", "completed"]),
                ], required: ["content", "status"])),
            ], required: ["todos"])
        )
    }

    private struct Input: Decodable {
        struct Item: Decodable {
            var content: String
            var status: String
        }
        var todos: [Item]
    }

    public func call(_ input: JSONValue, context: ToolContext) async throws -> ToolOutput {
        let parsed = try input.decode(Input.self)
        let items = parsed.todos.map { item in
            TodoItem(content: item.content,
                     status: TodoItem.Status(rawValue: item.status) ?? .pending)
        }
        await store.replace(with: items)
        let snapshot = await store.all
        context.emit(.todosUpdated(snapshot))

        let done = snapshot.filter { $0.status == .completed }.count
        return .ok("已更新待办：\(done)/\(snapshot.count) 完成。")
    }
}

// MARK: - 子 Agent（s06）

/// 子 agent = 全新的 messages 数组 + 受限工具集 + 独立的轮数预算。
/// 它只把「最终文本」交回父循环，中间几十次工具调用不污染父上下文。
public struct SubagentTool: Tool {
    public typealias Factory = @Sendable (SubagentSpec) -> AgentRuntime

    private let factory: Factory
    private let config: AgentConfig

    public init(config: AgentConfig, factory: @escaping Factory) {
        self.config = config
        self.factory = factory
    }

    public var spec: ToolSpec {
        ToolSpec(
            name: "subagent",
            description: """
            把一个自包含的子任务交给子 agent 独立完成。适合：需要大量搜索/阅读、彼此独立的多条线索、
            或希望隔离上下文的长任务。子 agent 看不到当前对话，任务描述必须自包含。
            返回它的最终结论（不是完整过程）。
            """,
            inputSchema: Schema.object([
                "task": Schema.string("完整、自包含的任务说明，包含目标、约束、期望输出格式"),
                "role": Schema.string("子 agent 的角色，例如 researcher / reviewer / coder"),
                "allowed_tools": Schema.array("只允许使用这些工具（省略则继承全部）",
                                              of: Schema.string("工具名")),
            ], required: ["task"])
        )
    }

    private struct Input: Decodable {
        var task: String
        var role: String?
        var allowed_tools: [String]?
    }

    public func call(_ input: JSONValue, context: ToolContext) async throws -> ToolOutput {
        guard context.depth < config.subagentDepthLimit else {
            throw ToolError.executionFailed("子 agent 嵌套超过 \(config.subagentDepthLimit) 层")
        }
        let parsed = try input.decode(Input.self)
        let role = parsed.role ?? "generalist"
        let spec = SubagentSpec(role: role, task: parsed.task,
                                allowedTools: parsed.allowed_tools,
                                maxRounds: min(12, config.maxRounds),
                                depth: context.depth + 1)

        let child = factory(spec)
        let childID = UUID()
        context.emit(.subagentStarted(id: childID, role: role))

        var systemPrompt = """
        You are a subagent with role "\(role)". You cannot ask the user questions.
        Work autonomously, use tools as needed, and finish with a compact result
        (findings + evidence + anything the parent must know). Do not narrate your steps.
        """
        if let allowed = spec.allowedTools {
            systemPrompt += "\nYou may only use these tools: \(allowed.joined(separator: ", "))."
        }

        let runInput = RunInput(sessionID: context.sessionID,
                                systemPrompt: systemPrompt,
                                messages: [ChatMessage(role: .user, text: parsed.task)],
                                model: config.model, depth: spec.depth)

        var finalText = ""
        var toolCount = 0
        do {
            for try await event in child.run(runInput) {
                context.emit(.subagentEvent(id: childID, event: event))
                switch event {
                case .assistantMessage(let turn):
                    let text = turn.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty { finalText = text }
                case .toolCallFinished:
                    toolCount += 1
                case .failed(let failure):
                    throw ToolError.executionFailed(failure.message)
                default:
                    break
                }
            }
        } catch {
            context.emit(.subagentFinished(id: childID, summary: "失败：\(error.localizedDescription)"))
            throw error
        }

        context.emit(.subagentFinished(id: childID, summary: finalText))
        let summary = finalText.isEmpty ? "子 agent 结束，但没有返回文本结论。" : finalText
        return .ok("子 agent（\(role)，\(toolCount) 次工具调用）返回：\n\(summary)")
    }
}
