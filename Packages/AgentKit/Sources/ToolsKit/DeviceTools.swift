import Foundation
import AgentCore

#if canImport(UIKit)
import UIKit
import UserNotifications
#endif

// MARK: - 系统工具

public struct DeviceTools {
    public init() {}

    public var tools: [AnyTool] {
        [AnyTool(CurrentTime()), AnyTool(ClipboardRead()), AnyTool(ClipboardWrite()),
         AnyTool(NotifyUser()), AnyTool(OpenURL())]
    }

    struct CurrentTime: Tool {
        var spec: ToolSpec {
            ToolSpec(name: "get_current_datetime",
                     description: "获取当前日期、时间、时区和星期。涉及「今天/明天/下周」时先调用。",
                     inputSchema: Schema.object([:]))
        }
        func call(_ input: JSONValue, context: ToolContext) async throws -> ToolOutput {
            let now = Date()
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "zh_CN")
            formatter.dateFormat = "yyyy-MM-dd EEEE HH:mm"
            return .ok("\(formatter.string(from: now))（\(TimeZone.current.identifier)）")
        }
    }

    struct ClipboardRead: Tool {
        var spec: ToolSpec {
            ToolSpec(name: "clipboard_read", description: "读取系统剪贴板文本。",
                     inputSchema: Schema.object([:]))
        }
        func call(_ input: JSONValue, context: ToolContext) async throws -> ToolOutput {
            #if canImport(UIKit)
            let text = await MainActor.run { UIPasteboard.general.string ?? "" }
            return .ok(text.isEmpty ? "剪贴板为空。" : text)
            #else
            return .error("当前平台不支持")
            #endif
        }
    }

    struct ClipboardWrite: Tool {
        var spec: ToolSpec {
            ToolSpec(name: "clipboard_write", description: "把文本写入系统剪贴板。",
                     inputSchema: Schema.object([
                        "text": Schema.string("要复制的文本"),
                     ], required: ["text"]))
        }
        struct Input: Decodable { var text: String }
        func call(_ input: JSONValue, context: ToolContext) async throws -> ToolOutput {
            let parsed = try input.decode(Input.self)
            #if canImport(UIKit)
            await MainActor.run { UIPasteboard.general.string = parsed.text }
            return .ok("已复制 \(parsed.text.count) 字。")
            #else
            return .error("当前平台不支持")
            #endif
        }
    }

    struct NotifyUser: Tool {
        var spec: ToolSpec {
            ToolSpec(name: "notify_user",
                     description: "发一条本地通知。适合后台任务完成、或用户离开 App 后告知结果。",
                     inputSchema: Schema.object([
                        "title": Schema.string("标题"),
                        "body": Schema.string("正文"),
                     ], required: ["title", "body"]))
        }
        struct Input: Decodable { var title: String; var body: String }
        func call(_ input: JSONValue, context: ToolContext) async throws -> ToolOutput {
            let parsed = try input.decode(Input.self)
            #if canImport(UIKit)
            let center = UNUserNotificationCenter.current()
            let granted = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
            guard granted else { throw ToolError.permissionDenied("通知权限未开启") }
            let content = UNMutableNotificationContent()
            content.title = parsed.title
            content.body = parsed.body
            let request = UNNotificationRequest(identifier: UUID().uuidString,
                                                content: content, trigger: nil)
            try await center.add(request)
            return .ok("已发送通知。")
            #else
            return .error("当前平台不支持")
            #endif
        }
    }

    struct OpenURL: Tool {
        var spec: ToolSpec {
            ToolSpec(name: "open_url",
                     description: "在系统浏览器/对应 App 中打开链接（例如 maps://、mailto:）。",
                     inputSchema: Schema.object([
                        "url": Schema.string("URL"),
                     ], required: ["url"]))
        }
        struct Input: Decodable { var url: String }
        func call(_ input: JSONValue, context: ToolContext) async throws -> ToolOutput {
            let parsed = try input.decode(Input.self)
            guard let url = URL(string: parsed.url) else { throw ToolError.invalidInput("URL 非法") }
            #if canImport(UIKit)
            let opened = await MainActor.run { UIApplication.shared.canOpenURL(url) }
            guard opened else { throw ToolError.executionFailed("系统无法打开该链接") }
            await MainActor.run { UIApplication.shared.open(url) }
            return .ok("已打开。")
            #else
            return .error("当前平台不支持")
            #endif
        }
    }
}

// MARK: - 通知桥接

#if canImport(UIKit)
public enum NotificationBridgeInstaller {
    public static func install() {
        NotificationBridge.shared.install { title, body in
            let center = UNUserNotificationCenter.current()
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            let request = UNNotificationRequest(identifier: UUID().uuidString,
                                                content: content, trigger: nil)
            try? await center.add(request)
        }
    }
}
#endif
