import Combine
import Foundation
import JotCore
import JotEngine

/// Settings the screens and `jot settings` read and write. Each property reads `settings`; each setter saves and then calls
/// `settingChanged`, which applies that setting's side effect and redraws.
extension SpeechService {
    /// After the store took a new value for `key`, from a screen or from `jot settings`: the side effect that setting has,
    /// then a redraw. The store already holds the value, so a setting with no side effect only redraws.
    func settingChanged(_ key: String) {
        objectWillChange.send()
        switch key {
        case JotDefaultsKey.automaticMicrophone: capture.resetInputSearch()
        case JotDefaultsKey.suggestionsEnabled:
            if suggestionsEnabled && !DictationInput.accessibilityGranted { input.requestAccessibility() }
            updateSuggestionMonitoring()
        case JotDefaultsKey.typoFixEnabled:
            // On by default without asking: Accessibility is asked for only when someone turns it on.
            if typoFixEnabled && !DictationInput.accessibilityGranted { input.requestAccessibility() }
            updateSuggestionMonitoring()
        case JotDefaultsKey.suggestionScreenContext, JotDefaultsKey.suggestionHeardMatches, JotDefaultsKey.suggestionWindowMinutes:
            suggestions.dismiss(action: .settingsChanged)
        case JotDefaultsKey.highlightTargetField:
            if !highlightTargetField { dictation.hideHighlight() }
        case JotDefaultsKey.muteSpeakersDuringDictation:
            if !muteSpeakersDuringDictation { dictation.endSpeakerMute() }
        case JotDefaultsKey.keepMacAwakeWhileListening:
            updateKeepAwakeAssertion()
        case JotDefaultsKey.keepAudioForSpeakerPass:
            if !keepAudioForSpeakerPass { timeline.discardSessionAudio() }
        case JotSettings.speakerConfidence, JotSettings.minimumSpeakerTurn, JotSettings.hideFillerRows:
            library.refreshHistory()
        case let changed where JotSettings.providerKeys.contains(changed):
            refreshCapabilities()
            suggestions.dismiss(action: .settingsChanged)
            typoFix.stop()
        case JotSettings.paragraphPause:
            // Live groups by the paragraph pause alone, so a change to any other tuning value leaves it as it is.
            library.refreshHistory(); library.reloadLive()
        case JotSettings.recognitionEngine:
            if modelsLoaded, !ambientEnabled, !dictation.isActive, !dictation.isPending, !isTransitioning {
                unloadModels()
            } else if modelsLoaded {
                notice = "Unload and reload models to apply the new speech engine."
            }
        default: break
        }
    }

    private func save(_ key: String, _ value: Bool) { settings.set(key, value); settingChanged(key) }
    private func save(_ key: String, _ value: Int) { settings.set(key, value); settingChanged(key) }

    public var automaticMicrophone: Bool {
        get { settings.bool(JotDefaultsKey.automaticMicrophone) }
        set { save(JotDefaultsKey.automaticMicrophone, newValue) }
    }

    public var suggestionsEnabled: Bool {
        get { settings.bool(JotDefaultsKey.suggestionsEnabled) }
        set { save(JotDefaultsKey.suggestionsEnabled, newValue) }
    }
    /// Read the text shown above the field, such as a chat, for a request. Local and never stored.
    public var typoFixEnabled: Bool {
        get { settings.bool(JotDefaultsKey.typoFixEnabled) }
        set { save(JotDefaultsKey.typoFixEnabled, newValue) }
    }

    public var suggestionScreenContext: Bool {
        get { settings.bool(JotDefaultsKey.suggestionScreenContext) }
        set { save(JotDefaultsKey.suggestionScreenContext, newValue) }
    }

    /// Whether a feature's model can run: Apple Intelligence, as the dependencies report it, or the custom model.
    func modelAvailability(_ feature: ChosenModel.Feature) -> CleanupAvailability {
        ChosenModel(feature, settings: settings).availability(orApple: dependencies.intelligenceAvailability())
    }
    public var suggestionAvailability: CleanupAvailability { modelAvailability(.suggestions) }

    public var providerCatalog: ProviderCatalog {
        get { settings.providerCatalog }
        set {
            settings.setProviderCatalog(newValue)
            settingChanged(JotSettings.providersConfig)
        }
    }

    public func route(for feature: ChosenModel.Feature) -> String {
        settings.route(for: feature)
    }

