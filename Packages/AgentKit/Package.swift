// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "AgentKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "AgentCore", targets: ["AgentCore"]),
        .library(name: "LLMKit", targets: ["LLMKit"]),
        .library(name: "RuntimeKit", targets: ["RuntimeKit"]),
        .library(name: "ToolsKit", targets: ["ToolsKit"]),
        .library(name: "MCPKit", targets: ["MCPKit"]),
    ],
    targets: [
        // 纯逻辑：循环、消息模型、工具协议、权限、Hooks、上下文压缩、系统提示词
        .target(name: "AgentCore"),
        // 模型接入：Anthropic / OpenAI 兼容，SSE 流式
        .target(name: "LLMKit", dependencies: ["AgentCore"]),
        // 运行时：持久化、记忆、任务、定时、技能、团队、workflow、journal
        .target(name: "RuntimeKit", dependencies: ["AgentCore", "LLMKit"]),
        // iOS 原生工具：网络、文件、剪贴板、日历、提醒、OCR
        .target(name: "ToolsKit", dependencies: ["AgentCore", "RuntimeKit"]),
        // MCP 客户端（远程 HTTP/SSE）
        .target(name: "MCPKit", dependencies: ["AgentCore", "LLMKit"]),
        .testTarget(name: "AgentKitTests", dependencies: ["AgentCore", "RuntimeKit"], path: "Tests/AgentKitTests"),
    ]
)
