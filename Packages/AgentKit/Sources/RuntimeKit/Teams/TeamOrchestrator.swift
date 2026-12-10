import Foundation
import AgentCore

// MARK: - 团队（s13）

public struct Teammate: Codable, Sendable, Identifiable, Hashable {
    public enum Status: String, Codable, Sendable {
        case idle, working, waiting, offline
    }

    public var id: UUID
    public var name: String
    public var role: String
    public var systemPrompt: String
    public var status: Status
    public var createdAt: Date

    public init(id: UUID = UUID(), name: String, role: String,
                systemPrompt: String, status: Status = .idle) {
        self.id = id
        self.name = name
        self.role = role
        self.systemPrompt = systemPrompt
        self.status = status
        self.createdAt = .now
    }
}

public struct TeamMessage: Codable, Sendable, Identifiable, Hashable {
    public enum Kind: String, Codable, Sendable {
        case message, handoff, claim, result, protocolError
    }

    public var id: UUID
    public var from: String
    public var to: String?
    public var kind: Kind
    public var content: String
    public var createdAt: Date

    public init(id: UUID = UUID(), from: String, to: String? = nil, kind: Kind = .message,
                content: String, createdAt: Date = .now) {
        self.id = id
        self.from = from
        self.to = to
        self.kind = kind
        self.content = content
        self.createdAt = createdAt
    }
}

/// 队友 = 持久身份 + 邮箱 + 任务认领权。
/// 「worktree 隔离」在 iOS 上对应：每个任务一个独立 workspace 子目录 + 文件快照。
public actor TeamOrchestrator {
    private var teammates: [Teammate] = []
    private var mailboxes: [UUID: [TeamMessage]] = [:]
    private var transcript: [TeamMessage] = []
    private let taskStore: TaskStore
    private let workspaceRoot: URL

    public init(taskStore: TaskStore, workspaceRoot: URL) {
        self.taskStore = taskStore
        self.workspaceRoot = workspaceRoot
    }

    @discardableResult
    public func hire(name: String, role: String, systemPrompt: String) -> Teammate {
        let mate = Teammate(name: name, role: role, systemPrompt: systemPrompt)
        teammates.append(mate)
        mailboxes[mate.id] = []
        try? FileManager.default.createDirectory(at: workspace(for: mate),
                                                 withIntermediateDirectories: true)
        return mate
    }

    public func roster() -> [Teammate] { teammates }

    public func send(_ message: TeamMessage) {
        transcript.append(message)
        if let to = message.to, let mate = teammates.first(where: { $0.name == to }) {
            mailboxes[mate.id, default: []].append(message)
        } else {
            for index in mailboxes.keys { mailboxes[index, default: []].append(message) }
        }
    }

    public func inbox(for mate: Teammate, drain: Bool = true) -> [TeamMessage] {
        let messages = mailboxes[mate.id] ?? []
        if drain { mailboxes[mate.id] = [] }
        return messages
    }

    public func setStatus(_ status: Teammate.Status, for id: UUID) {
        if let index = teammates.firstIndex(where: { $0.id == id }) {
            teammates[index].status = status
        }
    }

    /// 原子认领：先认领，再建目录。失败（别人抢到）就返回 nil。
    public func claimTask(for mate: Teammate) async -> (AgentTaskRecord, URL)? {
        guard let task = await taskStore.claimReady(owner: mate.name) else { return nil }
        let dir = workspace(for: mate).appendingPathComponent(task.id.uuidString.prefix(8).description)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        send(TeamMessage(from: mate.name, kind: .claim, content: "认领任务：\(task.title)"))
        return (task, dir)
    }

    public func finishTask(_ task: AgentTaskRecord, result: String, by mate: Teammate) async throws {
        try await taskStore.update(task.id, status: .done, result: result)
        send(TeamMessage(from: mate.name, kind: .result, content: "[\(task.title)] \(result)"))
        setStatus(.idle, for: mate.id)
    }

    public func auditTrail(limit: Int = 50) -> [TeamMessage] {
        Array(transcript.suffix(limit))
    }

    private func workspace(for mate: Teammate) -> URL {
        workspaceRoot.appendingPathComponent("teams/\(mate.id.uuidString.prefix(8))/\(mate.name)")
    }
}
