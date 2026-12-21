import XCTest
@testable import StrengthApp
import StrengthCore

@MainActor
final class WatchRelayGatewayTests: XCTestCase {
    func testRelayedBootstrapUsesThePairedOriginAndPhoneCredential() async throws {
        var captured: URLRequest?
        let transport = StubTransport { request in
            captured = request
            return (200, Data(Fixtures.bootstrap.utf8))
        }
        let coordinator = makeCoordinator(transport: transport)
        let request = WatchRelayRequest(
            operation: .bootstrap,
            baseURL: "http://watch-chosen.local:9000",
            token: "watch-token",
            deviceID: "watch-1"
        )
        let value = try await sendRelay(request, coordinator: coordinator)
        XCTAssertTrue(value.ok)
        XCTAssertEqual(value.requestId, request.requestId)
        XCTAssertEqual(captured?.url?.host, "home.local")
        XCTAssertEqual(
            captured?.value(forHTTPHeaderField: "Authorization"), "Bearer phone-token"
        )
        let bootstrap = try JSONDecoder.withSnakeCase.decode(
            BootstrapResponse.self, from: try XCTUnwrap(value.payload)
        )
        XCTAssertEqual(bootstrap.apiVersion, "1")
    }

    func testRelayedTodayUsesThePairedPhoneOriginAndCredential() async throws {
        var captured: URLRequest?
        let transport = StubTransport { request in
            captured = request
            return (200, Data(Fixtures.today.utf8))
        }
        let coordinator = makeCoordinator(transport: transport)
        let request = WatchRelayRequest(
            operation: .today,
            baseURL: "http://watch-chosen.local:9000",
            token: "",
            deviceID: "watch-1"
        )

        let value = try await sendRelay(request, coordinator: coordinator)

        XCTAssertTrue(value.ok)
        XCTAssertEqual(captured?.url?.host, "home.local")
        XCTAssertEqual(
            captured?.value(forHTTPHeaderField: "Authorization"), "Bearer phone-token"
        )
        let today = try JSONDecoder.withSnakeCase.decode(
            TodayResponse.self, from: try XCTUnwrap(value.payload)
        )
        XCTAssertNotNil(today)
    }

    func testAPhoneThatCannotReachTheServerHoldsTheSet() async throws {
        let transport = StubTransport { _ in (500, Data()) }
        let coordinator = makeCoordinator(transport: transport)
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

    /// #42 item 5: a set captured before a re-pair keeps its stored origin on relay retry, so
    /// the same idempotency key never resends with a different body. The request carries the
    /// new session's device id; the body carries the origin the set was captured under.
    func testRelayedAddSetPreservesStoredOriginAfterRepair() async throws {
        var capturedBodies: [Data] = []
        let transport = StubTransport { request in
            if let body = request.httpBody { capturedBodies.append(body) }
            return (200, Data(Fixtures.workoutWithSet.utf8))
        }
        // The re-paired watch is the live link the relay authenticates; only the body keeps
        // the pre-repair origin it was captured under.
        let coordinator = makeCoordinator(
            transport: transport,
            link: FaultTestData.watchLink(deviceID: "watch-new")
        )
        let body = AddSetRequest(
            exerciseId: "competition_squat",
            loadKg: 150,
            reps: 3,
            rir: 1,
            velocityMps: nil,
            setIndex: 2,
            planItemIndex: 0,
            originDeviceId: "watch-old"
        )
        let request = WatchRelayRequest(
            operation: .addSet,
            baseURL: "http://home.local:8000",
            token: "watch-token",
            deviceID: "watch-new",
            workoutId: "workout-1",
            idempotencyKey: "watch-op-repair",
            payload: try snakeCaseEncoder().encode(body)
        )
        let value = try await sendRelay(request, coordinator: coordinator)
        XCTAssertTrue(value.ok)
        let sent = try JSONDecoder.withSnakeCase.decode(
            AddSetRequest.self, from: try XCTUnwrap(capturedBodies.last)
        )
        XCTAssertEqual(
            sent.originDeviceId, "watch-old",
            "the stored origin is preserved, not re-stamped with the new session device"
        )
    }

    func testRelayedAddSetFillsOriginWhenBodyOmitsIt() async throws {
        var capturedBodies: [Data] = []
        let transport = StubTransport { request in
            if let body = request.httpBody { capturedBodies.append(body) }
            return (200, Data(Fixtures.workoutWithSet.utf8))
        }
        let coordinator = makeCoordinator(transport: transport)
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
            idempotencyKey: "watch-op-no-origin",
            payload: try snakeCaseEncoder().encode(body)
        )
        let value = try await sendRelay(request, coordinator: coordinator)
        XCTAssertTrue(value.ok)
        let sent = try JSONDecoder.withSnakeCase.decode(
            AddSetRequest.self, from: try XCTUnwrap(capturedBodies.last)
        )
        XCTAssertEqual(sent.originDeviceId, "watch-1")
    }

