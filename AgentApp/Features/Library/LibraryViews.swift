import Foundation
import SwiftUI
import AgentCore
import RuntimeKit

// MARK: - 会话列表

struct SessionListView: View {
    @Environment(AppModel.self) private var model
    @State private var path = NavigationPath()

    var body: some View {
        NavigationStack(path: $path) {
            List {
                ForEach(model.sessions) { session in
                    NavigationLink(value: session) {
                        SessionRow(session: session)
                    }
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            model.deleteSession(session)
                        } label: { Label("删除", systemImage: "trash") }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Agent")
            .navigationDestination(for: SessionRecord.self) { session in
                ChatView(session: session)
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task {
                            let session = await model.createSession()
                            path.append(session)
                        }
                    } label: {
                        Image(systemName: "square.and.pencil")
                    }
                    .accessibilityLabel("新对话")
                }
            }
            .overlay {
                if model.sessions.isEmpty && model.isReady {
                    ContentUnavailableView {
                        Text("No conversations")
                            .font(.headline)
                    } description: {
                        Text("Start with a task. The agent can read and write workspace files, search the web, and check your calendar.")
                    }
                }
            }
            .task {
                await model.refreshSessions()
                pushDemoSessionIfNeeded()
            }
            .onChange(of: model.demoSessionID) { _, _ in
                pushDemoSessionIfNeeded()
            }
        }
    }

    private func pushDemoSessionIfNeeded() {
        guard path.isEmpty, let id = model.demoSessionID,
              let session = model.sessions.first(where: { $0.id == id }) else { return }
        path.append(session)
    }
}

struct SessionRow: View {
    let session: SessionRecord

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.md) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: Theme.Space.sm) {
                    if session.goalTitle != nil {
                        Image(systemName: "target")
                            .font(.system(size: 9))
                            .foregroundStyle(Theme.faint)
                    }
                    Text(session.title)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                }
                Text(session.lastSnippet.isEmpty ? "No messages" : session.lastSnippet)
                    .font(.caption)
                    .foregroundStyle(Theme.muted)
                    .lineLimit(1)
            }

            Spacer(minLength: Theme.Space.sm)

            VStack(alignment: .trailing, spacing: 3) {
                Text(session.updatedAt, format: .relative(presentation: .named))
                    .font(Theme.label(9))
                    .foregroundStyle(Theme.faint)
                if session.messageCount > 0 {
                    Text("\(session.messageCount)")
                        .font(Theme.label(9))
                        .foregroundStyle(Theme.faint)
                }
            }
        }
        .padding(.vertical, 3)
    }
}

// MARK: - 任务板

struct TaskBoardView: View {
    @Environment(AppModel.self) private var model
    @State private var showingAdd = false
    @State private var newTitle = ""
    @State private var newDetail = ""

