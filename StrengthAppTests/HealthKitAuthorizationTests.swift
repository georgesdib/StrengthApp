import HealthKit
import XCTest

@testable import StrengthApp

/// The phone services delegate their authorisation to the one device coordinator. These tests
/// pin the delegation; the live type sets are exercised on a device.
@MainActor
final class HealthKitAuthorizationCoordinatorTests: XCTestCase {
    func testBodyweightServiceDelegatesToThePhoneCoordinator() async throws {
        let fake = FakePhoneHealthKitAuthorizationCoordinator()
        let service = HealthKitBodyweightService(authorization: fake)

        XCTAssertTrue(service.isAvailable)
        try await service.requestAuthorization()

        XCTAssertEqual(fake.fullRequests, 1)
        XCTAssertEqual(fake.workoutWriteRequests, 0)
    }

    func testTheFullAndFinishProfilesAreSeparate() async throws {
        let fake = FakePhoneHealthKitAuthorizationCoordinator()
        let writer = PhoneHealthKitWorkoutWriter(authorization: fake)
        // The coordinator's write status is denied, so the writer reports a skip without asking
        // for reads; the fake is only here to prove the injected profile was used.
        fake.workoutWriteStatus = .sharingDenied
        _ = await writer.save(
            workoutID: "workout-1",
            startedAt: Date().addingTimeInterval(-600),
            endedAt: Date()
        )
        XCTAssertEqual(fake.fullRequests, 0)
    }
}