    public func setRoute(_ providerID: String, for feature: ChosenModel.Feature) {
        settings.setRoute(providerID, for: feature)
        settingChanged(feature.routeKey)
    }

    /// Updates a provider entry. Turning an enabled provider off resets any feature routes pointing to it
    /// back to Apple Intelligence and returns a summary notice when any route changed.
    @discardableResult
    public func updateProvider(_ entry: ProviderEntry) -> String? {
        var catalog = settings.providerCatalog
        let wasEnabled = catalog.entry(id: entry.id)?.enabled ?? false
        catalog.upsert(entry)
        settings.setProviderCatalog(catalog)
        let resetFeatures = (!entry.enabled && wasEnabled) ? resetRoutesPointing(to: entry.id) : []
        let message = Self.routeResetNotice(providerName: entry.trimmedName, action: "turned off", features: resetFeatures)
        if let message { notice = message }
        settingChanged(JotSettings.providersConfig)
        return message
    }

    /// Adds a new custom OpenAI-compatible HTTP endpoint and returns its created entry.
    @discardableResult
    public func addCustomProvider(name: String = "Local HTTP",
                                  endpoint: String = "http://localhost:11434/v1",
                                  model: String = "llama3.2") -> ProviderEntry {
        var catalog = settings.providerCatalog
        let entry = ProviderEntry.makeCustom(name: name, endpoint: endpoint, model: model, enabled: true)
        catalog.upsert(entry)
        settings.setProviderCatalog(catalog)
        settingChanged(JotSettings.providersConfig)
        return entry
    }

    /// Removes a custom endpoint, clears its Keychain key, resets any feature routes pointing to it back to
    /// Apple Intelligence, and returns a summary notice when any route changed.
    @discardableResult
    public func removeCustomProvider(id: String) -> String? {
        var catalog = settings.providerCatalog
        let removedName = catalog.entry(id: id)?.trimmedName ?? "Custom endpoint"
        catalog.removeCustom(id: id)
        _ = dependencies.removeProviderKey(id)
        settings.setProviderCatalog(catalog)
        let resetFeatures = resetRoutesPointing(to: id)
        let message = Self.routeResetNotice(providerName: removedName, action: "removed", features: resetFeatures)
        if let message { notice = message }
        settingChanged(JotSettings.providersConfig)
        return message
    }

    private static func routeResetNotice(providerName: String, action: String, features: [ChosenModel.Feature]) -> String? {
        guard !features.isEmpty else { return nil }
        let names = features.map(\.title).joined(separator: ", ")
        return "\(providerName) \(action) — switched \(names) back to Apple Intelligence."
    }

    public func hasAPIKey(for entry: ProviderEntry) -> Bool {
        dependencies.hasProviderKey(entry)
    }

    public func apiKey(for entry: ProviderEntry) -> String? {
        dependencies.readProviderKey(entry)
    }

    public func saveAPIKey(_ key: String, forProviderID id: String) {
        _ = dependencies.saveProviderKey(key, id)
    }

    public func removeAPIKey(forProviderID id: String) {
        _ = dependencies.removeProviderKey(id)
    }

    /// The provider entry currently routed for `feature` (falls back to Apple Intelligence if missing).
    public func routedProvider(for feature: ChosenModel.Feature) -> ProviderEntry {
        let id = settings.route(for: feature)
        return settings.providerCatalog.entry(id: id)
            ?? settings.providerCatalog.entry(id: ProviderEntry.appleID)
            ?? ProviderEntry(id: ProviderEntry.appleID, kind: .appleIntelligence, enabled: true)
    }

    public func usesCustomModel(for feature: ChosenModel.Feature) -> Bool {
        settings.route(for: feature) != ProviderEntry.appleID
    }

    /// Concise description of where a feature's text is sent, for General Settings info popovers.
    public func providerDestinationSummary(for feature: ChosenModel.Feature) -> String {
        let model = ChosenModel(feature, settings: settings)
        guard model.usesCustomModel else { return "Runs on this Mac with Apple Intelligence." }
        guard let entry = model.selectedEntry, entry.enabled else {
            return "Configure the selected provider in Settings → Providers."
        }
        switch entry.kind {
        case .appleIntelligence:
            return "Runs on this Mac with Apple Intelligence."
        case .gemini, .anthropic, .openAI, .customOpenAI:
            guard let configuration = entry.remoteConfiguration else {
                return "Set an endpoint and model name in Settings → Providers."
            }
            if configuration.isOnDevice {
                return "Text goes to \(entry.trimmedName) on this Mac (\(entry.trimmedModel))."
            }
            return "Text is sent to \(configuration.requestURL.host ?? entry.trimmedName) (\(entry.trimmedModel))."
        case .claudeCLI, .codexCLI, .piCLI:
            return "Runs via local \(entry.trimmedName) (\(entry.kind.cliCommandTag ?? ""))."
        }
    }

