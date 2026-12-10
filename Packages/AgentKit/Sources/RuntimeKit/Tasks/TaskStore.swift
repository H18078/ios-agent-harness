import Foundation
import AgentCore

/// 任务系统（s10）：落盘、依赖、原子认领。
/// 「原子认领」很关键：多个 agent 同时抢任务时，只有一次会成功。
public actor TaskStore {
    private let fileStore: FileStore
    private var tasks: [AgentTaskRecord] = []
    private var loaded = false

    public init(fileStore: FileStore) {
        self.fileStore = fileStore
    }

    private func ensureLoaded() async {
        guard !loaded else { return }
        tasks = await fileStore.loadTasks()
        loaded = true
        recomputeBlocked()
    }

    public func all() async -> [AgentTaskRecord] {
        await ensureLoaded()
        return tasks.sorted { $0.createdAt < $1.createdAt }
    }

    public func task(_ id: UUID) async -> AgentTaskRecord? {
        await ensureLoaded()
        return tasks.first { $0.id == id }
    }

    @discardableResult
    public func create(title: String, detail: String = "", blockedBy: [UUID] = [],
                       status: AgentTaskRecord.Status = .ready) async throws -> AgentTaskRecord {
        await ensureLoaded()
        let record = AgentTaskRecord(title: title, detail: detail, status: status,
                                     blockedBy: blockedBy)
        tasks.append(record)
        recomputeBlocked()
        try await persist()
        return record
    }

    public func update(_ id: UUID, status: AgentTaskRecord.Status? = nil,
                       result: String? = nil, owner: String? = nil) async throws {
        await ensureLoaded()
        guard let index = tasks.firstIndex(where: { $0.id == id }) else {
            throw ToolError.notFound("任务 \(id)")
        }
        if let status { tasks[index].status = status }
        if let result { tasks[index].result = result }
        if let owner { tasks[index].owner = owner }
        tasks[index].updatedAt = .now
        recomputeBlocked()
        try await persist()
    }

    public func delete(_ id: UUID) async throws {
        await ensureLoaded()
        tasks.removeAll { $0.id == id }
        recomputeBlocked()
        try await persist()
    }

    /// 原子认领：调用方拿到即代表所有权转移，其它 agent 不会再拿到同一任务。
    public func claimReady(owner: String) async -> AgentTaskRecord? {
        await ensureLoaded()
        guard let index = tasks.firstIndex(where: {
            ($0.status == .ready || $0.status == .pending) && $0.owner == nil
        }) else { return nil }
        tasks[index].status = .running
        tasks[index].owner = owner
        tasks[index].updatedAt = .now
        let claimed = tasks[index]
        try? await persist()
        return claimed
    }

    public func summary(limit: Int = 12) async -> String {
        await ensureLoaded()
        let visible = tasks.filter { $0.status != .done }.prefix(limit)
        guard !visible.isEmpty else { return "" }
        return visible.map { task in
            "• [\(task.status.label)] \(task.title)" + (task.owner.map { " @\($0)" } ?? "")
        }.joined(separator: "\n")
    }

    private func recomputeBlocked() {
        let doneIDs = Set(tasks.filter { $0.status == .done }.map(\.id))
        for index in tasks.indices {
            guard tasks[index].status == .pending || tasks[index].status == .ready
                    || tasks[index].status == .blocked else { continue }
            let blocked = !tasks[index].blockedBy.allSatisfy { doneIDs.contains($0) }
            tasks[index].status = blocked ? .blocked : .ready
        }
    }

    private func persist() async throws {
        try await fileStore.saveTasks(tasks)
    }
}

// MARK: - 工具

public struct TaskTools {
    public let store: TaskStore
    public init(store: TaskStore) { self.store = store }

    public var tools: [AnyTool] {
        [AnyTool(Create(store: store)), AnyTool(Update(store: store)),
         AnyTool(List(store: store))]
    }

    struct Create: Tool {
        let store: TaskStore

        var spec: ToolSpec {
            ToolSpec(name: "task_create",
                     description: "把一项工作登记到持久任务板，可声明依赖。适合跨多轮、需要记住的工作。",
                     inputSchema: Schema.object([
                        "title": Schema.string("任务标题"),
                        "detail": Schema.string("细节/验收标准"),
                        "blocked_by": Schema.array("前置任务 id", of: Schema.string("任务 id")),
                     ], required: ["title"]))
        }

        struct Input: Decodable { var title: String; var detail: String?; var blocked_by: [String]? }

        func call(_ input: JSONValue, context: ToolContext) async throws -> ToolOutput {
            let parsed = try input.decode(Input.self)
            let blockers = (parsed.blocked_by ?? []).compactMap(UUID.init(uuidString:))
            let record = try await store.create(title: parsed.title, detail: parsed.detail ?? "",
                                                blockedBy: blockers)
            return .ok("已创建任务 \(record.id.uuidString.prefix(8))：\(record.title)")
        }
    }

    struct Update: Tool {
        let store: TaskStore

        var spec: ToolSpec {
            ToolSpec(name: "task_update",
                     description: "更新任务状态或结果。完成任务时传 status=done。",
                     inputSchema: Schema.object([
                        "id": Schema.string("任务 id"),
                        "status": Schema.string("新状态", enum: AgentTaskRecord.Status.allCases.map(\.rawValue)),
                        "result": Schema.string("产出摘要"),
                     ], required: ["id"]))
        }

        struct Input: Decodable { var id: String; var status: String?; var result: String? }

        func call(_ input: JSONValue, context: ToolContext) async throws -> ToolOutput {
            let parsed = try input.decode(Input.self)
            guard let id = UUID(uuidString: parsed.id) else { throw ToolError.invalidInput("id 非法") }
            let status = parsed.status.flatMap(AgentTaskRecord.Status.init(rawValue:))
            try await store.update(id, status: status, result: parsed.result)
            return .ok("已更新。")
        }
    }

    struct List: Tool {
        let store: TaskStore

        var spec: ToolSpec {
            ToolSpec(name: "task_list",
                     description: "查看任务板与依赖状态。",
                     inputSchema: Schema.object([:]))
        }

        func call(_ input: JSONValue, context: ToolContext) async throws -> ToolOutput {
            let all = await store.all()
            guard !all.isEmpty else { return .ok("任务板为空。") }
            return .ok(all.map {
                "[\($0.status.label)] \($0.id.uuidString.prefix(8)) \($0.title)"
                    + ($0.blockedBy.isEmpty ? "" : " (依赖 \($0.blockedBy.count) 项)")
            }.joined(separator: "\n"))
        }
    }
}
