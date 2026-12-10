import Foundation

// MARK: - 运行环境（注入系统提示词）

public struct EnvironmentInfo: Sendable {
    public var appName: String
    public var appVersion: String
    public var osVersion: String
    public var deviceModel: String
    public var localeIdentifier: String
    public var timeZoneIdentifier: String
    public var workspacePath: String
    public var userName: String?

    public init(appName: String = "Agent", appVersion: String = "1.0",
                osVersion: String, deviceModel: String,
                localeIdentifier: String, timeZoneIdentifier: String,
                workspacePath: String, userName: String? = nil) {
        self.appName = appName
        self.appVersion = appVersion
        self.osVersion = osVersion
        self.deviceModel = deviceModel
        self.localeIdentifier = localeIdentifier
        self.timeZoneIdentifier = timeZoneIdentifier
        self.workspacePath = workspacePath
        self.userName = userName
    }
}

public struct SkillSummary: Codable, Sendable, Hashable {
    public var name: String
    public var description: String
    public var whenToUse: String?

    public init(name: String, description: String, whenToUse: String? = nil) {
        self.name = name
        self.description = description
        self.whenToUse = whenToUse
    }
}

// MARK: - 系统提示词（s15）

/// 别把「人格」写死在这里。这里只放：身份、环境、规则、索引。
/// 人格、语气放 SOUL/自定义指令，业务知识放 skills。
public enum SystemPromptBuilder {
    public static func build(env: EnvironmentInfo,
                             skills: [SkillSummary] = [],
                             memoryDigest: String? = nil,
                             taskSummary: String? = nil,
                             customInstructions: String? = nil,
                             availableToolNames: [String] = []) -> String {
        var sections: [String] = []

        sections.append("""
        You are \(env.appName), an AI agent running natively on the user's iPhone/iPad. \
        You are not a chat window: you can call tools to read and write files in your workspace, \
        search the web, and access calendars, reminders, notifications and the clipboard with the user's permission.
        """)

        sections.append("""
        # Environment
        - Date: \(Date.now.formatted(date: .complete, time: .shortened)) (\(env.timeZoneIdentifier))
        - Device: \(env.deviceModel), iOS \(env.osVersion)
        - Locale: \(env.localeIdentifier)
        - Workspace: \(env.workspacePath) (all relative paths resolve here; never try to escape it)
        - App version: \(env.appVersion)
        """)

        sections.append("""
        # Operating rules
        1. Prefer doing over asking. If a tool can answer the question, call it instead of guessing.
        2. Some tools require user approval. When a call is denied, do not retry it; explain and offer an alternative.
        3. Keep tool outputs small: read only the parts you need, and summarise before moving on.
        4. For multi-step work, write a todo list first with `todo_write`, and update it as you go.
        5. Never invent tool results. If something failed, say it failed.
        6. Answer in the user's language. Be concise; no filler.
        7. When you are done, finish with a short result summary — not a transcript of your steps.
        """)

        if !availableToolNames.isEmpty {
            sections.append("# Available tools\n" + availableToolNames.joined(separator: ", "))
        }

        if !skills.isEmpty {
            let lines = skills.map { skill -> String in
                var line = "- \(skill.name): \(skill.description)"
                if let when = skill.whenToUse { line += " (use when: \(when))" }
                return line
            }
            sections.append("""
            # Skills
            Skills are instruction packs that are NOT loaded yet. If one matches the task, \
            call `use_skill` with its name to load the full instructions before acting.
            \(lines.joined(separator: "\n"))
            """)
        }

        if let memoryDigest, !memoryDigest.isEmpty {
            sections.append("# Memory (recalled)\n\(memoryDigest)")
        }

        if let taskSummary, !taskSummary.isEmpty {
            sections.append("# Task board\n\(taskSummary)")
        }

        if let customInstructions, !customInstructions.isEmpty {
            sections.append("# User instructions\n\(customInstructions)")
        }

        return sections.joined(separator: "\n\n")
    }
}
