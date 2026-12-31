import Foundation
import JotCore
import JotEngine
@testable import JotService

extension RecoveryFlowChecks {
    @MainActor static func checkOptionalIntelligence(directory: URL) async throws {
        for availability in CleanupAvailability.allCases {
            let probe = Probe()
            probe.deliveryFails = false
            let store = try TranscriptStore(directory: directory.appendingPathComponent("optional-\(availability.rawValue)"), key: .scratch)
            let service = SpeechService(dependencies: .init(
                infer: { _, job, _ in probe.infer(job) },
                deliver: { _, text in try probe.deliver(text) }, now: { probe.now },
                cleanup: { cleaner, texts, timeout in
                    await cleaner.cleanWithOutcome(texts, timeout: timeout, generator: { _ in
                        preconditionFailure("Opted-out or unavailable Apple Intelligence was invoked")
                    })
                }, intelligenceAvailability: { availability }))
            service.highlightTargetField = false; service.muteSpeakersDuringDictation = false
            service.keepAudioForSpeakerPass = false
            // Available but opted out; unavailable with saved opt-in preferences. Neither may generate.
            service.cleanUpDictation = availability != .available
            service.cleanUpTranscriptions = availability != .available
            service.suggestionsEnabled = availability != .available
            service.beginRecoveryVerification(store: store, startedAt: probe.now)
            precondition(!service.canRequestSuggestion, "Disabled or unavailable suggestions were allowed")
            precondition(service.cleanupAvailability == availability, "Settings lost the availability reason")
            service.dictation.begin()
            do {
                _ = try await service.dictation.savedDictationForReview()
                preconditionFailure("Review opened an unfinished hold")
            } catch {}
            probe.now += 3
            service.ingestRecoveryVerification(samples: Array(repeating: Float(1), count: 48_000), at: probe.now)
            service.dictation.end()
            await service.waitForRecoveryVerification()
            precondition(probe.delivered == ["segment1"], "Basic dictation depended on Apple Intelligence")
            probe.deliveryFails = true
            service.dictation.begin()
            probe.now += 3
            service.ingestRecoveryVerification(samples: Array(repeating: Float(2), count: 48_000), at: probe.now)
            service.dictation.end()
            await service.waitForRecoveryVerification()
            service.pause()
            while service.pauseRequested { try await Task.sleep(for: .milliseconds(10)) }
            let before = try store.latestRecoverableDictationAttempt()
            let reviewed = try await service.dictation.savedDictationForReview()
            let after = try store.latestRecoverableDictationAttempt()
            precondition(reviewed?.text == "segment2" && reviewed == before && before == after,
                         "Paused review changed or lost saved dictation")
            precondition(service.isPaused && !service.capture.running && probe.delivered == ["segment1"],
                         "Review restarted capture or inserted saved speech")
            service.shutdown()
        }
        // Verify provider toggle-off & custom removal surface route resets without silently editing routes on disabled edits.
        let suiteName = "jot-provider-reset-" + UUID().uuidString
        let providerDefaults = UserDefaults(suiteName: suiteName)!
        defer { providerDefaults.removePersistentDomain(forName: suiteName) }
        let providerSettings = JotSettings(defaults: providerDefaults)
        let providerService = SpeechService(dependencies: .init(
            infer: { _, _, _ in SpeechOutput(transcripts: [], text: "", processingSeconds: 0) },
            deliver: { _, _ in throw DictationInput.InputError.targetChanged },
            now: { Date() },
            hasProviderKey: { _ in false }, readProviderKey: { _ in nil },
            saveProviderKey: { _, _ in true }, removeProviderKey: { _ in true }
        ), settings: providerSettings)
        defer { providerService.shutdown() }
        var gemini = providerService.providerCatalog.entry(id: ProviderEntry.geminiID)!
        gemini.enabled = true
        precondition(providerService.updateProvider(gemini) == nil, "Enabling a provider should not report a route reset")
        providerService.setRoute(ProviderEntry.geminiID, for: .cleanup)
        gemini.enabled = false
        let disabledNotice = providerService.updateProvider(gemini)
        precondition(disabledNotice?.contains("turned off") == true && providerService.route(for: .cleanup) == ProviderEntry.appleID,
                     "Disabling a routed provider did not reset route with notice: \(String(describing: disabledNotice))")
        // Editing a disabled provider must not silently overwrite a route set via CLI/settings.
        providerService.setRoute(ProviderEntry.geminiID, for: .notes)
        gemini.model = "gemini-2.5-flash"
        precondition(providerService.updateProvider(gemini) == nil && providerService.route(for: .notes) == ProviderEntry.geminiID,
                     "Editing a disabled provider unexpectedly modified feature routes")
        let custom = providerService.addCustomProvider(name: "oMLX Local", endpoint: "http://localhost:8000/v1", model: "qwen")
        providerService.setRoute(custom.id, for: .suggestions)
        let removedNotice = providerService.removeCustomProvider(id: custom.id)
        precondition(removedNotice?.contains("removed") == true && providerService.route(for: .suggestions) == ProviderEntry.appleID,
                     "Removing a routed custom provider did not reset route with notice: \(String(describing: removedNotice))")
        print("PASS: Apple Intelligence opt-out, provider route-reset notices, and every unavailable reason preserve dictation, raw text and paused read-only recovery without generation.")
    }
}
