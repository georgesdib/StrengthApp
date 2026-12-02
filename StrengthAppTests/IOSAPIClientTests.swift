import XCTest

@testable import StrengthApp
import StrengthCore

@MainActor
final class IOSAPIClientTests: XCTestCase {
    private let session = IOSSession(
        baseURL: URL(string: "http://127.0.0.1:8000")!,
        token: "token-abc"
    )

    private func makeClient(
        _ handler: @escaping (URLRequest) throws -> (Int, Data)
    ) -> (IOSAPIClient, StubTransport) {
        let transport = StubTransport(handler: handler)
        return (IOSAPIClient(transport: transport), transport)
    }

    func testUpdateSetPostsOneCorrectionKeepingTheServerIdentity() async throws {
        let (client, transport) = makeClient { request in
            XCTAssertEqual(request.url?.path, "/api/ios/v1/workouts/workout-1/update-set")
            let object = request.httpBody.flatMap {
                try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
            }
            XCTAssertEqual(object?["set_id"] as? Int, 42)
            XCTAssertEqual(object?["load_kg"] as? Double, 142.5)
            XCTAssertEqual(object?["reps"] as? Int, 3)
            XCTAssertEqual(object?["rir"] as? Int, 1)
            XCTAssertNil(object?["remove"])
            return (200, Data(Fixtures.workoutWithSet.utf8))
        }
        _ = try await client.updateSet(
            workoutId: "workout-1",
            body: UpdateSetRequest(
                setId: 42, loadKg: 142.5, reps: 3, rir: 1, velocityMps: 0.61
            ),
            session: session,
            idempotencyKey: "update-1"
        )
        XCTAssertEqual(transport.requests.count, 1)
    }

    func testRemoveSetPostsOnlyTheSelectedSetIDAndReturnsServerState() async throws {
        let (client, transport) = makeClient { request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(
                request.url?.path,
                "/api/ios/v1/workouts/workout-1/remove-set"
            )
            XCTAssertEqual(
                request.value(forHTTPHeaderField: "Authorization"),
                "Bearer token-abc"
            )
            XCTAssertEqual(
                request.value(forHTTPHeaderField: "Idempotency-Key"),
                "remove-1"
            )
            let object = request.httpBody.flatMap {
                try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
            }
            XCTAssertEqual(object?.count, 1)
            XCTAssertEqual(object?["set_id"] as? Int, 42)
            return (200, Data(Fixtures.workoutInProgress.utf8))
        }

        let result = try await client.removeSet(
            workoutId: "workout-1",
            body: RemoveSetRequest(setId: 42),
            session: session,
            idempotencyKey: "remove-1"
        )

        XCTAssertEqual(result.workoutId, "workout-1")
        XCTAssertEqual(result.status, "in_progress")
        XCTAssertEqual(result.sets?.count, 0)
        XCTAssertEqual(transport.requests.count, 1)
    }

    func testExecutionChangePostsThePhoneAuthoredChange() async throws {
        let (client, transport) = makeClient { request in
            XCTAssertEqual(
                request.url?.path,
                "/api/ios/v1/workouts/workout-1/execution"
            )
            XCTAssertEqual(request.httpMethod, "POST")
            let object = request.httpBody.flatMap {
                try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
            }
            XCTAssertEqual(object?["event_id"] as? String, "event-1")
            XCTAssertEqual(object?["change"] as? String, "substitution")
            XCTAssertEqual(object?["plan_item_index"] as? Int, 0)
            XCTAssertEqual(object?["exercise_id"] as? String, "squat")
            XCTAssertEqual(object?["prefill_load_kg"] as? Double, 95)
            XCTAssertEqual(object?["prefill_catalogue_version"] as? String, "load-catalogue/v1")
            XCTAssertNil(object?["prefill_requested"])
            return (200, Data("""
            {"execution": {"workout_id": "workout-1", "watermark": 3,
             "substitutions": [], "additions": []}}
            """.utf8))
        }

        let response = try await client.recordExecutionChange(
            workoutId: "workout-1",
            body: ExecutionChangeRequest(
                eventId: "event-1",
                change: "substitution",
                planItemIndex: 0,
                exerciseId: "squat",
                prefillLoadKg: 95,
                prefillCatalogueVersion: "load-catalogue/v1"
            ),
            session: session,
            idempotencyKey: "exec-1"
        )

        XCTAssertEqual(response.execution.watermark, 3)
        XCTAssertEqual(transport.requests.count, 1)
    }