    var body: some View {
        NavigationStack {
            List {
                ForEach(displayOrder, id: \.self) { status in
                    let items = model.tasks.filter { $0.status == status }
                    if !items.isEmpty {
                        Section {
                            ForEach(items) { task in
                                TaskRow(task: task) {
                                    toggle(task)
                                }
                                .swipeActions {
                                    Button(role: .destructive) {
                                        Task {
                                            try? await model.taskStore.delete(task.id)
                                            await model.refreshTaskBoard()
                                        }
                                    } label: { Label("删除", systemImage: "trash") }
                                }
                            }
                        } header: {
                            HStack {
                                Text(status.label.uppercased())
                                    .font(Theme.label(9.5))
                                    .tracking(0.6)
                                    .foregroundStyle(Theme.muted)
                                Spacer()
                                Text("\(items.count)")
                                    .font(Theme.label(9.5))
                                    .foregroundStyle(Theme.faint)
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Tasks")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showingAdd = true } label: { Image(systemName: "plus") }
                }
            }
            .overlay {
                if model.tasks.isEmpty {
                    ContentUnavailableView {
                        Text("No tasks").font(.headline)
                    } description: {
                        Text("Tasks are persisted to disk. The agent can create and claim them too.")
                    }
                }
            }
            .task { await model.refreshTaskBoard() }
            .sheet(isPresented: $showingAdd) {
                NavigationStack {
                    Form {
                        Section("任务") {
                            TextField("标题", text: $newTitle)
                            TextField("细节 / 验收标准", text: $newDetail, axis: .vertical)
                                .lineLimit(2...6)
                        }
                    }
                    .navigationTitle("新任务")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("取消") { showingAdd = false }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("添加") {
                                let title = newTitle.trimmingCharacters(in: .whitespaces)
                                guard !title.isEmpty else { return }
                                Task {
                                    try? await model.taskStore.create(title: title, detail: newDetail)
                                    await model.refreshTaskBoard()
                                }
                                newTitle = ""; newDetail = ""; showingAdd = false
                            }
                        }
                    }
                }
                .presentationDetents([.medium])
            }
        }
    }

    private var displayOrder: [AgentTaskRecord.Status] {
        [.running, .ready, .pending, .blocked, .done, .failed]
    }

    private func toggle(_ task: AgentTaskRecord) {
        Task {
            let next: AgentTaskRecord.Status = task.status == .done ? .ready : .done
            try? await model.taskStore.update(task.id, status: next,
                                              result: next == .done ? "用户手动标记完成" : nil)
            await model.refreshTaskBoard()
        }
    }
}

struct TaskRow: View {
    let task: AgentTaskRecord
    let onToggle: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onToggle) {
                Image(systemName: task.status == .done ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(task.status == .done ? Theme.faint : Theme.muted)
                    .font(.title3)
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 3) {
                Text(task.title)
                    .font(.subheadline)
                    .strikethrough(task.status == .done)
                    .foregroundStyle(task.status == .done ? .secondary : .primary)
                if !task.detail.isEmpty {
                    Text(task.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                HStack(spacing: Theme.Space.sm) {
                    Text(task.status.label.uppercased())
                        .font(Theme.label(9))
                        .foregroundStyle(statusColor)
                    if let owner = task.owner {
                        Text("@\(owner)")
                            .font(Theme.label(9))
                            .foregroundStyle(Theme.faint)
                    }
                    if !task.blockedBy.isEmpty {
                        Text("\(task.blockedBy.count) DEP")
                            .font(Theme.label(9))
                            .foregroundStyle(Theme.faint)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
    }

    private var statusColor: Color {
        switch task.status {
        case .failed: return Theme.danger
        case .blocked: return Theme.warning
        case .done: return Theme.muted
        case .running: return .primary
        default: return Theme.faint
        }
    }
}

// MARK: - 运行 / 定时

struct RunsView: View {
    @Environment(AppModel.self) private var model
    @State private var unfinished: [UUID] = []
    @State private var showingAdd = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(model.schedules) { schedule in
                        ScheduleRow(schedule: schedule) { enabled in
                            var copy = schedule
                            copy.isEnabled = enabled
                            Task {
                                try? await model.scheduleStore.upsert(copy)
                                await model.refreshSchedules()
                            }
                        }
                        .swipeActions {
                            Button(role: .destructive) {
                                Task {
                                    try? await model.scheduleStore.delete(schedule.id)
                                    await model.refreshSchedules()
                                }
                            } label: { Label("删除", systemImage: "trash") }
                        }
                    }
                } header: {
                    Text("定时任务")
                } footer: {
                    Text("iOS 不保证准点执行。前台运行时最可靠；后台由系统择机唤醒。需要绝对可靠请用「快捷指令」的个人自动化。")
                }

                Section("未完成的运行（可恢复）") {
                    if unfinished.isEmpty {
                        Text("没有中断的运行。").font(.callout).foregroundStyle(.secondary)
                    } else {
                        ForEach(unfinished, id: \.self) { id in
                            Label(id.uuidString.prefix(8).description, systemImage: "arrow.clockwise")
                                .font(.callout.monospaced())
                        }
                    }
                }

                Section("机制说明") {
                    Label("每一步都写入 journal，被杀后可以续跑", systemImage: "doc.text.magnifyingglass")
                    Label("后台窗口只做确定性维护，不跑完整对话", systemImage: "clock.arrow.circlepath")
                    Label("完成或失败都会发本地通知", systemImage: "bell.badge")
                }
                .font(.callout)
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Runs")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showingAdd = true } label: { Image(systemName: "plus") }
                }
            }
            .task {
                await model.refreshSchedules()
                unfinished = await model.journal.unfinishedRuns()
            }
            .sheet(isPresented: $showingAdd) {
                ScheduleEditor { record in
                    Task {
                        try? await model.scheduleStore.upsert(record)
                        await model.refreshSchedules()
                    }
                }
            }
        }
    }
}

