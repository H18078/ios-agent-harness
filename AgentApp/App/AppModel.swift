import Foundation
import Observation
import AgentCore
import LLMKit
import RuntimeKit
import ToolsKit
import MCPKit
#if canImport(UIKit)
import UIKit
#endif

@MainActor
@Observable
final class AppModel {
    let settings = AppSettings()

    private(set) var sessions: [SessionRecord] = []
    private(set) var tasks: [AgentTaskRecord] = []
    private(set) var memories: [MemoryEntry] = []
    private(set) var skills: [Skill] = []
    private(set) var schedules: [ScheduleRecord] = []
    private(set) var isReady = false
    private(set) var demoSessionID: UUID?
    var bannerMessage: String?

    let fileStore: FileStore
    let memoryStore: MemoryStore
    let taskStore: TaskStore
    let skillLoader: SkillLoader
    let scheduleStore: ScheduleStore
    let journal: RunJournal
    let mcpManager = MCPManager()
    let workspace: URL
    private var mcpTools: [AnyTool] = []

    init() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        workspace = documents.appendingPathComponent("Workspace")
        try? FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)

        let support = documents.appendingPathComponent("AgentData")
        fileStore = FileStore(root: support)
        memoryStore = MemoryStore(fileStore: fileStore,
                                  markdownRoot: support.appendingPathComponent("Memory"))
        taskStore = TaskStore(fileStore: fileStore)
        scheduleStore = ScheduleStore(fileStore: fileStore)
        journal = RunJournal(root: support.appendingPathComponent("runs"))

        var roots: [URL] = []
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("Skills") {
            roots.append(bundled)
        }
        roots.append(documents.appendingPathComponent("Skills"))
        skillLoader = SkillLoader(roots: roots)
    }

    // MARK: - 启动

    func bootstrap() async {
        sessions = await fileStore.listSessions()
        await refreshTaskBoard()
        await refreshMemory()
        skills = await skillLoader.all()
        schedules = await scheduleStore.all()

        if !settings.mcpServers.isEmpty {
            let errors = await mcpManager.connect(settings.mcpServers)
            mcpTools = await mcpManager.tools()
            if !errors.isEmpty {
                bannerMessage = "MCP 连接失败：" + errors.map { "\($0.key)（\($0.value)）" }.joined(separator: "，")
            }
        }
        #if canImport(BackgroundTasks)
        BackgroundWork.shared.install { [weak self] in
            guard let self else { return false }
            return await self.runBackgroundMaintenance()
        }
        #endif

        if DemoData.isEnabled {
            let demoID = await DemoData.seedIfNeeded(model: self)
            sessions = await fileStore.listSessions()
            demoSessionID = demoID
            await refreshTaskBoard()
            await refreshMemory()
            await refreshSchedules()
        }
        isReady = true
    }

    func refreshTaskBoard() async {
        tasks = await taskStore.all()
    }

    func refreshSessions() async {
        sessions = await fileStore.listSessions()
    }

    func refreshMemory() async {
        memories = await memoryStore.all()
    }

    func refreshSchedules() async {
        schedules = await scheduleStore.all()
    }

    func reloadSkills() async {
        skills = await skillLoader.all()
    }

    func connectMCPServers() async {
        let errors = await mcpManager.connect(settings.mcpServers)
        mcpTools = await mcpManager.tools()
        bannerMessage = errors.isEmpty ? nil
            : "MCP 连接失败：" + errors.map { "\($0.key)（\($0.value)）" }.joined(separator: "，")
    }

    // MARK: - 会话

    func createSession() async -> SessionRecord {
        var record = SessionRecord(title: "新对话", model: settings.model)
        record.messageCount = 0
        try? await fileStore.saveSession(record)
        sessions.insert(record, at: 0)
        return record
    }

    func deleteSession(_ record: SessionRecord) {
        sessions.removeAll { $0.id == record.id }
        Task { await fileStore.deleteSession(record.id) }
    }

    func rename(_ record: SessionRecord, to title: String) async {
        var copy = record
        copy.title = title
        copy.updatedAt = .now
        try? await fileStore.saveSession(copy)
        if let index = sessions.firstIndex(where: { $0.id == record.id }) {
            sessions[index] = copy
        }
    }

    func touch(_ record: SessionRecord, lastMessage: String) async {
        var copy = record
        copy.updatedAt = .now
        copy.lastSnippet = String(lastMessage.prefix(80))
        try? await fileStore.saveSession(copy)
        if let index = sessions.firstIndex(where: { $0.id == record.id }) {
            sessions[index] = copy
        }
    }

    func makeChatModel(for session: SessionRecord) async -> ChatViewModel {
        let todos = TodoStore()
        let harness = makeHarness(todos: todos)
        let messages = await fileStore.loadMessages(session.id)
        let prompt = await makeSystemPrompt(harness: harness)
        return ChatViewModel(session: session, harness: harness,
                             store: fileStore, systemPrompt: prompt,
                             initialMessages: messages)
    }

    // MARK: - 组装

    private func makeProvider() -> any LLMProvider {
        (try? LLMFactory.make(configuration: settings.providerConfiguration,
                              apiKey: settings.apiKey)) ?? UnconfiguredProvider()
    }

    private func makeHarness(todos: TodoStore) -> Harness {
        let config = settings.agentConfig
        let policy = PermissionPolicy(rules: settings.permissionRules) { [weak self] rules in
            Task { @MainActor in self?.settings.permissionRules = rules }
        }
        let provider = makeProvider()
        let model = settings.model
        let contextEngine = ContextEngine(config: config, summarizer: { messages, previous in
            try await Self.summarize(messages: messages, previous: previous,
                                     provider: provider, model: model)
        })

        var tools: [AnyTool] = []
        tools += FileTools().tools
        tools += DeviceTools().tools
        tools += CalendarTools().tools
        tools += VisionTools().tools
        tools.append(AnyTool(HTTPFetchTool()))
        let searchKey = settings.searchAPIKey
        tools.append(AnyTool(WebSearchTool { searchKey }))
        tools.append(AnyTool(TodoWriteTool(store: todos)))
        tools.append(AnyTool(MemorySearchTool(store: memoryStore)))
        tools.append(AnyTool(MemoryWriteTool(store: memoryStore)))
        tools += TaskTools(store: taskStore).tools
        tools.append(AnyTool(SkillListTool(loader: skillLoader)))
        tools.append(AnyTool(UseSkillTool(loader: skillLoader)))
        tools += mcpTools

        return Harness(provider: makeProvider(),
                       config: config,
                       policy: policy,
                       broker: ApprovalBroker(),
                       hooks: HookBus(rules: Self.defaultHooks),
                       contextEngine: contextEngine,
                       journal: journal,
                       workspace: workspace,
                       todos: todos,
                       baseTools: tools)
    }

    private func makeSystemPrompt(harness: Harness) async -> String {
        #if canImport(UIKit)
        let device = await MainActor.run { UIDevice.current.model }
        let os = await MainActor.run { UIDevice.current.systemVersion }
        #else
        let device = "Mac"
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        #endif
        let env = EnvironmentInfo(appName: "Agent", appVersion: "1.0",
                                  osVersion: os, deviceModel: device,
                                  localeIdentifier: Locale.current.identifier,
                                  timeZoneIdentifier: TimeZone.current.identifier,
                                  workspacePath: workspace.path)
        return SystemPromptBuilder.build(
            env: env,
            skills: await skillLoader.summaries(),
            memoryDigest: await memoryStore.digest(),
            taskSummary: await taskStore.summary(),
            customInstructions: settings.customInstructions,
            availableToolNames: harness.toolNames)
    }

    private static func summarize(messages: [ChatMessage], previous: String?,
                                  provider: any LLMProvider, model: String) async throws -> String {
        let transcript = messages.suffix(30).map { message -> String in
            "[\(message.role.rawValue)] " + String(message.plainText.prefix(2_000))
        }.joined(separator: "\n")
        let prompt = """
        把下面的对话压缩成结构化摘要，供另一个 agent 继续工作：
        1) 用户目标与约束 2) 已确认的事实与结论 3) 已完成/未完成的动作 4) 关键文件路径与数据
        保留精确的标识符、路径、错误信息。不要写评论。
        \(previous.map { "\n已有摘要（请合并）：\n\($0)" } ?? "")

        对话：
        \(transcript)
        """
        let request = LLMRequest(model: model, system: "你是一个只输出摘要的压缩器。",
                                 messages: [ChatMessage(role: .user, text: prompt)],
                                 tools: [], maxTokens: 1_200, temperature: 0)
        var text = ""
        for try await event in provider.stream(request) {
            if case .textDelta(let delta) = event { text += delta }
            if case .completed(let turn) = event, !turn.text.isEmpty { text = turn.text }
        }
        return text
    }

    /// 内置 Hook：拦截明显的危险路径 + 结束后通知
    static let defaultHooks: [HookRule] = [
        HookRule(name: "保护系统路径", point: .preToolUse, toolPattern: "write_file",
                 matchRegex: "\\.\\./|\\.\\./|/System/|/private/",
                 action: .block(reason: "禁止写入工作区之外的路径")),
        HookRule(name: "自动脱敏", point: .postToolUse,
                 matchRegex: "sk-[A-Za-z0-9]{10,}",
                 action: .redact(pattern: "sk-[A-Za-z0-9]{10,}", replacement: "sk-***")),
    ]

    // MARK: - 后台维护

    func runBackgroundMaintenance() async -> Bool {
        // 后台窗口只有几十秒：只做确定性维护，不跑完整 agent 回合。
        // 1) 处理到期的定时任务（能否成功取决于系统给了多少时间）
        let due = await scheduleStore.due()
        for schedule in due {
            // 真正的 agent run 需要 UI 承载，这里只发通知提醒用户回到 App
            await NotificationBridge.shared.post("定时任务到期", schedule.title)
            try? await scheduleStore.markFired(schedule.id)
        }
        BackgroundScheduler.shared.scheduleNext()
        return true
    }
}