    func testScheduledDeloadDecisionUsesExplicitPrescriptionContract() async throws {
        let (client, transport) = makeClient { request in
            XCTAssertEqual(request.url?.path, "/api/ios/v1/prescriptions")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(
                request.value(forHTTPHeaderField: "Idempotency-Key"),
                "decision-1"
            )
            let object = request.httpBody.flatMap {
                try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
            }
            let decision = object?["scheduled_deload_decision"] as? [String: Any]
            XCTAssertEqual(decision?["event_id"] as? String, "scheduled:2026-01-01:2026-02-05")
            XCTAssertEqual(decision?["decision"] as? String, "defer")
            XCTAssertEqual(decision?["expected_decision_id"] as? Int, 4)
            XCTAssertNil(object?["deload"])
            return (202, Data("""
            {"issued_plan_id":"plan-1","execution_id":"exec-1","status":"queued",
             "for_date":"2026-02-05","request_expires_at":"2026-02-05T12:00:00Z"}
            """.utf8))
        }

        _ = try await client.issuePrescription(
            IssuePrescriptionRequest(
                readinessAck: false,
                confirmations: nil,
                settings: nil,
                scheduledDeloadDecision: ScheduledDeloadDecisionRequest(
                    eventId: "scheduled:2026-01-01:2026-02-05",
                    decision: "defer",
                    expectedDecisionId: 4
                )
            ),
            session: session,
            idempotencyKey: "decision-1"
        )
        XCTAssertEqual(transport.requests.count, 1)
    }

    // MARK: Decoding

