import XCTest
@testable import StrengthApp
import StrengthCore

@MainActor
final class WatchRelayGatewayTests: XCTestCase {
    func testPhoneExecutesTheRelayedBootstrapWithTheWatchToken() async throws {
        let transport = StubTransport { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer watch-token")
            return (200, Data(Fixtures.bootstrap.utf8))
        }
        let defaults = UserDefaults(suiteName: "WatchRelayGatewayTests-\(UUID())")!
        let coordinator = WatchPairingCoordinator(
            client: IOSAPIClient(transport: transport),
            store: PairedStore(defaults: defaults)
        )
        let request = WatchRelayRequest(
            operation: .bootstrap,
            baseURL: "http://home.local:8000",
            token: "watch-token",
            deviceID: "watch-1"
        )
        let encoded = try XCTUnwrap(WatchRelayCoding.encodeRequest(request))
        let reply = expectation(description: "relay reply")
        var response: WatchRelayResponse?
        coordinator.watchConnectivityDidReceiveMessage(
            ["kind": "relay", "request": encoded]
        ) { dictionary in
            response = (dictionary["response"] as? String)
                .flatMap(WatchRelayCoding.decodeResponse)
            reply.fulfill()
        }
        await fulfillment(of: [reply], timeout: 5)
        let value = try XCTUnwrap(response)
        XCTAssertTrue(value.ok)
        XCTAssertEqual(value.requestId, request.requestId)
        let bootstrap = try JSONDecoder.withSnakeCase.decode(
            BootstrapResponse.self, from: try XCTUnwrap(value.payload)
        )
        XCTAssertEqual(bootstrap.apiVersion, "1")
    }

    func testAPhoneThatCannotReachTheServerHoldsTheSet() async throws {
        let transport = StubTransport { _ in (500, Data()) }
        let defaults = UserDefaults(suiteName: "WatchRelayGatewayTests-\(UUID())")!
        let coordinator = WatchPairingCoordinator(
            client: IOSAPIClient(transport: transport),
            store: PairedStore(defaults: defaults)
        )
        coordinator.updateSession(
            IOSSession(
                baseURL: URL(string: "http://home.local:8000")!,
                token: "phone-token",
                deviceID: "phone-1"
            ),
            homeBaseURL: "http://home.local:8000"
        )
        let workout = try JSONDecoder.withSnakeCase.decode(
            WorkoutDetail.self, from: Data(Fixtures.workoutWithSet.utf8)
        )
        var heldKey: String?
        var heldDevice: String?
        coordinator.holdAddSet = { _, key, deviceId, _ in
            heldKey = key
            heldDevice = deviceId
            return .held(workout)
        }
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let body = AddSetRequest(
            exerciseId: "competition_squat",
            loadKg: 150,
            reps: 3,
            rir: 1,
            velocityMps: nil,
            setIndex: 2,
            planItemIndex: 0
        )
        let request = WatchRelayRequest(
            operation: .addSet,
            baseURL: "http://home.local:8000",
            token: "watch-token",
            deviceID: "watch-1",
            workoutId: "workout-1",
            idempotencyKey: "watch-op-1",
            payload: try encoder.encode(body)
        )
        let encoded = try XCTUnwrap(WatchRelayCoding.encodeRequest(request))
        let reply = expectation(description: "relay reply")
        var response: WatchRelayResponse?
        coordinator.watchConnectivityDidReceiveMessage(
            ["kind": "relay", "request": encoded]
        ) { dictionary in
            response = (dictionary["response"] as? String)
                .flatMap(WatchRelayCoding.decodeResponse)
            reply.fulfill()
        }
        await fulfillment(of: [reply], timeout: 5)

        let value = try XCTUnwrap(response)
        XCTAssertTrue(value.ok, "the phone owns the set instead of failing the relay")
        XCTAssertNotEqual(value.retryable, true)
        XCTAssertEqual(heldKey, "watch-op-1")
        XCTAssertEqual(heldDevice, "watch-1")
        let returned = try JSONDecoder.withSnakeCase.decode(
            WorkoutDetail.self, from: try XCTUnwrap(value.payload)
        )
        XCTAssertEqual(returned.workoutId, "workout-1")
    }


