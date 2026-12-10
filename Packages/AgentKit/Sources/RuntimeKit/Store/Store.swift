import Foundation
import AgentCore

/// 运行时持久化模型。全部 Codable，方便从 JSON 平滑迁到 SQLite/GRDB。
public struct SessionRecord: Codable, Sendable, Identifiable, Hashable {
    public var id: UUID
    public var title: String
    public var createdAt: Date
    public var updatedAt: Date
    public var model: String
    public var messageCount: Int
    public var lastSnippet: String
    public var goalTitle: String?

    public init(id: UUID = UUID(), title: String = "新对话", createdAt: Date = .now,
                updatedAt: Date = .now, model: String = "", messageCount: Int = 0,
                lastSnippet: String = "", goalTitle: String? = nil) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.model = model
        self.messageCount = messageCount
        self.lastSnippet = lastSnippet
        self.goalTitle = goalTitle
    }
}

public struct AgentTaskRecord: Codable, Sendable, Identifiable, Hashable {
    public enum Status: String, Codable, Sendable, CaseIterable {
        case pending, ready, running, blocked, done, failed

        public var label: String {
            switch self {
            case .pending: return "待处理"
            case .ready: return "可开始"
            case .running: return "进行中"
            case .blocked: return "被阻塞"
            case .done: return "完成"
            case .failed: return "失败"
            }
        }
    }

    public var id: UUID
    public var title: String
    public var detail: String
    public var status: Status
    public var blockedBy: [UUID]
    public var owner: String?
    public var createdAt: Date
    public var updatedAt: Date
    public var result: String?

    public init(id: UUID = UUID(), title: String, detail: String = "",
                status: Status = .ready, blockedBy: [UUID] = [], owner: String? = nil,
                createdAt: Date = .now, updatedAt: Date = .now, result: String? = nil) {
        self.id = id
        self.title = title
        self.detail = detail
        self.status = status
        self.blockedBy = blockedBy
        self.owner = owner
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.result = result
    }
}

public struct ScheduleRecord: Codable, Sendable, Identifiable, Hashable {
    public enum Cadence: String, Codable, Sendable, CaseIterable {
        case hourly, daily, weekdays, weekly

        public var label: String {
            switch self {
            case .hourly: return "每小时"
            case .daily: return "每天"
            case .weekdays: return "工作日"
            case .weekly: return "每周"
            }
        }
    }

    public var id: UUID
    public var title: String
    public var prompt: String
    public var cadence: Cadence
    public var hour: Int
    public var minute: Int
    public var isEnabled: Bool
    public var lastRunAt: Date?
    public var nextFireAt: Date?

    public init(id: UUID = UUID(), title: String, prompt: String, cadence: Cadence = .daily,
                hour: Int = 9, minute: Int = 0, isEnabled: Bool = true,
                lastRunAt: Date? = nil, nextFireAt: Date? = nil) {
        self.id = id
        self.title = title
        self.prompt = prompt
        self.cadence = cadence
        self.hour = hour
        self.minute = minute
        self.isEnabled = isEnabled
        self.lastRunAt = lastRunAt
        self.nextFireAt = nextFireAt
    }
}

public struct MemoryEntry: Codable, Sendable, Identifiable, Hashable {
    public enum Scope: String, Codable, Sendable { case global, daily }

    public var id: UUID
    public var text: String
    public var scope: Scope
    public var createdAt: Date
    public var tags: [String]

    public init(id: UUID = UUID(), text: String, scope: Scope = .daily,
                createdAt: Date = .now, tags: [String] = []) {
        self.id = id
        self.text = text
        self.scope = scope
        self.createdAt = createdAt
        self.tags = tags
    }
}

// MARK: - 文件存储

