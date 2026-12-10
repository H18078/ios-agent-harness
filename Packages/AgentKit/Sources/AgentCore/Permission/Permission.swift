import Foundation

// MARK: - 权限模型（s03）

public enum PermissionDecision: String, Codable, Sendable {
    case allow, ask, deny

    public var label: String {
        switch self {
        case .allow: return "允许"
        case .ask: return "每次询问"
        case .deny: return "禁止"
        }
    }
}

public enum RuleScope: String, Codable, Sendable {
    case session, persistent
}

public struct PermissionRule: Codable, Sendable, Identifiable, Hashable {
    public var id: UUID
    /// 工具名，支持 `*` 与 `mcp__*` 通配
    public var tool: String
    public var decision: PermissionDecision
    public var scope: RuleScope
    /// 对参数签名做正则匹配，例如 `^https://api\\.example\\.com/` 或 `^Documents/notes`
    public var pattern: String?
    public var note: String?

    public init(id: UUID = UUID(), tool: String, decision: PermissionDecision,
                scope: RuleScope = .persistent, pattern: String? = nil, note: String? = nil) {
        self.id = id
        self.tool = tool
        self.decision = decision
        self.scope = scope
        self.pattern = pattern
        self.note = note
    }
}

public struct ApprovalRequest: Identifiable, Sendable, Hashable {
    public var id: UUID
    public var toolUseID: String
    public var toolName: String
    /// 给人看的一句话，例如「读取 3 个文件」
    public var summary: String
    /// 给人看的参数详情（截断后）
    public var detail: String
    /// 规则建议的持久化 pattern，nil 表示只能「仅本次」
    public var rememberPattern: String?
    public var risk: Risk

    public enum Risk: String, Sendable { case low, medium, high }
}

public enum ApprovalResolution: String, Sendable {
    case allowOnce, allowAlways, deny
}

// MARK: - 参数签名

public extension ToolUse {
    /// 用于规则匹配的稳定签名字符串
    var signature: String {
        if let url = input["url"]?.stringValue { return url }
        if let path = input["path"]?.stringValue { return path }
        if let query = input["query"]?.stringValue { return query }
        if let name = input["name"]?.stringValue { return name }
        if let days = input["days_ahead"]?.intValue { return "查看未来 \(days) 天日程" }
        if let text = input["text"]?.stringValue { return text }
        return input.compactString
    }

    var humanSummary: String {
        if let url = input["url"]?.stringValue { return "访问 \(url)" }
        if let path = input["path"]?.stringValue { return "文件 \(path)" }
        if let query = input["query"]?.stringValue { return "搜索「\(query)」" }
        if let title = input["title"]?.stringValue { return "「\(title)」" }
        if let cmd = input["command"]?.stringValue { return cmd }
        return signature.prefix(120).description
    }
}

// MARK: - 策略

/// 规则来源优先级：session 规则 > persistent 规则 > 工具默认值。
/// 规则既可以用 UI 里的「始终允许」写入，也可以手写在 Settings 里。
public actor PermissionPolicy {
    private var persistentRules: [PermissionRule]
    private var sessionRules: [PermissionRule] = []
    private let defaults: [String: PermissionDecision]
    private let persistence: (@Sendable ([PermissionRule]) -> Void)?

    /// 只读工具默认放行，写入/外发类默认询问。
    public static let defaultReadOnlyTools: Set<String> = [
        "todo_write", "memory_search", "task_list", "skill_list", "use_skill",
        "list_files", "read_file", "calendar_list_events", "reminders_list",
        "get_current_datetime", "clipboard_read",
    ]

    public init(rules: [PermissionRule] = [],
                defaults: [String: PermissionDecision] = [:],
                persist: (@Sendable ([PermissionRule]) -> Void)? = nil) {
        self.persistentRules = rules
        self.defaults = defaults
        self.persistence = persist
    }

    public func decision(for use: ToolUse) -> PermissionDecision {
        if let d = match(use, in: sessionRules) { return d }
        if let d = match(use, in: persistentRules) { return d }
        if let d = defaults[use.name] { return d }
        if Self.defaultReadOnlyTools.contains(use.name) { return .allow }
        if use.name.hasPrefix("mcp__") { return .ask }
        return .ask
    }

    private func match(_ use: ToolUse, in rules: [PermissionRule]) -> PermissionDecision? {
        for rule in rules where globMatch(rule.tool, use.name) {
            if let pattern = rule.pattern {
                guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
                let range = NSRange(use.signature.startIndex..., in: use.signature)
                if regex.firstMatch(in: use.signature, range: range) != nil { return rule.decision }
            } else {
                return rule.decision
            }
        }
        return nil
    }

    private func globMatch(_ pattern: String, _ value: String) -> Bool {
        if pattern == "*" { return true }
        if pattern.hasSuffix("*") { return value.hasPrefix(String(pattern.dropLast())) }
        return pattern == value
    }

    public func grant(_ resolution: ApprovalResolution, for use: ToolUse) {
        switch resolution {
        case .allowOnce:
            break
        case .allowAlways:
            let pattern = suggestedPattern(for: use)
            let rule = PermissionRule(tool: use.name, decision: .allow,
                                      scope: .persistent, pattern: pattern,
                                      note: "用户于 \(Date.now.formatted(date: .numeric, time: .shortened)) 授权")
            persistentRules.removeAll { $0.tool == rule.tool && $0.pattern == rule.pattern }
            persistentRules.append(rule)
            persistence?(persistentRules)
        case .deny:
            sessionRules.append(PermissionRule(tool: use.name, decision: .deny,
                                               scope: .session, pattern: suggestedPattern(for: use)))
        }
    }

    /// 「始终允许」时固化的匹配范围：尽量窄（host / 目录），不扩大到整个工具
    public func suggestedPattern(for use: ToolUse) -> String? {
        if let urlString = use.input["url"]?.stringValue, let host = URL(string: urlString)?.host {
            return "^https://\(NSRegularExpression.escapedPattern(for: host))/"
        }
        if let path = use.input["path"]?.stringValue {
            let dir = (path as NSString).deletingLastPathComponent
            return "^\(NSRegularExpression.escapedPattern(for: dir))"
        }
        return nil
    }

    public func allRules() -> [PermissionRule] { persistentRules }
    public func updatePersistentRules(_ rules: [PermissionRule]) {
        persistentRules = rules
        persistence?(rules)
    }
    public func resetSessionRules() { sessionRules.removeAll() }
}

// MARK: - 审批桥（挂起循环，等 UI 回答）

public actor ApprovalBroker {
    private var continuations: [UUID: CheckedContinuation<ApprovalResolution, Never>] = [:]

    public init() {}

    public func request(_ request: ApprovalRequest) async -> ApprovalResolution {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<ApprovalResolution, Never>) in
                if Task.isCancelled {
                    cont.resume(returning: .deny)
                } else {
                    continuations[request.id] = cont
                }
            }
        } onCancel: {
            Task { await self.resolve(request.id, resolution: .deny) }
        }
    }

    public func resolve(_ id: UUID, resolution: ApprovalResolution) {
        guard let cont = continuations.removeValue(forKey: id) else { return }
        cont.resume(returning: resolution)
    }

    public func cancelAll() {
        let all = continuations
        continuations.removeAll()
        all.values.forEach { $0.resume(returning: .deny) }
    }

    public var pendingCount: Int { continuations.count }
}
