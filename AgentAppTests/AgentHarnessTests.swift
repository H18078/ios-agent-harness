import XCTest
import Foundation
import AgentCore
import RuntimeKit
import LLMKit

final class AgentHarnessTests: XCTestCase {
    // s02：工具参数是模型生成的任意 JSON，先接住再解码
    func testJSONValueRoundTrip() throws {
        let value: JSONValue = .object([
            "name": .string("测试"),
            "count": .number(3),
            "flags": .array([.bool(true), .null]),
            "nested": .object(["path": .string("notes/a.md")]),
        ])
        let data = try JSONEncoder().encode(value)
        let decoded = try JSONDecoder().decode(JSONValue.self, from: data)
        XCTAssertEqual(decoded["name"]?.stringValue, "测试")
        XCTAssertEqual(decoded["count"]?.intValue, 3)
        XCTAssertEqual(decoded["nested"]?["path"]?.stringValue, "notes/a.md")
    }

    // s03：只读默认放行，写入默认询问
    func testPermissionDefaults() async {
        let policy = PermissionPolicy()
        let read = await policy.decision(for: ToolUse(id: "1", name: "read_file",
                                                      input: .object(["path": .string("a.md")])))
        let write = await policy.decision(for: ToolUse(id: "2", name: "write_file",
                                                       input: .object(["path": .string("a.md")])))
        XCTAssertEqual(read, .allow)
        XCTAssertEqual(write, .ask)
    }

    // s03：「始终允许」只固化到 host / 目录，不扩大到整个工具
    func testPermissionRememberNarrowsToHost() async {
        let policy = PermissionPolicy()
        let use = ToolUse(id: "1", name: "http_fetch",
                          input: .object(["url": .string("https://example.com/a")]))
        let pattern = await policy.suggestedPattern(for: use)
        XCTAssertEqual(pattern, "^https://example\\.com/")
        await policy.grant(.allowAlways, for: use)
        let decision = await policy.decision(for: use)
        XCTAssertEqual(decision, .allow)
    }

    // s08：压缩之后 tool_use 与 tool_result 仍然成对
    func testCompactionKeepsToolPairs() async {
        var config = AgentConfig()
        config.contextWindow = 8_000
        config.maxTokens = 1_000
        let engine = ContextEngine(config: config)
        var messages: [ChatMessage] = []
        for index in 0..<40 {
            messages.append(ChatMessage(role: .assistant, blocks: [
                .toolUse(ToolUse(id: "t\(index)", name: "read_file", input: .object([:])))
            ]))
            messages.append(ChatMessage(role: .user, blocks: [
                .toolResult(ToolResult(toolUseID: "t\(index)",
                                       content: String(repeating: "x", count: 2_000)))
            ]))
        }
        let result = await engine.prepare(system: "sys", messages: messages)
        XCTAssertLessThan(result.stats.estimatedTokens, 8_000)
        let useIDs = Set(result.messages.flatMap(\.toolUses).map(\.id))
        for message in result.messages {
            for toolResult in message.toolResults {
                XCTAssertTrue(useIDs.contains(toolResult.toolUseID))
            }
        }
    }

    // s10：多个 agent 同时认领，只有一个成功
    func testTaskClaimIsAtomic() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let store = FileStore(root: root)
        let tasks = TaskStore(fileStore: store)
        _ = try await tasks.create(title: "只应被认领一次")

        async let first = tasks.claimReady(owner: "a")
        async let second = tasks.claimReady(owner: "b")
        let a = await first
        let b = await second
        XCTAssertEqual([a, b].compactMap { $0 }.count, 1)
    }

    // s01：SSE 帧解析（Anthropic / OpenAI 共用）
    func testSSEParserFrames() async throws {
        let lines = AsyncThrowingStream<String, Error> { continuation in
            continuation.yield("event: message_start")
            continuation.yield("data: {\"type\":\"message_start\"}")
            continuation.yield("")
            continuation.yield("data: {\"type\":\"message_stop\"}")
            continuation.yield("")
            continuation.finish()
        }
        var frames: [SSEFrame] = []
        for try await frame in SSEParser.frames(lines) {
            frames.append(frame)
        }
        XCTAssertEqual(frames.count, 2)
        XCTAssertEqual(frames.first?.event, "message_start")
        XCTAssertTrue(frames.first?.data.contains("message_start") == true)
    }

    // 沙盒：路径不允许逃出工作区
    func testWorkspaceRejectsEscapingPath() {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let workspace = Workspace(root: root)
        XCTAssertThrowsError(try workspace.resolve("../secrets", mustExist: false)) { error in
            guard case ToolError.pathEscapesWorkspace = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
    }
}
