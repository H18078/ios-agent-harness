![Build & Test](https://github.com/H18078/ios-agent-harness/actions/workflows/build-test.yml/badge.svg)

# iOS AI Agent App — 项目骨架与架构设计

按 [learn-claude-code](https://github.com/shareAI-lab/learn-claude-code) 的 17 章主线，把「Agent Harness」落到一台 iPhone 上。
这不是聊天套壳：模型能读写沙盒文件、抓网页、查日历、发通知、开子 agent、跑工作流，并在敏感操作前请求许可。

> 关键认知：**Agency 来自模型，产品 = 模型 + Harness。** 这个仓库 80% 的代码在造载具，而不是在写提示词。

---

## 1. 技术选型

| 关注点 | 选择 | 原因 |
|---|---|---|
| UI | SwiftUI，iOS 17+（`@Observable`）；Liquid Glass 走 iOS 26 | 状态驱动、易做流式 UI；玻璃效果自动降级 |
| 并发 | Swift Concurrency（actor + AsyncStream） | Agent 循环天然是长生命周期异步任务；actor 隔离工具/存储 |
| 项目结构 | 1 个 App target + 1 个本地 SwiftPM 包（5 个模块） | 编译期边界，AgentCore 可单独测试 |
| 持久化 | JSONL 会话 + JSON 文档（`FileStore`） | 追加写可恢复；接口窄，后续可换 SwiftData/GRDB |
| 网络 | `URLSession.bytes` 手写 SSE | 同时支持 Anthropic 与 OpenAI 兼容，无第三方依赖 |
| 密钥 | Keychain | 不落 UserDefaults |
| 工程生成 | XcodeGen（`project.yml`） | 文本化工程，方便 review/diff |

**不需要**：LangChain、任何 Agent 框架。循环只有 60 行。

---

## 2. 分层架构

```mermaid
flowchart TB
    subgraph UI["SwiftUI 表现层"]
        Chat["ChatView\n(消息流 / 工具卡 / 审批卡)"]
        VM["ChatViewModel\n@Observable"]
        Lib["Sessions · Tasks · Runs · Memory · Settings"]
    end

    subgraph CORE["AgentCore (纯逻辑, 可测试)"]
        RT["AgentRuntime actor\nwhile(true) 主循环"]
        CTX["ContextEngine\nbudget→snip→micro→summary"]
        POL["PermissionPolicy + ApprovalBroker"]
        HK["HookBus\npre/post tool"]
        TR["ToolRegistry\nJSON Schema → handler"]
        SP["SystemPromptBuilder"]
        GJ["GoalJudge (s17)"]
    end

    subgraph PROVIDERS["LLMKit"]
        AN["AnthropicProvider"]
        OA["OpenAICompatibleProvider"]
        SSE["SSEParser"]
    end

    subgraph RUNTIME["RuntimeKit"]
        STORE["FileStore / RunJournal"]
        MEM["MemoryStore"]
        TASKS["TaskStore (原子认领)"]
        SK["SkillLoader"]
        SCH["ScheduleStore + BGTask"]
        TEAM["TeamOrchestrator"]
        WF["WorkflowRuntime"]
    end

    subgraph TOOLS["ToolsKit / MCPKit"]
        FT["文件(沙盒)"]
        WEB["http_fetch / web_search"]
        DEV["日历 · 提醒 · 剪贴板 · 通知 · OCR"]
        MCP["MCP 远程服务器"]
    end

    Chat --> VM --> RT
    Lib --> STORE
    RT -->|AsyncThrowingStream&lt;AgentEvent&gt;| VM
    RT --> CTX & POL & HK & TR & GJ
    RT --> AN & OA
    TR --> FT & WEB & DEV & MCP
    RT --> STORE
    RT --> MEM & TASKS & SK & SCH & TEAM & WF
```

### 数据流（最重要的一条）

```
用户输入 → ChatViewModel.send()
        → AgentRuntime.run(RunInput)  ← AsyncThrowingStream<AgentEvent>
        → ChatViewModel.handle(event) → UI
                       ↓
                FileStore.appendMessages（每个事件后落盘）
```

UI 不直接调用模型，也不自己拼装工具结果。**唯一的真相是事件流 + transcript 快照**。

---

## 3. 目录结构

```
ios-agent-design/
├── project.yml                  # XcodeGen：xcodegen generate 得到 .xcodeproj
├── AgentApp/
│   ├── App/
│   │   ├── RootView.swift       # @main + TabView
│   │   ├── AppModel.swift       # 组合根：存储、工具池、系统提示词
│   │   ├── AppSettings.swift    # 设置 + Keychain
│   │   └── Harness.swift        # 运行时工厂（含子 agent 递归）
│   ├── Design/Theme.swift
│   ├── Features/
│   │   ├── Chat/  ChatView · ChatViewModel
│   │   ├── Library/ 会话 · 任务板 · 运行 · 记忆
│   │   └── Settings/ 模型 · 权限 · MCP · 技能
│   └── Resources/  Info.plist · Skills/weekly-review/SKILL.md
└── Packages/AgentKit/
    ├── Sources/AgentCore/       # 无 UI、无 EventKit，可 macOS 单测
    │   ├── Models/              # ChatMessage · ContentBlock · JSONValue
    │   ├── Loop/                # AgentRuntime · AgentEvent · LLMProvider 协议
    │   ├── Context/             # ContextEngine · TokenEstimator
    │   ├── Permission/          # 规则引擎 + 审批 continuation
    │   ├── Hooks/               # pre/postToolUse 规则
    │   ├── Prompt/              # 系统提示词
    │   └── Tools/               # Tool 协议 · Registry · todo · subagent
    ├── Sources/LLMKit/          # SSE · Anthropic · OpenAI 兼容
    ├── Sources/RuntimeKit/      # 存储 · 记忆 · 任务 · 技能 · 定时 · 团队 · 工作流
    ├── Sources/ToolsKit/        # 文件 · 网络 · 设备 · 日历 · Vision
    ├── Sources/MCPKit/          # JSON-RPC / Streamable HTTP
    └── Tests/AgentKitTests/
```

---

## 4. 17 章 → iOS 落地映射

| 章节 | 机制 | 在 iOS 上怎么做 | 关键文件 |
|---|---|---|---|
| s01 Agent Loop | `while true` + tool_use | actor 内循环，事件流出 UI | `Loop/AgentRuntime.swift` |
| s02 Tool Use | dispatch map | `Tool` 协议 + `ToolRegistry` actor，JSON Schema 描述 | `Tools/Tool.swift` |
| s03 Permission | 审批管线 | 规则引擎 + `CheckedContinuation` 挂起，UI 卡片回答 | `Permission/Permission.swift` |
| s04 Hooks | 前后置扩展点 | 可序列化规则（block / redact / notify / inject），无 shell | `Hooks/HookBus.swift` |
| s05 TodoWrite | 先计划后执行 | `todo_write` 工具 + 计划卡（可折叠、带进度） | `SessionTools.swift` |
| s06 Subagent | 独立 messages | 子 runtime，工具集收窄，深度上限，事件嵌套转发 | `SessionTools.swift` + `Harness.swift` |
| s07 Skill Loading | 渐进披露 | `SKILL.md` 目录 + frontmatter；索引进提示词，正文按需加载 | `RuntimeKit/Skills` |
| s08 Context Compact | budget/snip/micro/summary | 4 步压缩 + 校准系数；**保持 tool_use/result 成对** | `Context/ContextEngine.swift` |
| s09 Memory | 选择/提取/合并 | JSON + Markdown 镜像；关键词+二元组检索；`memory_search/write` | `RuntimeKit/Memory` |
| s10 Task System | 依赖 + 落盘 | `AgentTaskRecord` + `blockedBy`；actor 串行保证原子认领 | `RuntimeKit/Tasks` |
| s11 Background | 线程 + 通知 | `BGProcessingTask` + RunJournal 续跑；只做确定性维护 | `Schedules/ScheduleStore.swift` |
| s12 Cron | 持久调度 | 前台 Timer + BGAppRefresh；说明「不保证准点」，快捷指令兜底 | 同上 + `RunsView` |
| s13 Agent Teams | 队友 + 邮箱 + 认领 | `TeamOrchestrator`：名单、邮箱、任务绑定子目录（worktree 替代） | `RuntimeKit/Teams` |
| s14 MCP Plugin | 工具发现 | 远程 Streamable HTTP + JSON-RPC；`mcp__server__tool` 命名空间 | `MCPKit/MCPClient.swift` |
| s15 Harness 集成 | 回到同一循环 | `Harness` 组合根：工具池 + 权限 + 提示词 + 压缩 + 日志 | `App/Harness.swift` |
| s16 Workflow | 脚本编排 + journal | `WorkflowStep` 可序列化 AST，逐步 journal，可 resume | `RuntimeKit/Workflow` |
| s17 Goal Loop | 目标闸门 | 模型说「完成」后由独立 judge 复核，未过则注入 nudge 续跑 | `AgentRuntime.judge` |

---

## 5. 几个不能踩的坑（设计里已经处理）

1. **tool_use 与 tool_result 必须成对。** 压缩时按「安全切分点」丢消息；丢一条 `tool_use` 而留下 `tool_result`，Anthropic 直接 400。
2. **审批必须串行。** 三个工具同时要权限，一次弹三张卡片很糟。先把要问的都问完，再并发执行。
3. **不要把完整工具输出塞回上下文。** 24k 字符截断 + 旧结果 snipping；否则两轮就爆窗口。
4. **iOS 没有常驻进程。** 后台只能争取几十秒；真正的长任务要 journal + 前台续跑，别承诺「关掉 App 也会跑完」。
5. **子 agent 必须有深度上限和工具白名单。** 否则递归 subagent 会把 token 烧光。
6. **沙盒路径必须二次校验。** `Workspace.resolve` 拒绝 `..` 与绝对路径逃逸；原生 App 没有 shell，但文件工具仍可能被诱导。
7. **Key 放 Keychain，日志不打印 tool input。** 工具参数里可能有隐私。

---

## 6. 设计系统：Vercel design.md + Liquid Glass

设计参照 [vercel.com/design.md](https://vercel.com/design.md)：克制、中性、证据优先。所有界面规则落在 `AgentApp/Design/Theme.swift`。

![设计预览](design-preview.jpg)

> `mock.html` 是可交互的静态设计稿（浏览器打开）；`design-preview.jpg` 是同一稿的截图。

### 原则

| 维度 | 规则 |
|---|---|
| 颜色 | 黑 / 白 / 灰为主。唯一强调色 `#0070F3` 只用于链接与焦点；红、琥珀仅表达错误与需要注意的状态 |
| 字体 | SF Pro 正文与标题；工具名、路径、计数、状态、时间等技术标识用 SF Mono |
| 字号角色 | 标题 26/17，正文 15/16，说明 13，元信息 11，mono label 9.5（tracking 0.7） |
| 间距 | 4 的倍数：组内 8–12，组间 16–24，章节 32–40；关系决定距离，不为凑版面临时加值 |
| 表面 | 内容卡片 = 平面 + 0.5pt hairline，无阴影、无渐变；只有浮动层用玻璃 |
| 图标 | 只用 SF Symbols，单色、无彩色底、不做装饰；**不使用任何 emoji** |
| 动效 | 默认静止。只有状态变化才动（审批卡出现、工具完成、展开参数）；无脉冲、无跑马灯、无自动播放 |
| 语言 | 正文跟随用户；`PLAN` / `PERMISSION` / `DONE` 这类机器事实用 mono 大写小标签 |

### Liquid Glass 落地

`glassSurface()` 是唯一入口：iOS 26 用真玻璃，旧系统自动退回 `ultraThinMaterial` + hairline，业务代码不需要写 `if #available`。

```swift
@ViewBuilder
func glassSurface(cornerRadius: CGFloat = 20, tint: Color? = nil, interactive: Bool = true) -> some View {
    #if compiler(>=6.2)   // Xcode 26 SDK
    if #available(iOS 26.0, *) {
        self.glassEffect(GlassFactory.make(tint: tint, interactive: interactive),
                         in: .rect(cornerRadius: cornerRadius))
    } else { fallback }
    #else
    fallback               // Xcode 15/16 仍可编译
    #endif
}
```

使用范围（刻意克制）：

- **输入栏**：玻璃胶囊，浮在消息之上
- **审批卡**：玻璃 + 1px 外描边，最重要的动作是实心黑胶囊 `Allow once`
- **Tab bar**：iOS 26 的 `TabView` 自动使用 Liquid Glass，不需要自定义
- **内容卡片**（消息、工具、计划）：保持实体，不叠玻璃——整屏玻璃会失去层级

> 需要 Xcode 26 / iOS 26 SDK 才能看到真玻璃；低版本是材质降级，不是布局差异。`Glass` API 只在 `@available(iOS 26.0, *)` 分支里出现。

### 信息架构

```
TabView
├── Chat    NavigationStack → 会话列表 → ChatView
│                                      ├─ 消息流（Markdown / 代码块 / 图片）
│                                      ├─ 工具卡（mono 工具名，点开看原始输出）
│                                      ├─ 计划卡（PLAN + 3/7，吸底）
│                                      ├─ 审批卡（玻璃，浮在输入栏上方）
│                                      └─ 输入栏（相册 / 多行 / 停止）
├── Tasks   按状态分组的任务板（mono 状态、依赖数、认领者）
├── Runs    定时任务、未完成 journal、机制说明
├── Memory  全局 / 日志，可编辑删除
└── Settings 模型 · Agent 行为 · 工具权限 · MCP · 技能
```

### 界面细节

- 用户消息右对齐、实心黑底白字；助手消息不套气泡，直接排版。
- 工具卡：SF Symbol + mono 工具名 + 一句摘要 + `DONE` / `RUNNING` / `FAILED`；默认折叠。
- 审批卡：`PERMISSION` 标签 + 工具名 + 参数（可展开）+ 三个动作；拒绝是文字按钮，主操作是实心胶囊。
- 上下文占用改成 mono 百分比 + 2pt 细条，不做装饰性圆环。
- 计划卡的完成项用灰色删除线，进行项用半填充圆点；没有彩色进度条。
- 空状态是排版页：`AGENT` 眉标 + 一句话标题 + 01/02/03 编号建议，没有插画和图标堆。
- 无障碍：工具卡合并朗读状态；审批按钮 44pt；支持动态字体与深色模式（黑/白自动反转）。

## 7. 跑起来

```bash
brew install xcodegen
cd ios-agent-design
xcodegen generate
open AgentApp.xcodeproj
```

1. 选一个 iOS 17+ 模拟器或真机（想看 Liquid Glass 需要 iOS 26 / Xcode 26）。
2. 设置 → 模型：填 API Key（Anthropic 或任意 OpenAI 兼容 Base URL）。
3. 点「测试连接」，回对话页发一句「帮我看看工作区里有什么文件」。

首次启动没有 Key 也不会崩：`UnconfiguredProvider` 会返回一条可操作的提示。

### 单元测试

```bash
cd Packages/AgentKit && swift test
```

覆盖：JSON 往返、token 估算、权限默认值与窄化规则、压缩后 tool 配对完整、任务原子认领。

---

## 8. 里程碑（建议按此顺序写，每步都能跑）

| 阶段 | 内容 | 完成标准 |
|---|---|---|
| M0 | 工程 + 设置 + Keychain + 假 provider | 能发消息并看到流式回声 |
| M1 | s01–s02：循环、工具协议、文件/时间工具、事件流 UI | 能读工作区文件并回答 |
| M2 | s03–s05：权限、审批卡、hooks、todo 计划卡 | 写文件会弹许可；计划可见 |
| M3 | s06–s08：子 agent、技能、上下文压缩 | 长对话不 400；子 agent 有独立上下文 |
| M4 | s09–s12：记忆、任务板、后台、定时 | 重启后记忆/任务仍在；journal 可查 |
| M5 | s13–s15：团队、MCP、统一 harness | 远程 MCP 工具出现在工具池 |
| M6 | s16–s17：workflow、目标闸门 | 一个目标能自动续跑到验收通过 |

---

## 9. 已知限制（诚实清单）

- **不能在后台跑完整对话**：iOS 只给有限后台窗口。当前后台只处理到期提醒，并提示用户回到 App。
- **定时不保证准点**：`BGTaskScheduler` 是「建议」，不是 cron。要可靠请用快捷指令个人自动化（可加 `AppIntent` 入口）。
- **MCP 只支持远程**：无法 spawn stdio 子进程。
- **token 是估算**：CJK 1 字≈1 token、拉丁 4 字符≈1 token，用服务端 usage 持续校准。
- **Swift 6 严格并发**：骨架按 Swift 5 语言模式写，迁移到 Swift 6 需要给 `Harness` / 闭包补隔离标注。
- **多模态输出**：目前只处理文本 + 工具结果图片；TTS/图片生成未接。

---

## 10. 下一步可以加什么

1. **App Intents**：把「运行某个 workflow / 定时任务」暴露给快捷指令与 Siri。
2. **Widget**：显示当前任务板与最近运行状态。
3. **照片/文件附件**：PhotosPicker 已接图片，补 Files 的 security-scoped bookmark。
4. **本地模型**：MLX / Core ML 适配一个新的 `LLMProvider`，实现离线 agent。
5. **可观测性**：把 `RunJournal` 做成可视化时间线（每个 step 的 token、耗时、工具）。
6. **评测**：用固定任务集（读文件、建日程、跨会话记忆）做回归，防止改 prompt 悄悄退化。


---

## 11. CI：ios-ci-workflows 等级 1

按 [ios-ci-workflows](https://github.com/wenjinliuu/ios-ci-workflows) 的 **等级 1（Build & Test）** 接入，不配置任何 Secrets。

| 文件 | 作用 |
|---|---|
| `.ios-ci.yml` | 工程路径、scheme、Bundle ID、Xcode 26.6.0 / iPhone 17 Pro / iOS 26.5（跟随 runner 镜像） |
| `.github/workflows/build-test.yml` | 引用中央工作流 `v1.1.0`（固定提交 `df71d60`），push / PR 自动跑 |
| `AgentAppTests/` | App 测试 target：JSON、权限、压缩配对、任务原子认领、SSE、沙盒路径 |
| `AGENTS.md` | 给 AI 的硬规则：CI 是唯一测试入口、新功能必须带测试 |

最近一次运行（2026-12-10）：**[Build & Test 通过](https://github.com/H18078/ios-agent-harness/actions/runs/48585568221)** · 7 个测试全部通过 · iPhone 17 Pro (iOS 26.5) · 已上传启动截图与 ui-tree。

规则：

- 本地不跑 Xcode；改完 push，读 Actions → **Build & Test** 的测试报告再修。
- 目前只有一条线，每次都跑 scheme 的全部测试；等 UI 测试让一次运行超过 10 分钟，再拆快线 / 慢线。
- `xcode` / `simulator` / `ios` 必须填 runner 上真实存在的组合；runner 镜像升级后按 CI 报错里列出的清单改。
- 入口文件里的 `uses:` 固定到 Release 提交，不引用 `@main`。
- 需要绝对可靠的定时任务仍用快捷指令；CI 只负责编译、测试与证据。

---

## 页面截图

全部来自 CI 的 [Screenshots 工作流](https://github.com/H18078/ios-agent-harness/actions/workflows/screenshots.yml)，在 iPhone 17 Pro / iOS 26.5 上用演示数据启动后逐页截取，不是设计稿。

| Chat | Tasks |
|---|---|
| <img src="docs/screenshots/01-chat.png" width="300"> | <img src="docs/screenshots/02-tasks.png" width="300"> |
| **Runs** | **Memory** |
| <img src="docs/screenshots/03-runs.png" width="300"> | <img src="docs/screenshots/04-memory.png" width="300"> |

<img src="docs/screenshots/05-settings.png" width="300">

> 截图工作流手动触发，用 `-demo` 注入演示数据，用 `-page` 启动参数切换页面；不参与 Build & Test 的通过判定。
