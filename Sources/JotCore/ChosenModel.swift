import Foundation

/// The model one feature uses, resolved dynamically from `JotSettings` on each request so changes in Settings → Providers
/// or `jot settings` apply immediately without rebuilding owners.
public struct ChosenModel: GenerationProvider {
    public enum Feature: String, Sendable, CaseIterable, Identifiable {
        case cleanup, typoFix, suggestions, notes

        public var id: String { rawValue }

        public var routeKey: String {
            switch self {
            case .cleanup: return JotSettings.routeCleanup
            case .typoFix: return JotSettings.routeTypoFix
            case .suggestions: return JotSettings.routeSuggestions
            case .notes: return JotSettings.routeNotes
            }
        }

        public var title: String {
            switch self {
            case .cleanup: return "Dictation & live cleanup"
            case .typoFix: return "Fix typos"
            case .suggestions: return "Double-tap suggestions"
            case .notes: return "Session & meeting notes"
            }
        }

        /// CLI harnesses pay ~1.5–4 s process startup per call and are gated off live cleanup and inline typo fixes.
        public var allowsCLIHarness: Bool {
            switch self {
            case .cleanup, .typoFix: return false
            case .suggestions, .notes: return true
            }
        }
    }

    /// Returned when a non-Apple route points to an unconfigured, disabled, or gated provider.
    private struct UnconfiguredProvider: GenerationProvider {
        var availability: CleanupAvailability { .notConfigured }
        var isOnDevice: Bool { false }
        func generate(_ request: ModelRequest) async throws -> String {
            throw ModelUnavailable(reason: CleanupAvailability.notConfigured.rawValue)
        }
        func generateTexts(_ request: ModelRequest) async throws -> [String] {
            throw ModelUnavailable(reason: CleanupAvailability.notConfigured.rawValue)
        }
    }

    public let feature: Feature
    private let settings: JotSettings
    private let apple: any GenerationProvider
    private let key: @Sendable (ProviderEntry) -> String?
    private let cliBinary: @Sendable (ProviderKind) -> String?
    private let cliRunner: CLIHarnessProvider.Runner?

    public init(_ feature: Feature,
                settings: JotSettings = .standard,
                apple: any GenerationProvider = AppleIntelligenceProvider(),
                key: @escaping @Sendable (ProviderEntry) -> String? = { ModelKeyStore.key(for: $0) },
                cliBinary: @escaping @Sendable (ProviderKind) -> String? = { CLIHarnessLocator.locate($0) },
                cliRunner: CLIHarnessProvider.Runner? = nil) {
        self.feature = feature
        self.settings = settings
        self.apple = apple
        self.key = key
        self.cliBinary = cliBinary
        self.cliRunner = cliRunner
    }

    /// The provider ID saved for this feature (`"apple"` by default).
    public var selectedProviderID: String { settings.route(for: feature) }

    /// The matching provider entry in the catalog, or nil if the saved route points to a deleted provider.
    public var selectedEntry: ProviderEntry? { settings.providerCatalog.entry(id: selectedProviderID) }

    /// True when this feature routes to a provider other than Apple Intelligence.
    public var usesCustomModel: Bool { selectedProviderID != ProviderEntry.appleID }

    /// The model's name as `jot status` and `jot notes` report it.
    public var displayName: String {
        guard usesCustomModel else { return "Apple on-device" }
        return selectedEntry?.statusDisplayName ?? selectedProviderID
    }

    /// The provider for a request made now.
    public var current: any GenerationProvider {
        guard usesCustomModel else { return apple }
        guard let entry = selectedEntry, entry.enabled else { return UnconfiguredProvider() }
        switch entry.kind {
        case .appleIntelligence:
            return apple
        case .gemini, .anthropic, .openAI, .customOpenAI:
            let configuration = entry.remoteConfiguration
            let keyReader = key
            return RemoteModelProvider(configuration: configuration, key: { keyReader(entry) })
        case .claudeCLI, .codexCLI, .piCLI:
            guard feature.allowsCLIHarness else { return UnconfiguredProvider() }
            return CLIHarnessProvider(kind: entry.kind, model: entry.model, binaryPath: cliBinary(entry.kind), runner: cliRunner)
        }
    }

    public var availability: CleanupAvailability { current.availability }

    /// `apple` replaces Apple Intelligence's own availability, as the recovery harness injects it; other providers report their own.
    public func availability(orApple apple: @autoclosure () -> CleanupAvailability) -> CleanupAvailability {
        usesCustomModel ? current.availability : apple()
    }

    public var isOnDevice: Bool { current.isOnDevice }
    public func generate(_ request: ModelRequest) async throws -> String { try await current.generate(request) }
    public func generateTexts(_ request: ModelRequest) async throws -> [String] { try await current.generateTexts(request) }
}
