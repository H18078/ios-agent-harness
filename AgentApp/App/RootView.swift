import SwiftUI
import ToolsKit
import RuntimeKit

@main
struct AgentHarnessApp: App {
    @State private var model = AppModel()

    init() {
        #if canImport(UIKit)
        NotificationBridgeInstaller.install()
        #endif
        #if canImport(BackgroundTasks)
        // 必须在 App 完成启动前注册；真正的维护逻辑放到 AppModel 里按需接入。
        BackgroundScheduler.shared.register { await BackgroundWork.shared.run() }
        BackgroundScheduler.shared.scheduleNext()
        #endif
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
        }
    }
}

enum AppTab: Hashable {
    case chat, tasks, runs, memory, settings
}

struct RootView: View {
    @Environment(AppModel.self) private var model
    @State private var selection: AppTab = .chat

    var body: some View {
        TabView(selection: $selection) {
            SessionListView()
                .tabItem { Label("Chat", systemImage: "bubble.left.and.text.bubble.right") }
                .tag(AppTab.chat)

            TaskBoardView()
                .tabItem { Label("Tasks", systemImage: "checklist") }
                .tag(AppTab.tasks)

            RunsView()
                .tabItem { Label("Runs", systemImage: "clock.arrow.circlepath") }
                .tag(AppTab.runs)

            MemoryBrowserView()
                .tabItem { Label("Memory", systemImage: "archivebox") }
                .tag(AppTab.memory)

            SettingsView()
                .tabItem { Label("Settings", systemImage: "slider.horizontal.3") }
                .tag(AppTab.settings)
        }
        .tint(.primary)
        .task {
            applyLaunchArguments()
            await model.bootstrap()
        }
        .onOpenURL { url in
            guard url.scheme == "agentapp" else { return }
            switch url.host {
            case "chat": selection = .chat
            case "tasks": selection = .tasks
            case "runs": selection = .runs
            case "memory": selection = .memory
            case "settings": selection = .settings
            default: break
            }
        }
        .overlay(alignment: .top) {
            if let banner = model.bannerMessage {
                Text(banner)
                    .font(.caption)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.thinMaterial, in: Capsule())
                    .padding(.top, 6)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .onTapGesture { model.bannerMessage = nil }
            }
        }
        .animation(.snappy, value: model.bannerMessage)
    }

    /// `-page tasks` 只用于截图/自动化；正常启动走默认的 Chat。
    private func applyLaunchArguments() {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-page"),
              arguments.indices.contains(index + 1) else { return }
        switch arguments[index + 1] {
        case "tasks": selection = .tasks
        case "runs": selection = .runs
        case "memory": selection = .memory
        case "settings": selection = .settings
        default: selection = .chat
        }
    }
}
