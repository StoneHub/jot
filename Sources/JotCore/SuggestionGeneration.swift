import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Suggestion and evaluation requests to Apple's on-device model. Jot owns the prompt, bounds and deadline.
public enum AppleFMGeneration {
    public static let sampling = "greedy"

    public static var availability: String { OnDeviceModel.availability.rawValue }

    /// Each call is a fresh session with no retained conversation state.
    public static func generate(_ request: ModelRequest) async throws -> String {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            do {
                return try await OnDeviceModel.respond(instructions: request.instructions, prompt: request.prompt,
                    options: options(for: request))
            } catch OnDeviceModelError.unavailable(let availability) {
                throw ModelUnavailable(reason: availability.rawValue)
            }
        }
        #endif
        throw ModelUnavailable(reason: OnDeviceAvailability.unsupportedOS.rawValue)
    }

    #if canImport(FoundationModels)
    @available(macOS 26.0, *)
    static func options(for request: ModelRequest) -> GenerationOptions {
        GenerationOptions(samplingMode: .greedy, maximumResponseTokens: request.maximumResponseTokens)
    }
    #endif
}
