import Foundation

// MARK: - 估算

/// 没有 tokenizer 时的实用估算：CJK 约 1 字 1 token，拉丁约 4 字符 1 token。
/// 真实值用服务端返回的 usage 校准（ContextEngine.calibrate）。
public enum TokenEstimator {
    public static func estimate(_ text: String) -> Int {
        var tokens = 0
        var latinRun = 0
        for scalar in text.unicodeScalars {
            if isCJK(scalar) {
                tokens += 1
                latinRun = 0
            } else if scalar == "\n" {
                tokens += 1
                latinRun = 0
            } else {
                latinRun += 1
                if latinRun == 4 { tokens += 1; latinRun = 0 }
            }
        }
        if latinRun > 0 { tokens += 1 }
        return tokens
    }

    public static func estimate(_ blocks: [ContentBlock]) -> Int {
        blocks.reduce(0) { sum, block in
            switch block {
            case .text(let t): return sum + estimate(t)
            case .thinking(let t): return sum + estimate(t)
            case .image: return sum + 1_600
            case .toolUse(let use): return sum + 12 + estimate(use.input.compactString)
            case .toolResult(let result): return sum + 8 + estimate(result.content)
            }
        }
    }

    public static func estimate(_ messages: [ChatMessage]) -> Int {
        messages.reduce(0) { $0 + 4 + estimate($1.blocks) }
    }

    private static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3000...0x303F, 0x3040...0x30FF, 0x3400...0x4DBF,
             0x4E00...0x9FFF, 0xAC00...0xD7AF, 0xF900...0xFAFF,
             0xFF00...0xFFEF, 0x20000...0x2FA1F:
            return true
        default:
            return false
        }
    }
}

// MARK: - 统计

public struct ContextStats: Sendable, Hashable {
    public var estimatedTokens: Int
    public var budgetTokens: Int
    public var messageCount: Int
    public var compacted: Bool
    public var summaryCount: Int
    public var calibratedRatio: Double

    public var usageRatio: Double {
        guard budgetTokens > 0 else { return 0 }
        return min(1, Double(estimatedTokens) / Double(budgetTokens))
    }
}

// MARK: - 压缩引擎（s08）

