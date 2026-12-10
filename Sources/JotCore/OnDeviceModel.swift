import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Whether Apple's on-device model can run. The raw values are the strings Jot reports in `jot status`, suggestion
/// receipts and evaluation records, so keep them stable.
public enum OnDeviceAvailability: String, Sendable, Equatable {
    case available = "available"
    case unsupportedOS = "unsupported_os"
    case deviceNotEligible = "device_not_eligible"
    case appleIntelligenceNotEnabled = "apple_intelligence_not_enabled"
    case modelNotReady = "model_not_ready"
    case unavailable = "unavailable"
}

/// What an on-device request can throw besides `CancellationError`. Model error text never leaves this type.
public enum OnDeviceModelError: Error, Sendable, Equatable {
    case unavailable(OnDeviceAvailability)
    case generationFailed
}

/// Apple's on-device Foundation Model, called through the system FoundationModels framework. Each request is a fresh
/// session with `SystemLanguageModel.default`: no retained conversation, no cloud fallback, no logging. Callers own the
/// wording, bounds, deadline and validation.
public enum OnDeviceModel {
    /// Callable on every supported macOS version.
    public static var availability: OnDeviceAvailability {
        #if canImport(FoundationModels)
        guard #available(macOS 26, *) else { return .unsupportedOS }
        switch SystemLanguageModel.default.availability {
        case .available: return .available
        case .unavailable(let reason):
            switch reason {
            case .deviceNotEligible: return .deviceNotEligible
            case .appleIntelligenceNotEnabled: return .appleIntelligenceNotEnabled
            case .modelNotReady: return .modelNotReady
            @unknown default: return .unavailable
            }
        }
        #else
        return .unsupportedOS
        #endif
    }

    /// Checks cancellation and availability around `operation`, and turns any model error into `generationFailed`.
    /// Cancellation wins over a model error that arrives after it.
    static func run<Output>(availability: @Sendable () -> OnDeviceAvailability,
                            operation: @Sendable () async throws -> Output) async throws -> Output {
        do {
            try Task.checkCancellation()
            let current = availability()
            guard current == .available else { throw OnDeviceModelError.unavailable(current) }
            let output = try await operation()
            try Task.checkCancellation()
            return output
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as OnDeviceModelError {
            try Task.checkCancellation()
            throw error
        } catch {
            try Task.checkCancellation()
            throw OnDeviceModelError.generationFailed
        }
    }

    #if canImport(FoundationModels)
    @available(macOS 26.0, *)
    public static func respond(instructions: String, prompt: String, options: GenerationOptions) async throws -> String {
        try await run(availability: { availability }) {
            try await LanguageModelSession(model: .default, instructions: instructions)
                .respond(to: prompt, options: options).content
        }
    }

    @available(macOS 26.0, *)
    public static func respond<Content: Generable>(instructions: String, prompt: String, generating type: Content.Type,
                                                   options: GenerationOptions) async throws -> Content {
        try await run(availability: { availability }) {
            try await LanguageModelSession(model: .default, instructions: instructions)
                .respond(to: prompt, generating: type, includeSchemaInPrompt: true, options: options).content
        }
    }
    #endif
}
