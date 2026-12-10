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

struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        TabView {
            SessionListView()
                .tabItem { Label("Chat", systemImage: "bubble.left.and.text.bubble.right") }

            TaskBoardView()
                .tabItem { Label("Tasks", systemImage: "checklist") }

            RunsView()
                .tabItem { Label("Runs", systemImage: "clock.arrow.circlepath") }

            MemoryBrowserView()
                .tabItem { Label("Memory", systemImage: "archivebox") }

            SettingsView()
                .tabItem { Label("Settings", systemImage: "slider.horizontal.3") }
        }
        .tint(.primary)
        .task { await model.bootstrap() }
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
}
