import Foundation
import Observation
import Security
import AgentCore
import LLMKit
import RuntimeKit
import MCPKit

// MARK: - Keychain

enum Keychain {
    private static let service = "com.example.agentapp"

    static func save(_ value: String, for key: String) {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        SecItemDelete(query as CFDictionary)
        guard !value.isEmpty else { return }
        var attributes = query
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(attributes as CFDictionary, nil)
    }

    static func read(_ key: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

// MARK: - 设置

@MainActor
@Observable
final class AppSettings {
    private let defaults = UserDefaults.standard

    var providerKind: ProviderKind {
        didSet { defaults.set(providerKind.rawValue, forKey: "providerKind") }
    }
    var baseURL: String {
        didSet { defaults.set(baseURL, forKey: "baseURL") }
    }
    var model: String {
        didSet { defaults.set(model, forKey: "model") }
    }
    var apiKey: String {
        didSet { Keychain.save(apiKey, for: "llm.apiKey") }
    }
    var searchAPIKey: String {
        didSet { Keychain.save(searchAPIKey, for: "search.apiKey") }
    }
    var maxRounds: Int {
        didSet { defaults.set(maxRounds, forKey: "maxRounds") }
    }
    var contextWindow: Int {
        didSet { defaults.set(contextWindow, forKey: "contextWindow") }
    }
    var maxTokens: Int {
        didSet { defaults.set(maxTokens, forKey: "maxTokens") }
    }
    var customInstructions: String {
        didSet { defaults.set(customInstructions, forKey: "customInstructions") }
    }
    var permissionRules: [PermissionRule] {
        didSet {
            if let data = try? JSONEncoder().encode(permissionRules) {
                defaults.set(data, forKey: "permissionRules")
            }
        }
    }
    var mcpServers: [MCPServerConfig] {
        didSet {
            if let data = try? JSONEncoder().encode(mcpServers) {
                defaults.set(data, forKey: "mcpServers")
            }
        }
    }

    init() {
        let kind = ProviderKind(rawValue: defaults.string(forKey: "providerKind") ?? "") ?? .anthropic
        providerKind = kind
        baseURL = defaults.string(forKey: "baseURL") ?? kind.defaultBaseURL
        model = defaults.string(forKey: "model") ?? kind.defaultModel
        apiKey = Keychain.read("llm.apiKey") ?? ""
        searchAPIKey = Keychain.read("search.apiKey") ?? ""
        let rounds = defaults.integer(forKey: "maxRounds")
        maxRounds = rounds == 0 ? 24 : rounds
        let window = defaults.integer(forKey: "contextWindow")
        contextWindow = window == 0 ? 200_000 : window
        let tokens = defaults.integer(forKey: "maxTokens")
        maxTokens = tokens == 0 ? 4_096 : tokens
        customInstructions = defaults.string(forKey: "customInstructions") ?? ""
        if let data = defaults.data(forKey: "permissionRules"),
           let rules = try? JSONDecoder().decode([PermissionRule].self, from: data) {
            permissionRules = rules
        } else {
            permissionRules = []
        }
        if let data = defaults.data(forKey: "mcpServers"),
           let servers = try? JSONDecoder().decode([MCPServerConfig].self, from: data) {
            mcpServers = servers
        } else {
            mcpServers = []
        }
    }

    var providerConfiguration: ProviderConfiguration {
        ProviderConfiguration(kind: providerKind, baseURL: baseURL, model: model)
    }

    var agentConfig: AgentConfig {
        AgentConfig(model: model, maxRounds: maxRounds, maxTokens: maxTokens,
                    contextWindow: contextWindow, subagentDepthLimit: 2)
    }

    func switchProvider(to kind: ProviderKind) {
        providerKind = kind
        baseURL = kind.defaultBaseURL
        model = kind.defaultModel
    }
}
