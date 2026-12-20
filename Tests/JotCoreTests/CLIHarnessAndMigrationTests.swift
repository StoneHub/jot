import XCTest
@testable import JotCore

final class CLIHarnessAndMigrationTests: XCTestCase {
    func testMigratesMonroeGeminiCleanupSetupLosslessly() throws {
        let defaults = MemoryDefaults()
        defaults.set("openai", forKey: JotSettings.customModelFormat)
        defaults.set("https://generativelanguage.googleapis.com/v1beta/openai", forKey: JotSettings.customModelEndpoint)
        defaults.set("gemini-3.1-flash-lite", forKey: JotSettings.customModelName)
        defaults.set(true, forKey: JotSettings.customModelForCleanup)
        defaults.set(false, forKey: JotSettings.customModelForSuggestions)
        defaults.set(false, forKey: JotSettings.customModelForNotes)

        let settings = JotSettings(defaults: defaults)
        let gemini = try XCTUnwrap(settings.providerCatalog.entry(id: ProviderEntry.geminiID))
        XCTAssertTrue(gemini.enabled)
        XCTAssertEqual(gemini.endpoint, "https://generativelanguage.googleapis.com/v1beta/openai")
        XCTAssertEqual(gemini.model, "gemini-3.1-flash-lite")
        XCTAssertEqual(gemini.legacyKeyAccount, "openai")

        XCTAssertEqual(settings.route(for: .cleanup), ProviderEntry.geminiID)
        XCTAssertEqual(settings.route(for: .typoFix), ProviderEntry.geminiID, "Fix typos previously shared cleanup")
        XCTAssertEqual(settings.route(for: .suggestions), ProviderEntry.appleID)
        XCTAssertEqual(settings.route(for: .notes), ProviderEntry.appleID)

        for legacyKey in JotSettings.legacyCustomModelKeys {
            XCTAssertNil(defaults.object(forKey: legacyKey), "Legacy key \(legacyKey) should be cleaned after migration")
        }

        // Relaunch does not overwrite user edits made after migration.
        settings.setRoute(ProviderEntry.appleID, for: .typoFix)
        let relaunched = JotSettings(defaults: defaults)
        XCTAssertEqual(relaunched.route(for: .cleanup), ProviderEntry.geminiID)
        XCTAssertEqual(relaunched.route(for: .typoFix), ProviderEntry.appleID)
    }

    func testMigratesLegacyOllamaCustomEndpoint() throws {
        let defaults = MemoryDefaults()
        defaults.set("openai", forKey: JotSettings.customModelFormat)
        defaults.set("http://localhost:11434/v1", forKey: JotSettings.customModelEndpoint)
        defaults.set("qwen3:4b", forKey: JotSettings.customModelName)
        defaults.set(true, forKey: JotSettings.customModelForNotes)

        let settings = JotSettings(defaults: defaults)
        let custom = try XCTUnwrap(settings.providerCatalog.entry(id: "custom-migrated"))
        XCTAssertEqual(custom.kind, .customOpenAI)
        XCTAssertEqual(custom.name, "Ollama")
        XCTAssertEqual(custom.model, "qwen3:4b")
        XCTAssertTrue(custom.enabled)
        XCTAssertTrue(custom.isOnDevice)
        XCTAssertEqual(settings.route(for: .notes), "custom-migrated")
        XCTAssertEqual(settings.route(for: .cleanup), ProviderEntry.appleID)
    }

    func testMigratesLegacyAnthropicEndpoint() throws {
        let defaults = MemoryDefaults()
        defaults.set("anthropic", forKey: JotSettings.customModelFormat)
        defaults.set("https://api.anthropic.com/v1", forKey: JotSettings.customModelEndpoint)
        defaults.set("claude-haiku-4-5", forKey: JotSettings.customModelName)
        defaults.set(true, forKey: JotSettings.customModelForSuggestions)

        let settings = JotSettings(defaults: defaults)
        let anthropic = try XCTUnwrap(settings.providerCatalog.entry(id: ProviderEntry.anthropicID))
        XCTAssertTrue(anthropic.enabled)
        XCTAssertEqual(anthropic.model, "claude-haiku-4-5")
        XCTAssertEqual(anthropic.legacyKeyAccount, "anthropic")
        XCTAssertEqual(settings.route(for: .suggestions), ProviderEntry.anthropicID)
    }

