import XCTest
@testable import AgentCore
@testable import RuntimeKit

final class AgentCoreTests: XCTestCase {
    func testJSONRoundTrip() throws {
        let value: JSONValue = .object([
            "name": .string("测试"),
            "count": .number(3),
            "flags": .array([.bool(true), .null]),
        ])
        let data = try JSONEncoder().encode(value)
        let decoded = try JSONDecoder().decode(JSONValue.self, from: data)
        XCTAssertEqual(decoded["name"]?.stringValue, "测试")
        XCTAssertEqual(decoded["count"]?.intValue, 3)
    }

    func testTokenEstimatorHandlesCJK() {
        XCTAssertGreaterThan(TokenEstimator.estimate("你好世界"), 3)
        XCTAssertLessThan(TokenEstimator.estimate("hello world hello world"), 10)
    }

    func testPermissionDefaults() async {
        let policy = PermissionPolicy()
        let read = await policy.decision(for: ToolUse(id: "1", name: "read_file",
                                                      input: .object(["path": .string("a.md")])))
        let write = await policy.decision(for: ToolUse(id: "2", name: "write_file",
                                                       input: .object(["path": .string("a.md")])))
        XCTAssertEqual(read, .allow)
        XCTAssertEqual(write, .ask)
    }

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

    func testContextEngineSnippingKeepsPairing() async {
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
                .toolResult(ToolResult(toolUseID: "t\(index)", content: String(repeating: "x", count: 2_000)))
            ]))
        }
        let result = await engine.prepare(system: "sys", messages: messages)
        XCTAssertLessThan(result.stats.estimatedTokens, 8_000)
        // 每个 tool_result 仍然有对应的 tool_use
        let useIDs = Set(result.messages.flatMap(\.toolUses).map(\.id))
        for message in result.messages {
            for toolResult in message.toolResults {
                XCTAssertTrue(useIDs.contains(toolResult.toolUseID))
            }
        }
    }

    func testTaskClaimIsAtomic() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = FileStore(root: root)
        let tasks = TaskStore(fileStore: store)
        _ = try await tasks.create(title: "只应被认领一次")
        async let first = tasks.claimReady(owner: "a")
        async let second = tasks.claimReady(owner: "b")
        let a = await first
        let b = await second
        XCTAssertEqual([a, b].compactMap { $0 }.count, 1)
    }
}
