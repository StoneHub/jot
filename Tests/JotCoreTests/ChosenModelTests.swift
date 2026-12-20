import XCTest
@testable import JotCore

final class ChosenModelTests: XCTestCase {
    private struct FixedProvider: GenerationProvider {
        var availability: CleanupAvailability { .available }
        var isOnDevice: Bool { true }
        func generate(_ request: ModelRequest) async throws -> String { "apple" }
        func generateTexts(_ request: ModelRequest) async throws -> [String] { ["apple"] }
    }

    func testAppleIntelligenceStaysTheDefaultForEveryFeature() async throws {
        let settings = JotSettings(defaults: MemoryDefaults())
        for feature in ChosenModel.Feature.allCases {
            let model = ChosenModel(feature, settings: settings, apple: FixedProvider(),
                                    key: { _ in XCTFail("No key is read for Apple"); return nil },
                                    cliBinary: { _ in nil })
            XCTAssertFalse(model.usesCustomModel)
            XCTAssertTrue(model.isOnDevice)
            XCTAssertEqual(model.displayName, "Apple on-device")
            XCTAssertEqual(model.availability(orApple: .notEnabled), .notEnabled)
            let text = try await model.generate(ModelRequest(instructions: "", prompt: "", maximumResponseTokens: 1))
            XCTAssertEqual(text, "apple")
        }
    }

    func testEachFeatureRoutesIndependentlyAcrossHTTPAndCLIProviders() async throws {
        let settings = JotSettings(defaults: MemoryDefaults())
        var catalog = settings.providerCatalog
        catalog.upsert(ProviderEntry(id: ProviderEntry.geminiID, kind: .gemini, enabled: true,
                                     endpoint: "https://generativelanguage.googleapis.com/v1beta/openai",
                                     model: "gemini-3.1-flash-lite"))
        catalog.upsert(ProviderEntry.makeCustom(id: "custom-omlx", name: "oMLX Local",
                                                endpoint: "http://127.0.0.1:8000/v1", model: "qwen3-4b", enabled: true))
        catalog.upsert(ProviderEntry(id: ProviderEntry.claudeCLIID, kind: .claudeCLI, enabled: true, model: "claude-sonnet-4-6"))
        settings.setProviderCatalog(catalog)

        settings.setRoute(ProviderEntry.geminiID, for: .cleanup)
        settings.setRoute("custom-omlx", for: .typoFix)
        settings.setRoute(ProviderEntry.appleID, for: .suggestions)
        settings.setRoute(ProviderEntry.claudeCLIID, for: .notes)

        let cleanup = ChosenModel(.cleanup, settings: settings, apple: FixedProvider(), key: { _ in "k" }, cliBinary: { _ in nil })
        XCTAssertTrue(cleanup.usesCustomModel)
        XCTAssertTrue(cleanup.current is RemoteModelProvider)
        XCTAssertFalse(cleanup.isOnDevice)
        XCTAssertEqual(cleanup.availability(orApple: .notEnabled), .available)
        XCTAssertEqual(cleanup.displayName, "gemini-3.1-flash-lite")

        let typoFix = ChosenModel(.typoFix, settings: settings, apple: FixedProvider(), key: { _ in nil }, cliBinary: { _ in nil })
        XCTAssertTrue(typoFix.usesCustomModel)
        XCTAssertTrue(typoFix.current is RemoteModelProvider)
        XCTAssertTrue(typoFix.isOnDevice, "Loopback oMLX stays on-device")
        XCTAssertEqual(typoFix.displayName, "qwen3-4b")

        let suggestions = ChosenModel(.suggestions, settings: settings, apple: FixedProvider(), key: { _ in nil }, cliBinary: { _ in nil })
        XCTAssertFalse(suggestions.usesCustomModel)
        XCTAssertTrue(suggestions.isOnDevice)
        XCTAssertEqual(suggestions.displayName, "Apple on-device")

        let notes = ChosenModel(.notes, settings: settings, apple: FixedProvider(),
                                key: { _ in nil },
                                cliBinary: { $0 == .claudeCLI ? "/opt/homebrew/bin/claude" : nil },
                                cliRunner: { _ in .init(exitCode: 0, stdout: "Meeting summary.") })
        XCTAssertTrue(notes.usesCustomModel)
        XCTAssertTrue(notes.current is CLIHarnessProvider)
        XCTAssertFalse(notes.isOnDevice)
        XCTAssertEqual(notes.availability(orApple: .notEnabled), .available)
        XCTAssertEqual(notes.displayName, "claude-sonnet-4-6")
        let noteText = try await notes.generate(ModelRequest(instructions: "Summarize", prompt: "Transcript", maximumResponseTokens: 64))
        XCTAssertEqual(noteText, "Meeting summary.")
    }

    func testCLIHarnessesAreGatedForLiveCleanupAndTypoFix() {
        let settings = JotSettings(defaults: MemoryDefaults())
        var catalog = settings.providerCatalog
        catalog.upsert(ProviderEntry(id: ProviderEntry.claudeCLIID, kind: .claudeCLI, enabled: true, model: "claude-sonnet-4-6"))
        settings.setProviderCatalog(catalog)

        settings.setRoute(ProviderEntry.claudeCLIID, for: .cleanup)
        settings.setRoute(ProviderEntry.claudeCLIID, for: .typoFix)
        settings.setRoute(ProviderEntry.claudeCLIID, for: .suggestions)
        settings.setRoute(ProviderEntry.claudeCLIID, for: .notes)

        let binary: @Sendable (ProviderKind) -> String? = { _ in "/opt/homebrew/bin/claude" }
        XCTAssertEqual(ChosenModel(.cleanup, settings: settings, apple: FixedProvider(), key: { _ in nil }, cliBinary: binary).availability, .notConfigured)
        XCTAssertEqual(ChosenModel(.typoFix, settings: settings, apple: FixedProvider(), key: { _ in nil }, cliBinary: binary).availability, .notConfigured)
        XCTAssertEqual(ChosenModel(.suggestions, settings: settings, apple: FixedProvider(), key: { _ in nil }, cliBinary: binary).availability, .available)
        XCTAssertEqual(ChosenModel(.notes, settings: settings, apple: FixedProvider(), key: { _ in nil }, cliBinary: binary).availability, .available)
    }

    func testPlainHTTPOffThisMacAndDisabledProvidersReportNotConfigured() {
        let settings = JotSettings(defaults: MemoryDefaults())
        var catalog = settings.providerCatalog
        catalog.upsert(ProviderEntry.makeCustom(id: "custom-lan", name: "LAN",
                                                endpoint: "http://192.168.1.9:11434/v1", model: "llama3.2", enabled: true))
        catalog.upsert(ProviderEntry(id: ProviderEntry.openAIID, kind: .openAI, enabled: false, model: "gpt-4.1-mini"))
        settings.setProviderCatalog(catalog)

        settings.setRoute("custom-lan", for: .suggestions)
        XCTAssertEqual(ChosenModel(.suggestions, settings: settings, apple: FixedProvider(), key: { _ in nil }).availability, .notConfigured)

        settings.setRoute(ProviderEntry.openAIID, for: .notes)
        XCTAssertEqual(ChosenModel(.notes, settings: settings, apple: FixedProvider(), key: { _ in nil }).availability, .notConfigured)
    }
}
