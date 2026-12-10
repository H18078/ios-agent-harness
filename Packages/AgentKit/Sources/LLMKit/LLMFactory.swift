import Foundation
import AgentCore

// MARK: - 供应商配置

public enum ProviderKind: String, Codable, Sendable, CaseIterable, Identifiable {
    case anthropic
    case openAICompatible

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .anthropic: return "Anthropic"
        case .openAICompatible: return "OpenAI 兼容"
        }
    }

    public var defaultBaseURL: String {
        switch self {
        case .anthropic: return "https://api.anthropic.com"
        case .openAICompatible: return "https://api.openai.com/v1"
        }
    }

    public var defaultModel: String {
        switch self {
        case .anthropic: return "claude-sonnet-4-5"
        case .openAICompatible: return "gpt-4.1"
        }
    }
}

public struct ProviderConfiguration: Codable, Sendable, Equatable {
    public var kind: ProviderKind
    public var baseURL: String
    public var model: String
    public var extraHeaders: [String: String]

    public init(kind: ProviderKind = .anthropic, baseURL: String = "", model: String = "",
                extraHeaders: [String: String] = [:]) {
        self.kind = kind
        self.baseURL = baseURL.isEmpty ? kind.defaultBaseURL : baseURL
        self.model = model.isEmpty ? kind.defaultModel : model
        self.extraHeaders = extraHeaders
    }
}

public enum LLMFactory {
    public static func make(configuration: ProviderConfiguration, apiKey: String) throws -> any LLMProvider {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty || configuration.kind == .openAICompatible else {
            throw LLMError.missingAPIKey
        }
        guard let url = URL(string: configuration.baseURL), url.scheme != nil else {
            throw LLMError.invalidURL(configuration.baseURL)
        }
        switch configuration.kind {
        case .anthropic:
            return AnthropicProvider(apiKey: trimmedKey, baseURL: url)
        case .openAICompatible:
            return OpenAICompatibleProvider(apiKey: trimmedKey, baseURL: url,
                                            extraHeaders: configuration.extraHeaders)
        }
    }
}
