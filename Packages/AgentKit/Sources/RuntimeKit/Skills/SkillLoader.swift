import Foundation
import AgentCore

// MARK: - 技能（s07）

public struct Skill: Codable, Sendable, Identifiable, Hashable {
    public var id: String { slug }
    public var slug: String
    public var name: String
    public var description: String
    public var whenToUse: String?
    public var allowedTools: [String]
    public var body: String
    public var path: String
    public var isBuiltin: Bool
}

/// 只把「名称 + 一句话」放进系统提示词；模型需要时再 `use_skill` 展开全文。
/// 这就是渐进披露：100 个技能也不会撑爆上下文。
public actor SkillLoader {
    private let roots: [URL]
    private var skills: [Skill] = []
    private var loaded = false

    public init(roots: [URL]) {
        self.roots = roots
    }

    private func ensureLoaded() {
        guard !loaded else { return }
        loaded = true
        for root in roots {
            skills.append(contentsOf: load(from: root))
        }
        // 同名技能，用户目录覆盖内置
        var bySlug: [String: Skill] = [:]
        for skill in skills { bySlug[skill.slug] = skill }
        skills = bySlug.values.sorted { $0.slug < $1.slug }
    }

    private func load(from root: URL) -> [Skill] {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey]) else {
            return []
        }
        return dirs.compactMap { dir -> Skill? in
            let file = dir.appendingPathComponent("SKILL.md")
            guard fm.fileExists(atPath: file.path),
                  let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
            return parse(text, slug: dir.lastPathComponent,
                         path: file.path, builtin: !root.path.contains("/Documents/"))
        }
    }

    private func parse(_ text: String, slug: String, path: String, builtin: Bool) -> Skill {
        var name = slug
        var description = ""
        var whenToUse: String?
        var allowed: [String] = []
        var body = text

        if text.hasPrefix("---") {
            let parts = text.components(separatedBy: "---")
            if parts.count >= 3 {
                let frontmatter = parts[1]
                body = parts.dropFirst(2).joined(separator: "---")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                for line in frontmatter.split(separator: "\n") {
                    let pair = line.split(separator: ":", maxSplits: 1)
                    guard pair.count == 2 else { continue }
                    let key = pair[0].trimmingCharacters(in: .whitespaces)
                    let value = pair[1].trimmingCharacters(in: .whitespaces)
                    switch key {
                    case "name": name = value
                    case "description": description = value
                    case "when_to_use", "whenToUse": whenToUse = value
                    case "allowed-tools", "allowed_tools":
                        allowed = value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                    default: break
                    }
                }
            }
        }
        return Skill(slug: slug, name: name, description: description, whenToUse: whenToUse,
                     allowedTools: allowed, body: body, path: path, isBuiltin: builtin)
    }

    public func all() -> [Skill] {
        ensureLoaded()
        return skills
    }

    public func summaries() -> [SkillSummary] {
        ensureLoaded()
        return skills.map { SkillSummary(name: $0.slug, description: $0.description, whenToUse: $0.whenToUse) }
    }

    public func body(for name: String) -> Skill? {
        ensureLoaded()
        let needle = name.lowercased()
        return skills.first { $0.slug.lowercased() == needle || $0.name.lowercased() == needle }
    }
}

// MARK: - 工具

public struct SkillListTool: Tool {
    private let loader: SkillLoader
    public init(loader: SkillLoader) { self.loader = loader }

    public var spec: ToolSpec {
        ToolSpec(name: "skill_list", description: "列出可用技能（名称 + 用途）。",
                 inputSchema: Schema.object([:]))
    }

    public func call(_ input: JSONValue, context: ToolContext) async throws -> ToolOutput {
        let skills = await loader.all()
        guard !skills.isEmpty else { return .ok("没有安装技能。") }
        return .ok(skills.map { "- \($0.slug): \($0.description)" }.joined(separator: "\n"))
    }
}

public struct UseSkillTool: Tool {
    private let loader: SkillLoader
    public init(loader: SkillLoader) { self.loader = loader }

    public var spec: ToolSpec {
        ToolSpec(name: "use_skill",
                 description: "加载某个技能的完整说明，然后严格按说明执行。使用前先调用，不要凭记忆猜技能内容。",
                 inputSchema: Schema.object([
                    "name": Schema.string("技能 slug"),
                 ], required: ["name"]))
    }

    private struct Input: Decodable { var name: String }

    public func call(_ input: JSONValue, context: ToolContext) async throws -> ToolOutput {
        let parsed = try input.decode(Input.self)
        guard let skill = await loader.body(for: parsed.name) else {
            let available = await loader.all().map(\.slug).joined(separator: ", ")
            throw ToolError.notFound("技能 \(parsed.name)，可用：\(available)")
        }
        return .ok("""
        <skill name="\(skill.slug)">
        \(skill.body)
        </skill>
        以上是技能说明。按它执行；如与用户请求冲突，以用户为准。
        """)
    }
}
