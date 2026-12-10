import Foundation
import SwiftUI
import PhotosUI
import AgentCore
import RuntimeKit
#if canImport(UIKit)
import UIKit
#endif

// MARK: - 对话主界面

struct ChatView: View {
    let session: SessionRecord

    @Environment(AppModel.self) private var model
    @State private var vm: ChatViewModel?
    @State private var draft = ""
    @State private var photoItem: PhotosPickerItem?
    @State private var pendingImage: Data?
    @State private var showGoalEditor = false
    @State private var showClearConfirm = false

    var body: some View {
        Group {
            if let vm {
                conversation(vm)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle(vm?.title ?? session.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if let vm, let stats = vm.contextStats {
                    ContextIndicator(stats: stats)
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        showGoalEditor = true
                    } label: {
                        Label(vm?.goal == nil ? "Set goal" : "Edit goal", systemImage: "target")
                    }
                    Button(role: .destructive) {
                        showClearConfirm = true
                    } label: {
                        Label("Clear conversation", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                }
            }
        }
        .task {
            if vm == nil { vm = await model.makeChatModel(for: session) }
        }
        .sheet(isPresented: $showGoalEditor) {
            GoalEditor(goal: vm?.goal) { goal in vm?.setGoal(goal) }
        }
        .confirmationDialog("Clear this conversation?", isPresented: $showClearConfirm,
                            titleVisibility: .visible) {
            Button("Clear", role: .destructive) { vm?.clear() }
        }
    }

    @ViewBuilder
    private func conversation(_ vm: ChatViewModel) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Theme.Space.xl) {
                    if vm.messages.isEmpty {
                        EmptyChatHint()
                            .padding(.top, Theme.Space.xxl)
                    }
                    ForEach(vm.messages) { message in
                        MessageRow(message: message,
                                   results: vm.resultIndex,
                                   runningIDs: Set(vm.toolRuns.filter(\.isRunning).map(\.id)))
                    }
                    if !vm.streamingText.isEmpty {
                        AssistantText(text: vm.streamingText)
                            .id("streaming")
                    } else if vm.isRunning {
                        WorkingIndicator()
                    }
                    if let failure = vm.failureMessage {
                        ErrorBanner(message: failure)
                    }
                    if let verdict = vm.lastVerdict, !verdict.isSatisfied, vm.isRunning {
                        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.sm) {
                            MonoLabel(text: "Goal")
                            Text(verdict.reason)
                                .font(.footnote)
                                .foregroundStyle(Theme.muted)
                                .lineLimit(2)
                        }
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(.horizontal, Theme.Space.lg)
                .padding(.top, Theme.Space.md)
                .padding(.bottom, Theme.Space.xl)
                .frame(maxWidth: Theme.contentMaxWidth)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: vm.messages.count) { _, _ in scroll(proxy, animated: true) }
            .onChange(of: vm.streamingText) { _, _ in scroll(proxy, animated: false) }
            .onAppear { scroll(proxy, animated: false) }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: Theme.Space.sm) {
                if !vm.todos.isEmpty {
                    TodoPlanCard(items: vm.todos)
                }
                if let approval = vm.pendingApproval {
                    ApprovalCard(request: approval) { resolution in
                        vm.resolve(resolution)
                    }
                    .transition(.opacity)
                }
                ComposerBar(text: $draft,
                            isRunning: vm.isRunning,
                            pendingImage: $pendingImage,
                            photoItem: $photoItem,
                            onSend: send,
                            onStop: { vm.stop() })
            }
            .padding(.horizontal, Theme.Space.md)
            .padding(.top, Theme.Space.sm)
            .padding(.bottom, Theme.Space.sm)
        }
    }

    private func send() {
        guard let vm else { return }
        let base64 = pendingImage?.base64EncodedString()
        vm.send(draft, imageBase64: base64, mediaType: "image/jpeg")
        draft = ""
        pendingImage = nil
        photoItem = nil
    }

    private func scroll(_ proxy: ScrollViewProxy, animated: Bool) {
        if animated {
            withAnimation(.easeOut(duration: 0.18)) { proxy.scrollTo("bottom", anchor: .bottom) }
        } else {
            proxy.scrollTo("bottom", anchor: .bottom)
        }
    }
}

