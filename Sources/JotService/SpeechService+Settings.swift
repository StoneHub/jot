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
        case let changed where JotSettings.customModelKeys.contains(changed):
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

    public var customModelForCleanup: Bool {
        get { settings.bool(JotSettings.customModelForCleanup) }
        set { save(JotSettings.customModelForCleanup, newValue) }
    }
    public var customModelForSuggestions: Bool {
        get { settings.bool(JotSettings.customModelForSuggestions) }
        set { save(JotSettings.customModelForSuggestions, newValue) }
    }
    public var customModelForNotes: Bool {
        get { settings.bool(JotSettings.customModelForNotes) }
        set { save(JotSettings.customModelForNotes, newValue) }
    }
    public var customModelFormat: RemoteModelConfiguration.Format {
        get { RemoteModelConfiguration.Format(rawValue: settings.text(JotSettings.customModelFormat)) ?? .openAICompatible }
        set { saveText(JotSettings.customModelFormat, newValue.rawValue) }
    }
    public var customModelEndpoint: String {
        get { settings.text(JotSettings.customModelEndpoint) }
        set { saveText(JotSettings.customModelEndpoint, newValue) }
    }
    public var customModelName: String {
        get { settings.text(JotSettings.customModelName) }
        set { saveText(JotSettings.customModelName, newValue) }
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
