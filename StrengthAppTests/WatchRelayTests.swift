import XCTest
@testable import StrengthApp
import StrengthCore

@MainActor
private final class RecordingRelay: WatchRelayTransport {
    var requests: [WatchRelayRequest] = []
    var response: WatchRelayResponse?

    func send(_ request: WatchRelayRequest) async throws -> WatchRelayResponse {
        requests.append(request)
        guard let response else { throw APIError.transport("no relay response") }
        return response
    }
}

@MainActor
final class WatchRelayTests: XCTestCase {
    func testTransportFailureFallsBackToThePhoneWithoutTheWatchTokenForWrites() async throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let workout = try decoder.decode(
            WorkoutDetail.self, from: Data(Fixtures.workoutWithSet.utf8)
        )
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let payload = try encoder.encode(workout)

        let relay = RecordingRelay()
        relay.response = WatchRelayResponse(
            requestId: "request-1", ok: true, payload: payload
        )
        let transport = StubTransport { _ in throw APIError.transport("offline") }
        let client = IOSAPIClient(transport: transport)
        client.relay = relay
        let session = IOSSession(
            baseURL: URL(string: "http://home.local:8000")!,
            token: "watch-token",
            deviceID: "watch-1"
        )

        let started = try await client.startWorkout(
            issuedPlanId: "plan-1",
            session: session,
            idempotencyKey: "start-key"
        )
        XCTAssertEqual(started.workoutId, workout.workoutId)
        let request = try XCTUnwrap(relay.requests.first)
        XCTAssertEqual(request.operation, .start)
        XCTAssertEqual(request.token, "", "a relayed write must not carry the watch token")
        XCTAssertEqual(request.deviceID, "watch-1")
        XCTAssertEqual(request.idempotencyKey, "start-key")
        XCTAssertEqual(request.issuedPlanId, "plan-1")
    }

    func testTodayReadFallsBackToPhoneRelayWhenWatchCredentialIsRejected() async throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let today = try decoder.decode(TodayResponse.self, from: Data(Fixtures.today.utf8))
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let relay = RecordingRelay()
        relay.response = WatchRelayResponse(
            requestId: "today-request", ok: true, payload: try encoder.encode(today)
        )
        let transport = StubTransport { _ in (401, Data(#"{"error":"unauthorized"}"#.utf8)) }
        let client = IOSAPIClient(transport: transport)
        client.relay = relay
        client.requiresPhoneRelay = true
        let session = IOSSession(
            baseURL: URL(string: "http://home.local:8000")!,
            token: "",
            deviceID: "watch-1"
        )

        let response = try await client.today(session: session)

        XCTAssertEqual(response.activeWorkout?.workoutId, today.activeWorkout?.workoutId)
        let request = try XCTUnwrap(relay.requests.first)
        XCTAssertEqual(request.operation, .today)
        XCTAssertEqual(request.token, "")
        XCTAssertNil(request.workoutId)
    }

    func testTransportFailureFallsBackToThePhoneWithTheWatchTokenForBootstrap() async throws {
        let relay = RecordingRelay()
        relay.response = WatchRelayResponse(
            requestId: "request-1", ok: true, payload: Data(Fixtures.bootstrap.utf8)
        )
        let transport = StubTransport { _ in throw APIError.transport("offline") }
        let client = IOSAPIClient(transport: transport)
        client.relay = relay
        let session = IOSSession(
            baseURL: URL(string: "http://home.local:8000")!,
            token: "watch-token",
            deviceID: "watch-1"
        )

        _ = try await client.bootstrap(session: session)

        let request = try XCTUnwrap(relay.requests.first)
        XCTAssertEqual(request.operation, .bootstrap)
        XCTAssertEqual(
            request.token, "watch-token",
            "an older phone needs the watch token for the relayed bootstrap read"
        )
        XCTAssertEqual(request.deviceID, "watch-1")
    }

    func testPhoneRelayRequirementSkipsTheDirectPath() async throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let workout = try decoder.decode(
            WorkoutDetail.self, from: Data(Fixtures.workoutWithSet.utf8)
        )
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let relay = RecordingRelay()
        relay.response = WatchRelayResponse(
            requestId: "request-1", ok: true, payload: try encoder.encode(workout)
        )
        var directCalls = 0
        let transport = StubTransport { _ in
            directCalls += 1
            return (200, Data(Fixtures.workoutWithSet.utf8))
        }
        let client = IOSAPIClient(transport: transport)
        client.relay = relay
        client.requiresPhoneRelay = true
        let session = IOSSession(
            baseURL: URL(string: "http://home.local:8000")!,
            token: "watch-token",
            deviceID: "watch-1"
        )
        _ = try await client.startWorkout(
            issuedPlanId: "plan-1", session: session, idempotencyKey: "start-key"
        )
        XCTAssertEqual(directCalls, 0)
        XCTAssertEqual(relay.requests.first?.operation, .start)
    }

    func testDirectSuccessDoesNotUseTheRelay() async throws {
        let relay = RecordingRelay()
        let transport = StubTransport { _ in
            (200, Data(Fixtures.workoutWithSet.utf8))
        }
        let client = IOSAPIClient(transport: transport)
        client.relay = relay
        let session = IOSSession(
            baseURL: URL(string: "http://home.local:8000")!,
            token: "watch-token"
        )
        _ = try await client.startWorkout(
            issuedPlanId: "plan-1", session: session, idempotencyKey: "start-key"
        )
        XCTAssertTrue(relay.requests.isEmpty)
    }

    func testRetryableRelayFailureIsATransportFailure() async throws {
        let relay = RecordingRelay()
        relay.response = WatchRelayResponse(
            requestId: "request-1",
            ok: false,
            errorMessage: "Could not reach the Home Server.",
            retryable: true
        )
        let client = IOSAPIClient(transport: StubTransport { _ in
            (200, Data(Fixtures.workoutWithSet.utf8))
        })
        client.relay = relay
        client.requiresPhoneRelay = true
        let session = IOSSession(
            baseURL: URL(string: "http://home.local:8000")!,
            token: "watch-token"
        )

        do {
            _ = try await client.startWorkout(
                issuedPlanId: "plan-1", session: session, idempotencyKey: "start-key"
            )
            XCTFail("expected the phone relay failure to throw")
        } catch let error as APIError {
            guard case .transport = error else {
                return XCTFail("expected a transport failure, got \(error)")
            }
        }
    }

    func testNonRetryableRelayFailureStaysAServerConflict() async throws {
        let relay = RecordingRelay()
        relay.response = WatchRelayResponse(
            requestId: "request-1",
            ok: false,
            errorMessage: "The plan slot moved.",
            retryable: false
        )
        let client = IOSAPIClient(transport: StubTransport { _ in
            (200, Data(Fixtures.workoutWithSet.utf8))
        })
        client.relay = relay
        client.requiresPhoneRelay = true
        let session = IOSSession(
            baseURL: URL(string: "http://home.local:8000")!,
            token: "watch-token"
        )

        do {
            _ = try await client.startWorkout(
                issuedPlanId: "plan-1", session: session, idempotencyKey: "start-key"
            )
            XCTFail("expected the phone relay failure to throw")
        } catch let error as APIError {
            guard case .server(_, let code, _, _, _) = error, code == "relay_failed" else {
                return XCTFail("expected a relay conflict, got \(error)")
            }
        }
    }

    func testRelayedServerRefusalCarriesStatusFieldsAndDetails() async throws {
        let relay = RecordingRelay()
        relay.response = WatchRelayResponse(
            requestId: "request-1",
            ok: false,
            errorMessage: "The workout already ended.",
            retryable: false,
            errorCode: "workout_not_active",
            errorStatus: 409,
            errorFields: ["status": "required"],
            errorDetails: ["status": .string("completed")]
        )
        let client = IOSAPIClient(transport: StubTransport { _ in (200, Data()) })
        client.relay = relay
        client.requiresPhoneRelay = true
        let session = IOSSession(
            baseURL: URL(string: "http://home.local:8000")!, token: "watch-token"
        )

        do {
            _ = try await client.startWorkout(
                issuedPlanId: "plan-1", session: session, idempotencyKey: "start-key"
            )
            XCTFail("expected the relayed refusal to throw")
        } catch let error as APIError {
            guard case let .server(status, code, message, fields, details) = error else {
                return XCTFail("expected the original server error, got \(error)")
            }
            XCTAssertEqual(status, 409)
            XCTAssertEqual(code, "workout_not_active")
            XCTAssertEqual(message, "The workout already ended.")
            XCTAssertEqual(fields, ["status": "required"])
            XCTAssertEqual(details["status"], .string("completed"))
        }
    }

    func testARelayed401FromThePhonesCredentialDoesNotInvalidateTheWatch() async throws {
        let relay = RecordingRelay()
        relay.response = WatchRelayResponse(
            requestId: "request-1",
            ok: false,
            errorMessage: "The Home Server rejected this iPhone's credential.",
            retryable: false,
            errorStatus: 401
        )
        let client = IOSAPIClient(transport: StubTransport { _ in (200, Data()) })
        client.relay = relay
        client.requiresPhoneRelay = true
        let session = IOSSession(
            baseURL: URL(string: "http://home.local:8000")!, token: "watch-token"
        )

        do {
            _ = try await client.startWorkout(
                issuedPlanId: "plan-1", session: session, idempotencyKey: "start-key"
            )
            XCTFail("expected the relayed phone-auth failure to throw")
        } catch let error as APIError {
            guard case .transport = error else {
                return XCTFail("a phone credential failure must stay retryable, got \(error)")
            }
        }
    }

    func testALegacyCodeOnlyRefusalStillCarriesTheServerCode() async throws {
        let relay = RecordingRelay()
        relay.response = WatchRelayResponse(
            requestId: "request-1",
            ok: false,
            errorMessage: "That set index is already taken.",
            retryable: false,
            errorCode: "set_index_conflict"
        )
        let client = IOSAPIClient(transport: StubTransport { _ in (200, Data()) })
        client.relay = relay
        client.requiresPhoneRelay = true
        let session = IOSSession(
            baseURL: URL(string: "http://home.local:8000")!, token: "watch-token"
        )

        do {
            _ = try await client.startWorkout(
                issuedPlanId: "plan-1", session: session, idempotencyKey: "start-key"
            )
            XCTFail("expected the relayed refusal to throw")
        } catch let error as APIError {
            guard case let .server(status, code, _, _, _) = error else {
                return XCTFail("expected a server error, got \(error)")
            }
            XCTAssertEqual(status, 400)
            XCTAssertEqual(code, "set_index_conflict")
        }
    }

    func testAnOKRelayWithoutAPayloadIsRetryableForEveryGenericOperation() async throws {
        let relay = RecordingRelay()
        relay.response = WatchRelayResponse(
            requestId: "request-1", ok: true, payload: nil
        )
        let client = IOSAPIClient(transport: StubTransport { _ in
            throw APIError.transport("offline")
        })
        client.relay = relay
        client.requiresPhoneRelay = true
        let session = IOSSession(
            baseURL: URL(string: "http://home.local:8000")!,
            token: "watch-token",
            deviceID: "watch-1"
        )
        let operations: [(String, () async throws -> Void)] = [
            ("start", {
                _ = try await client.startWorkout(
                    issuedPlanId: "plan-1", session: session, idempotencyKey: "start-key"
                )
            }),
            ("update", {
                _ = try await client.updateSet(
                    workoutId: "workout-1",
                    body: UpdateSetRequest(setId: 1, loadKg: 150),
                    session: session,
                    idempotencyKey: "update-key"
                )
            }),
            ("remove", {
                _ = try await client.removeSet(
                    workoutId: "workout-1",
                    body: RemoveSetRequest(setId: 1),
                    session: session,
                    idempotencyKey: "remove-key"
                )
            }),
            ("events", {
                _ = try await client.submitExecutionEvents(
                    workoutId: "workout-1",
                    events: [],
                    session: session,
                    idempotencyKey: "events-key"
                )
            }),
            ("abandon", {
                _ = try await client.abandonWorkout(
                    workoutId: "workout-1",
                    session: session,
                    idempotencyKey: "abandon-key"
                )
            }),
            ("bootstrap", {
                _ = try await client.bootstrap(session: session)
            })
        ]

        for (name, operation) in operations {
            do {
                try await operation()
                XCTFail("\(name) should not accept a missing relayed body")
            } catch let error as APIError {
                XCTAssertEqual(
                    error, .decoding,
                    "\(name) must be retryable, not a relay conflict"
                )
            } catch {
                XCTFail("\(name) threw \(error)")
            }
        }
    }
}