// MARK: - 消息

struct MessageRow: View {
    let message: ChatMessage
    let results: [String: ToolResult]
    let runningIDs: Set<String>

    var body: some View {
        if message.role == .user, message.blocks.allSatisfy({ if case .toolResult = $0 { return true }; return false }) {
            EmptyView()
        } else if message.isCompactionSummary {
            CompactionCard(text: message.plainText)
        } else if message.role == .user {
            HStack {
                Spacer(minLength: 48)
                VStack(alignment: .trailing, spacing: Theme.Space.sm) {
                    ForEach(Array(message.blocks.enumerated()), id: \.offset) { _, block in
                        if case .image(let mediaType, let base64) = block {
                            ChatImage(base64: base64, mediaType: mediaType)
                        } else if case .text(let text) = block {
                            Text(text)
                                .font(.body)
                                .lineSpacing(3)
                                .textSelection(.enabled)
                                .foregroundStyle(Color(uiColor: .systemBackground))
                                .padding(.horizontal, Theme.Space.md)
                                .padding(.vertical, Theme.Space.sm + 2)
                                .background(Color.primary,
                                            in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        }
                    }
                }
            }
        } else {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                ForEach(Array(message.blocks.enumerated()), id: \.offset) { _, block in
                    switch block {
                    case .text(let text):
                        AssistantText(text: text)
                    case .thinking(let text):
                        ThinkingDisclosure(text: text)
                    case .toolUse(let use):
                        ToolCallCard(use: use,
                                     result: results[use.id],
                                     isRunning: runningIDs.contains(use.id))
                    case .image(let mediaType, let base64):
                        ChatImage(base64: base64, mediaType: mediaType)
                    case .toolResult:
                        EmptyView()
                    }
                }
            }
        }
    }
}

// MARK: - 文本

struct AssistantText: View {
    let text: String

    var body: some View {
        MarkdownText(text: text)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct MarkdownText: View {
    let text: String

    private enum Segment {
        case prose(String)
        case code(language: String?, body: String)
    }

    private var segments: [Segment] {
        var result: [Segment] = []
        var buffer = ""
        var inCode = false
        var language: String?
        for line in text.components(separatedBy: "\n") {
            if line.hasPrefix("```") {
                if inCode {
                    result.append(.code(language: language, body: buffer))
                    buffer = ""
                    language = nil
                    inCode = false
                } else {
                    if !buffer.isEmpty { result.append(.prose(buffer)); buffer = "" }
                    language = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                    inCode = true
                }
            } else {
                buffer += (buffer.isEmpty ? "" : "\n") + line
            }
        }
        if inCode { result.append(.code(language: language, body: buffer)) }
        else if !buffer.isEmpty { result.append(.prose(buffer)) }
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                switch segment {
                case .prose(let prose):
                    if let attributed = try? AttributedString(
                        markdown: prose,
                        options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
                        Text(attributed)
                            .font(.body)
                            .lineSpacing(4)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text(prose).font(.body).lineSpacing(4)
                    }
                case .code(let language, let body):
                    CodeBlock(language: language, code: body)
                }
            }
        }
    }
}

struct CodeBlock: View {
    let language: String?
    let code: String
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                MonoLabel(text: language?.isEmpty == false ? language! : "code")
                Spacer()
                Button {
                    UIPasteboard.general.string = code
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.4))
                        copied = false
                    }
                } label: {
                    Text(copied ? "Copied" : "Copy")
                        .font(Theme.label(9.5))
                        .foregroundStyle(Theme.muted)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, Theme.Space.md)
            .padding(.vertical, Theme.Space.sm)

            Hairline()

            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(Theme.mono(.caption))
                    .padding(Theme.Space.md)
                    .textSelection(.enabled)
            }
        }
        .background(Theme.surface.opacity(0.6),
                    in: RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Theme.radius, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.5)
        }
    }
}

struct ThinkingDisclosure: View {
    let text: String
    @State private var expanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            Text(text)
                .font(.caption)
                .foregroundStyle(Theme.muted)
                .lineSpacing(3)
                .padding(.top, Theme.Space.sm)
        } label: {
            MonoLabel(text: "Reasoning")
        }
        .tint(Theme.muted)
    }
}

