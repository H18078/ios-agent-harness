import Foundation
import AgentCore

/// 记忆（s09）：选择 / 提取 / 合并。
/// 存储上刻意保持「人能读」：JSON + Markdown 镜像，用户可以在 App 里直接编辑。
public actor MemoryStore {
    private let fileStore: FileStore
    private let markdownRoot: URL
    private var entries: [MemoryEntry] = []
    private var loaded = false

    public init(fileStore: FileStore, markdownRoot: URL) {
        self.fileStore = fileStore
        self.markdownRoot = markdownRoot
    }

    private func ensureLoaded() async {
        guard !loaded else { return }
        entries = await fileStore.loadMemory()
        loaded = true
    }

    public func all() async -> [MemoryEntry] {
        await ensureLoaded()
        return entries.sorted { $0.createdAt > $1.createdAt }
    }

    /// 关键词 + 字符二元组打分 + 时间衰减。够用，且完全离线。
    public func search(_ query: String, limit: Int = 6) async -> [MemoryEntry] {
        await ensureLoaded()
        let terms = Self.terms(query)
        guard !terms.isEmpty else { return Array(entries.suffix(limit)) }

        let now = Date()
        let scored = entries.map { entry -> (MemoryEntry, Double) in
            let haystack = (entry.text + " " + entry.tags.joined(separator: " ")).lowercased()
            var score = 0.0
            for term in terms where haystack.contains(term) { score += 1 }
            let ageDays = max(0, now.timeIntervalSince(entry.createdAt) / 86_400)
            score += entry.scope == .global ? 1.0 : 0
            score *= 1.0 / (1.0 + ageDays / 30.0)
            return (entry, score)
        }
        return scored.filter { $0.1 > 0 }
            .sorted { $0.1 > $1.1 }
            .prefix(limit)
            .map(\.0)
    }

    public func write(_ text: String, scope: MemoryEntry.Scope = .daily,
                      tags: [String] = []) async throws {
        await ensureLoaded()
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        // 简单去重：高度相似的条目不重复写
        if entries.contains(where: { $0.text == trimmed }) { return }
        entries.append(MemoryEntry(text: trimmed, scope: scope, tags: tags))
        try await persist()
    }

    public func delete(_ id: UUID) async throws {
        await ensureLoaded()
        entries.removeAll { $0.id == id }
        try await persist()
    }

    public func digest(limit: Int = 8) async -> String {
        await ensureLoaded()
        let selected = entries.sorted {
            if $0.scope != $1.scope { return $0.scope == .global }
            return $0.createdAt > $1.createdAt
        }.prefix(limit)
        guard !selected.isEmpty else { return "" }
        return selected.map { "- \($0.text)" }.joined(separator: "\n")
    }

    private func persist() async throws {
        try await fileStore.saveMemory(entries)
        try? FileManager.default.createDirectory(at: markdownRoot, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        let global = entries.filter { $0.scope == .global }
        let globalText = "# 全局记忆\n\n" + global.map { "- \($0.text)" }.joined(separator: "\n") + "\n"
        try? globalText.write(to: markdownRoot.appendingPathComponent("GLOBAL.md"),
                              atomically: true, encoding: .utf8)

        let daily = Dictionary(grouping: entries.filter { $0.scope == .daily }) {
            formatter.string(from: $0.createdAt)
        }
        for (day, items) in daily {
            let text = "# \(day)\n\n" + items.map { "- \($0.text)" }.joined(separator: "\n") + "\n"
            try? text.write(to: markdownRoot.appendingPathComponent("\(day).md"),
                            atomically: true, encoding: .utf8)
        }
    }

    private static func terms(_ text: String) -> [String] {
        let lower = text.lowercased()
        var result = Set<String>()
        for word in lower.components(separatedBy: CharacterSet.alphanumerics.inverted)
        where word.count >= 2 {
            result.insert(word)
        }
        // 中文没有空格：用二元组
        let scalars = Array(lower.unicodeScalars)
        if scalars.count >= 2 {
            for index in 0..<(scalars.count - 1) {
                let first = scalars[index]
                let second = scalars[index + 1]
                guard first.value >= 0x4E00, first.value <= 0x9FFF,
                      second.value >= 0x4E00, second.value <= 0x9FFF else { continue }
                result.insert(String(first) + String(second))
            }
        }
        return Array(result)
    }
}

// MARK: - 工具

public struct MemorySearchTool: Tool {
    private let store: MemoryStore

    public init(store: MemoryStore) { self.store = store }

    public var spec: ToolSpec {
        ToolSpec(name: "memory_search",
                 description: "搜索长期记忆（用户偏好、过往结论、项目背景）。回答涉及用户历史时先搜一下。",
                 inputSchema: Schema.object([
                    "query": Schema.string("搜索关键词"),
                    "limit": Schema.integer("返回条数，默认 6"),
                 ], required: ["query"]))
    }

    private struct Input: Decodable { var query: String; var limit: Int? }

    public func call(_ input: JSONValue, context: ToolContext) async throws -> ToolOutput {
        let parsed = try input.decode(Input.self)
        let hits = await store.search(parsed.query, limit: parsed.limit ?? 6)
        guard !hits.isEmpty else { return .ok("没有找到相关记忆。") }
        return .ok(hits.map { "- [\($0.scope == .global ? "全局" : "日志")] \($0.text)" }.joined(separator: "\n"))
    }
}

public struct MemoryWriteTool: Tool {
    private let store: MemoryStore

    public init(store: MemoryStore) { self.store = store }

    public var spec: ToolSpec {
        ToolSpec(name: "memory_write",
                 description: """
                 写入一条值得跨会话保留的事实（用户偏好、长期目标、重要结论、项目约定）。
                 不要写临时信息、寒暄、或能从文件里随时读到的内容。
                 """,
                 inputSchema: Schema.object([
                    "text": Schema.string("一句话事实，尽量自包含"),
                    "scope": Schema.string("global 长期偏好 / daily 当日记录", enum: ["global", "daily"]),
                    "tags": Schema.array("标签", of: Schema.string("标签")),
                 ], required: ["text"]))
    }

    private struct Input: Decodable { var text: String; var scope: String?; var tags: [String]? }

    public func call(_ input: JSONValue, context: ToolContext) async throws -> ToolOutput {
        let parsed = try input.decode(Input.self)
        let scope: MemoryEntry.Scope = parsed.scope == "global" ? .global : .daily
        try await store.write(parsed.text, scope: scope, tags: parsed.tags ?? [])
        return .ok("已记住。")
    }
}
