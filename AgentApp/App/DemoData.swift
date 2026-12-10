import Foundation
import AgentCore
import RuntimeKit

/// 只在使用 `-demo` 启动参数时写入的截图用数据。
/// 这样 CI 的截图工作流可以拍到有内容的页面，正常启动完全不受影响。
enum DemoData {
    static var isEnabled: Bool {
        ProcessInfo.processInfo.arguments.contains("-demo")
    }

    @discardableResult
    static func seedIfNeeded(model: AppModel) async -> UUID? {
        let existing = await model.fileStore.listSessions()
        if let session = existing.first(where: { $0.title == "Weekly report" }) {
            return session.id
        }

        let sessionID = UUID()
        let messages = demoMessages()
        var session = SessionRecord(id: sessionID,
                                    title: "Weekly report",
                                    createdAt: .now.addingTimeInterval(-3_600),
                                    updatedAt: .now,
                                    model: "claude-sonnet-4-5",
                                    messageCount: messages.count,
                                    lastSnippet: "周报已生成：reports/2026-W50.md")
        session.goalTitle = "完成 W50 周报"
        try? await model.fileStore.saveSession(session)
        try? await model.fileStore.appendMessages(messages, to: sessionID)

        if await model.taskStore.all().isEmpty {
            let calendar = try? await model.taskStore.create(
                title: "读取本周日历", detail: "12/07 – 12/10 · 3 个会议", status: .done)
            if let calendar {
                try? await model.taskStore.update(calendar.id, status: .done,
                                                  result: "3 个会议已汇总")
            }
            let report = try? await model.taskStore.create(
                title: "生成 W50 周报", detail: "reports/2026-W50.md",
                blockedBy: calendar.map { [$0.id] } ?? [])
            if let report {
                try? await model.taskStore.update(report.id, status: .running, owner: "weekly")
            }
            _ = try? await model.taskStore.create(
                title: "整理会议纪要中的行动项", detail: "notes/")
            _ = try? await model.taskStore.create(
                title: "把下周日程同步到提醒事项", detail: "需要日历权限")
        }

        if await model.scheduleStore.all().isEmpty {
            try? await model.scheduleStore.upsert(ScheduleRecord(
                title: "早间简报", prompt: "汇总今天的日程与未完成事项。",
                cadence: .weekdays, hour: 8, minute: 30))
            try? await model.scheduleStore.upsert(ScheduleRecord(
                title: "周报草稿", prompt: "生成本周周报草稿。",
                cadence: .weekly, hour: 17, minute: 30))
        }

        if await model.memoryStore.all().isEmpty {
            try? await model.memoryStore.write("用户偏好：周报先结论后细节，用中文。",
                                               scope: .global, tags: ["preference"])
            try? await model.memoryStore.write("W50 周报已写入 reports/2026-W50.md。",
                                               scope: .daily, tags: ["report"])
            try? await model.memoryStore.write("会议纪要默认放在 notes/ 目录。",
                                               scope: .global, tags: ["convention"])
        }

        return sessionID
    }

    private static func demoMessages() -> [ChatMessage] {
        let calendarUse = ToolUse(
            id: "demo-calendar", name: "calendar_list_events",
            input: .object(["days_ahead": .number(4)]))
        let writeUse = ToolUse(
            id: "demo-write", name: "write_file",
            input: .object([
                "path": .string("reports/2026-W50.md"),
                "content": .string("# 周报\n\n## 本周完成\n- ..."),
            ]))

        return [
            ChatMessage(role: .user, text: "把本周会议整理成周报，存到 reports 里"),
            ChatMessage(role: .assistant, blocks: [
                .text("我先读本周日历和提醒，再把要点写成文件。"),
                .toolUse(calendarUse),
            ]),
            ChatMessage(role: .user, blocks: [
                .toolResult(ToolResult(
                    toolUseID: calendarUse.id,
                    content: "12-08 10:00 Design review\n12-09 15:00 1:1\n12-10 09:30 Weekly sync")),
            ]),
            ChatMessage(role: .assistant, blocks: [
                .text("已确认 3 个会议。现在写入 reports/2026-W50.md。"),
                .toolUse(writeUse),
            ]),
            ChatMessage(role: .user, blocks: [
                .toolResult(ToolResult(
                    toolUseID: writeUse.id,
                    content: "已写入 reports/2026-W50.md（1.8 KB）")),
            ]),
            ChatMessage(role: .assistant, blocks: [
                .text("周报已生成：reports/2026-W50.md。包含 3 个会议的行动项，本周风险 1 条。"),
            ]),
        ]
    }
}
