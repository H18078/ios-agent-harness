import Foundation
import AgentCore

// MARK: - Workflow（s16）

/// 把「模型自己决定下一步」换成「脚本决定下一步」。适合可重复、需要审计的流程。
/// 每一步都写入 journal，App 被杀后可从断点续跑。
public struct Workflow: Codable, Sendable, Identifiable, Hashable {
    public var id: UUID
    public var name: String
    public var steps: [WorkflowStep]

    public init(id: UUID = UUID(), name: String, steps: [WorkflowStep]) {
        self.id = id
        self.name = name
        self.steps = steps
    }
}

public indirect enum WorkflowStep: Codable, Sendable, Hashable {
    /// 调用工具，输出存进变量
    case tool(name: String, input: JSONValue, saveAs: String?)
    /// 调一次模型，输出存进变量
    case llm(prompt: String, saveAs: String?)
    /// 并行分支
    case parallel([WorkflowStep])
    /// 变量包含某段文字时走 then
    case branch(variable: String, contains: String, then: [WorkflowStep], otherwise: [WorkflowStep])
    /// 固定等待
    case wait(seconds: Double)
}

public struct WorkflowRunResult: Sendable {
    public var variables: [String: String]
    public var completedStepIDs: [String]
    public var isFinished: Bool
}

public actor WorkflowRuntime {
    public typealias ToolExecutor = @Sendable (String, JSONValue, ToolContext) async throws -> String
    public typealias LLMExecutor = @Sendable (String) async throws -> String

    private let toolExecutor: ToolExecutor
    private let llmExecutor: LLMExecutor
    private let journal: RunJournaling?
    private let runID: UUID

    private var variables: [String: String] = [:]
    private var completed: Set<String> = []

    public init(runID: UUID = UUID(), journal: RunJournaling? = nil,
                toolExecutor: @escaping ToolExecutor,
                llmExecutor: @escaping LLMExecutor) {
        self.runID = runID
        self.journal = journal
        self.toolExecutor = toolExecutor
        self.llmExecutor = llmExecutor
    }

    public func run(_ workflow: Workflow, context: ToolContext,
                    resumeVariables: [String: String] = [:],
                    resumeCompleted: [String] = []) async throws -> WorkflowRunResult {
        variables = resumeVariables
        completed = Set(resumeCompleted)

        for (index, step) in workflow.steps.enumerated() {
            try Task.checkCancellation()
            let path = "\(index)"
            if completed.contains(path) { continue }
            try await execute(step, path: path, context: context)
            completed.insert(path)
            await journal?.record(runID: runID, kind: "workflow.step",
                                  detail: "\(workflow.name)#\(path) done")
        }
        return WorkflowRunResult(variables: variables, completedStepIDs: Array(completed),
                                 isFinished: true)
    }

    private func execute(_ step: WorkflowStep, path: String, context: ToolContext) async throws {
        switch step {
        case .tool(let name, let input, let saveAs):
            // 变量插值：{{var}}
            let resolved = interpolate(input)
            let output = try await toolExecutor(name, resolved, context)
            if let key = saveAs { variables[key] = output }

        case .llm(let prompt, let saveAs):
            let output = try await llmExecutor(interpolate(prompt))
            if let key = saveAs { variables[key] = output }

        case .parallel(let steps):
            try await withThrowingTaskGroup(of: Void.self) { group in
                for (offset, child) in steps.enumerated() {
                    group.addTask {
                        try await self.execute(child, path: "\(path).\(offset)", context: context)
                    }
                }
                try await group.waitForAll()
            }

        case .branch(let variable, let needle, let thenSteps, let otherwise):
            let value = variables[variable] ?? ""
            let branch = value.contains(needle) ? thenSteps : otherwise
            for (offset, child) in branch.enumerated() {
                try await execute(child, path: "\(path).\(offset)", context: context)
            }

        case .wait(let seconds):
            try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
        }
    }

    private func interpolate(_ value: JSONValue) -> JSONValue {
        switch value {
        case .string(let text): return .string(interpolate(text))
        case .array(let items): return .array(items.map(interpolate))
        case .object(let dict): return .object(dict.mapValues(interpolate))
        default: return value
        }
    }

    private func interpolate(_ text: String) -> String {
        var result = text
        for (key, value) in variables {
            result = result.replacingOccurrences(of: "{{\(key)}}", with: value)
        }
        return result
    }
}
