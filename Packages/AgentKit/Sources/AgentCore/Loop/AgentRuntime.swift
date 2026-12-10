import Foundation

/// Agent 主循环（s01-s15 的汇合点）。
///
/// 设计要点：
/// 1. 它是一个 actor，状态只有依赖，不持有会话；每次 run 是独立事务。
/// 2. 对外只暴露 `AsyncThrowingStream<AgentEvent>` —— UI、日志、测试都消费同一条事件流。
/// 3. 工具执行与审批分离：先把需要审批的调用逐个问完，再并发执行。
/// 4. 目标闸门（s17）在「模型说完了」之后介入，而不是打断工具调用。
public actor AgentRuntime {
    public struct Dependencies: Sendable {
        public var provider: any LLMProvider
        public var config: AgentConfig
        public var tools: ToolRegistry
        public var policy: PermissionPolicy
        public var broker: ApprovalBroker
        public var hooks: HookBus
        public var contextEngine: ContextEngine
        public var journal: RunJournaling?
        /// 由 App 注入：用同一套依赖创建子 agent（s06）
        public var subagentFactory: (@Sendable (SubagentSpec) -> AgentRuntime)?
        /// 每轮动态追加的上下文（例如最新记忆、任务板）
        public var dynamicContext: @Sendable () async -> String
        /// 所有文件工具被限制在这个目录内
        public var workspaceRoot: URL

        public init(provider: any LLMProvider,
                    config: AgentConfig,
                    tools: ToolRegistry,
                    policy: PermissionPolicy,
                    broker: ApprovalBroker,
                    hooks: HookBus,
                    contextEngine: ContextEngine,
                    journal: RunJournaling? = nil,
                    subagentFactory: (@Sendable (SubagentSpec) -> AgentRuntime)? = nil,
                    workspaceRoot: URL = FileManager.default.urls(for: .documentDirectory,
                                                                  in: .userDomainMask)[0]
                                        .appendingPathComponent("Workspace"),
                    dynamicContext: @escaping @Sendable () async -> String = { "" }) {
            self.provider = provider
            self.config = config
            self.tools = tools
            self.policy = policy
            self.broker = broker
            self.hooks = hooks
            self.contextEngine = contextEngine
            self.journal = journal
            self.subagentFactory = subagentFactory
            self.workspaceRoot = workspaceRoot
            self.dynamicContext = dynamicContext
        }
    }

    private let deps: Dependencies

    public init(dependencies: Dependencies) {
        self.deps = dependencies
    }

    // MARK: - 对外接口

    public nonisolated func run(_ input: RunInput) -> AsyncThrowingStream<AgentEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                await self.executeRun(input) { event in continuation.yield(event) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// UI 回答审批后调用
    public func resolveApproval(_ requestID: UUID, resolution: ApprovalResolution) async {
        await deps.broker.resolve(requestID, resolution: resolution)
    }

    public func cancelAllApprovals() async {
        await deps.broker.cancelAll()
    }

    // MARK: - 主循环

    private func executeRun(_ input: RunInput, emit: @escaping @Sendable (AgentEvent) -> Void) async {
        let context = ToolContext(sessionID: input.sessionID, runID: input.runID,
                                  workspace: Workspace(root: deps.workspaceRoot),
                                  depth: input.depth, emit: emit)
        var messages = input.messages
        var usage = Usage.zero
        var round = 0
        var continuationCount = 0
        var compactionCount = 0

        emit(.runStarted(runID: input.runID))
        await deps.journal?.begin(runID: input.runID, sessionID: input.sessionID, goal: input.goal?.title)

        do {
            var systemPrompt = input.systemPrompt
            let extra = await deps.dynamicContext()
            if !extra.isEmpty { systemPrompt += "\n\n" + extra }

            while true {
                try Task.checkCancellation()
                if round >= deps.config.maxRounds {
                    await finishJournal(input, status: "max_rounds", summary: messages.last?.plainText)
                    emit(.finished(.maxRounds))
                    return
                }
                round += 1
                emit(.turnStarted(round))

                // 1) 上下文预算与压缩
                let prepared = await deps.contextEngine.prepare(system: systemPrompt, messages: messages)
                messages = prepared.messages
                if prepared.stats.compacted { compactionCount += 1 }
                emit(.transcript(messages))
                emit(.contextStats(prepared.stats))
                emit(.compactions(compactionCount))

                // 2) 模型流
                let request = LLMRequest(model: input.model, system: systemPrompt,
                                         messages: messages, tools: await deps.tools.specs,
                                         maxTokens: deps.config.maxTokens,
                                         temperature: deps.config.temperature)
                var turn = AssistantTurn()
                var streamedText = ""
                for try await event in deps.provider.stream(request) {
                    switch event {
                    case .textDelta(let delta):
                        streamedText += delta
                        emit(.assistantDelta(delta))
                    case .thinkingDelta(let delta):
                        emit(.thinkingDelta(delta))
                    case .toolUseStarted:
                        break
                    case .toolUseInputDelta:
                        break
                    case .completed(let completed):
                        turn = completed
                    }
                }

                if turn.blocks.isEmpty, !streamedText.isEmpty {
                    turn.blocks = [.text(streamedText)]
                }
                guard !turn.blocks.isEmpty else {
                    throw AgentFailure(message: "模型返回了空响应")
                }

                messages.append(ChatMessage(role: .assistant, blocks: turn.blocks))
                usage = usage + turn.usage
                if turn.usage.inputTokens > 0 {
                    await deps.contextEngine.calibrate(
                        estimated: TokenEstimator.estimate(messages),
                        actualInputTokens: turn.usage.inputTokens)
                }
                emit(.assistantMessage(turn))
                emit(.transcript(messages))
                emit(.usageUpdated(usage))
                await deps.journal?.record(runID: input.runID, kind: "assistant",
                                           detail: String(turn.text.prefix(500)))

                // 3) 没有工具调用 = 模型认为本轮结束
                let toolUses = turn.blocks.compactMap { block -> ToolUse? in
                    if case .toolUse(let use) = block { return use }
                    return nil
                }
                if toolUses.isEmpty {
                    if let goal = input.goal {
                        let verdict = await judge(goal: goal, messages: messages, model: input.model)
                        emit(.goalVerdict(verdict))
                        if verdict.isSatisfied {
                            await finishJournal(input, status: "goal_satisfied", summary: verdict.reason)
                            emit(.finished(.endTurn))
                            return
                        }
                        continuationCount += 1
                        if continuationCount > goal.maxContinuations {
                            await finishJournal(input, status: "goal_blocked", summary: verdict.reason)
                            emit(.finished(.goalBlocked))
                            return
                        }
                        let nudge = """
                        [目标闸门] 目标尚未完成：\(verdict.reason)
                        下一步：\(verdict.nextStep ?? "继续推进目标，优先完成剩余验收标准。")
                        请继续执行，不要向用户复述这条提示。
                        """
                        messages.append(ChatMessage(role: .user, blocks: [.text(nudge)]))
                        emit(.transcript(messages))
                        continue
                    }
                    await finishJournal(input, status: "completed", summary: turn.text)
                    emit(.finished(.endTurn))
                    return
                }

                // 4) 审批（串行，避免一次弹三张卡片）
                var approved: [ToolUse] = []
                var results: [ToolResult] = []
                for use in toolUses {
                    if let blocked = await runPreToolHook(use) {
                        results.append(blocked)
                        emit(.toolCallFinished(use, blocked))
                        continue
                    }
                    switch await deps.policy.decision(for: use) {
                    case .allow:
                        approved.append(use)
                    case .deny:
                        let denied = ToolResult(toolUseID: use.id,
                                                content: "该操作已被权限策略禁止：\(use.name)", isError: true)
                        results.append(denied)
                        emit(.toolCallFinished(use, denied))
                    case .ask:
                        let request = await makeApprovalRequest(for: use)
                        emit(.toolCallAwaitingApproval(request))
                        let resolution = await deps.broker.request(request)
                        emit(.toolCallResolved(requestID: request.id, resolution: resolution))
                        await deps.policy.grant(resolution, for: use)
                        if resolution == .deny {
                            let denied = ToolResult(toolUseID: use.id, content: "用户拒绝了这次操作。",
                                                    isError: true)
                            results.append(denied)
                            emit(.toolCallFinished(use, denied))
                        } else {
                            approved.append(use)
                        }
                    }
                }

                // 5) 并发执行
                let executed = await execute(approved, context: context, emit: emit)
                results.append(contentsOf: executed)

                // 保持与 tool_use 相同的顺序，缺失的补错误结果
                let ordered = toolUses.map { use in
                    results.first(where: { $0.toolUseID == use.id })
                        ?? ToolResult(toolUseID: use.id, content: "工具未执行", isError: true)
                }
                messages.append(ChatMessage(role: .user, blocks: ordered.map { .toolResult($0) }))
                emit(.transcript(messages))

                // 6) 全部完成时清空 todo 的计划态（保留给 UI 展示）
                if ordered.allSatisfy({ !$0.isError }) {
                    await deps.journal?.record(runID: input.runID, kind: "tools",
                                               detail: ordered.map(\.toolUseID).joined(separator: ","))
                }
            }
        } catch is CancellationError {
            await deps.broker.cancelAll()
            await finishJournal(input, status: "cancelled", summary: nil)
            emit(.failed(AgentFailure(message: "已停止", isCancellation: true)))
        } catch {
            await deps.broker.cancelAll()
            await finishJournal(input, status: "failed", summary: error.localizedDescription)
            emit(.failed(AgentFailure(message: error.localizedDescription)))
        }
    }

    // MARK: - 工具执行

    private func execute(_ uses: [ToolUse], context: ToolContext,
                         emit: @escaping @Sendable (AgentEvent) -> Void) async -> [ToolResult] {
        guard !uses.isEmpty else { return [] }
        let limit = max(1, deps.config.maxConcurrentTools)

        return await withTaskGroup(of: ToolResult.self) { group in
            var iterator = uses.makeIterator()
            var results: [ToolResult] = []

            for _ in 0..<min(limit, uses.count) {
                if let use = iterator.next() {
                    group.addTask { await self.runOneTool(use, context: context, emit: emit) }
                }
            }
            while let result = await group.next() {
                results.append(result)
                if let use = iterator.next() {
                    group.addTask { await self.runOneTool(use, context: context, emit: emit) }
                }
            }
            return results
        }
    }

    private func runOneTool(_ use: ToolUse, context: ToolContext,
                            emit: @escaping @Sendable (AgentEvent) -> Void) async -> ToolResult {
        emit(.toolCallStarted(use))
        guard let tool = await deps.tools.tool(named: use.name) else {
            let result = ToolResult(toolUseID: use.id, content: "未知工具：\(use.name)", isError: true)
            emit(.toolCallFinished(use, result))
            return result
        }

        var output: ToolOutput
        do {
            output = try await tool.call(use.input, context: context)
        } catch {
            output = .error(error.localizedDescription)
        }

        // postToolUse hook：可脱敏 / 注入
        let post = await deps.hooks.run(HookContext(point: .postToolUse, toolUse: use, text: output.text))
        if let rewritten = post.rewrittenText { output.text = rewritten }

        output.text = truncate(output.text, limit: deps.config.maxToolOutputChars)
        let result = ToolResult(toolUseID: use.id, content: output.text, isError: output.isError,
                                imageBase64: output.imageBase64, mediaType: output.mediaType)
        emit(.toolCallFinished(use, result))
        return result
    }

    private func runPreToolHook(_ use: ToolUse) async -> ToolResult? {
        let outcome = await deps.hooks.run(HookContext(point: .preToolUse, toolUse: use))
        guard outcome.blocked else { return nil }
        return ToolResult(toolUseID: use.id,
                          content: "被 Hook 阻止：\(outcome.blockReason ?? "未说明原因")", isError: true)
    }

    private func makeApprovalRequest(for use: ToolUse) async -> ApprovalRequest {
        let pattern = await deps.policy.suggestedPattern(for: use)
        let risk: ApprovalRequest.Risk
        if ["write_file", "delete_file", "edit_file", "calendar_create_event", "reminders_create"].contains(use.name) {
            risk = .high
        } else if use.name.hasPrefix("mcp__") || use.name == "http_fetch" {
            risk = .medium
        } else {
            risk = .low
        }
        return ApprovalRequest(id: UUID(), toolUseID: use.id, toolName: use.name,
                               summary: use.humanSummary,
                               detail: String(use.input.prettyString.prefix(1_200)),
                               rememberPattern: pattern, risk: risk)
    }

    private func truncate(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        let kept = text.prefix(limit)
        return String(kept) + "\n…[输出过长，已截断 \(text.count - limit) 字]"
    }

    // MARK: - 目标闸门（s17）

    private func judge(goal: AgentGoal, messages: [ChatMessage], model: String) async -> GoalVerdict {
        let transcript = messages.suffix(10).map { message -> String in
            let text = message.plainText.isEmpty ? message.toolUses.map { "调用 \($0.name)" }.joined(separator: ", ") : message.plainText
            return "[\(message.role.rawValue)] \(String(text.prefix(1_500)))"
        }.joined(separator: "\n")

        let prompt = """
        你是目标验收员。只根据对话证据判断目标是否已经真正完成，不要相信自我声明。
        目标：\(goal.title)
        验收标准：
        \(goal.successCriteria.map { "- \($0)" }.joined(separator: "\n"))

        对话记录：
        \(transcript)

        只输出 JSON：{"satisfied": true/false, "reason": "...", "next": "若未完成，下一步具体动作"}
        """
        let request = LLMRequest(model: model, system: "你是严格的验收员，只输出 JSON。",
                                 messages: [ChatMessage(role: .user, text: prompt)],
                                 tools: [], maxTokens: 400, temperature: 0)
        var text = ""
        do {
            for try await event in deps.provider.stream(request) {
                if case .textDelta(let delta) = event { text += delta }
                if case .completed(let turn) = event, !turn.text.isEmpty { text = turn.text }
            }
        } catch {
            return GoalVerdict(isSatisfied: false, reason: "验收判断失败：\(error.localizedDescription)")
        }

        let satisfied = text.range(of: "\"satisfied\"\\s*:\\s*true", options: .regularExpression) != nil
        let reason = firstMatch(in: text, pattern: "\"reason\"\\s*:\\s*\"([^\"]*)\"") ?? String(text.prefix(200))
        let next = firstMatch(in: text, pattern: "\"next\"\\s*:\\s*\"([^\"]*)\"")
        return GoalVerdict(isSatisfied: satisfied, reason: reason, nextStep: next)
    }

    private func firstMatch(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }

    private func finishJournal(_ input: RunInput, status: String, summary: String?) async {
        await deps.journal?.finish(runID: input.runID, status: status,
                                   summary: summary.map { String($0.prefix(2_000)) })
    }
}
