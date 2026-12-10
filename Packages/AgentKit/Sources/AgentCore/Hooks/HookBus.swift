import Foundation

// MARK: - Hooks（s04）

/// 生命周期扩展点。iOS 上没有 shell，所以 hook 的「动作」是内置的、
/// 可序列化的几种：阻断、脱敏、注入上下文、通知、记录。
public enum HookPoint: String, Codable, Sendable, CaseIterable {
    case sessionStart
    case userPromptSubmit
    case preToolUse
    case postToolUse
    case stop
    case error
}

public enum HookAction: Codable, Sendable, Hashable {
    /// 直接阻止这次工具调用 / 提交
    case block(reason: String)
    /// 对文本做正则替换（例如抹掉身份证号、API Key）
    case redact(pattern: String, replacement: String)
    /// 往下一轮上下文注入一段文字
    case injectContext(String)
    /// 发本地通知
    case notify(title: String, body: String)
    /// 写审计日志
    case log(level: LogLevel)

    public enum LogLevel: String, Codable, Sendable { case info, warning, error }
}

public struct HookRule: Codable, Sendable, Identifiable, Hashable {
    public var id: UUID
    public var name: String
    public var point: HookPoint
    /// 工具名通配，仅 preToolUse / postToolUse 生效
    public var toolPattern: String?
    /// 命中条件：对参数签名或输出文本做正则
    public var matchRegex: String?
    public var action: HookAction
    public var isEnabled: Bool

    public init(id: UUID = UUID(), name: String, point: HookPoint,
                toolPattern: String? = nil, matchRegex: String? = nil,
                action: HookAction, isEnabled: Bool = true) {
        self.id = id
        self.name = name
        self.point = point
        self.toolPattern = toolPattern
        self.matchRegex = matchRegex
        self.action = action
        self.isEnabled = isEnabled
    }
}

public struct HookContext: Sendable {
    public var point: HookPoint
    public var toolUse: ToolUse?
    public var text: String?

    public init(point: HookPoint, toolUse: ToolUse? = nil, text: String? = nil) {
        self.point = point
        self.toolUse = toolUse
        self.text = text
    }
}

public struct HookOutcome: Sendable {
    public var blocked: Bool = false
    public var blockReason: String?
    public var injectedContexts: [String] = []
    public var rewrittenText: String?

    public init() {}
}

/// 顺序执行规则；任何一条 block 立即短路。
public actor HookBus {
    private var rules: [HookRule]

    public init(rules: [HookRule] = []) {
        self.rules = rules
    }

    public func setRules(_ newRules: [HookRule]) { rules = newRules }
    public var allRules: [HookRule] { rules }

    public func run(_ context: HookContext) async -> HookOutcome {
        var outcome = HookOutcome()
        for rule in rules where rule.isEnabled && rule.point == context.point {
            if let toolPattern = rule.toolPattern {
                guard let name = context.toolUse?.name, glob(toolPattern, name) else { continue }
            }
            let subject = context.toolUse?.signature ?? context.text ?? ""
            if let regexPattern = rule.matchRegex {
                guard (try? NSRegularExpression(pattern: regexPattern))?.firstMatch(
                    in: subject, range: NSRange(subject.startIndex..., in: subject)) != nil else { continue }
            }
            switch rule.action {
            case .block(let reason):
                outcome.blocked = true
                outcome.blockReason = reason
                return outcome
            case .redact(let pattern, let replacement):
                if let source = outcome.rewrittenText ?? context.text,
                   let regex = try? NSRegularExpression(pattern: pattern) {
                    let range = NSRange(source.startIndex..., in: source)
                    outcome.rewrittenText = regex.stringByReplacingMatches(
                        in: source, range: range, withTemplate: replacement)
                }
            case .injectContext(let text):
                outcome.injectedContexts.append(text)
            case .notify(let title, let body):
                await NotificationBridge.shared.post(title, body)
            case .log:
                break // 交给上层 logger
            }
        }
        return outcome
    }

    private func glob(_ pattern: String, _ value: String) -> Bool {
        if pattern == "*" { return true }
        if pattern.hasSuffix("*") { return value.hasPrefix(String(pattern.dropLast())) }
        return pattern == value
    }
}

/// RuntimeKit / App 注入真实实现，避免 AgentCore 依赖 UserNotifications。
public final class NotificationBridge: @unchecked Sendable {
    public static let shared = NotificationBridge()
    private let lock = NSLock()
    private var handler: (@Sendable (String, String) async -> Void)?

    private init() {}

    public func install(_ handler: @escaping @Sendable (String, String) async -> Void) {
        lock.lock()
        self.handler = handler
        lock.unlock()
    }

    public func post(_ title: String, _ body: String) async {
        lock.lock()
        let current = handler
        lock.unlock()
        await current?(title, body)
    }
}
