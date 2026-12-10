import Foundation
import AgentCore

#if canImport(UIKit) && canImport(Vision)
import UIKit
import Vision
#endif

/// 视觉工具：OCR 与图片描述（在设备上跑，图片不出设备）。
public struct VisionTools {
    public init() {}

    public var tools: [AnyTool] { [AnyTool(OCRImage())] }

    struct OCRImage: Tool {
        var spec: ToolSpec {
            ToolSpec(name: "ocr_image",
                     description: "识别图片中的文字（中/英）。图片路径相对工作区。",
                     inputSchema: Schema.object([
                        "path": Schema.string("图片相对路径"),
                        "languages": Schema.array("识别语言，默认 zh-Hans/en-US",
                                                  of: Schema.string("BCP-47 语言码")),
                     ], required: ["path"]))
        }
        struct Input: Decodable { var path: String; var languages: [String]? }

        func call(_ input: JSONValue, context: ToolContext) async throws -> ToolOutput {
            let parsed = try input.decode(Input.self)
            #if canImport(UIKit) && canImport(Vision)
            let url = try context.workspace.resolve(parsed.path)
            guard let image = UIImage(contentsOfFile: url.path), let cgImage = image.cgImage else {
                throw ToolError.invalidInput("无法读取图片")
            }
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            request.recognitionLanguages = parsed.languages ?? ["zh-Hans", "en-US"]

            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            try handler.perform([request])
            let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
            guard !lines.isEmpty else { return .ok("图片中没有识别到文字。") }
            return .ok("识别到 \(lines.count) 行：\n" + lines.prefix(200).joined(separator: "\n"))
            #else
            return .error("当前平台不支持")
            #endif
        }
    }
}
