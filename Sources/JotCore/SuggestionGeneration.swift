import CoreGraphics
import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Suggestion and evaluation requests to Apple's on-device model. Jot owns the prompt, bounds and deadline.
public enum AppleFMGeneration {
    public static let sampling = "greedy"

    public static var availability: String { OnDeviceModel.availability.rawValue }

    /// "available" when the model is ready and takes an image with the prompt; otherwise why not.
    /// Checked before a window is captured, so an unsupported Mac never takes a screenshot.
    public static var imageAvailability: String {
        let model = OnDeviceModel.availability
        guard model == .available else { return model.rawValue }
        let support = OnDeviceModel.imageSupport
        return support == .supported ? OnDeviceAvailability.available.rawValue : support.rawValue
    }

    public static var acceptsImages: Bool { imageAvailability == OnDeviceAvailability.available.rawValue }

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

    /// The same request with one image of the window around the field. The image is used for this call only. When the
    /// model turns the image down, a grounded `textOnly` request can run within the same deadline; the result reports it.
    public static func generate(_ request: ModelRequest, image: CGImage, textOnly: ModelRequest,
                                allowsTextOnly: Bool, onImageRejected: @Sendable () async -> Void) async throws -> WindowImageGeneration.Result {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            do {
                return try await WindowImageGeneration.run(allowsTextOnly: allowsTextOnly, onRejected: onImageRejected, image: {
                    try await OnDeviceModel.respond(instructions: request.instructions, prompt: request.prompt,
                        image: image, options: options(for: request))
                }, text: { try await generate(textOnly) })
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
