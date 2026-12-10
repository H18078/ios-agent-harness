import Foundation
import AgentCore

// MARK: - 文件工具（全部限制在 Workspace 内）

public struct FileTools {
    public init() {}

    public var tools: [AnyTool] {
        [AnyTool(ListFiles()), AnyTool(ReadFile()), AnyTool(WriteFile()), AnyTool(EditFile())]
    }

    struct ListFiles: Tool {
        var spec: ToolSpec {
            ToolSpec(name: "list_files",
                     description: "列出工作区目录内容（递归一层）。路径相对工作区，默认根目录。",
                     inputSchema: Schema.object([
                        "path": Schema.string("相对路径，默认 ."),
                     ]))
        }
        struct Input: Decodable { var path: String? }

        func call(_ input: JSONValue, context: ToolContext) async throws -> ToolOutput {
            let parsed = try input.decode(Input.self)
            let url = try context.workspace.resolve(parsed.path ?? ".", mustExist: true)
            let fm = FileManager.default
            let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey]
            let items = try fm.contentsOfDirectory(at: url, includingPropertiesForKeys: keys)
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            guard !items.isEmpty else { return .ok("目录为空。") }
            let lines = items.prefix(200).map { item -> String in
                let values = try? item.resourceValues(forKeys: Set(keys))
                let isDir = values?.isDirectory == true
                let size = values?.fileSize ?? 0
                return (isDir ? "[dir] " : "[file] ") + context.workspace.displayPath(item)
                    + (isDir ? "" : " (\(size) B)")
            }
            return .ok(lines.joined(separator: "\n"))
        }
    }

    struct ReadFile: Tool {
        var spec: ToolSpec {
            ToolSpec(name: "read_file",
                     description: "读取工作区内的文本文件。大文件请用 offset/limit 分段读。",
                     inputSchema: Schema.object([
                        "path": Schema.string("相对路径"),
                        "offset": Schema.integer("起始行，从 1 开始"),
                        "limit": Schema.integer("最多读取行数，默认 400"),
                     ], required: ["path"]))
        }
        struct Input: Decodable { var path: String; var offset: Int?; var limit: Int? }

        func call(_ input: JSONValue, context: ToolContext) async throws -> ToolOutput {
            let parsed = try input.decode(Input.self)
            let url = try context.workspace.resolve(parsed.path)
            let text = try String(contentsOf: url, encoding: .utf8)
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            let start = max(0, (parsed.offset ?? 1) - 1)
            let limit = min(parsed.limit ?? 400, 1_500)
            guard start < lines.count else { return .ok("（超出文件末尾，共 \(lines.count) 行）") }
            let end = min(lines.count, start + limit)
            var output = lines[start..<end].enumerated().map { "\(start + $0.offset + 1)\t\($0.element)" }
                .joined(separator: "\n")
            if end < lines.count { output += "\n…（共 \(lines.count) 行，用 offset=\(end + 1) 继续）" }
            return .ok(output)
        }
    }

    struct WriteFile: Tool {
        var spec: ToolSpec {
            ToolSpec(name: "write_file",
                     description: "在工作区创建或覆盖文件。目录会自动创建。",
                     inputSchema: Schema.object([
                        "path": Schema.string("相对路径"),
                        "content": Schema.string("完整内容"),
                     ], required: ["path", "content"]))
        }
        struct Input: Decodable { var path: String; var content: String }

        func call(_ input: JSONValue, context: ToolContext) async throws -> ToolOutput {
            let parsed = try input.decode(Input.self)
            let url = try context.workspace.resolve(parsed.path, mustExist: false)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try parsed.content.write(to: url, atomically: true, encoding: .utf8)
            return .ok("已写入 \(context.workspace.displayPath(url))（\(parsed.content.count) 字）")
        }
    }

    struct EditFile: Tool {
        var spec: ToolSpec {
            ToolSpec(name: "edit_file",
                     description: "在文件中做精确字符串替换。old_string 必须唯一，否则会失败。",
                     inputSchema: Schema.object([
                        "path": Schema.string("相对路径"),
                        "old_string": Schema.string("要替换的原文（含缩进）"),
                        "new_string": Schema.string("替换后的文本"),
                     ], required: ["path", "old_string", "new_string"]))
        }
        struct Input: Decodable { var path: String; var old_string: String; var new_string: String }

        func call(_ input: JSONValue, context: ToolContext) async throws -> ToolOutput {
            let parsed = try input.decode(Input.self)
            let url = try context.workspace.resolve(parsed.path)
            let text = try String(contentsOf: url, encoding: .utf8)
            let occurrences = text.components(separatedBy: parsed.old_string).count - 1
            guard occurrences == 1 else {
                throw ToolError.invalidInput("old_string 出现 \(occurrences) 次，必须恰好 1 次")
            }
            let updated = text.replacingOccurrences(of: parsed.old_string, with: parsed.new_string)
            try updated.write(to: url, atomically: true, encoding: .utf8)
            return .ok("已修改 \(context.workspace.displayPath(url))")
        }
    }
}