    func testAPhoneThatCannotReachTheServerHoldsTheFinish() async throws {
        let transport = StubTransport { _ in (500, Data()) }
        let coordinator = makeCoordinator(transport: transport)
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
        let coordinator = makeCoordinator(transport: transport)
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
        let coordinator = makeCoordinator(transport: transport)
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

    // MARK: Corrections, removals and abandon (WP4, D-R8)

    func testPhoneExecutesRelayedCorrectionWithPhoneCredential() async throws {
        var capturedPath: String?
        var capturedAuth: String?
        var capturedBody: UpdateSetRequest?
        let transport = StubTransport { request in
            capturedPath = request.url?.path
            capturedAuth = request.value(forHTTPHeaderField: "Authorization")
            capturedBody = request.httpBody.flatMap {
                try? JSONDecoder.withSnakeCase.decode(UpdateSetRequest.self, from: $0)
            }
            return (200, Data(Fixtures.workoutWithSet.utf8))
        }
        let coordinator = makeCoordinator(transport: transport)
        var relayed: WorkoutDetail?
        coordinator.onRelayedWorkout = { relayed = $0 }
        let body = UpdateSetRequest(
            setId: 1, loadKg: 155, reps: 5, rir: 1, velocityMps: 0.7
        )
        let request = WatchRelayRequest(
            operation: .updateSet,
            baseURL: "http://home.local:8000",
            token: "watch-token",
            deviceID: "watch-1",
            workoutId: "workout-1",
            idempotencyKey: "watch-update-1",
            payload: try snakeCaseEncoder().encode(body)
        )

        let response = try await sendRelay(request, coordinator: coordinator)

        XCTAssertTrue(response.ok)
        XCTAssertNotEqual(response.retryable, true)
        XCTAssertNotNil(response.payload)
        XCTAssertEqual(capturedPath, "/api/ios/v1/workouts/workout-1/update-set")
        XCTAssertEqual(capturedAuth, "Bearer phone-token")
        XCTAssertEqual(capturedBody, body)
        XCTAssertEqual(relayed?.workoutId, "workout-1")
    }

    func testPhoneExecutesRelayedRemovalWithPhoneCredential() async throws {
        var capturedPath: String?
        var capturedBody: RemoveSetRequest?
        let transport = StubTransport { request in
            capturedPath = request.url?.path
            capturedBody = request.httpBody.flatMap {
                try? JSONDecoder.withSnakeCase.decode(RemoveSetRequest.self, from: $0)
            }
            return (200, Data(Fixtures.workoutInProgress.utf8))
        }
        let coordinator = makeCoordinator(transport: transport)
        var relayed: WorkoutDetail?
        coordinator.onRelayedWorkout = { relayed = $0 }
        let body = RemoveSetRequest(setId: 1)
        let request = WatchRelayRequest(
            operation: .removeSet,
            baseURL: "http://home.local:8000",
            token: "watch-token",
            deviceID: "watch-1",
            workoutId: "workout-1",
            idempotencyKey: "watch-remove-1",
            payload: try snakeCaseEncoder().encode(body)
        )

        let response = try await sendRelay(request, coordinator: coordinator)

        XCTAssertTrue(response.ok)
        XCTAssertNotEqual(response.retryable, true)
        XCTAssertEqual(capturedPath, "/api/ios/v1/workouts/workout-1/remove-set")
        XCTAssertEqual(capturedBody, body)
        XCTAssertEqual(relayed?.workoutId, "workout-1")
    }

    func testPhoneExecutesRelayedAbandon() async throws {
        var capturedPath: String?
        let abandoned = Fixtures.workoutWithSet.replacingOccurrences(
            of: "\"status\": \"in_progress\"",
            with: "\"status\": \"abandoned\""
        )
        let transport = StubTransport { request in
            capturedPath = request.url?.path
            return (200, Data(abandoned.utf8))
        }
        let coordinator = makeCoordinator(transport: transport)
        var relayed: WorkoutDetail?
        coordinator.onRelayedWorkout = { relayed = $0 }
        let request = WatchRelayRequest(
            operation: .abandon,
            baseURL: "http://home.local:8000",
            token: "watch-token",
            deviceID: "watch-1",
            workoutId: "workout-1",
            idempotencyKey: "watch-abandon-1"
        )

        let response = try await sendRelay(request, coordinator: coordinator)

        XCTAssertTrue(response.ok)
        XCTAssertEqual(capturedPath, "/api/ios/v1/workouts/workout-1/abandon")
        XCTAssertEqual(relayed?.status, "abandoned")
        let payload = try JSONDecoder.withSnakeCase.decode(
            WorkoutDetail.self, from: try XCTUnwrap(response.payload)
        )
        XCTAssertEqual(payload.status, "abandoned")
    }

    func testAFailedRelayedCorrectionOrRemovalIsRetryableAndNotHeld() async throws {
        let transport = StubTransport { _ in (500, Data()) }
        let coordinator = makeCoordinator(transport: transport)
        var holdCalls = 0
        coordinator.holdHandoffOperation = { _, _, _ in
            holdCalls += 1
            return .declined
        }
        let update = WatchRelayRequest(
            operation: .updateSet,
            baseURL: "http://home.local:8000",
            token: "watch-token",
            deviceID: "watch-1",
            workoutId: "workout-1",
            idempotencyKey: "watch-update-2",
            payload: try snakeCaseEncoder().encode(UpdateSetRequest(setId: 1, loadKg: 155))
        )
        let removal = WatchRelayRequest(
            operation: .removeSet,
            baseURL: "http://home.local:8000",
            token: "watch-token",
            deviceID: "watch-1",
            workoutId: "workout-1",
            idempotencyKey: "watch-remove-2",
            payload: try snakeCaseEncoder().encode(RemoveSetRequest(setId: 1))
        )

        let updateResponse = try await sendRelay(update, coordinator: coordinator)
        let removeResponse = try await sendRelay(removal, coordinator: coordinator)

        XCTAssertFalse(updateResponse.ok)
        XCTAssertEqual(updateResponse.retryable, true)
        XCTAssertNotEqual(updateResponse.held, true)
        XCTAssertFalse(removeResponse.ok)
        XCTAssertEqual(removeResponse.retryable, true)
        XCTAssertNotEqual(removeResponse.held, true)
        XCTAssertEqual(holdCalls, 0, "a live-relayed correction or removal has no per-kind hold")
    }

    func testARefusedRelayedCorrectionIsNotRetryable() async throws {
        let transport = StubTransport { _ in
            (
                409,
                Data(
                    #"{"error":"This set was removed.","code":"late_event_rejected"}"#.utf8
                )
            )
        }
        let coordinator = makeCoordinator(transport: transport)
        let request = WatchRelayRequest(
            operation: .updateSet,
            baseURL: "http://home.local:8000",
            token: "watch-token",
            deviceID: "watch-1",
            workoutId: "workout-1",
            idempotencyKey: "watch-update-3",
            payload: try snakeCaseEncoder().encode(UpdateSetRequest(setId: 1, loadKg: 155))
        )

        let response = try await sendRelay(request, coordinator: coordinator)

        XCTAssertFalse(response.ok)
        XCTAssertNotEqual(response.retryable, true)
        XCTAssertEqual(response.errorCode, "late_event_rejected")
    }

    // MARK: Helpers

    func testARelayedPhoneCredentialFailureStaysRetryableAndReportsThePhoneFailure() async throws {
        let transport = StubTransport { _ in (401, Data()) }
        let coordinator = makeCoordinator(transport: transport)
        let probe = AuthProbe()
        let failed = expectation(description: "phone authentication failure")
        coordinator.onAuthenticationFailure = { message in
            probe.messages.append(message ?? "")
            failed.fulfill()
        }
        let request = WatchRelayRequest(
            operation: .start,
            baseURL: "http://home.local:8000",
            token: "watch-token",
            deviceID: "watch-1",
            issuedPlanId: "plan-1",
            idempotencyKey: "watch-start-401"
        )

        let response = try await sendRelay(request, coordinator: coordinator)

        XCTAssertFalse(response.ok)
        XCTAssertEqual(response.retryable, true)
        XCTAssertNil(response.errorStatus, "the phone's 401 is not the watch's credential failure")
        XCTAssertEqual(response.errorCode, "phone_authentication_required")
        await fulfillment(of: [failed], timeout: 5)
        XCTAssertEqual(probe.messages.count, 1)
    }

    func testARefusedRelayedWriteKeepsTheServerStatusForTheWatch() async throws {
        let transport = StubTransport { _ in
            (403, Data(#"{"error":"This watch is read-only.","code":"watch_read_only"}"#.utf8))
        }
        let coordinator = makeCoordinator(transport: transport)
        let probe = AuthProbe()
        coordinator.onAuthenticationFailure = { _ in probe.messages.append("called") }
        let request = WatchRelayRequest(
            operation: .updateSet,
            baseURL: "http://home.local:8000",
            token: "watch-token",
            deviceID: "watch-1",
            workoutId: "workout-1",
            idempotencyKey: "watch-update-403",
            payload: try snakeCaseEncoder().encode(UpdateSetRequest(setId: 1, loadKg: 155))
        )

        let response = try await sendRelay(request, coordinator: coordinator)

        XCTAssertFalse(response.ok)
        XCTAssertNotEqual(response.retryable, true)
        XCTAssertEqual(response.errorStatus, 403)
        XCTAssertEqual(response.errorCode, "watch_read_only")
        XCTAssertTrue(probe.messages.isEmpty, "403 is a permission refusal, not credential death")
    }

    func testARevokedWatchCannotWriteThroughTheLiveRelay() async throws {
        let transport = StubTransport { _ in (200, Data(Fixtures.workoutWithSet.utf8)) }
        let coordinator = makeCoordinator(
            transport: transport, link: FaultTestData.watchLink(revoked: true)
        )
        let request = WatchRelayRequest(
            operation: .start,
            baseURL: "http://home.local:8000",
            token: "watch-token",
            deviceID: "watch-1",
            issuedPlanId: "plan-1",
            idempotencyKey: "watch-revoked-start"
        )

        let response = try await sendRelay(request, coordinator: coordinator)

        XCTAssertFalse(response.ok)
        XCTAssertEqual(response.retryable, false)
        XCTAssertEqual(response.errorStatus, 403)
        XCTAssertEqual(response.errorCode, "watch_not_authorized")
        XCTAssertTrue(transport.requests.isEmpty, "the revoked watch never reaches the server")
    }

    func testALiveRelayFromStaleOrUnknownDevicesIsRejected() async throws {
        let senderIDs: [String?] = ["watch-stale", nil, "watch-2"]
        for senderID in senderIDs {
            let transport = StubTransport { _ in (200, Data(Fixtures.workoutWithSet.utf8)) }
            let coordinator = makeCoordinator(transport: transport)
            let request = WatchRelayRequest(
                operation: .start,
                baseURL: "http://home.local:8000",
                token: "watch-token",
                deviceID: senderID,
                issuedPlanId: "plan-1",
                idempotencyKey: "watch-stale-start"
            )

            let response = try await sendRelay(request, coordinator: coordinator)

            XCTAssertFalse(response.ok)
            XCTAssertEqual(response.retryable, false)
            XCTAssertEqual(response.errorStatus, 403)
            XCTAssertEqual(response.errorCode, "watch_not_authorized")
            XCTAssertTrue(transport.requests.isEmpty)
        }
    }

    func testALiveRelayWithoutAPairedLinkIsRejected() async throws {
        let transport = StubTransport { _ in (200, Data(Fixtures.workoutWithSet.utf8)) }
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
        let request = WatchRelayRequest(
            operation: .start,
            baseURL: "http://home.local:8000",
            token: "watch-token",
            deviceID: "watch-1",
            issuedPlanId: "plan-1",
            idempotencyKey: "watch-unpaired-start"
        )

        let response = try await sendRelay(request, coordinator: coordinator)

        XCTAssertFalse(response.ok)
        XCTAssertEqual(response.retryable, false)
        XCTAssertEqual(response.errorStatus, 403)
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testARelayedBootstrapPhoneCredentialFailureStaysRetryableAndReportsThePhoneFailure() async throws {
        let transport = StubTransport { _ in (401, Data()) }
        let coordinator = makeCoordinator(transport: transport)
        let probe = AuthProbe()
        let failed = expectation(description: "phone authentication failure")
        coordinator.onAuthenticationFailure = { message in
            probe.messages.append(message ?? "")
            failed.fulfill()
        }
        let request = WatchRelayRequest(
            operation: .bootstrap,
            baseURL: "http://home.local:8000",
            token: "watch-token",
            deviceID: "watch-1"
        )

        let response = try await sendRelay(request, coordinator: coordinator)

        XCTAssertFalse(response.ok)
        XCTAssertEqual(response.retryable, true)
        XCTAssertNil(response.errorStatus, "the phone's 401 is not the watch's credential failure")
        XCTAssertEqual(response.errorCode, "phone_authentication_required")
        await fulfillment(of: [failed], timeout: 5)
        XCTAssertEqual(probe.messages.count, 1)
    }

    func testLostLiveRelaySetAckRepeatsTheRenumberedBodyAndKey() async throws {
        let base = try JSONDecoder.withSnakeCase.decode(
            WorkoutDetail.self, from: Data(Fixtures.workoutWithSet.utf8)
        )
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        var currentWorkout = base
        var received: [AddSetRequest] = []
        var receipts: [String: (body: AddSetRequest, payload: Data)] = [:]
        let transport = StubTransport { request in
            let key = request.value(forHTTPHeaderField: "Idempotency-Key") ?? ""
            let body = try XCTUnwrap(request.httpBody.flatMap {
                try? JSONDecoder.withSnakeCase.decode(AddSetRequest.self, from: $0)
            })
            received.append(body)
            if let receipt = receipts[key] {
                guard receipt.body == body else {
                    return (
                        400,
                        Data(#"{"error":"idempotency conflict","code":"idempotency_conflict"}"#.utf8)
                    )
                }
                return (200, receipt.payload)
            }
            let newSet = WorkoutSet(
                setId: 2,
                exerciseId: body.exerciseId,
                setIndex: body.setIndex,
                planItemIndex: body.planItemIndex,
                loadKg: body.loadKg,
                reps: body.reps,
                rir: body.rir,
                velocity: body.velocityMps,
                source: "manual",
                repsDetail: nil,
                repSummary: nil,
                substitutesPlanItemIndex: body.substitutesPlanItemIndex,
                originDeviceId: body.originDeviceId
            )
            let workout = base.replacingPreservingProvenance(
                sets: (base.sets ?? []) + [newSet]
            )
            let payload = try encoder.encode(workout)
            receipts[key] = (body, payload)
            return (200, payload)
        }
        let coordinator = makeCoordinator(transport: transport)
        coordinator.currentWorkout = { currentWorkout }
        coordinator.onRelayedWorkout = { currentWorkout = $0 }
        let body = AddSetRequest(
            exerciseId: "competition_squat",
            loadKg: 150,
            reps: 3,
            rir: 1,
            velocityMps: nil,
            setIndex: 1,
            planItemIndex: 0
        )
        let request = WatchRelayRequest(
            operation: .addSet,
            baseURL: "http://home.local:8000",
            token: "watch-token",
            deviceID: "watch-1",
            workoutId: "workout-1",
            idempotencyKey: "watch-live-\(UUID().uuidString)",
            payload: try snakeCaseEncoder().encode(body)
        )

        let first = try await sendRelay(request, coordinator: coordinator)
        let second = try await sendRelay(request, coordinator: coordinator)

        XCTAssertTrue(first.ok)
        XCTAssertTrue(second.ok, "the retry must replay the stored receipt, not conflict")
        XCTAssertEqual(received.count, 2)
        XCTAssertEqual(received.map(\.setIndex), [2, 2], "the renumbered index is pinned")
        XCTAssertEqual(received.first, received.last, "the retry body is byte-for-byte the first")
        XCTAssertNil(second.errorStatus)
    }

    func testRelayedStartUpdateRemoveAndAbandonDoNotJournalOnThePhone() async throws {
        let journalURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("issue34-relay-journal-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: journalURL) }
        let journal = MutationJournal(fileURL: journalURL)
        var journalCounts: [Int] = []
        let transport = StubTransport { _ in
            journalCounts.append(
                journal.all(
                    for: "phone-1", serverURL: "http://home.local:8000"
                ).count
            )
            return (200, Data(Fixtures.workoutWithSet.utf8))
        }
        let coordinator = makeCoordinator(transport: transport, journal: journal)
        let encoder = snakeCaseEncoder()
        let requests = [
            WatchRelayRequest(
                operation: .start,
                baseURL: "http://home.local:8000",
                token: "watch-token",
                deviceID: "watch-1",
                issuedPlanId: "plan-1",
                idempotencyKey: "relay-start-\(UUID().uuidString)"
            ),
            WatchRelayRequest(
                operation: .updateSet,
                baseURL: "http://home.local:8000",
                token: "watch-token",
                deviceID: "watch-1",
                workoutId: "workout-1",
                idempotencyKey: "relay-update-\(UUID().uuidString)",
                payload: try encoder.encode(UpdateSetRequest(setId: 1, loadKg: 155))
            ),
            WatchRelayRequest(
                operation: .removeSet,
                baseURL: "http://home.local:8000",
                token: "watch-token",
                deviceID: "watch-1",
                workoutId: "workout-1",
                idempotencyKey: "relay-remove-\(UUID().uuidString)",
                payload: try encoder.encode(RemoveSetRequest(setId: 1))
            ),
            WatchRelayRequest(
                operation: .abandon,
                baseURL: "http://home.local:8000",
                token: "watch-token",
                deviceID: "watch-1",
                workoutId: "workout-1",
                idempotencyKey: "relay-abandon-\(UUID().uuidString)"
            )
        ]

        for request in requests {
            let response = try await sendRelay(request, coordinator: coordinator)
            XCTAssertTrue(response.ok, "\(request.operation) should succeed")
        }

        XCTAssertEqual(journalCounts.count, requests.count)
        XCTAssertTrue(
            journalCounts.allSatisfy { $0 == 0 },
            "a relayed watch write must not become a second phone journal authority"
        )
        XCTAssertTrue(
            journal.all(for: "phone-1", serverURL: "http://home.local:8000").isEmpty
        )
    }

    private func makeCoordinator(
        transport: HTTPTransport,
        link: PairedWatch = FaultTestData.watchLink(),
        journal: MutationJournal? = nil
    ) -> WatchPairingCoordinator {
        let defaults = UserDefaults(suiteName: "WatchRelayGatewayTests-\(UUID())")!
        let store = PairedStore(defaults: defaults)
        store.watchLink = link
        let coordinator = WatchPairingCoordinator(
            client: IOSAPIClient(transport: transport, journal: journal),
            store: store
        )
        coordinator.updateSession(
            IOSSession(
                baseURL: URL(string: "http://home.local:8000")!,
                token: "phone-token",
                deviceID: "phone-1"
            ),
            homeBaseURL: "http://home.local:8000"
        )
        return coordinator
    }

    private func sendRelay(
        _ request: WatchRelayRequest,
        coordinator: WatchPairingCoordinator
    ) async throws -> WatchRelayResponse {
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
        return try XCTUnwrap(response)
    }

    private func snakeCaseEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return encoder
    }

    private final class AuthProbe {
        var messages: [String] = []
    }
}

private extension JSONDecoder {
    static var withSnakeCase: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }
}
