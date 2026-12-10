import Foundation
import AgentCore

#if canImport(EventKit)
import EventKit
#endif

// MARK: - 日历 / 提醒（EventKit）

public struct CalendarTools {
    public init() {}

    public var tools: [AnyTool] {
        [AnyTool(ListEvents()), AnyTool(CreateEvent()),
         AnyTool(ListReminders()), AnyTool(CreateReminder())]
    }

    #if canImport(EventKit)
    private static func eventStore() async throws -> EKEventStore {
        let store = EKEventStore()
        let granted = try await store.requestFullAccessToEvents()
        guard granted else { throw ToolError.permissionDenied("日历权限未开启") }
        return store
    }

    private static func reminderStore() async throws -> EKEventStore {
        let store = EKEventStore()
        let granted = try await store.requestFullAccessToReminders()
        guard granted else { throw ToolError.permissionDenied("提醒事项权限未开启") }
        return store
    }
    #endif

    struct ListEvents: Tool {
        var spec: ToolSpec {
            ToolSpec(name: "calendar_list_events",
                     description: "列出指定时间范围内的日历事件。默认今天。",
                     inputSchema: Schema.object([
                        "days_ahead": Schema.integer("往后看几天，默认 1"),
                     ]))
        }
        struct Input: Decodable { var days_ahead: Int? }

        func call(_ input: JSONValue, context: ToolContext) async throws -> ToolOutput {
            let parsed = try input.decode(Input.self)
            #if canImport(EventKit)
            let store = try await CalendarTools.eventStore()
            let calendar = Calendar.current
            let start = calendar.startOfDay(for: .now)
            let end = calendar.date(byAdding: .day, value: max(1, parsed.days_ahead ?? 1), to: start) ?? start
            let predicate = store.predicateForEvents(withStart: start, end: end, calendars: nil)
            let events = store.events(matching: predicate).sorted { $0.startDate < $1.startDate }
            guard !events.isEmpty else { return .ok("这段时间没有日程。") }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "zh_CN")
            formatter.dateFormat = "MM-dd HH:mm"
            return .ok(events.prefix(50).map { event in
                let time = event.isAllDay ? "全天" : "\(formatter.string(from: event.startDate))-\(formatter.string(from: event.endDate))"
                return "• \(time) \(event.title ?? "(无标题)")"
            }.joined(separator: "\n"))
            #else
            return .error("当前平台不支持")
            #endif
        }
    }

    struct CreateEvent: Tool {
        var spec: ToolSpec {
            ToolSpec(name: "calendar_create_event",
                     description: "创建日历事件。时间用 ISO8601（例如 2026-12-11T15:00:00+08:00）。写入前必须先询问用户确认。",
                     inputSchema: Schema.object([
                        "title": Schema.string("标题"),
                        "start": Schema.string("开始时间 ISO8601"),
                        "end": Schema.string("结束时间 ISO8601"),
                        "notes": Schema.string("备注"),
                        "location": Schema.string("地点"),
                     ], required: ["title", "start", "end"]))
        }
        struct Input: Decodable {
            var title: String; var start: String; var end: String
            var notes: String?; var location: String?
        }

        func call(_ input: JSONValue, context: ToolContext) async throws -> ToolOutput {
            let parsed = try input.decode(Input.self)
            #if canImport(EventKit)
            let store = try await CalendarTools.eventStore()
            let formatter = ISO8601DateFormatter()
            guard let start = formatter.date(from: parsed.start),
                  let end = formatter.date(from: parsed.end) else {
                throw ToolError.invalidInput("时间必须是 ISO8601")
            }
            let event = EKEvent(eventStore: store)
            event.title = parsed.title
            event.startDate = start
            event.endDate = end
            event.notes = parsed.notes
            event.location = parsed.location
            event.calendar = store.defaultCalendarForNewEvents
            try store.save(event, span: .thisEvent)
            return .ok("已创建日程：\(parsed.title)")
            #else
            return .error("当前平台不支持")
            #endif
        }
    }

    struct ListReminders: Tool {
        var spec: ToolSpec {
            ToolSpec(name: "reminders_list",
                     description: "列出未完成的提醒事项。",
                     inputSchema: Schema.object([:]))
        }
        func call(_ input: JSONValue, context: ToolContext) async throws -> ToolOutput {
            #if canImport(EventKit)
            let store = try await CalendarTools.reminderStore()
            let predicate = store.predicateForReminders(in: nil)
            let reminders: [EKReminder] = await withCheckedContinuation { continuation in
                store.fetchReminders(matching: predicate) { continuation.resume(returning: $0 ?? []) }
            }
            let open = reminders.filter { !$0.isCompleted }
            guard !open.isEmpty else { return .ok("没有未完成的提醒。") }
            return .ok(open.prefix(50).map { "• \($0.title ?? "(无标题)")" }.joined(separator: "\n"))
            #else
            return .error("当前平台不支持")
            #endif
        }
    }

    struct CreateReminder: Tool {
        var spec: ToolSpec {
            ToolSpec(name: "reminders_create",
                     description: "创建提醒事项，可带截止时间。",
                     inputSchema: Schema.object([
                        "title": Schema.string("提醒内容"),
                        "due": Schema.string("截止时间 ISO8601，可省略"),
                        "notes": Schema.string("备注"),
                     ], required: ["title"]))
        }
        struct Input: Decodable { var title: String; var due: String?; var notes: String? }

        func call(_ input: JSONValue, context: ToolContext) async throws -> ToolOutput {
            let parsed = try input.decode(Input.self)
            #if canImport(EventKit)
            let store = try await CalendarTools.reminderStore()
            let reminder = EKReminder(eventStore: store)
            reminder.title = parsed.title
            reminder.notes = parsed.notes
            reminder.calendar = store.defaultCalendarForNewReminders()
            if let due = parsed.due, let date = ISO8601DateFormatter().date(from: due) {
                reminder.dueDateComponents = Calendar.current.dateComponents(
                    [.year, .month, .day, .hour, .minute], from: date)
            }
            try store.save(reminder, commit: true)
            return .ok("已创建提醒：\(parsed.title)")
            #else
            return .error("当前平台不支持")
            #endif
        }
    }
}