/// 四步压缩：budget -> snip -> microcompact -> summarize。
/// 关键不变量：tool_use 与 tool_result 必须成对保留，否则 API 直接 400。
public actor ContextEngine {
    public typealias Summarizer = @Sendable (_ messages: [ChatMessage], _ previousSummary: String?) async throws -> String

    private let config: AgentConfig
    private let summarizer: Summarizer?

    /// 用真实 usage 校准估算比例（输入 token / 估算 token）
    private var calibration: Double = 1.0

    public init(config: AgentConfig, summarizer: Summarizer? = nil) {
        self.config = config
        self.summarizer = summarizer
    }

    public func calibrate(estimated: Int, actualInputTokens: Int) {
        guard estimated > 0, actualInputTokens > 0 else { return }
        let sample = Double(actualInputTokens) / Double(estimated)
        calibration = calibration * 0.7 + sample * 0.3
    }

    public func prepare(system: String, messages: [ChatMessage]) async -> (messages: [ChatMessage], stats: ContextStats) {
        let budget = max(4_000, config.contextWindow - config.maxTokens - TokenEstimator.estimate(system) - 1_500)
        var working = messages
        var compacted = false

        func stats(_ list: [ChatMessage], _ didCompact: Bool) -> ContextStats {
            let estimated = Int(Double(TokenEstimator.estimate(list)) * calibration)
            return ContextStats(estimatedTokens: estimated,
                                budgetTokens: budget,
                                messageCount: list.count,
                                compacted: didCompact,
                                summaryCount: list.filter(\.isCompactionSummary).count,
                                calibratedRatio: calibration)
        }

        var current = stats(working, false)
        if current.estimatedTokens <= Int(Double(budget) * config.compactThreshold) {
            return (working, current)
        }

        // 第 1 步：snip —— 旧工具结果换成一句话
        working = snipToolResults(working, keepRecent: 6, maxChars: 600)
        compacted = true
        current = stats(working, true)
        if current.estimatedTokens <= Int(Double(budget) * config.compactThreshold) {
            return (working, current)
        }

        // 第 2 步：microcompact —— 截断超长输出 + 去重
        working = microCompact(working, keepRecent: 4, maxChars: 4_000)
        current = stats(working, true)
        if current.estimatedTokens <= Int(Double(budget) * 0.95) {
            return (working, current)
        }

        // 第 3 步：summarize —— 把最老的一半交给模型压缩
        if let summarizer,
           let split = safeSplitIndex(working, keepRecentTurns: 4), split > 0 {
            let prefix = Array(working[..<split])
            let rest = Array(working[split...])
            let previous = prefix.last(where: \.isCompactionSummary)?.plainText
            if let summary = try? await summarizer(prefix, previous) {
                let summaryMessage = ChatMessage(
                    role: .user,
                    blocks: [.text("【此前对话摘要，供你继续任务，不要向用户复述】\n\(summary)")],
                    isCompactionSummary: true)
                working = [summaryMessage] + rest
                compacted = true
                current = stats(working, true)
            }
        }

        // 第 4 步：兜底硬截断（极少走到）
        if current.estimatedTokens > budget {
            working = hardTrim(working, budget: Int(Double(budget) * 0.9))
            current = stats(working, true)
        }
        return (working, current)
    }

    // MARK: - 步骤实现

    private func snipToolResults(_ messages: [ChatMessage], keepRecent: Int, maxChars: Int) -> [ChatMessage] {
        let cutoff = max(0, messages.count - keepRecent)
        return messages.enumerated().map { index, message in
            guard index < cutoff else { return message }
            var copy = message
            copy.blocks = message.blocks.map { block in
                guard case .toolResult(var result) = block, result.content.count > maxChars else { return block }
                result.content = "[" + String(result.content.prefix(maxChars)) + " …已省略 \(result.content.count - maxChars) 字]"
                return .toolResult(result)
            }
            return copy
        }
    }

    private func microCompact(_ messages: [ChatMessage], keepRecent: Int, maxChars: Int) -> [ChatMessage] {
        let cutoff = max(0, messages.count - keepRecent)
        var seenHashes: [Int: String] = [:]
        return messages.enumerated().map { index, message in
            var copy = message
            copy.blocks = message.blocks.map { block in
                guard case .toolResult(var result) = block else { return block }
                let hash = result.content.hashValue
                if index < cutoff, let firstID = seenHashes[hash], firstID != result.toolUseID {
                    result.content = "[与 \(firstID) 的输出重复，已省略]"
                    return .toolResult(result)
                }
                seenHashes[hash] = result.toolUseID
                if index < cutoff, result.content.count > maxChars {
                    result.content = String(result.content.prefix(maxChars)) + " …[截断]"
                }
                return .toolResult(result)
            }
            return copy
        }
    }

    /// 找一条可以安全切分的位置：切完之后的第一个消息不能是 tool_result，
    /// 否则会留下没有对应 tool_use 的孤儿结果。
    private func safeSplitIndex(_ messages: [ChatMessage], keepRecentTurns: Int) -> Int? {
        var index = max(0, messages.count - keepRecentTurns * 2)
        while index > 0 {
            let firstKept = messages[index]
            let hasToolResult = firstKept.blocks.contains { if case .toolResult = $0 { return true }; return false }
            if !hasToolResult { return index }
            index -= 1
        }
        return nil
    }

    private func hardTrim(_ messages: [ChatMessage], budget: Int) -> [ChatMessage] {
        var result = messages
        while TokenEstimator.estimate(result) > budget, result.count > 2 {
            // 从最老的、非 tool_result 的消息开始丢
            if result[0].blocks.contains(where: { if case .toolResult = $0 { return true }; return false }) {
                result.removeFirst()
            } else {
                result.removeFirst()
            }
        }
        return result
    }
}