/// MVP 用 JSON/JSONL。接口保持窄，后续换 SQLite 只改这一层。
public actor FileStore {
    public let root: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private var sessionCache: [UUID: [ChatMessage]] = [:]

    public init(root: URL) {
        self.root = root
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        self.encoder = encoder
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        self.decoder = decoder
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: root.appendingPathComponent("sessions"),
                                                 withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: root.appendingPathComponent("runs"),
                                                 withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: root.appendingPathComponent("memory"),
                                                 withIntermediateDirectories: true)
    }

    // MARK: 会话

    private func metaURL(_ id: UUID) -> URL {
        root.appendingPathComponent("sessions/\(id.uuidString)/meta.json")
    }

    private func messagesURL(_ id: UUID) -> URL {
        root.appendingPathComponent("sessions/\(id.uuidString)/messages.jsonl")
    }

    public func saveSession(_ record: SessionRecord) throws {
        let dir = root.appendingPathComponent("sessions/\(record.id.uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try encoder.encode(record).write(to: metaURL(record.id), options: .atomic)
    }

    public func loadSession(_ id: UUID) throws -> SessionRecord? {
        guard FileManager.default.fileExists(atPath: metaURL(id).path) else { return nil }
        return try decoder.decode(SessionRecord.self, from: Data(contentsOf: metaURL(id)))
    }

    public func listSessions() -> [SessionRecord] {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(at: root.appendingPathComponent("sessions"),
                                                     includingPropertiesForKeys: nil) else { return [] }
        return dirs.compactMap { dir -> SessionRecord? in
            guard let data = try? Data(contentsOf: dir.appendingPathComponent("meta.json")) else { return nil }
            return try? decoder.decode(SessionRecord.self, from: data)
        }.sorted { $0.updatedAt > $1.updatedAt }
    }

    public func deleteSession(_ id: UUID) {
        try? FileManager.default.removeItem(at: root.appendingPathComponent("sessions/\(id.uuidString)"))
        sessionCache[id] = nil
    }

    public func loadMessages(_ id: UUID) -> [ChatMessage] {
        if let cached = sessionCache[id] { return cached }
        guard let data = try? Data(contentsOf: messagesURL(id)),
              let text = String(data: data, encoding: .utf8) else { return [] }
        let messages = text.split(separator: "\n").compactMap { line -> ChatMessage? in
            guard let lineData = line.data(using: .utf8) else { return nil }
            return try? decoder.decode(ChatMessage.self, from: lineData)
        }
        sessionCache[id] = messages
        return messages
    }

    /// 追加写，天然可恢复：即使进程被杀，已落盘的消息不会丢
    public func appendMessages(_ messages: [ChatMessage], to id: UUID) throws {
        guard !messages.isEmpty else { return }
        var existing = sessionCache[id] ?? loadMessages(id)
        existing.append(contentsOf: messages)
        sessionCache[id] = existing

        let dir = root.appendingPathComponent("sessions/\(id.uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = messagesURL(id)
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        for message in messages {
            let data = try encoder.encode(message)
            try handle.write(contentsOf: data)
            try handle.write(contentsOf: Data("\n".utf8))
        }
    }

    public func rewriteMessages(_ messages: [ChatMessage], for id: UUID) throws {
        sessionCache[id] = messages
        let dir = root.appendingPathComponent("sessions/\(id.uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var data = Data()
        for message in messages {
            data.append(try encoder.encode(message))
            data.append(Data("\n".utf8))
        }
        try data.write(to: messagesURL(id), options: .atomic)
    }

    // MARK: 集合型文档

    private func documentURL(_ name: String) -> URL { root.appendingPathComponent("\(name).json") }

    public func loadTasks() -> [AgentTaskRecord] {
        guard let data = try? Data(contentsOf: documentURL("tasks")),
              let value = try? decoder.decode([AgentTaskRecord].self, from: data) else { return [] }
        return value
    }

    public func saveTasks(_ tasks: [AgentTaskRecord]) throws {
        try encoder.encode(tasks).write(to: documentURL("tasks"), options: .atomic)
    }

    public func loadSchedules() -> [ScheduleRecord] {
        guard let data = try? Data(contentsOf: documentURL("schedules")),
              let value = try? decoder.decode([ScheduleRecord].self, from: data) else { return [] }
        return value
    }

    public func saveSchedules(_ schedules: [ScheduleRecord]) throws {
        try encoder.encode(schedules).write(to: documentURL("schedules"), options: .atomic)
    }

    public func loadMemory() -> [MemoryEntry] {
        guard let data = try? Data(contentsOf: documentURL("memory")),
              let value = try? decoder.decode([MemoryEntry].self, from: data) else { return [] }
        return value
    }

    public func saveMemory(_ entries: [MemoryEntry]) throws {
        try encoder.encode(entries).write(to: documentURL("memory"), options: .atomic)
    }
}

// MARK: - 运行日志（s11 / s16）

/// 每一步都落盘。应用被挂起后，下次启动可以从中断处继续。
public actor RunJournal: RunJournaling {
    public struct Entry: Codable, Sendable {
        public var at: Date
        public var kind: String
        public var detail: String
    }

    private let root: URL
    private let encoder = JSONEncoder()

    public init(root: URL) {
        self.root = root
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        encoder.dateEncodingStrategy = .iso8601
    }

    private func directory(_ runID: UUID) -> URL {
        root.appendingPathComponent(runID.uuidString)
    }

    public func begin(runID: UUID, sessionID: UUID, goal: String?) async {
        let dir = directory(runID)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let header: [String: JSONValue] = [
            "run": .string(runID.uuidString),
            "session": .string(sessionID.uuidString),
            "goal": goal.map(JSONValue.string) ?? .null,
            "started": .string(ISO8601DateFormatter().string(from: .now)),
        ]
        if let data = try? JSONEncoder().encode(header) {
            try? data.write(to: dir.appendingPathComponent("state.json"), options: .atomic)
        }
        FileManager.default.createFile(atPath: dir.appendingPathComponent("events.jsonl").path, contents: nil)
    }

    public func record(runID: UUID, kind: String, detail: String) async {
        let entry = Entry(at: .now, kind: kind, detail: String(detail.prefix(2_000)))
        guard let data = try? encoder.encode(entry),
              let line = String(data: data, encoding: .utf8) else { return }
        let url = directory(runID).appendingPathComponent("events.jsonl")
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        defer { try? handle.close() }
        try? handle.seekToEnd()
        try? handle.write(contentsOf: Data((line + "\n").utf8))
    }

    public func finish(runID: UUID, status: String, summary: String?) async {
        await record(runID: runID, kind: "finish:\(status)", detail: summary ?? "")
    }

    public func events(runID: UUID) -> [Entry] {
        let url = directory(runID).appendingPathComponent("events.jsonl")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap {
            try? JSONDecoder().decode(Entry.self, from: Data($0.utf8))
        }
    }

    /// 最近一次未完成的 run（status 里没有 finish:*）
    public func unfinishedRuns() -> [UUID] {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return [] }
        return dirs.compactMap { dir in
            guard let runID = UUID(uuidString: dir.lastPathComponent) else { return nil }
            let finished = events(runID: runID).contains { $0.kind.hasPrefix("finish:") }
            return finished ? nil : runID
        }
    }
}