    func testAPhoneThatCannotReachTheServerHoldsTheFinish() async throws {
        let transport = StubTransport { _ in (500, Data()) }
        let defaults = UserDefaults(suiteName: "WatchRelayGatewayTests-\(UUID())")!
        let coordinator = WatchPairingCoordinator(
            client: IOSAPIClient(transport: transport),
            store: PairedStore(defaults: defaults)
        )
        coordinator.updateSession(
            IOSSession(
                baseURL: URL(string: "http://home.local:8000")!,
                token: "phone-token",
                deviceID: "phone-1"
            ),
            homeBaseURL: "http://home.local:8000"
        )
        var heldKey: String?
        coordinator.holdFinish = { _, key, workoutId in
            heldKey = key
            XCTAssertEqual(workoutId, "workout-1")
            return true
        }
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let request = WatchRelayRequest(
            operation: .finish,
            baseURL: "http://home.local:8000",
            token: "watch-token",
            deviceID: "watch-1",
            workoutId: "workout-1",
            idempotencyKey: "watch-finish-1",
            payload: try encoder.encode(CompleteWorkoutRequest(
                sessionRpe: 8,
                notRecorded: false,
                durationMin: 45,
                notes: nil
            ))
        )
        let encoded = try XCTUnwrap(WatchRelayCoding.encodeRequest(request))
        let reply = expectation(description: "relay reply")
        var response: WatchRelayResponse?
        coordinator.watchConnectivityDidReceiveMessage(
            ["kind": "relay", "request": encoded]
        ) { dictionary in
            response = (dictionary["response"] as? String)
                .flatMap(WatchRelayCoding.decodeResponse)
            reply.fulfill()
        }
        await fulfillment(of: [reply], timeout: 5)

        let value = try XCTUnwrap(response)
        XCTAssertTrue(value.ok, "the phone owns the finish instead of failing the relay")
        XCTAssertEqual(value.held, true)
        XCTAssertNil(value.payload, "the completed body is the server's to produce")
        XCTAssertEqual(heldKey, "watch-finish-1")
    }

    func testARejectedFinishIsNotHeld() async throws {
        let transport = StubTransport { _ in
            (409, Data(#"{"error":"not active","code":"workout_not_active"}"#.utf8))
        }
        let defaults = UserDefaults(suiteName: "WatchRelayGatewayTests-\(UUID())")!
        let coordinator = WatchPairingCoordinator(
            client: IOSAPIClient(transport: transport),
            store: PairedStore(defaults: defaults)
        )
        coordinator.updateSession(
            IOSSession(
                baseURL: URL(string: "http://home.local:8000")!,
                token: "phone-token",
                deviceID: "phone-1"
            ),
            homeBaseURL: "http://home.local:8000"
        )
        var held = false
        coordinator.holdFinish = { _, _, _ in
            held = true
            return true
        }
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let request = WatchRelayRequest(
            operation: .finish,
            baseURL: "http://home.local:8000",
            token: "watch-token",
            deviceID: "watch-1",
            workoutId: "workout-1",
            idempotencyKey: "watch-finish-2",
            payload: try encoder.encode(CompleteWorkoutRequest(
                sessionRpe: nil,
                notRecorded: true,
                durationMin: nil,
                notes: nil
            ))
        )
        let encoded = try XCTUnwrap(WatchRelayCoding.encodeRequest(request))
        let reply = expectation(description: "relay reply")
        var response: WatchRelayResponse?
        coordinator.watchConnectivityDidReceiveMessage(
            ["kind": "relay", "request": encoded]
        ) { dictionary in
            response = (dictionary["response"] as? String)
                .flatMap(WatchRelayCoding.decodeResponse)
            reply.fulfill()
        }
        await fulfillment(of: [reply], timeout: 5)

        let value = try XCTUnwrap(response)
        XCTAssertFalse(value.ok)
        XCTAssertNotEqual(value.held, true)
        XCTAssertFalse(held, "a refusal is never held")
    }
    func testARejectedRelayIsNotHeld() async throws {
        let transport = StubTransport { _ in (409, Data(#"{"error":"closed","code":"reconciliation_window_closed"}"#.utf8)) }
        let defaults = UserDefaults(suiteName: "WatchRelayGatewayTests-\(UUID())")!
        let coordinator = WatchPairingCoordinator(
            client: IOSAPIClient(transport: transport),
            store: PairedStore(defaults: defaults)
        )
        coordinator.updateSession(
            IOSSession(
                baseURL: URL(string: "http://home.local:8000")!,
                token: "phone-token",
                deviceID: "phone-1"
            ),
            homeBaseURL: "http://home.local:8000"
        )
        var held = false
        coordinator.holdAddSet = { _, _, _, _ in
            held = true
            return .declined
        }
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let request = WatchRelayRequest(
            operation: .addSet,
            baseURL: "http://home.local:8000",
            token: "watch-token",
            deviceID: "watch-1",
            workoutId: "workout-1",
            idempotencyKey: "watch-op-2",
            payload: try encoder.encode(AddSetRequest(
                exerciseId: "competition_squat",
                loadKg: 150,
                reps: 3,
                rir: 1,
                velocityMps: nil,
                setIndex: 2,
                planItemIndex: 0
            ))
        )
        let encoded = try XCTUnwrap(WatchRelayCoding.encodeRequest(request))
        let reply = expectation(description: "relay reply")
        var response: WatchRelayResponse?
        coordinator.watchConnectivityDidReceiveMessage(
            ["kind": "relay", "request": encoded]
        ) { dictionary in
            response = (dictionary["response"] as? String)
                .flatMap(WatchRelayCoding.decodeResponse)
            reply.fulfill()
        }
        await fulfillment(of: [reply], timeout: 5)

        let value = try XCTUnwrap(response)
        XCTAssertFalse(value.ok, "a 4xx is the server's answer and reaches the watch as a rejection")
        XCTAssertFalse(held, "a refusal is never held")
    }
}

private extension JSONDecoder {
    static var withSnakeCase: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }
}