struct CompactionCard: View {
    let text: String

    var body: some View {
        DisclosureGroup {
            Text(text)
                .font(.caption)
                .foregroundStyle(Theme.muted)
                .padding(.top, Theme.Space.sm)
        } label: {
            HStack(spacing: Theme.Space.sm) {
                Image(systemName: "arrow.down.right.and.arrow.up.left")
                    .font(.system(size: 10))
                MonoLabel(text: "Context compacted")
            }
            .foregroundStyle(Theme.muted)
        }
        .tint(Theme.muted)
        .agentCard(padding: Theme.Space.md)
    }
}

// MARK: - 工具

struct ToolCallCard: View {
    let use: ToolUse
    let result: ToolResult?
    let isRunning: Bool
    @State private var expanded = false

    private var icon: String {
        switch use.name {
        case "web_search", "http_fetch": return "globe"
        case "read_file", "write_file", "edit_file", "list_files": return "doc"
        case "calendar_list_events", "calendar_create_event": return "calendar"
        case "reminders_list", "reminders_create": return "checklist"
        case "ocr_image": return "viewfinder"
        case "subagent": return "person.2"
        case "memory_search", "memory_write": return "archivebox"
        case "todo_write": return "list.bullet"
        case "notify_user": return "bell"
        case "task_create", "task_update", "task_list": return "square.stack"
        default: return "wrench"
        }
    }

    private var output: String {
        if let result { return result.content }
        return isRunning ? "Running" : "No output"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            HStack(alignment: .center, spacing: Theme.Space.md) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(Theme.muted)
                    .frame(width: 18)

                VStack(alignment: .leading, spacing: 2) {
                    Text(use.name)
                        .font(Theme.mono(.footnote))
                        .foregroundStyle(.primary)
                    Text(use.humanSummary)
                        .font(.caption)
                        .foregroundStyle(Theme.muted)
                        .lineLimit(1)
                }

                Spacer(minLength: Theme.Space.sm)

                if isRunning {
                    ProgressView().controlSize(.mini)
                } else if result?.isError == true {
                    MonoLabel(text: "Failed", color: Theme.danger)
                } else {
                    MonoLabel(text: "Done")
                }
            }

            if expanded {
                Hairline()
                Text(output)
                    .font(Theme.mono(.caption2))
                    .foregroundStyle(result?.isError == true ? Theme.danger : Theme.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .lineLimit(24)
                    .textSelection(.enabled)
            }
        }
        .agentCard(padding: Theme.Space.md)
        .contentShape(Rectangle())
        .onTapGesture {
            withAnimation(.easeOut(duration: 0.16)) { expanded.toggle() }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(use.name)，\(isRunning ? "running" : (result?.isError == true ? "failed" : "done"))")
    }
}

// MARK: - 计划

struct TodoPlanCard: View {
    let items: [TodoItem]
    @State private var expanded = true

    private var done: Int { items.filter { $0.status == .completed }.count }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Button {
                withAnimation(.easeOut(duration: 0.16)) { expanded.toggle() }
            } label: {
                HStack(spacing: Theme.Space.sm) {
                    MonoLabel(text: "Plan")
                    Spacer()
                    Text("\(done)/\(items.count)")
                        .font(Theme.label(9.5))
                        .foregroundStyle(Theme.muted)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Theme.faint)
                        .rotationEffect(.degrees(expanded ? 0 : -90))
                }
            }
            .buttonStyle(.plain)

            if expanded {
                VStack(alignment: .leading, spacing: Theme.Space.xs + 2) {
                    ForEach(items) { item in
                        HStack(spacing: Theme.Space.sm) {
                            Image(systemName: icon(for: item.status))
                                .font(.system(size: 11))
                                .foregroundStyle(item.status == .completed ? Theme.faint : Theme.muted)
                            Text(item.content)
                                .font(.footnote)
                                .strikethrough(item.status == .completed)
                                .foregroundStyle(item.status == .completed ? Theme.muted : .primary)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                    }
                }
                .padding(.top, 2)
            }
        }
        .agentCard(padding: Theme.Space.md)
    }

    private func icon(for status: TodoItem.Status) -> String {
        switch status {
        case .completed: return "checkmark.circle.fill"
        case .inProgress: return "circle.lefthalf.filled"
        case .pending: return "circle"
        }
    }
}

