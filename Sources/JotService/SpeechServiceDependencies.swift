import AppKit
import AVFoundation
import Combine
import Foundation
import JotCore
import JotEngine

/// Injectable seams for the agent-runnable recovery harness. Production still uses
/// the real local pipeline and accessibility delivery; no socket or product UI is
/// involved in synthetic verification.
public struct SpeechServiceDependencies: Sendable {
    public var infer: @MainActor (SpeechPipeline, AudioJob, TranscriptionTuning) async throws -> SpeechOutput
    public var deliver: @MainActor (DictationInput, String) async throws -> DictationInput.DeliveryResult
    public var submitKey: @MainActor (DictationInput, UInt16, ShortcutModifiers) async -> Void = { input, keyCode, modifiers in
        await input.postSubmitKey(keyCode: keyCode, modifiers: modifiers)
    }
    public var now: @MainActor () -> Date
    public var cleanup: @MainActor (TranscriptCleanup, [String], Duration) async -> CleanupResult = { cleaner, texts, timeout in
        await cleaner.cleanWithOutcome(texts, timeout: timeout)
    }
    public var intelligenceAvailability: @MainActor () -> CleanupAvailability = { TranscriptCleanup.availability }
    public var makeMicrophone: @MainActor () -> MicrophoneSource = SpeechServiceDependencies.defaultMicrophone
    public var microphoneRetry = MicrophoneStartRetry()
    public var availableInputs: @MainActor () -> [AudioInputDevice] = AudioInputDevice.available
    public var defaultInputUID: @MainActor () -> String? = AudioInputDevice.defaultUID
    public var prepareModels: @MainActor (SpeechPipeline) async throws -> Void = { try await $0.prepare() }
    public var unloadModels: @MainActor (SpeechPipeline) async -> Void = { await $0.unload() }
    public var microphoneAuthorization: @MainActor () -> AVAuthorizationStatus = { AVCaptureDevice.authorizationStatus(for: .audio) }
    public var requestMicrophoneAccess: @MainActor () async -> Bool = { await AVCaptureDevice.requestAccess(for: .audio) }
    /// The key that opens the history in Jot's directory; the app's comes from the login keychain.
    public var historyKey: @MainActor (URL) throws -> StoreKey = { try StoreKeyStore.keyForOpening(directory: $0) }
    /// Provider API key operations; production uses the login Keychain (`ModelKeyStore`), while window checks inject memory-only closures.
    public var hasProviderKey: @Sendable (ProviderEntry) -> Bool = { ModelKeyStore.hasKey(for: $0) }
    public var readProviderKey: @Sendable (ProviderEntry) -> String? = { ModelKeyStore.key(for: $0) }
    public var saveProviderKey: @Sendable (String, String) -> Bool = { ModelKeyStore.save($0, forProviderID: $1) }
    public var removeProviderKey: @Sendable (String) -> Bool = { ModelKeyStore.remove(forProviderID: $0) }
    /// Directory where Jot keeps its lock, database, session audio, and tuning audio.
    public var dataDirectory: @MainActor () -> URL = { JotPaths.directory }
    /// Starts the local Unix socket server during `launch()`. Synthetic tests disable this so they never collide with a running Jot.
    public var startLocalServer: Bool = true

    @MainActor public static func defaultMicrophone() -> MicrophoneSource { MicrophoneCapture() }

    public init(
        infer: @escaping @MainActor (SpeechPipeline, AudioJob, TranscriptionTuning) async throws -> SpeechOutput,
        deliver: @escaping @MainActor (DictationInput, String) async throws -> DictationInput.DeliveryResult,
        submitKey: @escaping @MainActor (DictationInput, UInt16, ShortcutModifiers) async -> Void = { input, keyCode, modifiers in
            await input.postSubmitKey(keyCode: keyCode, modifiers: modifiers)
        },
        now: @escaping @MainActor () -> Date,
        cleanup: @escaping @MainActor (TranscriptCleanup, [String], Duration) async -> CleanupResult = { cleaner, texts, timeout in
            await cleaner.cleanWithOutcome(texts, timeout: timeout)
        },
        intelligenceAvailability: @escaping @MainActor () -> CleanupAvailability = { TranscriptCleanup.availability },
        makeMicrophone: @escaping @MainActor () -> MicrophoneSource = SpeechServiceDependencies.defaultMicrophone,
        microphoneRetry: MicrophoneStartRetry = MicrophoneStartRetry(),
        availableInputs: @escaping @MainActor () -> [AudioInputDevice] = AudioInputDevice.available,
        defaultInputUID: @escaping @MainActor () -> String? = AudioInputDevice.defaultUID,
        prepareModels: @escaping @MainActor (SpeechPipeline) async throws -> Void = { try await $0.prepare() },
        unloadModels: @escaping @MainActor (SpeechPipeline) async -> Void = { await $0.unload() },
        microphoneAuthorization: @escaping @MainActor () -> AVAuthorizationStatus = { AVCaptureDevice.authorizationStatus(for: .audio) },
        requestMicrophoneAccess: @escaping @MainActor () async -> Bool = { await AVCaptureDevice.requestAccess(for: .audio) },
        historyKey: @escaping @MainActor (URL) throws -> StoreKey = { try StoreKeyStore.keyForOpening(directory: $0) },
        hasProviderKey: @escaping @Sendable (ProviderEntry) -> Bool = { ModelKeyStore.hasKey(for: $0) },
        readProviderKey: @escaping @Sendable (ProviderEntry) -> String? = { ModelKeyStore.key(for: $0) },
        saveProviderKey: @escaping @Sendable (String, String) -> Bool = { ModelKeyStore.save($0, forProviderID: $1) },
        removeProviderKey: @escaping @Sendable (String) -> Bool = { ModelKeyStore.remove(forProviderID: $0) },
        dataDirectory: @escaping @MainActor () -> URL = { JotPaths.directory },
        startLocalServer: Bool = true
    ) {
        self.infer = infer
        self.deliver = deliver
        self.submitKey = submitKey
        self.now = now
        self.cleanup = cleanup
        self.intelligenceAvailability = intelligenceAvailability
        self.makeMicrophone = makeMicrophone
        self.microphoneRetry = microphoneRetry
        self.availableInputs = availableInputs
        self.defaultInputUID = defaultInputUID
        self.prepareModels = prepareModels
        self.unloadModels = unloadModels
        self.microphoneAuthorization = microphoneAuthorization
        self.requestMicrophoneAccess = requestMicrophoneAccess
        self.historyKey = historyKey
        self.hasProviderKey = hasProviderKey
        self.readProviderKey = readProviderKey
        self.saveProviderKey = saveProviderKey
        self.removeProviderKey = removeProviderKey
        self.dataDirectory = dataDirectory
        self.startLocalServer = startLocalServer
    }

    public static let live = SpeechServiceDependencies(
        infer: { pipeline, job, tuning in try await pipeline.infer(job, tuning: tuning) },
        deliver: { input, text in try await input.insert(text) },
        now: Date.init)
}