    @discardableResult
    private func resetRoutesPointing(to providerID: String) -> [ChosenModel.Feature] {
        var reset: [ChosenModel.Feature] = []
        for feature in ChosenModel.Feature.allCases where settings.route(for: feature) == providerID {
            settings.setRoute(ProviderEntry.appleID, for: feature)
            reset.append(feature)
        }
        return reset
    }
    /// Blank or oversized text is refused, so the field shows the saved value again.
    private func saveText(_ key: String, _ value: String) {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if (try? settings.set(key, value)) == nil { objectWillChange.send() } else { settingChanged(key) }
    }
    /// A selection rewrite can restore quoted words from matching speech within the context window.
    public var suggestionHeardMatches: Bool {
        get { settings.bool(JotDefaultsKey.suggestionHeardMatches) }
        set { save(JotDefaultsKey.suggestionHeardMatches, newValue) }
    }
    /// How far back a suggestion may read: speech Jot heard and messages agents sent it, in minutes.
    public var suggestionWindowMinutes: Int {
        get { settings.int(JotDefaultsKey.suggestionWindowMinutes) }
        set { save(JotDefaultsKey.suggestionWindowMinutes, newValue) }
    }
    public var highlightTargetField: Bool {
        get { settings.bool(JotDefaultsKey.highlightTargetField) }
        set { save(JotDefaultsKey.highlightTargetField, newValue) }
    }
    public var muteSpeakersDuringDictation: Bool {
        get { settings.bool(JotDefaultsKey.muteSpeakersDuringDictation) }
        set { save(JotDefaultsKey.muteSpeakersDuringDictation, newValue) }
    }
    public var keepMacAwakeWhileListening: Bool {
        get { settings.bool(JotDefaultsKey.keepMacAwakeWhileListening) }
        set { save(JotDefaultsKey.keepMacAwakeWhileListening, newValue) }
    }
    /// Minutes of quiet that end an ambient session; 0 keeps one session until capture stops. A named meeting never splits.
    public var newSessionAfterSilence: Int {
        get { settings.int(JotDefaultsKey.newSessionAfterSilence) }
        set { save(JotDefaultsKey.newSessionAfterSilence, newValue) }
    }
    /// Off means no audio reaches disk and no speaker pass runs. Switching off mid-session deletes that session's file; switching on waits for the next session, since a file that starts mid-session would misplace every segment.
    public var keepAudioForSpeakerPass: Bool {
        get { settings.bool(JotDefaultsKey.keepAudioForSpeakerPass) }
        set { save(JotDefaultsKey.keepAudioForSpeakerPass, newValue) }
    }
    public var cleanUpTranscriptions: Bool {
        get { settings.bool(JotDefaultsKey.cleanUpTranscriptions) }
        set { save(JotDefaultsKey.cleanUpTranscriptions, newValue) }
    }
    public var cleanUpDictation: Bool {
        get { settings.bool(JotDefaultsKey.cleanUpDictation) }
        set { save(JotDefaultsKey.cleanUpDictation, newValue) }
    }
    public var appleSpeechAvailable: Bool { SpeechEngineCatalog.isAppleSpeechAvailable }

    /// The resolved local STT backend (`apple` by default on macOS 26+; `parakeet` optional or on macOS 14–25).
    public var recognitionEngine: RecognitionEngineChoice {
        get { SpeechEngineCatalog.resolvedChoice(for: settings) }
        set { saveText(JotSettings.recognitionEngine, newValue.rawValue) }
    }

    public var expectedModels: [ModelDownload] { ModelCache.expected(for: recognitionEngine) }
    public var expectedModelBytes: Int64 { ModelCache.expectedBytes(for: recognitionEngine) }

    /// The four grouping and speaker values as one, for the sliders and the code that groups rows.
    public var tuning: TranscriptionTuning {
        get { settings.tuning }
        set {
            let previous = settings.tuning
            settings.setTuning(newValue)
            let saved = settings.tuning
            objectWillChange.send()
            guard saved != previous else { return }
            library.refreshHistory()
            if saved.paragraphPause != previous.paragraphPause { library.reloadLive() }
        }
    }
}