// MARK: - 审批

struct ApprovalCard: View {
    let request: ApprovalRequest
    let resolve: (ApprovalResolution) -> Void
    @State private var showDetail = false

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            HStack(alignment: .center, spacing: Theme.Space.sm) {
                MonoLabel(text: "Permission")
                Spacer()
                Text(request.toolName)
                    .font(Theme.label(9.5))
                    .foregroundStyle(Theme.muted)
            }

            Text(request.summary)
                .font(.callout)
                .lineSpacing(2)

            if !request.detail.isEmpty {
                DisclosureGroup(isExpanded: $showDetail) {
                    Text(request.detail)
                        .font(Theme.mono(.caption2))
                        .foregroundStyle(Theme.muted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, Theme.Space.xs)
                } label: {
                    Text("Arguments")
                        .font(.caption)
                        .foregroundStyle(Theme.muted)
                }
                .tint(Theme.muted)
            }

            HStack(spacing: Theme.Space.sm) {
                Button {
                    resolve(.deny)
                } label: {
                    Text("Deny")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(Theme.muted)
                        .padding(.horizontal, Theme.Space.sm)
                        .padding(.vertical, 7)
                }
                .buttonStyle(.plain)

                Spacer()

                if request.rememberPattern != nil {
                    Button {
                        resolve(.allowAlways)
                    } label: {
                        Text("Always")
                            .font(.footnote.weight(.medium))
                            .padding(.horizontal, Theme.Space.md)
                            .padding(.vertical, 7)
                            .overlay {
                                Capsule().strokeBorder(Theme.hairlineStrong, lineWidth: 1)
                            }
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    resolve(.allowOnce)
                } label: {
                    Text("Allow once")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Color(uiColor: .systemBackground))
                        .padding(.horizontal, Theme.Space.md)
                        .padding(.vertical, 7)
                        .background(Color.primary, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(Theme.Space.md + 2)
        .glassSurface(cornerRadius: 18)
    }
}

// MARK: - 输入

struct ComposerBar: View {
    @Binding var text: String
    let isRunning: Bool
    @Binding var pendingImage: Data?
    @Binding var photoItem: PhotosPickerItem?
    let onSend: () -> Void
    let onStop: () -> Void

    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: Theme.Space.sm) {
            if let data = pendingImage, let image = UIImage(data: data) {
                HStack(spacing: Theme.Space.sm) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 40, height: 40)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    MonoLabel(text: "Image attached")
                    Spacer()
                    Button {
                        pendingImage = nil
                        photoItem = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Theme.muted)
                    }
                }
                .padding(.horizontal, Theme.Space.xs)
            }

            HStack(alignment: .bottom, spacing: Theme.Space.sm) {
                PhotosPicker(selection: $photoItem, matching: .images) {
                    Image(systemName: "plus")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Theme.muted)
                        .frame(width: 30, height: 30)
                        .background(Theme.hairline, in: Circle())
                }
                .onChange(of: photoItem) { _, item in
                    guard let item else { return }
                    Task {
                        if let data = try? await item.loadTransferable(type: Data.self) {
                            pendingImage = data
                        }
                    }
                }

                TextField("Message", text: $text, axis: .vertical)
                    .font(.body)
                    .lineLimit(1...6)
                    .focused($focused)
                    .padding(.vertical, 6)
                    .submitLabel(.send)
                    .onSubmit { if !isRunning { onSend() } }

                Button {
                    isRunning ? onStop() : onSend()
                } label: {
                    Image(systemName: isRunning ? "stop.fill" : "arrow.up")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color(uiColor: .systemBackground))
                        .frame(width: 30, height: 30)
                        .background(Color.primary, in: Circle())
                }
                .disabled(!isRunning && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && pendingImage == nil)
                .accessibilityLabel(isRunning ? "Stop" : "Send")
            }
            .padding(6)
            .glassSurface(cornerRadius: 22, interactive: true)
        }
    }
}

// MARK: - 状态组件

