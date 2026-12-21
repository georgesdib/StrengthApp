import XCTest
@testable import StrengthApp
import StrengthCore

@MainActor
final class FaultServerReceiptTests: XCTestCase {
    func testIdempotencyReceiptsAreScopedToAuthenticatedDevice() async throws {
        let server = FaultServerTransport()
        let first = try await server.data(for: request(
            token: "device-a", key: "same-key", workoutId: "workout-a"
        ))
        let second = try await server.data(for: request(
            token: "device-b", key: "same-key", workoutId: "workout-b"
        ))

        XCTAssertEqual(first.1.statusCode, 200)
        XCTAssertEqual(second.1.statusCode, 200)
        XCTAssertEqual(server.committed.count, 2)
    }

    func testExpiredReceiptNoLongerBlocksReuseOfTheSameKey() async throws {
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let server = FaultServerTransport(now: { clock })
        let first = try await server.data(for: request(
            token: "device-a", key: "reusable-key", workoutId: "workout-a"
        ))
        XCTAssertEqual(first.1.statusCode, 200)

        clock = clock.addingTimeInterval(server.receiptRetention + 1)
        let second = try await server.data(for: request(
            token: "device-a", key: "reusable-key", workoutId: "workout-b"
        ))

        XCTAssertEqual(second.1.statusCode, 200)
        XCTAssertEqual(server.committed.count, 2)
        let response = try JSONDecoder.withSnakeCase.decode(
            WorkoutDetail.self, from: second.0
        )
        XCTAssertEqual(response.workoutId, "workout-b")
    }

    private func request(token: String, key: String, workoutId: String) -> URLRequest {
        var request = URLRequest(
            url: URL(string: "http://home.local:8000/api/ios/v1/workouts")!
        )
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(key, forHTTPHeaderField: "Idempotency-Key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(
            """
            {"issued_plan_id":"plan-1","execution_id":"\(workoutId)",
             "started_at":"2026-11-07T16:00:00+00:00"}
            """.utf8
        )
        return request
    }
}

private extension JSONDecoder {
    static var withSnakeCase: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }
}
