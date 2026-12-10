import Foundation
import Observation
import AgentCore
import RuntimeKit

struct ToolRun: Identifiable, Hashable {
    var id: String { use.id }
    let use: ToolUse
    var result: ToolResult?
    var startedAt = Date()
    var isRunning: Bool { result == nil }
}

@MainActor
@Observable
final class ChatViewModel {
    let session: SessionRecord
    private(set) var messages: [ChatMessage]
    private let harness: Harness
    private let runtime: AgentRuntime
    private let store: FileStore
    private let systemPrompt: String

    var streamingText = ""
    var thinkingText = ""
    var toolRuns: [ToolRun] = []
    var todos: [TodoItem] = []
    var pendingApproval: ApprovalRequest?
    var contextStats: ContextStats?
    var usage = Usage.zero
    var isRunning = false
    var failureMessage: String?
    var goal: AgentGoal?
    var lastVerdict: GoalVerdict?
    var subagentCount = 0

    private var runTask: Task<Void, Never>?
    private var lastPersisted = 0

    init(session: SessionRecord, harness: Harness, store: FileStore,
         systemPrompt: String, initialMessages: [ChatMessage]) {
        self.session = session
        self.harness = harness
        self.store = store
        self.systemPrompt = systemPrompt
        self.messages = initialMessages
        self.lastPersisted = initialMessages.count
        self.runtime = harness.runtime()
    }

    var title: String {
        if !session.title.isEmpty, session.title != "新对话" { return session.title }
        if let first = messages.first(where: { $0.role == .user }), !first.plainText.isEmpty {
            return String(first.plainText.prefix(24))
        }
        return session.title
    }

    var resultIndex: [String: ToolResult] {
        var map: [String: ToolResult] = [:]
        for message in messages {
            for result in message.toolResults { map[result.toolUseID] = result }
        }
        for run in toolRuns where run.result != nil {
            map[run.use.id] = run.result
        }
        return map
    }

    // MARK: - 发送

    func send(_ text: String, imageBase64: String? = nil,
              mediaType: String = "image/jpeg") {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (!trimmed.isEmpty || imageBase64 != nil), !isRunning else { return }
        var blocks: [ContentBlock] = []
        if !trimmed.isEmpty { blocks.append(.text(trimmed)) }
        if let imageBase64 { blocks.append(.image(mediaType: mediaType, base64: imageBase64)) }
        messages.append(ChatMessage(role: .user, blocks: blocks))
        failureMessage = nil
        start()
    }

    private func start() {
        isRunning = true
        streamingText = ""
        thinkingText = ""
        toolRuns = []
        lastVerdict = nil
        subagentCount = 0

        let input = RunInput(sessionID: session.id,
                             systemPrompt: systemPrompt,
                             messages: messages,
                             model: harness.config.model,
                             goal: goal,
                             depth: 0)
        Task { await persistNewMessages() }

        runTask = Task { [weak self] in
            guard let self else { return }
            do {
                for try await event in self.runtime.run(input) {
                    await self.handle(event)
                }
            } catch {
                self.failureMessage = error.localizedDescription
            }
            self.isRunning = false
            await self.persistSessionMeta()
        }
    }

    func stop() {
        runTask?.cancel()
        if let approval = pendingApproval {
            Task { await runtime.resolveApproval(approval.id, resolution: .deny) }
        }
        isRunning = false
    }

    func resolve(_ resolution: ApprovalResolution) {
        guard let approval = pendingApproval else { return }
        pendingApproval = nil
        Task { await runtime.resolveApproval(approval.id, resolution: resolution) }
    }

    func clear() {
        messages.removeAll()
        toolRuns.removeAll()
        todos.removeAll()
        lastPersisted = 0
        Task {
            try? await store.rewriteMessages([], for: session.id)
            await persistSessionMeta()
        }
    }

    func setGoal(_ newGoal: AgentGoal?) {
        goal = newGoal
    }

    // MARK: - 事件

    private func handle(_ event: AgentEvent) async {
        switch event {
        case .runStarted:
            isRunning = true

        case .assistantDelta(let delta):
            streamingText += delta

        case .thinkingDelta(let delta):
            thinkingText += delta

        case .assistantMessage:
            streamingText = ""
            thinkingText = ""

        case .transcript(let snapshot):
            await applyTranscript(snapshot)

        case .toolCallStarted(let use):
            upsert(run: ToolRun(use: use))

        case .toolCallFinished(let use, let result):
            var run = toolRuns.first(where: { $0.use.id == use.id }) ?? ToolRun(use: use)
            run.result = result
            upsert(run: run)
            if use.name == "todo_write", let items = todos as [TodoItem]? { _ = items }

        case .toolCallAwaitingApproval(let request):
            pendingApproval = request

        case .toolCallResolved:
            pendingApproval = nil

        case .todosUpdated(let items):
            todos = items

        case .contextStats(let stats):
            contextStats = stats

        case .usageUpdated(let value):
            usage = value

        case .goalVerdict(let verdict):
            lastVerdict = verdict

        case .subagentStarted:
            subagentCount += 1

        case .subagentFinished:
            subagentCount = max(0, subagentCount - 1)

        case .failed(let failure):
            failureMessage = failure.message
            isRunning = false

        case .finished:
            isRunning = false

        case .subagentEvent, .compactions, .turnStarted:
            break
        }
    }

    private func upsert(run: ToolRun) {
        if let index = toolRuns.firstIndex(where: { $0.id == run.id }) {
            toolRuns[index] = run
        } else {
            toolRuns.append(run)
        }
    }

    private func applyTranscript(_ snapshot: [ChatMessage]) async {
        let rewrote = snapshot.count < messages.count
            || snapshot.first?.id != messages.first?.id
        messages = snapshot
        if rewrote {
            try? await store.rewriteMessages(snapshot, for: session.id)
            lastPersisted = snapshot.count
        } else {
            await persistNewMessages()
        }
    }

    private func persistNewMessages() async {
        guard messages.count > lastPersisted else { return }
        let newMessages = Array(messages.dropFirst(lastPersisted))
        try? await store.appendMessages(newMessages, to: session.id)
        lastPersisted = messages.count
        await persistSessionMeta()
    }

    private func persistSessionMeta() async {
        var record = session
        record.title = title
        record.updatedAt = .now
        record.messageCount = messages.count
        record.model = harness.config.model
        record.goalTitle = goal?.title
        record.lastSnippet = String((messages.last(where: { $0.role == .assistant })?.plainText ?? "")
            .prefix(80))
        try? await store.saveSession(record)
    }
}