struct ContextIndicator: View {
    let stats: ContextStats

    var body: some View {
        HStack(spacing: Theme.Space.xs + 1) {
            Text("\(Int(stats.usageRatio * 100))%")
                .font(Theme.label(10))
                .foregroundStyle(stats.usageRatio > 0.85 ? Theme.warning : Theme.muted)
            Capsule()
                .fill(Theme.hairline)
                .frame(width: 18, height: 2)
                .overlay(alignment: .leading) {
                    Capsule()
                        .fill(stats.usageRatio > 0.85 ? Theme.warning : Color.primary)
                        .frame(width: max(1, 18 * CGFloat(stats.usageRatio)), height: 2)
                }
        }
        .accessibilityLabel("Context \(Int(stats.usageRatio * 100)) percent")
    }
}

struct WorkingIndicator: View {
    var body: some View {
        HStack(spacing: Theme.Space.sm) {
            ProgressView().controlSize(.small)
            MonoLabel(text: "Working")
        }
        .padding(.vertical, Theme.Space.xs)
        .accessibilityLabel("Agent is working")
    }
}

struct ChatImage: View {
    let base64: String
    let mediaType: String

    var body: some View {
        if let data = Data(base64Encoded: base64), let image = UIImage(data: data) {
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: 260)
                .clipShape(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: Theme.radius, style: .continuous)
                        .strokeBorder(Theme.hairline, lineWidth: 0.5)
                }
        }
    }
}

struct ErrorBanner: View {
    let message: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.sm) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 11))
                .foregroundStyle(Theme.danger)
            Text(message)
                .font(.footnote)
                .foregroundStyle(Theme.muted)
            Spacer(minLength: 0)
        }
        .agentCard(padding: Theme.Space.md)
    }
}

struct EmptyChatHint: View {
    private let suggestions = [
        "Summarize today's calendar and list what I need to prepare.",
        "Read notes.md in the workspace and give me five bullet points.",
        "Search the web for current SwiftUI concurrency guidance.",
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xl) {
            MonoLabel(text: "Agent")
            Text("An agent that does the work.")
                .font(.system(size: 26, weight: .semibold))
                .tracking(-0.4)
                .lineSpacing(1)

            Text("It reads and writes files in your workspace, searches the web, checks calendar and reminders, and asks before anything sensitive.")
                .font(.callout)
                .foregroundStyle(Theme.muted)
                .lineSpacing(3)

            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(suggestions.enumerated()), id: \.offset) { index, suggestion in
                    HStack(alignment: .firstTextBaseline, spacing: Theme.Space.md) {
                        Text(String(format: "%02d", index + 1))
                            .font(Theme.label(9.5))
                            .foregroundStyle(Theme.faint)
                        Text(suggestion)
                            .font(.callout)
                            .lineSpacing(2)
                    }
                    .padding(.vertical, Theme.Space.md)
                    if index < suggestions.count - 1 { Hairline() }
                }
            }
            .padding(.top, Theme.Space.xs)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - 目标

struct GoalEditor: View {
    let goal: AgentGoal?
    let onSave: (AgentGoal?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var criteria = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Objective", text: $title)
                } header: {
                    MonoLabel(text: "Goal")
                }
                Section {
                    TextEditor(text: $criteria)
                        .frame(minHeight: 120)
                        .font(.callout)
                } header: {
                    MonoLabel(text: "Acceptance criteria")
                } footer: {
                    Text("One criterion per line. The judge checks each one before the loop stops.")
                        .font(.caption)
                }
                if goal != nil {
                    Section {
                        Button("Remove goal", role: .destructive) {
                            onSave(nil)
                            dismiss()
                        }
                    }
                }
            }
            .navigationTitle("Goal")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let lines = criteria.components(separatedBy: "\n")
                            .map { $0.trimmingCharacters(in: .whitespaces) }
                            .filter { !$0.isEmpty }
                        onSave(title.isEmpty ? nil : AgentGoal(title: title, successCriteria: lines))
                        dismiss()
                    }
                    .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .onAppear {
                title = goal?.title ?? ""
                criteria = goal?.successCriteria.joined(separator: "\n") ?? ""
            }
        }
    }
}
