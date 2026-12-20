import Foundation

/// A configured model backend kind in Settings → Providers.
/// `agy` / Antigravity CLI is intentionally excluded per Google's Antigravity ToS; Google Gemini is accessed via its API.
public enum ProviderKind: String, Codable, Sendable, CaseIterable {
    case appleIntelligence = "apple"
    case gemini = "gemini"
    case anthropic = "anthropic"
    case openAI = "openai"
    case customOpenAI = "custom_openai"
    case claudeCLI = "claude_cli"
    case codexCLI = "codex_cli"
    case piCLI = "pi_cli"

    public enum Group: String, Sendable, CaseIterable {
        case builtIn
        case directHTTP
        case cliHarness

        public var title: String {
            switch self {
            case .builtIn: return "Built-in"
            case .directHTTP: return "Direct API & Local HTTP"
            case .cliHarness: return "CLI Harnesses · ~1.5–4s startup"
            }
        }
    }

    public var group: Group {
        switch self {
        case .appleIntelligence: return .builtIn
        case .gemini, .anthropic, .openAI, .customOpenAI: return .directHTTP
        case .claudeCLI, .codexCLI, .piCLI: return .cliHarness
        }
    }

    public var isCLIHarness: Bool { group == .cliHarness }
    public var isHTTP: Bool { group == .directHTTP }

    /// The HTTP wire format for direct API / local HTTP providers, or nil for Apple Intelligence and CLI harnesses.
    public var remoteFormat: RemoteModelConfiguration.Format? {
        switch self {
        case .gemini, .openAI, .customOpenAI: return .openAICompatible
        case .anthropic: return .anthropic
        case .appleIntelligence, .claudeCLI, .codexCLI, .piCLI: return nil
        }
    }

    public var usesAPIKey: Bool { isHTTP }
    public var requiresAPIKey: Bool { self == .gemini || self == .anthropic || self == .openAI }

    public var defaultDisplayName: String {
        switch self {
        case .appleIntelligence: return "Apple Intelligence"
        case .gemini: return "Google Gemini"
        case .anthropic: return "Anthropic"
        case .openAI: return "OpenAI"
        case .customOpenAI: return "Custom endpoint"
        case .claudeCLI: return "Claude CLI"
        case .codexCLI: return "Codex CLI"
        case .piCLI: return "Pi CLI"
        }
    }

    public var defaultEndpoint: String {
        switch self {
        case .gemini: return "https://generativelanguage.googleapis.com/v1beta/openai"
        case .anthropic: return "https://api.anthropic.com/v1"
        case .openAI: return "https://api.openai.com/v1"
        case .customOpenAI: return "http://localhost:11434/v1"
        case .appleIntelligence, .claudeCLI, .codexCLI, .piCLI: return ""
        }
    }

    public var defaultModel: String {
        switch self {
        case .gemini: return "gemini-3.1-flash-lite"
        case .anthropic: return "claude-haiku-4-5"
        case .openAI: return "gpt-4.1-mini"
        case .customOpenAI: return "llama3.2"
        case .appleIntelligence, .claudeCLI, .codexCLI, .piCLI: return ""
        }
    }

    public var cliBinaryName: String? {
        switch self {
        case .claudeCLI: return "claude"
        case .codexCLI: return "codex"
        case .piCLI: return "pi"
        default: return nil
        }
    }

    public var cliCommandTag: String? {
        switch self {
        case .claudeCLI: return "claude -p"
        case .codexCLI: return "codex exec"
        case .piCLI: return "pi -p"
        default: return nil
        }
    }
}

/// One provider row in the Providers catalog. Keys live in `ModelKeyStore` (Keychain), never here.
public struct ProviderEntry: Codable, Sendable, Equatable, Identifiable {
    public static let appleID = "apple"
    public static let geminiID = "gemini"
    public static let anthropicID = "anthropic"
    public static let openAIID = "openai"
    public static let claudeCLIID = "claude-cli"
    public static let codexCLIID = "codex-cli"
    public static let piCLIID = "pi-cli"

    public let id: String
    public let kind: ProviderKind
    public var name: String
    public var enabled: Bool
    public var endpoint: String
    public var model: String
    /// Preserves an Anthropic-format custom proxy if migrated from legacy single-slot settings.
    public var formatOverride: RemoteModelConfiguration.Format?
    /// Legacy Keychain account (`"openai"` or `"anthropic"`) carried over during one-time migration.
    /// Cleared once the user saves or removes the key under `id`.
    public var legacyKeyAccount: String?

    public init(id: String, kind: ProviderKind, name: String? = nil, enabled: Bool,
                endpoint: String? = nil, model: String? = nil,
                formatOverride: RemoteModelConfiguration.Format? = nil,
                legacyKeyAccount: String? = nil) {
        self.id = id
        self.kind = kind
        self.name = name ?? kind.defaultDisplayName
        self.enabled = kind == .appleIntelligence ? true : enabled
        self.endpoint = endpoint ?? kind.defaultEndpoint
        self.model = model ?? kind.defaultModel
        self.formatOverride = formatOverride
        self.legacyKeyAccount = legacyKeyAccount
    }

    public var effectiveFormat: RemoteModelConfiguration.Format? {
        formatOverride ?? kind.remoteFormat
    }