struct ScheduleRow: View {
    let schedule: ScheduleRecord
    let onToggle: (Bool) -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "clock")
                .font(.system(size: 12))
                .foregroundStyle(Theme.muted)
            VStack(alignment: .leading, spacing: 3) {
                Text(schedule.title).font(.subheadline)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Toggle("", isOn: Binding(get: { schedule.isEnabled }, set: onToggle))
                .labelsHidden()
        }
    }

    private var detail: String {
        let time = String(format: "%02d:%02d", schedule.hour, schedule.minute)
        switch schedule.cadence {
        case .hourly: return "每小时 · 上次 \(schedule.lastRunAt?.formatted(date: .omitted, time: .shortened) ?? "从未")"
        case .daily: return "每天 \(time)"
        case .weekdays: return "工作日 \(time)"
        case .weekly: return "每周 \(time)"
        }
    }
}

struct ScheduleEditor: View {
    let onSave: (ScheduleRecord) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var prompt = ""
    @State private var cadence: ScheduleRecord.Cadence = .daily
    @State private var time = Calendar.current.date(from: DateComponents(hour: 9, minute: 0)) ?? .now

    var body: some View {
        NavigationStack {
            Form {
                Section("名称") { TextField("例如：早间简报", text: $title) }
                Section("交给 Agent 的指令") {
                    TextEditor(text: $prompt).frame(minHeight: 100)
                }
                Section("频率") {
                    Picker("重复", selection: $cadence) {
                        ForEach(ScheduleRecord.Cadence.allCases, id: \.self) { cadence in
                            Text(cadence.label).tag(cadence)
                        }
                    }
                    if cadence != .hourly {
                        DatePicker("时间", selection: $time, displayedComponents: .hourAndMinute)
                    }
                }
            }
            .navigationTitle("定时任务")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        let components = Calendar.current.dateComponents([.hour, .minute], from: time)
                        onSave(ScheduleRecord(title: title.isEmpty ? "未命名任务" : title,
                                              prompt: prompt, cadence: cadence,
                                              hour: components.hour ?? 9,
                                              minute: components.minute ?? 0))
                        dismiss()
                    }
                    .disabled(prompt.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .presentationDetents([.large])
    }
}

// MARK: - 记忆

struct MemoryBrowserView: View {
    @Environment(AppModel.self) private var model
    @State private var showingAdd = false
    @State private var draft = ""
    @State private var scope: MemoryEntry.Scope = .global

    var body: some View {
        NavigationStack {
            List {
                if !model.memories.isEmpty {
                    Section {
                        ForEach(model.memories) { entry in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(entry.text).font(.callout)
                                HStack(spacing: Theme.Space.sm) {
                                    Text(entry.scope == .global ? "GLOBAL" : "DAILY")
                                        .font(Theme.label(9))
                                        .foregroundStyle(entry.scope == .global ? Theme.muted : Theme.faint)
                                    Text(entry.createdAt, format: .dateTime.month().day().hour().minute())
                                        .font(Theme.label(9))
                                        .foregroundStyle(Theme.faint)
                                }
                            }
                            .swipeActions {
                                Button(role: .destructive) {
                                    Task {
                                        try? await model.memoryStore.delete(entry.id)
                                        await model.refreshMemory()
                                    }
                                } label: { Label("删除", systemImage: "trash") }
                            }
                        }
                    } header: {
                        Text("Agent 记住的事")
                    } footer: {
                        Text("同时以 Markdown 镜像保存在 AgentData/Memory，可以直接编辑。")
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Memory")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showingAdd = true } label: { Image(systemName: "plus") }
                }
            }
            .overlay {
                if model.memories.isEmpty {
                    ContentUnavailableView {
                        Text("No memory").font(.headline)
                    } description: {
                        Text("Say “remember this” in a conversation, or let the agent build it up.")
                    }
                }
            }
            .task { await model.refreshMemory() }
            .sheet(isPresented: $showingAdd) {
                NavigationStack {
                    Form {
                        Section("记住") {
                            TextField("一条可复用的事实", text: $draft, axis: .vertical)
                                .lineLimit(3...6)
                            Picker("范围", selection: $scope) {
                                Text("全局").tag(MemoryEntry.Scope.global)
                                Text("当日日志").tag(MemoryEntry.Scope.daily)
                            }
                            .pickerStyle(.segmented)
                        }
                    }
                    .navigationTitle("新记忆")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("取消") { showingAdd = false } }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("保存") {
                                let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                                guard !text.isEmpty else { return }
                                Task {
                                    try? await model.memoryStore.write(text, scope: scope)
                                    await model.refreshMemory()
                                }
                                draft = ""; showingAdd = false
                            }
                        }
                    }
                }
                .presentationDetents([.medium])
            }
        }
    }
}
