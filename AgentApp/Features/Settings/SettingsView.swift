import Foundation
import SwiftUI
import Observation
import AgentCore
import LLMKit
import RuntimeKit
import MCPKit

// MARK: - 设置

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var testResult: String?
    @State private var testing = false
    @State private var showMCPSheet = false

    var body: some View {
        @Bindable var settings = model.settings

        NavigationStack {
            Form {
                Section {
                    Picker("服务商", selection: Binding(
                        get: { settings.providerKind },
                        set: { settings.switchProvider(to: $0) })) {
                        ForEach(ProviderKind.allCases) { kind in
                            Text(kind.displayName).tag(kind)
                        }
                    }
                    TextField("Base URL", text: $settings.baseURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    TextField("模型", text: $settings.model)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("API Key", text: $settings.apiKey)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button {
                        Task { await testConnection() }
                    } label: {
                        HStack {
                            Text("测试连接")
                            Spacer()
                            if testing { ProgressView().controlSize(.small) }
                        }
                    }
                    .disabled(testing || settings.apiKey.isEmpty)
                } header: {
                    Text("模型")
                } footer: {
                    Text("Key 存在钥匙串。Base URL 可指向任意 OpenAI 兼容网关（OpenRouter / DeepSeek / Ollama / 自建代理）。")
                }

                Section("Agent 行为") {
                    Stepper(value: $settings.maxRounds, in: 1...60) {
                        LabeledContent("最大轮数", value: "\(settings.maxRounds)")
                    }
                    Picker("上下文窗口", selection: $settings.contextWindow) {
                        Text("32K").tag(32_000)
                        Text("128K").tag(128_000)
                        Text("200K").tag(200_000)
                        Text("1M").tag(1_000_000)
                    }
                    Stepper(value: $settings.maxTokens, in: 512...32_000, step: 512) {
                        LabeledContent("单次输出上限", value: "\(settings.maxTokens)")
                    }
                    NavigationLink {
                        InstructionsEditor(text: $settings.customInstructions)
                    } label: {
                        LabeledContent("自定义指令", value: settings.customInstructions.isEmpty ? "未设置" : "已设置")
                    }
                }

                Section {
                    NavigationLink {
                        PermissionsView()
                    } label: {
                        Label("工具权限", systemImage: "lock.shield")
                    }
                    SecureField("Tavily 搜索 Key（可选）", text: $settings.searchAPIKey)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("工具")
                } footer: {
                    Text("只读工具默认放行；写入、外发、日历修改默认询问。")
                }

                Section {
                    ForEach(settings.mcpServers) { server in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(server.name).font(.callout)
                            Text(server.urlString).font(.caption2).foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .onDelete { indexSet in
                        settings.mcpServers.remove(atOffsets: indexSet)
                        Task { await model.connectMCPServers() }
                    }
                    Button {
                        showMCPSheet = true
                    } label: {
                        Label("添加 MCP 服务器", systemImage: "plus.circle")
                    }
                } header: {
                    Text("MCP")
                } footer: {
                    Text("iOS 不支持本地 stdio，请填写远程 Streamable HTTP / SSE 地址。")
                }

                Section("技能") {
                    if model.skills.isEmpty {
                        Text("还没有安装技能。把 SKILL.md 放进 App 的 Documents/Skills/<名字>/。")
                            .font(.callout).foregroundStyle(.secondary)
                    } else {
                        ForEach(model.skills) { skill in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(skill.slug).font(.callout.monospaced())
                                Text(skill.description).font(.caption).foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                    }
                }

                Section("关于") {
                    LabeledContent("版本", value: "1.0 (Harness scaffold)")
                    LabeledContent("工作区", value: "Documents/Workspace")
                    LabeledContent("会话数", value: "\(model.sessions.count)")
                    LabeledContent("任务数", value: "\(model.tasks.count)")
                }
            }
            .navigationTitle("Settings")
            .task { await model.reloadSkills() }
            .alert("连接测试", isPresented: Binding(
                get: { testResult != nil },
                set: { if !$0 { testResult = nil } })) {
                Button("好") { testResult = nil }
            } message: {
                Text(testResult ?? "")
            }
            .sheet(isPresented: $showMCPSheet) {
                MCPEditor { server in
                    settings.mcpServers.append(server)
                    Task { await model.connectMCPServers() }
                }
            }
        }
    }

    private func testConnection() async {
        testing = true
        defer { testing = false }
        do {
            let provider = try LLMFactory.make(configuration: model.settings.providerConfiguration,
                                               apiKey: model.settings.apiKey)
            let request = LLMRequest(model: model.settings.model,
                                     system: "Reply with OK only.",
                                     messages: [ChatMessage(role: .user, text: "ping")],
                                     tools: [], maxTokens: 16, temperature: 0)
            var text = ""
            for try await event in provider.stream(request) {
                if case .textDelta(let delta) = event { text += delta }
                if case .completed(let turn) = event, !turn.text.isEmpty { text = turn.text }
            }
            testResult = "成功：\(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))"
        } catch {
            testResult = "失败：\(error.localizedDescription)"
        }
    }
}

// MARK: - 自定义指令

struct InstructionsEditor: View {
    @Binding var text: String

    var body: some View {
        TextEditor(text: $text)
            .font(.callout)
            .padding(8)
            .navigationTitle("自定义指令")
            .navigationBarTitleDisplayMode(.inline)
            .overlay {
                if text.isEmpty {
                    Text("例如：回答尽量短；涉及日程时先确认时区；不要主动发通知。")
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                        .padding(16)
                        .allowsHitTesting(false)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }
    }
}

// MARK: - 权限

struct PermissionsView: View {
    @Environment(AppModel.self) private var model

    private let tools: [(String, String)] = [
        ("read_file", "读取文件"), ("write_file", "写入文件"), ("edit_file", "修改文件"),
        ("list_files", "列目录"), ("http_fetch", "抓取网页"), ("web_search", "网页搜索"),
        ("ocr_image", "图片 OCR"), ("calendar_list_events", "查看日历"),
        ("calendar_create_event", "创建日程"), ("reminders_list", "查看提醒"),
        ("reminders_create", "创建提醒"), ("clipboard_read", "读剪贴板"),
        ("clipboard_write", "写剪贴板"), ("notify_user", "发通知"),
        ("open_url", "打开链接"), ("memory_search", "搜索记忆"),
        ("memory_write", "写入记忆"), ("task_create", "创建任务"),
        ("task_update", "更新任务"), ("subagent", "启动子 Agent"),
        ("use_skill", "加载技能"),
    ]

    var body: some View {
        @Bindable var settings = model.settings

        List {
            Section {
                ForEach(tools, id: \.0) { tool, label in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(label).font(.callout)
                            Text(tool).font(.caption2.monospaced()).foregroundStyle(.tertiary)
                        }
                        Spacer()
                        Picker("", selection: binding(for: tool, settings: settings)) {
                            Text("默认").tag(PermissionDecision?.none)
                            Text("允许").tag(PermissionDecision?.some(.allow))
                            Text("询问").tag(PermissionDecision?.some(.ask))
                            Text("禁止").tag(PermissionDecision?.some(.deny))
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                    }
                }
            } footer: {
                Text("「默认」由内置策略决定：只读放行，其它询问。对话里点「始终允许」会自动生成更窄的规则（按域名或目录）。")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("工具权限")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func binding(for tool: String,
                         settings: AppSettings) -> Binding<PermissionDecision?> {
        Binding(
            get: { settings.permissionRules.last { $0.tool == tool && $0.pattern == nil }?.decision },
            set: { decision in
                settings.permissionRules.removeAll { $0.tool == tool && $0.pattern == nil }
                if let decision {
                    settings.permissionRules.append(
                        PermissionRule(tool: tool, decision: decision, scope: .persistent,
                                       pattern: nil, note: "用户手动设置"))
                }
            })
    }
}

// MARK: - MCP 编辑

struct MCPEditor: View {
    let onSave: (MCPServerConfig) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var url = ""
    @State private var headerKey = ""
    @State private var headerValue = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("服务器") {
                    TextField("名称（用于工具命名空间）", text: $name)
                    TextField("https://example.com/mcp", text: $url)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                }
                Section("认证头（可选）") {
                    TextField("Header 名，例如 Authorization", text: $headerKey)
                    SecureField("Header 值", text: $headerValue)
                }
            }
            .navigationTitle("添加 MCP")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("添加") {
                        var headers: [String: String] = [:]
                        if !headerKey.isEmpty { headers[headerKey] = headerValue }
                        onSave(MCPServerConfig(name: name.isEmpty ? "mcp" : name,
                                               urlString: url, headers: headers))
                        dismiss()
                    }
                    .disabled(URL(string: url)?.scheme == nil)
                }
            }
        }
        .presentationDetents([.medium])
    }
}