    func testBootstrapDecodesAndSendsTheBearerToken() async throws {
        let (client, transport) = makeClient { _ in (200, Data(Fixtures.bootstrap.utf8)) }
        let bootstrap = try await client.bootstrap(session: session)

        XCTAssertEqual(bootstrap.apiVersion, "1")
        XCTAssertEqual(bootstrap.serverDate, "2026-11-07")
        XCTAssertEqual(bootstrap.serverTime, "2026-11-07T16:00:00+00:00")
        XCTAssertEqual(bootstrap.utcOffsetMinutes, 0)
        XCTAssertEqual(bootstrap.serverTimezone, "GMT")
        XCTAssertEqual(
            bootstrap.capabilities,
            Capabilities(
                readiness: true,
                prescription: false,
                workoutWrite: false,
                healthkit: false,
                offline: false
            )
        )

        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.url?.path, "/api/ios/v1/bootstrap")
        XCTAssertEqual(
            request.value(forHTTPHeaderField: "Authorization"),
            "Bearer token-abc"
        )
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
    }

    func testTodayDecodesTheReadinessScoreAndNullWorkout() async throws {
        let (client, _) = makeClient { _ in (200, Data(Fixtures.today.utf8)) }
        let today = try await client.today(session: session)

        XCTAssertEqual(today.date, "2026-11-07")
        XCTAssertNil(today.activeWorkout)
        let score = try XCTUnwrap(today.readinessScore)
        XCTAssertEqual(score.status, "ready")
        XCTAssertEqual(score.score ?? 0, 0.82, accuracy: 0.0001)
        XCTAssertEqual(score.basis, "5 core fields")
        XCTAssertEqual(score.contextFlags, ["travel"])
        XCTAssertEqual(today.readiness?.override?.value ?? 0, 0.9, accuracy: 0.0001)
        XCTAssertEqual(today.readiness?.override?.reason, "felt good")
        XCTAssertEqual(today.readiness?.score?.status, "ready")
        XCTAssertEqual(today.readiness?.registryVersion, 3)
    }

    func testReadinessSchemaFetchesTheRegistryWithBearerAuth() async throws {
        let body = #"""
        {
          "registry_id": 7,
          "effective_from": "2026-11-20",
          "schema_version": 1,
          "min_core_fields": 3,
          "require_any_of": ["sleep", "energy"],
          "wearable_weight": 0.1,
          "metrics": [
            {"key": "sleep", "label": "Sleep", "role": "core", "enabled": true,
             "weight": 1.0, "baseline_days": 0, "counts_as_core": true, "order": 1,
             "min_readings": null, "slope": null, "scale_min": 1, "scale_max": 5,
             "higher_is_better": true, "unit": null}
          ]
        }
        """#
        let (client, transport) = makeClient { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.url?.path, "/api/ios/v1/readiness/schema")
            XCTAssertEqual(
                request.value(forHTTPHeaderField: "Authorization"),
                "Bearer token-abc"
            )
            return (200, Data(body.utf8))
        }

        let schema = try await client.readinessSchema(session: session)

        XCTAssertEqual(schema.registryId, 7)
        XCTAssertEqual(schema.requireAnyOf, ["sleep", "energy"])
        XCTAssertEqual(schema.enabledMetrics.map(\.key), ["sleep"])
        XCTAssertEqual(transport.requests.count, 1)
    }

    func testTodayDecodesAnActiveWorkoutSummary() async throws {
        let body = Fixtures.today.replacingOccurrences(
            of: "\"active_workout\": null",
            with: #"""
            "active_workout": {
              "workout_id": "workout-1",
              "for_date": "2026-11-07",
              "session_type": "squat",
              "status": "in_progress",
              "started_at": "2026-11-07T17:00:00+00:00",
              "plan": {"items": []},
              "sets": []
            }
            """#
        )
        let (client, _) = makeClient { _ in (200, Data(body.utf8)) }
        let today = try await client.today(session: session)
        let workout = try XCTUnwrap(today.activeWorkout)
        XCTAssertEqual(workout.workoutId, "workout-1")
        XCTAssertEqual(workout.sessionType, "squat")
        XCTAssertEqual(workout.status, "in_progress")
    }

    func testHistoryDecodesAndSendsPaging() async throws {
        let (client, transport) = makeClient { _ in (200, Data(Fixtures.history.utf8)) }
        let history = try await client.history(session: session, limit: 10, offset: 5)

        XCTAssertEqual(history.total, 2)
        XCTAssertEqual(history.limit, 50)
        XCTAssertEqual(history.offset, 0)
        XCTAssertEqual(history.sessions.count, 2)
        XCTAssertEqual(history.sessions[0].sessionId, "s2")
        XCTAssertEqual(history.sessions[0].occurredOn, "2026-11-06")
        XCTAssertEqual(history.sessions[0].sessionType, "squat")
        XCTAssertEqual(history.sessions[0].setCount, 12)
        XCTAssertEqual(history.sessions[0].workingSetCount, 9)
        XCTAssertEqual(history.sessions[0].tonnageKg, 3450.5)
        XCTAssertEqual(history.sessions[1].mainLifts, ["Competition Deadlift"])
        XCTAssertEqual(history.sessions[1].needsReview, 1)

        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.url?.path, "/api/ios/v1/history")
        XCTAssertEqual(request.url?.query, "limit=10&offset=5")
    }

    func testPairPostsTheNormalizedCodeAndLabel() async throws {
        let (client, transport) = makeClient { _ in (200, Data(Fixtures.pair.utf8)) }
        let response = try await client.pair(
            baseURL: try IOSAPIClient.validatedBaseURL("http://127.0.0.1:8000"),
            code: "1234 5678",
            label: "  Gym iPhone  "
        )

        XCTAssertEqual(response.token, "token-abc")
        XCTAssertEqual(response.device.deviceId, "device-1")
        XCTAssertEqual(response.device.label, "iPhone")

        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.path, "/api/ios/v1/pair")
        XCTAssertEqual(
            request.value(forHTTPHeaderField: "Content-Type"),
            "application/json"
        )
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        let body = try JSONDecoder().decode(
            [String: String].self,
            from: XCTUnwrap(request.httpBody)
        )
        XCTAssertEqual(body, ["code": "12345678", "label": "Gym iPhone"])
    }

    // MARK: Errors

    func test401And403MapToAuthFailures() async {
        for status in [401, 403] {
            let (client, _) = makeClient { _ in (status, Data()) }
            do {
                _ = try await client.bootstrap(session: session)
                XCTFail("expected an auth failure for \(status)")
            } catch let error as APIError {
                XCTAssertTrue(error.isAuthenticationFailure)
                if status == 401 {
                    XCTAssertEqual(error, .unauthorized)
                } else {
                    XCTAssertEqual(error, .forbidden)
                }
            } catch {
                XCTFail("unexpected error: \(error)")
            }
        }
    }

    func testValidationEnvelopeIsKeptFor400() async {
        let body = #"{"error":"pairing code must be 8 digits","fields":{"code":"must be 8 digits"}}"#
        let (client, _) = makeClient { _ in (400, Data(body.utf8)) }
        do {
            _ = try await client.pair(
                baseURL: try IOSAPIClient.validatedBaseURL("http://127.0.0.1:8000"),
                code: "12345678",
                label: "iPhone"
            )
            XCTFail("expected a validation error")
        } catch let error as APIError {
            guard case .http(let status, let message, let fields) = error else {
                return XCTFail("unexpected error: \(error)")
            }
            XCTAssertEqual(status, 400)
            XCTAssertEqual(message, "pairing code must be 8 digits")
            XCTAssertEqual(fields["code"], "must be 8 digits")
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    func testWritePreservesStructured400409And410ErrorsWithoutRetry() async throws {
        let cases: [(status: Int, code: String, message: String)] = [
            (400, "validation_error", "RIR is outside the allowed range"),
            (409, "idempotency_conflict", "operation key was already used"),
            (410, "resource_gone", "workout is no longer writable"),
        ]

        for scenario in cases {
            let responseBody = try JSONSerialization.data(withJSONObject: [
                "error": scenario.message,
                "code": scenario.code,
                "fields": ["rir": "must be between 0 and 10"],
                "details": ["source": "server-validation"],
            ])
            let (client, transport) = makeClient { request in
                XCTAssertEqual(request.httpMethod, "POST")
                XCTAssertEqual(
                    request.url?.path,
                    "/api/ios/v1/workouts/workout-1/sets"
                )
                XCTAssertEqual(
                    request.value(forHTTPHeaderField: "Idempotency-Key"),
                    "write-\(scenario.status)"
                )
                return (scenario.status, responseBody)
            }

            do {
                _ = try await client.addSet(
                    workoutId: "workout-1",
                    body: AddSetRequest(
                        exerciseId: "competition_squat",
                        loadKg: 140,
                        reps: 3,
                        rir: 11,
                        velocityMps: nil,
                        setIndex: 1,
                        planItemIndex: 0
                    ),
                    session: session,
                    idempotencyKey: "write-\(scenario.status)"
                )
                XCTFail("expected HTTP \(scenario.status) to be surfaced")
            } catch let error as APIError {
                guard case .server(let status, let code, let message, let fields, let details) = error else {
                    return XCTFail("expected a structured server error, got \(error)")
                }
                XCTAssertEqual(status, scenario.status)
                XCTAssertEqual(code, scenario.code)
                XCTAssertEqual(message, scenario.message)
                XCTAssertEqual(fields["rir"], "must be between 0 and 10")
                XCTAssertEqual(details["source"]?.stringValue, "server-validation")
            } catch {
                XCTFail("unexpected error: \(error)")
            }

            XCTAssertEqual(
                transport.requests.count,
                1,
                "a server rejection must not be retried (HTTP \(scenario.status))"
            )
        }
    }

    func test500UsesTheGenericClientMessage() async {
        let body = #"{"error":"traceback with a local path"}"#
        let (client, _) = makeClient { _ in (500, Data(body.utf8)) }
        do {
            _ = try await client.bootstrap(session: session)
            XCTFail("expected a server error")
        } catch let error as APIError {
            XCTAssertEqual(
                error.errorDescription,
                "The server could not complete the request (HTTP 500)."
            )
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    // MARK: Retries

    func testGETRetriesTransientTransportErrorsTwice() async throws {
        var calls = 0
        let (client, _) = makeClient { _ in
            calls += 1
            if calls < 3 {
                throw URLError(.timedOut)
            }
            return (200, Data(Fixtures.bootstrap.utf8))
        }
        let bootstrap = try await client.bootstrap(session: session)
        XCTAssertEqual(bootstrap.apiVersion, "1")
        XCTAssertEqual(calls, 3)
    }

    func testGETStopsAfterBoundedRetries() async {
        var calls = 0
        let (client, _) = makeClient { _ in
            calls += 1
            throw URLError(.cannotConnectToHost)
        }
        do {
            _ = try await client.bootstrap(session: session)
            XCTFail("expected a transport error")
        } catch let error as APIError {
            guard case .transport = error else {
                return XCTFail("unexpected error: \(error)")
            }
            XCTAssertEqual(calls, 3)
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    func testPairDoesNotRetry() async {
        var calls = 0
        let (client, _) = makeClient { _ in
            calls += 1
            throw URLError(.timedOut)
        }
        do {
            _ = try await client.pair(
                baseURL: try IOSAPIClient.validatedBaseURL("http://127.0.0.1:8000"),
                code: "12345678",
                label: "iPhone"
            )
            XCTFail("expected a transport error")
        } catch {
            XCTAssertEqual(calls, 1)
        }
    }

    // MARK: Input validation

    func testBaseURLValidation() throws {
        XCTAssertEqual(
            try IOSAPIClient.validatedBaseURL("http://127.0.0.1:8000/").absoluteString,
            "http://127.0.0.1:8000"
        )
        XCTAssertEqual(
            try IOSAPIClient.validatedBaseURL("http://127.0.0.1:8000").absoluteString,
            "http://127.0.0.1:8000"
        )
        XCTAssertEqual(
            try IOSAPIClient.validatedBaseURL(" https://gym.local:8443 ").absoluteString,
            "https://gym.local:8443"
        )
        for invalid in [
            "",
            "not a url",
            "ftp://127.0.0.1:8000",
            "http:///missing-host",
            "http://user:pass@127.0.0.1:8000",
            "http://127.0.0.1:8000/?x=1",
        ] {
            XCTAssertThrowsError(try IOSAPIClient.validatedBaseURL(invalid)) { error in
                guard case APIError.invalidBaseURL = error else {
                    return XCTFail("unexpected error for \(invalid): \(error)")
                }
            }
        }
    }

    func testPairingCodeNormalization() throws {
        XCTAssertEqual(try IOSAPIClient.normalizeCode("1234 5678"), "12345678")
        XCTAssertEqual(try IOSAPIClient.normalizeCode("1234-5678"), "12345678")
        XCTAssertEqual(try IOSAPIClient.normalizeCode(" 12345678 "), "12345678")
        for invalid in ["", "1234567", "123456789", "abcdefgh", "１２３４５６７８"] {
            XCTAssertThrowsError(try IOSAPIClient.normalizeCode(invalid))
        }
    }

    func testLabelNormalization() throws {
        XCTAssertEqual(try IOSAPIClient.normalizeLabel(""), "iPhone")
        XCTAssertEqual(try IOSAPIClient.normalizeLabel("  Gym  "), "Gym")
        XCTAssertThrowsError(try IOSAPIClient.normalizeLabel(String(repeating: "x", count: 41)))
    }
}