    /// Valid HTTP request configuration, or nil if this entry is non-HTTP or incomplete/unsafe.
    public var remoteConfiguration: RemoteModelConfiguration? {
        guard let format = effectiveFormat else { return nil }
        return RemoteModelConfiguration(format: format, endpoint: endpoint, model: model)
    }

    /// True when requests stay strictly on this Mac (Apple Intelligence or loopback HTTP server).
    public var isOnDevice: Bool {
        switch kind {
        case .appleIntelligence: return true
        case .gemini, .anthropic, .openAI, .customOpenAI:
            return remoteConfiguration?.isOnDevice ?? false
        case .claudeCLI, .codexCLI, .piCLI:
            return false
        }
    }

    public var trimmedName: String {
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? kind.defaultDisplayName : cleaned
    }

    public var trimmedModel: String {
        model.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Concise display label used in routing menus and status rows.
    public var routingLabel: String {
        if kind == .appleIntelligence { return "Apple Intelligence (On-device)" }
        if !trimmedModel.isEmpty { return "\(trimmedName) · \(trimmedModel)" }
        return trimmedName
    }

    /// Compact model identifier reported in `jot status` and `jot notes`.
    public var statusDisplayName: String {
        if kind == .appleIntelligence { return "Apple on-device" }
        if !trimmedModel.isEmpty { return trimmedModel }
        return trimmedName
    }

    /// Host (and port if present) for compact local HTTP status badges, e.g. `localhost:8000`.
    public var endpointHostSummary: String? {
        guard kind.isHTTP, let url = remoteConfiguration?.requestURL, let host = url.host else { return nil }
        if let port = url.port { return "\(host):\(port)" }
        return host
    }

    public var isCustom: Bool { kind == .customOpenAI }

    public static func makeCustom(id: String = "custom-\(UUID().uuidString.prefix(8).lowercased())",
                                  name: String = "Local HTTP",
                                  endpoint: String = "http://localhost:11434/v1",
                                  model: String = "llama3.2",
                                  enabled: Bool = true,
                                  formatOverride: RemoteModelConfiguration.Format? = nil,
                                  legacyKeyAccount: String? = nil) -> ProviderEntry {
        ProviderEntry(id: id, kind: .customOpenAI, name: name, enabled: enabled,
                      endpoint: endpoint, model: model,
                      formatOverride: formatOverride, legacyKeyAccount: legacyKeyAccount)
    }
}

/// The complete ordered set of providers configured in Settings → Providers.
public struct ProviderCatalog: Codable, Sendable, Equatable {
    public var entries: [ProviderEntry]

    public init(entries: [ProviderEntry]) {
        self.entries = entries
    }

    public static let `default` = ProviderCatalog(entries: [
        ProviderEntry(id: ProviderEntry.appleID, kind: .appleIntelligence, enabled: true),
        ProviderEntry(id: ProviderEntry.geminiID, kind: .gemini, enabled: false),
        ProviderEntry(id: ProviderEntry.anthropicID, kind: .anthropic, enabled: false),
        ProviderEntry(id: ProviderEntry.openAIID, kind: .openAI, enabled: false),
        ProviderEntry(id: ProviderEntry.claudeCLIID, kind: .claudeCLI, enabled: false),
        ProviderEntry(id: ProviderEntry.codexCLIID, kind: .codexCLI, enabled: false),
        ProviderEntry(id: ProviderEntry.piCLIID, kind: .piCLI, enabled: false),
    ])

    /// Ensures every canonical built-in entry exists in stable order while keeping all custom endpoints.
    public func normalized() -> ProviderCatalog {
        var byID: [String: ProviderEntry] = [:]
        var customEntries: [ProviderEntry] = []
        for var entry in entries {
            if entry.kind == .appleIntelligence { entry.enabled = true }
            if entry.isCustom {
                customEntries.append(entry)
            } else if byID[entry.id] == nil {
                byID[entry.id] = entry
            }
        }
        var ordered: [ProviderEntry] = []
        for fallback in Self.default.entries {
            if fallback.kind == .claudeCLI {
                ordered.append(contentsOf: customEntries)
            }
            ordered.append(byID[fallback.id] ?? fallback)
        }
        return ProviderCatalog(entries: ordered)
    }

    public func entry(id: String) -> ProviderEntry? {
        entries.first { $0.id == id }
    }

    public mutating func upsert(_ entry: ProviderEntry) {
        if let index = entries.firstIndex(where: { $0.id == entry.id }) {
            entries[index] = entry
        } else if entry.isCustom, let cliIndex = entries.firstIndex(where: { $0.kind.isCLIHarness }) {
            entries.insert(entry, at: cliIndex)
        } else {
            entries.append(entry)
        }
        entries = normalized().entries
    }

    public mutating func removeCustom(id: String) {
        entries.removeAll { $0.id == id && $0.isCustom }
    }

    public func entries(in group: ProviderKind.Group) -> [ProviderEntry] {
        entries.filter { $0.kind.group == group }
    }

    public func encodedJSON() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(normalized()), let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }

    public static func decoded(from json: String) -> ProviderCatalog {
        let trimmed = json.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != "{}", let data = trimmed.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(ProviderCatalog.self, from: data) else {
            return .default
        }
        return decoded.normalized()
    }
}

extension RemoteModelConfiguration.Format: Codable {}
