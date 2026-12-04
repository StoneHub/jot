import XCTest
@testable import JotCore

final class OnDeviceModelTests: XCTestCase {
    private struct ModelFailure: Error {}

    func testUnavailableModelIsNeverCalled() async {
        do {
            _ = try await OnDeviceModel.run(availability: { .appleIntelligenceNotEnabled }) { () -> String in
                XCTFail("An unavailable model must not be asked")
                return "unused"
            }
            XCTFail("Expected unavailable")
        } catch {
            XCTAssertEqual(error as? OnDeviceModelError, .unavailable(.appleIntelligenceNotEnabled))
        }
    }

    func testModelErrorsAreSanitized() async {
        do {
            _ = try await OnDeviceModel.run(availability: { .available }) { () -> String in throw ModelFailure() }
            XCTFail("Expected a failure")
        } catch {
            XCTAssertEqual(error as? OnDeviceModelError, .generationFailed)
        }
    }

    func testImageRejectionKeepsItsType() async {
        do {
            _ = try await OnDeviceModel.run(availability: { .available }) { () -> String in
                throw OnDeviceModelError.imageUnsupported(.visionUnsupported)
            }
            XCTFail("Expected a rejection")
        } catch {
            XCTAssertEqual(error as? OnDeviceModelError, .imageUnsupported(.visionUnsupported))
        }
    }

    func testCancellationWinsOverALateModelError() async {
        let task = Task {
            try await OnDeviceModel.run(availability: { .available }) { () -> String in
                withUnsafeCurrentTask { $0?.cancel() }
                throw ModelFailure()
            }
        }
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }

    func testAvailabilityRawValuesStayStable() {
        XCTAssertEqual([OnDeviceAvailability.available, .unsupportedOS, .deviceNotEligible, .appleIntelligenceNotEnabled,
                        .modelNotReady, .unavailable].map(\.rawValue),
                       ["available", "unsupported_os", "device_not_eligible", "apple_intelligence_not_enabled",
                        "model_not_ready", "unavailable"])
    }
}