    func testCatalogNeverIncludesAntigravityCLI() {
        let allIDs = ProviderCatalog.default.entries.map(\.id)
        let allBinaries = ProviderKind.allCases.compactMap(\.cliBinaryName)
        XCTAssertFalse(allIDs.contains { $0.contains("agy") || $0.contains("antigravity") })
        XCTAssertFalse(allBinaries.contains("agy"))
        XCTAssertEqual(allBinaries, ["claude", "codex", "pi"])
    }

    func testCLIHarnessBuildsExpectedNonInteractiveInvocations() {
        let request = ModelRequest(instructions: "Be brief.", prompt: "Hello world", maximumResponseTokens: 64)

        let claude = CLIHarnessProvider.buildInvocation(kind: .claudeCLI, binaryPath: "/opt/homebrew/bin/claude",
                                                        model: "claude-sonnet-4-6", request: request, timeout: 30)
        XCTAssertEqual(claude.executablePath, "/opt/homebrew/bin/claude")
        XCTAssertEqual(claude.arguments, ["-p", "--output-format", "text", "--no-session-persistence",
                                          "--tools", "", "--system-prompt", "Be brief.", "--model", "claude-sonnet-4-6"])
        XCTAssertEqual(claude.stdin, "Hello world")
        XCTAssertNil(claude.outputFile)

        let codex = CLIHarnessProvider.buildInvocation(kind: .codexCLI, binaryPath: "/opt/homebrew/bin/codex",
                                                       model: "gpt-5.4-mini", request: request, timeout: 30)
        XCTAssertEqual(codex.executablePath, "/opt/homebrew/bin/codex")
        XCTAssertNotNil(codex.outputFile)
        XCTAssertTrue(codex.arguments.contains("exec"))
        XCTAssertTrue(codex.arguments.contains("--ephemeral"))
        XCTAssertTrue(codex.arguments.contains("--skip-git-repo-check"))
        XCTAssertTrue(codex.arguments.contains("-m"))
        XCTAssertTrue(codex.arguments.contains("gpt-5.4-mini"))
        XCTAssertEqual(codex.arguments.last, "-")
        XCTAssertEqual(codex.stdin, "Be brief.\n\nHello world")

        let pi = CLIHarnessProvider.buildInvocation(kind: .piCLI, binaryPath: "/usr/local/bin/pi",
                                                    model: "", request: request, timeout: 30)
        XCTAssertEqual(pi.arguments, ["-p", "--no-session", "--no-tools", "--system-prompt", "Be brief."])
        XCTAssertEqual(pi.stdin, "Hello world")
    }

    func testCLIHarnessParsesOutputStripsReasoningAndHandlesErrors() async throws {
        let request = ModelRequest(instructions: "Clean", prompt: #"["um hello"]"#, maximumResponseTokens: 64)

        let okProvider = CLIHarnessProvider(kind: .claudeCLI, binaryPath: "/opt/homebrew/bin/claude", runner: { _ in
            .init(exitCode: 0, stdout: "<think>checking</think>\n{\"texts\": [\"Hello.\"]}\n")
        })
        let texts = try await okProvider.generateTexts(request)
        XCTAssertEqual(texts, ["Hello."])

        let codexProvider = CLIHarnessProvider(kind: .codexCLI, binaryPath: "/opt/homebrew/bin/codex", runner: { _ in
            .init(exitCode: 0, stdout: "noisy banner", outputFileText: "Clean last message")
        })
        let codexText = try await codexProvider.generate(request)
        XCTAssertEqual(codexText, "Clean last message")

        let failedProvider = CLIHarnessProvider(kind: .piCLI, binaryPath: "/usr/local/bin/pi", runner: { _ in
            .init(exitCode: 2, stdout: "", stderr: "error")
        })
        do {
            _ = try await failedProvider.generate(request)
            XCTFail("Expected exitStatus failure")
        } catch let error as CLIHarnessProvider.Failure {
            XCTAssertEqual(error, .exitStatus(2))
        }

        let missingProvider = CLIHarnessProvider(kind: .piCLI, binaryPath: nil)
        XCTAssertEqual(missingProvider.availability, .notConfigured)
    }

    func testCLIHarnessLocatorFindsInstalledBinariesWithoutShell() {
        let found = CLIHarnessLocator.locate(.claudeCLI,
                                             environment: ["PATH": "/usr/bin", "HOME": "/Users/test"],
                                             isExecutable: { $0 == "/opt/homebrew/bin/claude" })
        XCTAssertEqual(found, "/opt/homebrew/bin/claude")

        let missing = CLIHarnessLocator.locate(.piCLI,
                                               environment: ["PATH": "/usr/bin", "HOME": "/Users/test"],
                                               isExecutable: { _ in false })
        XCTAssertNil(missing)
    }
}
