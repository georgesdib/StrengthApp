import XCTest

@testable import StrengthApp
import StrengthCore

@MainActor
final class Phase2ClientTests: XCTestCase {
    private let session = IOSSession(
        baseURL: URL(string: "http://127.0.0.1:8000")!,
        token: "token-abc"
    )

    private func body(_ request: URLRequest) -> [String: Any] {
        guard let data = request.httpBody,
              let object = try? JSONSerialization.jsonObject(with: data),
              let dictionary = object as? [String: Any] else {
            return [:]
        }
        return dictionary
    }

    func testPlanDecodesInjuryModified() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let plan = try decoder.decode(
            PrescriptionPlan.self,
            from: Data(#"{"items":[],"injury_modified":{"applied":true,"omitted_slots":[{"slot":"bench_support","reason":"no eligible candidate"}],"omitted_required_patterns":["horizontal_push"]}}"#.utf8)
        )
        XCTAssertEqual(plan.injuryModified?.applied, true)
        XCTAssertEqual(plan.injuryModified?.omittedSlots?.first?.slot, "bench_support")
        XCTAssertEqual(plan.injuryModified?.omittedRequiredPatterns, ["horizontal_push"])
    }

    func testPlanDecodesNeutralModifiedSession() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let plan = try decoder.decode(
            PrescriptionPlan.self,
            from: Data(#"{"items":[],"modified_session":{"applied":true,"cause":"constraint","label":"Modified session","omitted_slots":[{"slot":"bench_support","cause":"constraint","reason":"a recorded hard constraint excludes every candidate"}],"omitted_required_patterns":["horizontal_push"]}}"#.utf8)
        )
        XCTAssertNil(plan.injuryModified)
        XCTAssertEqual(plan.modifiedSession?.cause, "constraint")
        XCTAssertEqual(plan.modifiedSession?.isInjuryCaused, false)
        XCTAssertEqual(plan.modifiedSession?.omittedSlots?.first?.cause, "constraint")
        XCTAssertEqual(
            plan.modifiedSession?.omittedSlots?.first?.reason,
            "a recorded hard constraint excludes every candidate"
        )
    }

    func testPlanItemChoicesListRepeatedOccurrences() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let plan = try decoder.decode(
            PrescriptionPlan.self,
            from: Data(#"{"items":[{"order_index":0,"exercise_id":"competition_squat","sets":3,"reps_low":5,"reps_high":5,"load_kg":140,"rir_target":2},{"order_index":1,"exercise_id":"bench_press","sets":4,"reps_low":5,"reps_high":5,"load_kg":100,"rir_target":2},{"order_index":2,"exercise_id":"competition_squat","sets":2,"reps_low":3,"reps_high":3,"load_kg":120,"rir_target":3}]}"#.utf8)
        )
        let choices = plan.choices(for: "competition_squat")
        XCTAssertEqual(choices.count, 2)
        XCTAssertEqual(choices.map(\.index), [0, 2])
        XCTAssertEqual(choices[0].label, "Item 1 · 3 sets · 5 · 140.0 kg · RIR 2")
        XCTAssertEqual(choices[1].label, "Item 3 · 2 sets · 3 · 120.0 kg · RIR 3")
        XCTAssertNil(plan.uniquePlanItemIndex(for: "competition_squat"))
        XCTAssertEqual(plan.resolvedPlanItemIndex(for: "competition_squat", selected: 2), 2)
        XCTAssertNil(plan.resolvedPlanItemIndex(for: "competition_squat", selected: nil))
        XCTAssertNil(plan.resolvedPlanItemIndex(for: "competition_squat", selected: 99))
        XCTAssertEqual(plan.choices(for: "bench_press").count, 1)
        XCTAssertEqual(plan.uniquePlanItemIndex(for: "bench_press"), 1)
        XCTAssertEqual(plan.resolvedPlanItemIndex(for: "bench_press", selected: nil), 1)
    }

    func testOperationKeyReusesOnlyTheExactBody() {
        var token = OperationKey<AddSetRequest>()
        let first = AddSetRequest(
            exerciseId: "competition_squat", loadKg: 140, reps: 3,
            rir: 2, velocityMps: 0.62, setIndex: 1, planItemIndex: 0
        )
        let key = token.use(first)
        XCTAssertEqual(token.use(first), key)

        let changed = AddSetRequest(
            exerciseId: "competition_squat", loadKg: 140, reps: 4,
            rir: 2, velocityMps: 0.62, setIndex: 1, planItemIndex: 0
        )
        let changedKey = token.use(changed)
        XCTAssertNotEqual(changedKey, key)

        token.acknowledged()
        XCTAssertNil(token.body)
        XCTAssertNotEqual(token.use(changed), changedKey)
    }

    func testPlanItemAttributionOnlyUsesAUniqueExercise() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let repeated = try decoder.decode(
            PrescriptionPlan.self,
            from: Data(#"{"items":[{"order_index":0,"exercise_id":"competition_squat"},{"order_index":1,"exercise_id":"bench_press"},{"order_index":2,"exercise_id":"competition_squat"}]}"#.utf8)
        )
        XCTAssertNil(repeated.uniquePlanItemIndex(for: "competition_squat"))
        XCTAssertEqual(repeated.uniquePlanItemIndex(for: "bench_press"), 1)
        XCTAssertNil(repeated.uniquePlanItemIndex(for: "deadlift"))

        let unique = try decoder.decode(
            PrescriptionPlan.self,
            from: Data(#"{"items":[{"order_index":0,"exercise_id":"competition_squat"},{"order_index":1,"exercise_id":"bench_press"}]}"#.utf8)
        )
        XCTAssertEqual(unique.uniquePlanItemIndex(for: "competition_squat"), 0)
        XCTAssertEqual(unique.uniquePlanItemIndex(for: "bench_press"), 1)
    }
    func testJournaledMutationReplaysWithOriginalKeyAndBody() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("client-journal-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let journal = MutationJournal(fileURL: url)
        let transport = StubTransport { _ in
            throw URLError(.timedOut)
        }
        let client = IOSAPIClient(transport: transport, journal: journal)
        let session = IOSSession(
            baseURL: URL(string: "http://127.0.0.1:8000")!,
            token: "token-abc",
            deviceID: "device-1"
        )
        let body = AddSetRequest(
            exerciseId: "competition_squat", loadKg: 140, reps: 3,
            rir: 2, velocityMps: 0.62, setIndex: 1, planItemIndex: 0
        )
        do {
            _ = try await client.addSet(
                workoutId: "workout-1", body: body,
                session: session, idempotencyKey: "operation-1"
            )
            XCTFail("expected a transport failure")
        } catch {
            // The journal must retain the attempted operation.
        }
        let entries = journal.all(
            for: "device-1", serverURL: "http://127.0.0.1:8000"
        )
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].kind, .addSet)
        XCTAssertEqual(entries[0].operationId, "operation-1")

        transport.handler = { _ in
            (200, Data(Fixtures.workoutWithSet.utf8))
        }
        let replayed: WorkoutDetail = try await client.replay(
            entries[0], session: session
        )
        XCTAssertEqual(replayed.workoutId, "workout-1")
        XCTAssertEqual(replayed.sets?.count, 1)
        XCTAssertTrue(
            journal.all(for: "device-1", serverURL: "http://127.0.0.1:8000").isEmpty
        )
        XCTAssertEqual(transport.requests.count, 2)
        XCTAssertEqual(transport.requests[0].httpBody, transport.requests[1].httpBody)
        XCTAssertEqual(
            transport.requests[0].value(forHTTPHeaderField: "Idempotency-Key"),
            "operation-1"
        )
        XCTAssertEqual(
            transport.requests[1].value(forHTTPHeaderField: "Idempotency-Key"),
            "operation-1"
        )
    }

    func testIssuePrescriptionDoesNotSendAnExecutionTarget() async throws {
        let transport = StubTransport { _ in
            (202, Data(Fixtures.planAck.utf8))
        }
        let client = IOSAPIClient(transport: transport)
        _ = try await client.issuePrescription(
            IssuePrescriptionRequest(
                confirmations: nil,
                settings: nil
            ),
            session: session,
            idempotencyKey: "key-pairing-issue"
        )
        let issueRequest = try XCTUnwrap(transport.requests.first)
        let json = body(issueRequest)
        XCTAssertNil(json["execution_target"])
    }

    func testIssuePrescriptionSendsConfirmationsAndSettings() async throws {
        let transport = StubTransport { request in
            if request.url?.path == "/api/ios/v1/plans/current" {
                return (200, Data(Fixtures.plansReady.utf8))
            }
            return (202, Data(Fixtures.planAck.utf8))
        }
        let client = IOSAPIClient(transport: transport)
        let ack = try await client.issuePrescription(
            IssuePrescriptionRequest(
                confirmations: ["drop": false],
                settings: PlanSettings(
                    sessionType: "squat",
                    minimumSession: true,
                    minimumTargetMinutes: 45
                )
            ),
            session: session,
            idempotencyKey: "key-issue"
        )
        XCTAssertEqual(ack.issuedPlanId, "plan-1")
        XCTAssertEqual(ack.status, "queued")

        let issueRequest = try XCTUnwrap(
            transport.requests.first { $0.url?.path == "/api/ios/v1/prescriptions" }
        )
        XCTAssertEqual(issueRequest.value(forHTTPHeaderField: "Idempotency-Key"), "key-issue")
        let json = body(issueRequest)
        XCTAssertNil(json["readiness_ack"])
        let confirmations = json["confirmations"] as? [String: Bool]
        XCTAssertEqual(confirmations?["drop"], false)
        let settings = json["settings"] as? [String: Any]
        XCTAssertEqual(settings?["session_type"] as? String, "squat")
        XCTAssertEqual(settings?["minimum_session"] as? Bool, true)
        XCTAssertEqual(settings?["minimum_target_minutes"] as? Int, 45)
        XCTAssertNil(json["plan"])
        XCTAssertNil(json["execution_target"])

        // The plan itself comes from the authoritative read, never from the POST response.
        let state = try await client.planState(session: session)
        XCTAssertEqual(state.status, "ready")
        XCTAssertEqual(state.issuedPlan?.plan.items.first?.exerciseId, "competition_squat")
        XCTAssertEqual(state.issuedPlan?.plan.items.first?.loadKg, 140)
        let readRequest = try XCTUnwrap(
            transport.requests.first { $0.url?.path == "/api/ios/v1/plans/current" }
        )
        XCTAssertNil(readRequest.value(forHTTPHeaderField: "Idempotency-Key"))
    }

    func testPlanStateDecodesNoSessionDetails() async throws {
        let transport = StubTransport { request in
            XCTAssertEqual(request.url?.path, "/api/ios/v1/plans/current")
            return (200, Data(#"{"status":"error","error":{"code":"no_session_available","message":"no session type is available","reasons":{"squat":"slot 'bench_support'"},"suggestions":["log a current symptom reading for the blocking region"]}}"#.utf8))
        }
        let state = try await IOSAPIClient(transport: transport).planState(session: session)
        XCTAssertEqual(state.error?.code, "no_session_available")
        XCTAssertEqual(state.error?.reasons?["squat"], "slot 'bench_support'")
        XCTAssertEqual(
            state.error?.suggestions,
            ["log a current symptom reading for the blocking region"]
        )
    }

    func testStartAndAddSetSendSnakeCaseBodies() async throws {
        let transport = StubTransport { request in
            if request.url?.path.hasSuffix("/sets") == true {
                return (200, Data(Fixtures.workoutWithSet.utf8))
            }
            return (200, Data(Fixtures.workoutInProgress.utf8))
        }
        let client = IOSAPIClient(transport: transport)
        let started = try await client.startWorkout(
            issuedPlanId: "plan-1",
            session: session,
            idempotencyKey: "key-start"
        )
        XCTAssertEqual(started.workoutId, "workout-1")
        XCTAssertEqual(started.status, "in_progress")
        let startBody = body(try XCTUnwrap(transport.requests.first))
        XCTAssertEqual(startBody["issued_plan_id"] as? String, "plan-1")

        let updated = try await client.addSet(
            workoutId: "workout-1",
            body: AddSetRequest(
                exerciseId: "competition_squat",
                loadKg: 140,
                reps: 3,
                rir: 2,
                velocityMps: 0.62,
                setIndex: 1,
                planItemIndex: 0
            ),
            session: session,
            idempotencyKey: "key-set"
        )
        XCTAssertEqual(updated.sets?.count, 1)
        XCTAssertEqual(updated.sets?.first?.velocity, 0.62)
        let setRequest = try XCTUnwrap(transport.requests.last)
        XCTAssertEqual(setRequest.url?.path, "/api/ios/v1/workouts/workout-1/sets")
        XCTAssertEqual(setRequest.value(forHTTPHeaderField: "Idempotency-Key"), "key-set")
        let setBody = body(setRequest)
        XCTAssertEqual(setBody["exercise_id"] as? String, "competition_squat")
        XCTAssertEqual(setBody["velocity_mps"] as? Double, 0.62)
        XCTAssertEqual(setBody["set_index"] as? Int, 1)
        XCTAssertEqual(setBody["plan_item_index"] as? Int, 0)
    }

    func testFormCompleteAndAbandonBodies() async throws {
        let transport = StubTransport { request in
            if request.url?.path.hasSuffix("/form") == true {
                return (200, Data(Fixtures.workoutWithSet.utf8))
            }
            return (200, Data(Fixtures.workoutCompleted.utf8))
        }
        let client = IOSAPIClient(transport: transport)
        _ = try await client.rateForm(
            workoutId: "workout-1",
            body: FormRatingRequest(
                exerciseId: "competition_squat", rating: 4, note: nil
            ),
            session: session,
            idempotencyKey: "key-form"
        )
        let formBody = body(try XCTUnwrap(transport.requests.last))
        XCTAssertEqual(formBody["exercise_id"] as? String, "competition_squat")
        XCTAssertEqual(formBody["rating"] as? Int, 4)

        let completed = try await client.completeWorkout(
            workoutId: "workout-1",
            body: CompleteWorkoutRequest(
                sessionRpe: 7, notRecorded: false, durationMin: 45, notes: "good"
            ),
            session: session,
            idempotencyKey: "key-complete"
        )
        XCTAssertEqual(completed.status, "completed")
        XCTAssertEqual(completed.sessionRpe, 7)
        let completeBody = body(try XCTUnwrap(transport.requests.last))
        XCTAssertEqual(completeBody["session_rpe"] as? Double, 7)
        XCTAssertEqual(completeBody["not_recorded"] as? Bool, false)
        XCTAssertEqual(completeBody["duration_min"] as? Double, 45)
        XCTAssertEqual(completeBody["notes"] as? String, "good")

        _ = try await client.abandonWorkout(
            workoutId: "workout-1",
            session: session,
            idempotencyKey: "key-abandon"
        )
        let abandonRequest = try XCTUnwrap(transport.requests.last)
        XCTAssertEqual(abandonRequest.url?.path, "/api/ios/v1/workouts/workout-1/abandon")
        XCTAssertEqual(body(abandonRequest).count, 0)
    }

    func testProgressDecodesAndSendsWindow() async throws {
        let transport = StubTransport { _ in
            (200, Data(Fixtures.progress.utf8))
        }
        let client = IOSAPIClient(transport: transport)
        let progress = try await client.progress(weeks: 8, session: session)
        XCTAssertEqual(progress.coverage.sessions, 2)
        XCTAssertEqual(progress.volume.first?.pattern, "squat")
        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.url?.path, "/api/ios/v1/progress")
        let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)
        XCTAssertTrue(components?.queryItems?.contains(
            URLQueryItem(name: "weeks", value: "8")
        ) == true)
    }

    func testMutationsDoNotRetryTransportFailures() async throws {
        let transport = StubTransport { _ in
            throw URLError(.timedOut)
        }
        let client = IOSAPIClient(transport: transport)
        do {
            _ = try await client.addSet(
                workoutId: "workout-1",
                body: AddSetRequest(
                    exerciseId: "competition_squat", loadKg: 140, reps: 3,
                    rir: 2, velocityMps: nil, setIndex: 1, planItemIndex: 0
                ),
                session: session,
                idempotencyKey: "key-noretry"
            )
            XCTFail("expected a transport failure")
        } catch let error as APIError {
            guard case .transport = error else {
                return XCTFail("expected transport, got \(error)")
            }
        }
        XCTAssertEqual(transport.requests.count, 1)
    }
}

@MainActor
final class Phase2AppModelTests: XCTestCase {
    private func makeDefaults() -> (UserDefaults, String) {
        let suite = "com.georgesdibpersonalteam.StrengthApp.phase2tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    func testDiagnosticsTextSummarisesStateWithoutSecrets() async {
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(Fixtures.today.utf8))
            default:
                return (404, Data())
            }
        }
        let (model, defaults, suite, _) = pairedModel(transport: transport)
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()

        let text = model.diagnosticsText
        XCTAssertTrue(text.contains("StrengthApp"))
        XCTAssertTrue(text.contains("server:"))
        XCTAssertTrue(text.contains("watch:"))
        XCTAssertTrue(text.contains("healthkit:"))
        XCTAssertFalse(text.contains("token-abc"), "diagnostics must never include the token")
    }

    func testHealthKitImportUsesAJournaledBodyweightRequestAndRefreshesToday() async {
        let fake = FakeHealthKitBodyweightProvider()
        fake.selection = healthKitSelection()
        var healthKitBodies: [[String: Any]] = []
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(Fixtures.today.utf8))
            case "/api/ios/v1/healthkit/readiness":
                if let data = request.httpBody,
                   let object = try? JSONSerialization.jsonObject(with: data),
                   let body = object as? [String: Any] {
                    healthKitBodies.append(body)
                }
                return (200, Data("{}".utf8))
            default:
                return (404, Data())
            }
        }
        let (model, defaults, suite, _) = pairedModel(transport: transport, healthKit: fake)
        defer { defaults.removePersistentDomain(forName: suite) }

        await model.onLaunch()
        await model.setHealthKitEnabled(true)

        XCTAssertTrue(model.healthKitEnabled)
        XCTAssertEqual(fake.authorizationRequests, 1)
        XCTAssertEqual(model.healthKitState, .eligibleSample)
        XCTAssertEqual(healthKitBodies.count, 1)
        let samples = healthKitBodies[0]["samples"] as? [[String: Any]] ?? []
        XCTAssertEqual(samples.count, 1)
        XCTAssertEqual(samples[0]["field"] as? String, "bodyweight_kg")
        XCTAssertEqual((samples[0]["value"] as? NSNumber)?.doubleValue, 82.4)
        XCTAssertNil(samples[0]["hrv_ms"])
        XCTAssertNil(samples[0]["rhr_bpm"])
        XCTAssertEqual(healthKitBodies[0]["date"] as? String, "2026-11-07")
        XCTAssertTrue(model.pendingMutations.isEmpty)
    }

    /// The merged sync runs at most once per server day; the Settings button overrides the day
    /// stamp, but an unchanged weigh-in is still not re-posted.
    func testHealthKitSyncRunsOncePerServerDayAndForceRerunsIt() async {
        let fake = FakeHealthKitBodyweightProvider()
        fake.selection = healthKitSelection()
        var posts = 0
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(Fixtures.today.utf8))
            case "/api/ios/v1/healthkit/readiness":
                posts += 1
                return (200, Data("{}".utf8))
            default:
                return (404, Data())
            }
        }
        let (model, defaults, suite, _) = pairedModel(
            transport: transport, healthKit: fake, healthKitEnabled: true
        )
        defer { defaults.removePersistentDomain(forName: suite) }

        await model.onLaunch()
        XCTAssertEqual(posts, 1)
        XCTAssertEqual(fake.selectionCalls, 1)

        // A second activation on the same server day does no work at all.
        await model.syncHealthKit()
        XCTAssertEqual(posts, 1)
        XCTAssertEqual(fake.selectionCalls, 1)

        // A forced sync reads HealthKit again, but the same sample is not re-posted.
        await model.syncHealthKit(force: true, authorize: true)
        XCTAssertEqual(posts, 1)
        XCTAssertEqual(fake.selectionCalls, 2)

        // A new weigh-in, a new HealthKit UUID, is posted.
        fake.selection = healthKitSelection(sampleID: "sample-weight-2")
        await model.syncHealthKit(force: true, authorize: true)
        XCTAssertEqual(posts, 2)
    }

    /// A locked iPhone cannot be read, but that is not a sync failure: the raw HealthKit error must
    /// not reach Today and the run must not be stamped, so the next activation retries it.
    func testALockedHealthStoreIsRetriedInsteadOfReported() async {
        let fake = FakeHealthKitBodyweightProvider()
        fake.selection = healthKitSelection()
        fake.error = HealthKitBodyweightError.databaseInaccessible
        var posts = 0
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(Fixtures.today.utf8))
            case "/api/ios/v1/healthkit/readiness":
                posts += 1
                return (200, Data("{}".utf8))
            default:
                return (404, Data())
            }
        }
        let (model, defaults, suite, _) = pairedModel(
            transport: transport, healthKit: fake, healthKitEnabled: true
        )
        defer { defaults.removePersistentDomain(forName: suite) }

        await model.onLaunch()

        XCTAssertEqual(posts, 0)
        XCTAssertNil(model.mutationError, "a locked store is retried, never reported")
        XCTAssertEqual(model.healthKitState, .enabled)

        // The unlock happens: the same day runs again because the failed run was not stamped.
        fake.error = nil
        await model.syncHealthKit()

        XCTAssertEqual(posts, 1)
        XCTAssertEqual(model.healthKitState, .eligibleSample)
        XCTAssertNil(model.mutationError)
    }

    /// An import that fails leaves its message on Today. A later sync that completes supersedes it,
    /// so the banner disappears without force-quitting the app.
    func testASuccessfulHealthSyncClearsTheErrorItsFailedRunLeft() async {
        let fake = FakeHealthKitBodyweightProvider()
        fake.selection = healthKitSelection()
        var posts = 0
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(Fixtures.today.utf8))
            case "/api/ios/v1/healthkit/readiness":
                posts += 1
                return (200, Data("{}".utf8))
            default:
                return (404, Data())
            }
        }
        let (model, defaults, suite, _) = pairedModel(
            transport: transport, healthKit: fake, healthKitEnabled: true
        )
        defer { defaults.removePersistentDomain(forName: suite) }

        await model.onLaunch()
        XCTAssertEqual(posts, 1)

        fake.error = HealthKitBodyweightError.query("HealthKit could not be read.")
        await model.syncHealthKit(force: true, authorize: true)
        XCTAssertEqual(model.mutationError, "HealthKit could not be read.")

        // The same weigh-in is not re-posted, but the run completes, so the stale banner clears.
        fake.error = nil
        await model.syncHealthKit(force: true, authorize: true)

        XCTAssertEqual(posts, 1)
        XCTAssertNil(model.mutationError)
        XCTAssertEqual(model.healthKitState, .eligibleSample)
    }

    func testLaunchDoesNotPromptWhenWorkoutWriteAccessIsUndetermined() async {
        // Automatic launch and foreground paths never prompt. A reinstall is handled by the
        // explicit HealthKit switch/Sync now, or by the finish writer's workout-write profile.
        let fake = FakeHealthKitBodyweightProvider()
        let transport = StubTransport { _ in (404, Data()) }
        let (model, defaults, suite, _) = pairedModel(
            transport: transport, healthKit: fake, healthKitEnabled: true
        )
        defer { defaults.removePersistentDomain(forName: suite) }

        await model.onLaunch()

        XCTAssertEqual(fake.authorizationRequests, 0)
        XCTAssertTrue(model.healthKitEnabled)
    }

    func testWriteAccessIsNotAskedForWhenTheOptInIsOff() async {
        let fake = FakeHealthKitBodyweightProvider()
        let transport = StubTransport { _ in (404, Data()) }
        let (model, defaults, suite, _) = pairedModel(transport: transport, healthKit: fake)
        defer { defaults.removePersistentDomain(forName: suite) }

        await model.onLaunch()

        XCTAssertEqual(fake.authorizationRequests, 0)
    }

    func testHealthKitNoSampleIsIndeterminateAndDoesNotPost() async {
        let fake = FakeHealthKitBodyweightProvider()
        fake.selection = HealthKitBodyweightSelection(bodyweight: nil)
        var posted = false
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(Fixtures.today.utf8))
            case "/api/ios/v1/healthkit/readiness":
                posted = true
                return (200, Data("{}".utf8))
            default:
                return (404, Data())
            }
        }
        let (model, defaults, suite, _) = pairedModel(transport: transport, healthKit: fake)
        defer { defaults.removePersistentDomain(forName: suite) }

        await model.onLaunch()
        await model.setHealthKitEnabled(true)

        XCTAssertEqual(model.healthKitState, .noEligibleSample)
        XCTAssertFalse(posted)
        XCTAssertTrue(model.pendingMutations.isEmpty)
    }

    private func healthKitSelection(
        sampleID: String = "sample-weight"
    ) -> HealthKitBodyweightSelection {
        let bodyweight = HealthKitBodyweightObservation(
            value: 82.4,
            sampleID: sampleID,
            sampleAt: Date(),
            sourceName: "Scale",
            sourceBundleID: "com.example.scale",
            sourceClass: .unknown,
            sourceModel: nil,
            sourceManufacturer: nil
        )
        return HealthKitBodyweightSelection(bodyweight: bodyweight)
    }

    private func waitForCounter(_ counter: TestCounter, atLeast target: Int) async {
        for _ in 0..<200 {
            if counter.value >= target { return }
            await Task.yield()
        }
    }

    func testConcurrentRefreshRequestsAreCoalescedWithoutLosingFinalGet() async {
        let gate = TestGate()
        let todayCount = TestCounter()
        let transport = AsyncStubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                let count = todayCount.increment()
                if count == 2 { await gate.wait() }
                return (200, Data(Fixtures.today.utf8))
            default:
                return (404, Data())
            }
        }
        let (model, defaults, suite, _) = pairedModel(transport: transport)
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()

        let first = Task { await model.refresh() }
        await waitForCounter(todayCount, atLeast: 2)
        let second = Task { await model.refresh() }
        await Task.yield()
        await gate.openGate()

        let firstOutcome = await first.value
        let secondOutcome = await second.value
        XCTAssertTrue(firstOutcome.succeeded)
        XCTAssertTrue(secondOutcome.succeeded)
        XCTAssertEqual(todayCount.value, 3)
    }

    func testHealthKitPostSurvivesRefreshFailureWithoutRetryingMutation() async {
        let todayCount = TestCounter()
        let healthKitCount = TestCounter()
        let fake = FakeHealthKitBodyweightProvider()
        fake.selection = healthKitSelection()
        let transport = AsyncStubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                let count = todayCount.increment()
                if count >= 2 {
                    return (500, Data(#"{"error":"temporary","code":"server_error"}"#.utf8))
                }
                return (200, Data(Fixtures.today.utf8))
            case "/api/ios/v1/healthkit/readiness":
                _ = healthKitCount.increment()
                return (200, Data("{}".utf8))
            default:
                return (404, Data())
            }
        }
        let (model, defaults, suite, _) = pairedModel(transport: transport, healthKit: fake)
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        await model.setHealthKitEnabled(true)

        XCTAssertEqual(healthKitCount.value, 1)
        XCTAssertNotNil(model.healthKitRefreshError)
        XCTAssertEqual(model.healthKitState, .eligibleSample)
        XCTAssertTrue(model.pendingMutations.isEmpty)
    }

    func testImportStartedDuringRefreshWaitsAndThenRefreshesAgain() async {
        let gate = TestGate()
        let todayCount = TestCounter()
        let healthKitCount = TestCounter()
        let fake = FakeHealthKitBodyweightProvider()
        fake.selection = healthKitSelection()
        let transport = AsyncStubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                let count = todayCount.increment()
                if count == 3 { await gate.wait() }
                return (200, Data(Fixtures.today.utf8))
            case "/api/ios/v1/healthkit/readiness":
                _ = healthKitCount.increment()
                return (200, Data("{}".utf8))
            default:
                return (404, Data())
            }
        }
        let (model, defaults, suite, _) = pairedModel(transport: transport, healthKit: fake)
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        await model.setHealthKitEnabled(true)
        XCTAssertEqual(healthKitCount.value, 1)

        let refreshTask = Task { await model.refresh() }
        await waitForCounter(todayCount, atLeast: 3)
        // A new weigh-in arrives while the refresh is in flight: the follow-up run must post it
        // once the lock is free. The same sample would be skipped, which a separate test covers.
        fake.selection = healthKitSelection(sampleID: "sample-weight-2")
        let importTask = Task { await model.importHealthKit() }
        await Task.yield()
        await gate.openGate()
        _ = await refreshTask.value
        _ = await importTask.value

        XCTAssertEqual(healthKitCount.value, 2)
        XCTAssertEqual(todayCount.value, 4)
        XCTAssertNil(model.healthKitRefreshError)
    }

    func testRepVelocityParserAcceptsOptionalDetailAndRejectsBadInput() throws {
        let parsed = try RepVelocityParser.parse("0.62, 0.58 0.54", reps: 3)
        XCTAssertEqual(parsed?.map(\.repIndex), [1, 2, 3])
        XCTAssertEqual(parsed?.map(\.velocityMps), [0.62, 0.58, 0.54])
        XCTAssertNil(try RepVelocityParser.parse("  ", reps: 3))
        XCTAssertThrowsError(try RepVelocityParser.parse("0.62, 0.58, 0.54, 0.50", reps: 3))
        XCTAssertThrowsError(try RepVelocityParser.parse("0.62, nope", reps: 3))
    }

    func testRefreshWithHealthKitDoesNotImportAfterFailedRefresh() async {
        var failToday = false
        let fake = FakeHealthKitBodyweightProvider()
        fake.selection = healthKitSelection()
        let transport = AsyncStubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                if failToday {
                    return (500, Data(#"{"error":"temporary","code":"server_error"}"#.utf8))
                }
                return (200, Data(Fixtures.today.utf8))
            case "/api/ios/v1/healthkit/readiness":
                return (200, Data("{}".utf8))
            default:
                return (404, Data())
            }
        }
        let (model, defaults, suite, _) = pairedModel(
            transport: transport, healthKit: fake, healthKitEnabled: true
        )
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        XCTAssertEqual(fake.selectionCalls, 1)

        failToday = true
        await model.refreshWithHealthKit()
        XCTAssertEqual(fake.selectionCalls, 1)
    }

    func testHistoryDetailDecodesOutlineDurationAndSets() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let detail = try decoder.decode(HistoryDetail.self, from: Data(#"""
        {
          "session_id": "s1",
          "occurred_on": "2026-11-08",
          "workout_label": "Squat",
          "session_type": "squat",
          "set_count": 2,
          "duration_min": 44.5,
          "duration_basis": "measured",
          "tonnage_kg": 1200,
          "main_lifts": ["competition_squat"],
          "exercise_heart_rates": [
            {"exercise_id": "competition_squat", "avg_bpm": 132, "max_bpm": 158, "samples": 42}
          ],
          "sets": [
            {"set_id": 1, "exercise_id": "competition_squat", "load_kg": 140, "reps": 3, "rir": 2},
            {"set_id": 2, "exercise_id": "competition_squat", "load_kg": 130, "reps": 5, "rir": 3}
          ]
        }
        """#.utf8))
        XCTAssertEqual(detail.durationMin, 44.5)
        XCTAssertEqual(detail.durationBasis, "measured")
        XCTAssertEqual(detail.sets?.count, 2)
        XCTAssertEqual(detail.sets?.first?.summary, "140.0 kg × 3 · RIR 2")
        XCTAssertEqual(detail.exerciseHeartRates?.first?.summary, "132 avg / 158 max bpm")
    }

    func testWorkoutFormRatingLookupDistinguishesCurrentRating() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let workout = try decoder.decode(WorkoutDetail.self, from: Data(#"""
        {
          "workout_id": "w1",
          "status": "in_progress",
          "forms": [
            {"form_id": 1, "exercise_id": "competition_squat", "rating": 4},
            {"form_id": 2, "exercise_id": "competition_bench_press", "rating": 3}
          ]
        }
        """#.utf8))
        XCTAssertEqual(workout.formRating(for: "competition_squat")?.rating, 4)
        XCTAssertEqual(workout.formRating(for: "competition_bench_press")?.rating, 3)
        XCTAssertNil(workout.formRating(for: "competition_deadlift"))
    }

    func testExerciseCatalogueAndPlanItemAttributionDecode() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let catalogue = try decoder.decode(
            ExerciseCatalogueResponse.self,
            from: Data(#"""
            {"exercises":[
              {"id":"competition_squat","display":"Competition Squat","pattern":"squat"},
              {"id":"bench_press","display":"Bench Press","pattern":null}
            ]}
            """#.utf8)
        )
        XCTAssertEqual(catalogue.exercises.count, 2)
        XCTAssertEqual(catalogue.exercises[0].display, "Competition Squat")
        XCTAssertNil(catalogue.exercises[1].pattern)

        let set = try decoder.decode(
            WorkoutSet.self,
            from: Data(#"""
            {"set_id":1,"exercise_id":"competition_squat","set_index":1,
             "plan_item_index":2,"load_kg":140,"reps":3}
            """#.utf8)
        )
        XCTAssertEqual(set.planItemIndex, 2)
        XCTAssertEqual(set.exerciseId, "competition_squat")
    }

    func testPrescriptionWarmupDecodes() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let item = try decoder.decode(
            PrescriptionItem.self,
            from: Data(#"""
            {"order_index":0,"exercise_id":"competition_squat","sets":3,
             "warmup":[
               {"percent":0.126,"reps":10,"load_kg":20.0},
               {"percent":0.5,"reps":5,"load_kg":80.0}
             ]}
            """#.utf8)
        )
        XCTAssertEqual(item.warmup?.count, 2)
        XCTAssertEqual(item.warmup?.first?.reps, 10)
        XCTAssertEqual(item.warmup?.first?.loadKg, 20.0)
        XCTAssertEqual(item.warmup?.last?.percent, 0.5)
    }

    func testPlanIdentityUsesStableOrderIndexAfterRemoval() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let plan = try decoder.decode(
            PrescriptionPlan.self,
            from: Data(#"""
            {"items":[
              {"order_index":1,"exercise_id":"competition_bench_press"},
              {"order_index":2,"exercise_id":"competition_squat"}
            ]}
            """#.utf8)
        )
        XCTAssertEqual(plan.choices(for: "competition_bench_press").first?.index, 0)
        XCTAssertEqual(plan.choices(for: "competition_bench_press").first?.identity, 1)
        XCTAssertEqual(plan.resolvedPlanItemIdentity(for: "competition_bench_press", selected: nil), 1)
        XCTAssertEqual(plan.resolvedPlanItemIdentity(for: "competition_squat", selected: nil), 2)
    }

    func testOfflineCapturePersistsAddFormFinishAndCancellation() async throws {
        var offline = false
        let transport = StubTransport { request in
            if offline {
                return (500, Data())
            }
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(Fixtures.today.utf8))
            case "/api/ios/v1/prescriptions":
                return (202, Data(Fixtures.planAck.utf8))
            case "/api/ios/v1/plans/current":
                return (200, Data(Fixtures.plansReady.utf8))
            case "/api/ios/v1/workouts":
                return (200, Data(Fixtures.workoutInProgress.utf8))
            default:
                return (404, Data())
            }
        }
        let offlineURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("offline-integration-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: offlineURL) }
        let captureStore = OfflineCaptureStore(fileURL: offlineURL)
        let (model, defaults, suite, _) = pairedModel(
            transport: transport,
            offlineStore: captureStore
        )
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        await model.issuePrescription(idempotencyKey: "issue-offline")
        let started = await model.startWorkout(idempotencyKey: "start-offline")
        XCTAssertTrue(started)
        await model.syncOfflineCapture()
        let workoutId = try XCTUnwrap(model.activeWorkout?.workoutId)

        offline = true
        let add = AddSetRequest(
            exerciseId: "competition_squat",
            loadKg: 140,
            reps: 3,
            rir: 2,
            velocityMps: nil,
            setIndex: 1,
            planItemIndex: 0
        )
        let added = await model.addSet(add, idempotencyKey: "offline-set")
        XCTAssertTrue(added)
        XCTAssertTrue(model.activeWorkout?.sets?.last?.isPendingLocal == true)
        let substitutedAdd = AddSetRequest(
            exerciseId: "front_squat",
            loadKg: 140,
            reps: 3,
            rir: 2,
            velocityMps: nil,
            setIndex: 1,
            planItemIndex: nil,
            substitutesPlanItemIndex: 0
        )
        let substituted = await model.addSet(
            substitutedAdd,
            idempotencyKey: "offline-substituted-set"
        )
        XCTAssertTrue(substituted)
        XCTAssertEqual(model.activeWorkout?.sets?.last?.substitutesPlanItemIndex, 0)
        guard case .addSet(let queuedSet)? = try captureStore.load().operations.last?.body else {
            return XCTFail("the substituted set should be durably queued")
        }
        XCTAssertEqual(queuedSet.substitutesPlanItemIndex, 0)
        let rated = await model.rateForm(
            FormRatingRequest(exerciseId: "competition_squat", rating: 4, note: nil),
            idempotencyKey: "offline-form"
        )
        XCTAssertTrue(rated)
        XCTAssertEqual(
            model.activeWorkout?.formRating(for: "competition_squat")?.formId,
            -1
        )
        let finishOutcome = await model.completeWorkoutWithOutcome(
            CompleteWorkoutRequest(
                sessionRpe: 7,
                notRecorded: false,
                durationMin: nil,
                notes: "offline"
            ),
            idempotencyKey: "offline-finish"
        )
        guard case .durablyQueued? = finishOutcome else {
            return XCTFail("offline completion must be reported as durably queued")
        }
        XCTAssertTrue(model.offlineFinishPending)
        XCTAssertEqual(
            model.pendingOfflineOperations.map(\.kind),
            [.addSet, .addSet, .rateForm, .completeWorkout]
        )

        let (relaunched, relaunchDefaults, relaunchSuite, _) = pairedModel(
            transport: transport,
            offlineStore: captureStore
        )
        defer { relaunchDefaults.removePersistentDomain(forName: relaunchSuite) }
        await relaunched.onLaunch()
        XCTAssertEqual(relaunched.activeWorkout?.workoutId, workoutId)
        XCTAssertEqual(
            relaunched.activeWorkout?.sets?.first(where: { $0.exerciseId == "front_squat" })?.substitutesPlanItemIndex,
            0
        )
        XCTAssertEqual(relaunched.pendingOfflineCount, 4)
        XCTAssertTrue(relaunched.offlineFinishPending)

        let localSetId = try XCTUnwrap(relaunched.pendingOfflineOperations.first?.localSetId)
        let cancelledFinish = await relaunched.cancelOfflineFinish()
        XCTAssertTrue(cancelledFinish)
        XCTAssertEqual(relaunched.pendingOfflineCount, 3)
        XCTAssertFalse(relaunched.offlineFinishPending)
        let cancelledSet = await relaunched.cancelOfflineSet(localSetId: localSetId)
        XCTAssertTrue(cancelledSet)
        XCTAssertEqual(relaunched.pendingOfflineCount, 2)
        XCTAssertNil(relaunched.activeWorkout?.sets?.first(where: { $0.setId == localSetId }))
    }

    func testOfflineCaptureSyncReplaysWhenServerWorkoutMatches() async throws {
        var online = true
        let activeToday = #"{"date":"2026-11-07","active_workout":"# + Fixtures.workoutInProgress + "}"
        let transport = StubTransport { request in
            guard online else { return (500, Data()) }
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(activeToday.utf8))
            case "/api/ios/v1/prescriptions":
                return (202, Data(Fixtures.planAck.utf8))
            case "/api/ios/v1/plans/current":
                return (200, Data(Fixtures.plansReady.utf8))
            case "/api/ios/v1/workouts":
                return (200, Data(Fixtures.workoutInProgress.utf8))
            case "/api/ios/v1/workouts/workout-1/sets":
                return (200, Data(Fixtures.workoutWithSet.utf8))
            default:
                return (404, Data())
            }
        }
        let offlineURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("offline-sync-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: offlineURL) }
        let (model, defaults, suite, _) = pairedModel(
            transport: transport,
            offlineStore: OfflineCaptureStore(fileURL: offlineURL)
        )
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        await model.issuePrescription(idempotencyKey: "issue-sync")
        let started = await model.startWorkout(idempotencyKey: "start-sync")
        XCTAssertTrue(started)
        await model.syncOfflineCapture()

        online = false
        let add = AddSetRequest(
            exerciseId: "competition_squat", loadKg: 140, reps: 3,
            rir: 2, velocityMps: nil, setIndex: 1, planItemIndex: 0
        )
        let queued = await model.addSet(add, idempotencyKey: "sync-set")
        XCTAssertTrue(queued)
        XCTAssertEqual(model.pendingOfflineCount, 1)

        online = true
        await model.syncOfflineCapture()
        XCTAssertEqual(model.pendingOfflineCount, 0)
        XCTAssertNil(model.offlineSyncError)
        XCTAssertTrue(transport.requests.contains {
            $0.url?.path == "/api/ios/v1/workouts/workout-1/sets"
        })
    }

    /// A queued finish carries the completion it owed: the replay sends the finished session's
    /// telemetry in the same pass instead of reporting work that needs attention.
    func testAQueuedFinishDeliversTheCompletionItOwedInTheSameReplay() async throws {
        var online = true
        let activeToday = #"{"date":"2026-11-07","active_workout":"# + Fixtures.workoutInProgress + "}"
        let transport = StubTransport { request in
            guard online else { return (500, Data()) }
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(activeToday.utf8))
            case "/api/ios/v1/prescriptions":
                return (202, Data(Fixtures.planAck.utf8))
            case "/api/ios/v1/plans/current":
                return (200, Data(Fixtures.plansReady.utf8))
            case "/api/ios/v1/workouts":
                return (200, Data(Fixtures.workoutInProgress.utf8))
            case "/api/ios/v1/workouts/workout-1/complete":
                return (200, Data(Fixtures.workoutCompleted.utf8))
            case "/api/ios/v1/workouts/workout-1/execution-events":
                return (200, Data(#"{"workout_id":"workout-1","accepted":[],"duplicates":[],"received_at":"2026-11-07T11:00:00Z"}"#.utf8))
            default:
                return (404, Data())
            }
        }
        let offlineURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("owed-completion-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: offlineURL) }
        let captureStore = OfflineCaptureStore(fileURL: offlineURL)
        let (model, defaults, suite, _) = pairedModel(
            transport: transport, offlineStore: captureStore
        )
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        await model.issuePrescription(idempotencyKey: "issue-owed")
        let started = await model.startWorkout(idempotencyKey: "start-owed")
        XCTAssertTrue(started)
        await model.syncOfflineCapture()

        online = false
        let outcome = await model.completeWorkoutWithOutcome(
            CompleteWorkoutRequest(
                sessionRpe: 7, notRecorded: false, durationMin: nil, notes: "owed"
            ),
            idempotencyKey: "finish-owed"
        )
        guard case .durablyQueued? = outcome else {
            return XCTFail("offline completion must be reported as durably queued")
        }
        online = true
        // The completion the finish could not record sits behind the queued finish.
        XCTAssertTrue(model.queueCompletionsAfterFinish([ExecutionEvent(
            eventId: "33333333-3333-8333-8333-333333333333",
            eventType: .exerciseCompleted,
            occurredAt: "2026-11-07T10:30:00Z",
            payload: ["exercise_id": .string("competition_squat")]
        )], workoutId: "workout-1"))
        XCTAssertEqual(
            model.pendingOfflineOperations.map(\.kind),
            [.completeWorkout, .executionEvents],
            "the owed completion is queued behind the finish that owed it"
        )

        await model.syncOfflineCapture()

        XCTAssertEqual(model.pendingOfflineCount, 0)
        XCTAssertNil(
            model.offlineSyncError,
            "owed telemetry is accepted late, not work that needs attention"
        )
        XCTAssertTrue(transport.requests.contains {
            $0.url?.path == "/api/ios/v1/workouts/workout-1/execution-events"
        }, "the completion the finish owed must be delivered after it")
    }

    func testAnExecutionChangeReplaysBeforeTheSetsItIntroduces() async throws {
        var online = true
        let activeToday = #"{"date":"2026-11-07","active_workout":"# + Fixtures.workoutInProgress + "}"
        let transport = StubTransport { request in
            guard online else { return (500, Data()) }
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(activeToday.utf8))
            case "/api/ios/v1/prescriptions":
                return (202, Data(Fixtures.planAck.utf8))
            case "/api/ios/v1/plans/current":
                return (200, Data(Fixtures.plansReady.utf8))
            case "/api/ios/v1/workouts":
                return (200, Data(Fixtures.workoutInProgress.utf8))
            case "/api/ios/v1/workouts/workout-1/sets":
                return (200, Data(Fixtures.workoutWithSet.utf8))
            case "/api/ios/v1/workouts/workout-1/execution":
                return (200, Data(#"{"execution":{"workout_id":"workout-1","watermark":1,"substitutions":[{"event_id":1,"kind":"substitution","plan_item_index":0,"exercise_id":"bench_press"}],"additions":[]}}"#.utf8))
            default:
                return (404, Data())
            }
        }
        let offlineURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("journal-order-\(UUID().uuidString).json")
        let journalURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("journal-order-mutations-\(UUID().uuidString).json")
        defer {
            try? FileManager.default.removeItem(at: offlineURL)
            try? FileManager.default.removeItem(at: journalURL)
        }
        let journal = MutationJournal(fileURL: journalURL)
        let (model, defaults, suite, _) = pairedModel(
            transport: transport,
            journal: journal,
            offlineStore: OfflineCaptureStore(fileURL: offlineURL)
        )
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        await model.issuePrescription(idempotencyKey: "issue-order")
        let started = await model.startWorkout(idempotencyKey: "start-order")
        XCTAssertTrue(started)
        await model.syncOfflineCapture()

        online = false
        let changed = await model.recordExecutionChange(
            workoutId: "workout-1",
            planItemIndex: 0,
            exerciseId: "bench_press",
            idempotencyKey: "order-change"
        )
        XCTAssertTrue(changed, "a change authored offline is queued")
        let add = AddSetRequest(
            exerciseId: "competition_squat", loadKg: 140, reps: 3,
            rir: 2, velocityMps: nil, setIndex: 1, planItemIndex: 0
        )
        let queued = await model.addSet(add, idempotencyKey: "order-set")
        XCTAssertTrue(queued)
        XCTAssertEqual(model.pendingOfflineCount, 2)
        XCTAssertEqual(model.activeWorkout?.workoutId, "workout-1")

        online = true
        let before = transport.requests.count
        await model.syncOfflineCapture()

        let paths = transport.requests
            .dropFirst(before)
            .compactMap(\.url?.path)
        let change = try XCTUnwrap(paths.firstIndex(of: "/api/ios/v1/workouts/workout-1/execution"))
        let set = try XCTUnwrap(paths.firstIndex(of: "/api/ios/v1/workouts/workout-1/sets"))
        XCTAssertLessThan(change, set)
        XCTAssertTrue(model.pendingMutations.isEmpty)
        XCTAssertEqual(model.pendingOfflineCount, 0)
    }

    func testOfflineCaptureSyncDoesNotApplyToAnotherWorkout() async throws {
        var online = true
        let transport = StubTransport { request in
            guard online else { return (500, Data()) }
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(Fixtures.today.utf8))
            case "/api/ios/v1/prescriptions":
                return (202, Data(Fixtures.planAck.utf8))
            case "/api/ios/v1/plans/current":
                return (200, Data(Fixtures.plansReady.utf8))
            case "/api/ios/v1/workouts":
                return (200, Data(Fixtures.workoutInProgress.utf8))
            default:
                return (404, Data())
            }
        }
        let offlineURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("offline-conflict-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: offlineURL) }
        let (model, defaults, suite, _) = pairedModel(
            transport: transport,
            offlineStore: OfflineCaptureStore(fileURL: offlineURL)
        )
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        await model.issuePrescription(idempotencyKey: "issue-conflict")
        let started = await model.startWorkout(idempotencyKey: "start-conflict")
        XCTAssertTrue(started)
        await model.syncOfflineCapture()

        online = false
        let add = AddSetRequest(
            exerciseId: "competition_squat", loadKg: 140, reps: 3,
            rir: 2, velocityMps: nil, setIndex: 1, planItemIndex: 0
        )
        let queued = await model.addSet(add, idempotencyKey: "conflict-set")
        XCTAssertTrue(queued)
        online = true
        await model.syncOfflineCapture()
        XCTAssertEqual(model.pendingOfflineCount, 1)
        XCTAssertNotNil(model.offlineSyncError)
    }

    func testFailedFormRatingDoesNotBlockFinishOrVanish() async throws {
        var online = true
        var serverFinished = false
        let activeToday = #"{"date":"2026-11-07","active_workout":"# + Fixtures.workoutInProgress + "}"
        let transport = StubTransport { request in
            guard online else { return (500, Data()) }
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(serverFinished ? Fixtures.today.utf8 : activeToday.utf8))
            case "/api/ios/v1/prescriptions":
                return (202, Data(Fixtures.planAck.utf8))
            case "/api/ios/v1/plans/current":
                return (200, Data(Fixtures.plansReady.utf8))
            case "/api/ios/v1/workouts":
                return (200, Data(Fixtures.workoutInProgress.utf8))
            case "/api/ios/v1/workouts/workout-1/sets":
                return (200, Data(Fixtures.workoutWithSet.utf8))
            case "/api/ios/v1/workouts/workout-1/form":
                return (400, Data(#"{"error":"form rejected"}"#.utf8))
            case "/api/ios/v1/workouts/workout-1/complete":
                serverFinished = true
                return (200, Data(Fixtures.workoutCompleted.utf8))
            default:
                return (404, Data())
            }
        }
        let offlineURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("offline-form-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: offlineURL) }
        let (model, defaults, suite, _) = pairedModel(
            transport: transport,
            offlineStore: OfflineCaptureStore(fileURL: offlineURL)
        )
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        await model.issuePrescription(idempotencyKey: "issue-form")
        let started = await model.startWorkout(idempotencyKey: "start-form")
        XCTAssertTrue(started)
        await model.syncOfflineCapture()

        online = false
        let add = AddSetRequest(
            exerciseId: "competition_squat", loadKg: 140, reps: 3,
            rir: 2, velocityMps: nil, setIndex: 1, planItemIndex: 0
        )
        let added = await model.addSet(add, idempotencyKey: "form-set")
        XCTAssertTrue(added)
        let rated = await model.rateForm(
            FormRatingRequest(exerciseId: "competition_squat", rating: 4, note: nil),
            idempotencyKey: "form-rate"
        )
        XCTAssertTrue(rated)
        let finished = await model.completeWorkout(
            CompleteWorkoutRequest(sessionRpe: 7, notRecorded: false, durationMin: nil, notes: nil),
            idempotencyKey: "form-finish"
        )
        XCTAssertTrue(finished)
        online = true
        await model.syncOfflineCapture()
        XCTAssertEqual(model.pendingOfflineOperations.map(\.kind), [.rateForm])
        XCTAssertEqual(model.pendingOfflineOperations.first?.state, .failed)
        XCTAssertTrue(transport.requests.contains {
            $0.url?.path == "/api/ios/v1/workouts/workout-1/complete"
        })
        XCTAssertNil(model.activeWorkout)
        XCTAssertNil(model.offlineCapture?.activeWorkout)

        let (relaunched, relaunchDefaults, relaunchSuite, _) = pairedModel(
            transport: transport,
            offlineStore: OfflineCaptureStore(fileURL: offlineURL)
        )
        defer { relaunchDefaults.removePersistentDomain(forName: relaunchSuite) }
        await relaunched.onLaunch()
        XCTAssertNil(relaunched.activeWorkout)
        XCTAssertEqual(relaunched.pendingOfflineOperations.map(\.kind), [.rateForm])
        let discarded = await relaunched.discardOfflineOperation(
            try XCTUnwrap(relaunched.pendingOfflineOperations.first?.operationId)
        )
        XCTAssertTrue(discarded)
        await relaunched.refresh()
        XCTAssertNil(relaunched.activeWorkout)
    }

    func testOldLedgerEntryIsSentInsteadOfBeingAgedOut() async throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let cached = try decoder.decode(
            WorkoutDetail.self,
            from: Data(Fixtures.workoutInProgress.utf8)
        )
        let offlineURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("offline-expired-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: offlineURL) }
        let captureStore = OfflineCaptureStore(fileURL: offlineURL)
        _ = try captureStore.setActiveWorkout(cached)
        let old = OfflineOperation(
            operationId: "expired-set",
            workoutId: cached.workoutId,
            body: .addSet(
                AddSetRequest(
                    exerciseId: "competition_squat", loadKg: 140, reps: 3,
                    rir: 2, velocityMps: nil, setIndex: 1, planItemIndex: 0
                )
            ),
            createdAt: Date().addingTimeInterval(-(365 * 24 * 60 * 60)),
            localSetId: -1
        )
        _ = try captureStore.record(old)

        let activeToday = #"{"date":"2026-11-07","active_workout":"# + Fixtures.workoutInProgress + "}"
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(activeToday.utf8))
            case "/api/ios/v1/plans/current":
                return (200, Data(Fixtures.plansReady.utf8))
            default:
                return (404, Data())
            }
        }
        let (model, defaults, suite, _) = pairedModel(
            transport: transport,
            offlineStore: captureStore
        )
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        // Ledger semantics: an unacknowledged entry is never aged out. The old entry is offered
        // to the server; this stub answers 404, so it stays unresolved rather than expiring.
        XCTAssertNotEqual(model.pendingOfflineOperations.first?.state, .expired)
        XCTAssertTrue(transport.requests.contains {
            $0.url?.path == "/api/ios/v1/workouts/workout-1/sets"
        })
    }

    /// A ledger at the capacity guard: one queued set per entry, all for the fixture session.
    private func saturatedStore() throws -> (OfflineCaptureStore, URL) {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let workout = try decoder.decode(
            WorkoutDetail.self, from: Data(Fixtures.workoutInProgress.utf8)
        )
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("offline-saturated-\(UUID().uuidString).json")
        let store = OfflineCaptureStore(fileURL: url)
        _ = try store.setActiveWorkout(workout)
        for index in 0..<OfflineCaptureStore.maxOperations {
            _ = try store.record(OfflineOperation(
                operationId: "seed-\(index)",
                workoutId: workout.workoutId,
                body: .addSet(AddSetRequest(
                    exerciseId: "competition_squat",
                    loadKg: 100,
                    reps: 3,
                    rir: 2,
                    velocityMps: nil,
                    setIndex: index,
                    planItemIndex: 0
                )),
                createdAt: Date(),
                localSetId: -(index + 1)
            ))
        }
        return (store, url)
    }

    /// A full ledger is a backstop, not a wall: one flush, then the athlete's set is recorded.
    func testAFullLedgerFlushesOnceAndThenTakesTheSet() async throws {
        let (store, url) = try saturatedStore()
        defer { try? FileManager.default.removeItem(at: url) }
        let today = todayWithServerSet()
        var setsReachable = false
        var served = 0
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(today.utf8))
            case "/api/ios/v1/plans/current":
                return (200, Data(Fixtures.plansReady.utf8))
            case "/api/ios/v1/workouts/workout-1/sets":
                guard setsReachable else { throw URLError(.notConnectedToInternet) }
                served += 1
                guard served <= OfflineCaptureStore.maxOperations else {
                    throw URLError(.notConnectedToInternet)
                }
                return (200, Data(Fixtures.workoutWithSet.utf8))
            default:
                return (404, Data())
            }
        }
        let (model, defaults, suite, _) = pairedModel(transport: transport, offlineStore: store)
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        XCTAssertEqual(model.pendingOfflineOperations.count, OfflineCaptureStore.maxOperations)
        setsReachable = true

        let saved = await model.addSet(
            AddSetRequest(
                exerciseId: "competition_squat", loadKg: 140, reps: 3,
                rir: 2, velocityMps: nil, setIndex: 60, planItemIndex: 0
            ),
            idempotencyKey: "set-after-flush"
        )

        XCTAssertTrue(saved, "the set is recorded, not refused, once the flush frees room")
        XCTAssertEqual(model.pendingOfflineOperations.map(\.kind), [.addSet])
        XCTAssertGreaterThanOrEqual(served, OfflineCaptureStore.maxOperations)
    }

    /// When the flush cannot drain, the refusal is explicit and names the recovery.
    func testAFullLedgerThatCannotDrainRefusesOnceAndNamesTheSync() async throws {
        let (store, url) = try saturatedStore()
        defer { try? FileManager.default.removeItem(at: url) }
        let today = todayWithServerSet()
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(today.utf8))
            case "/api/ios/v1/plans/current":
                return (200, Data(Fixtures.plansReady.utf8))
            case "/api/ios/v1/workouts/workout-1/sets":
                throw URLError(.notConnectedToInternet)
            default:
                return (404, Data())
            }
        }
        let (model, defaults, suite, _) = pairedModel(transport: transport, offlineStore: store)
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        XCTAssertEqual(model.pendingOfflineOperations.count, OfflineCaptureStore.maxOperations)
        let todayReadsBefore = transport.requests.filter {
            $0.url?.path == "/api/ios/v1/today"
        }.count

        let saved = await model.addSet(
            AddSetRequest(
                exerciseId: "competition_squat", loadKg: 140, reps: 3,
                rir: 2, velocityMps: nil, setIndex: 60, planItemIndex: 0
            ),
            idempotencyKey: "set-when-full"
        )

        XCTAssertFalse(saved)
        XCTAssertEqual(
            model.pendingOfflineOperations.count, OfflineCaptureStore.maxOperations,
            "a refused set is not appended"
        )
        XCTAssertEqual(
            transport.requests.filter { $0.url?.path == "/api/ios/v1/today" }.count,
            todayReadsBefore + 1,
            "exactly one flush is attempted"
        )
        XCTAssertTrue(
            model.mutationError?.contains("Sync") == true,
            "the refusal names the recovery: \(model.mutationError ?? "none")"
        )
    }

    func testTopSetAndProductivityEncodeForTheServer() throws {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let settings = try encoder.encode(
            PlanSettings(sessionType: "squat", topSetIntent: .required)
        )
        let settingsText = try XCTUnwrap(String(data: settings, encoding: .utf8))
        XCTAssertTrue(settingsText.contains("\"top_set_intent\":\"required\""))

        let complete = try encoder.encode(
            CompleteWorkoutRequest(
                sessionRpe: 7, notRecorded: false, durationMin: 45,
                notes: nil, productivity: 4
            )
        )
        let completeText = try XCTUnwrap(String(data: complete, encoding: .utf8))
        XCTAssertTrue(completeText.contains("\"productivity\":4"))

        let removal = try encoder.encode(RemoveSetRequest(setId: 42))
        let removalText = try XCTUnwrap(String(data: removal, encoding: .utf8))
        XCTAssertTrue(removalText.contains("\"set_id\":42"))
    }

    func testNudgeResponseDecodes() throws {
        let json = """
        {
          "on_date": "2026-11-20",
          "nudge": {
            "key": "nudge:programme:deload",
            "family": "programme",
            "statement": "A scheduled deload is due (block week 3).",
            "gate": "signal",
            "n": 1,
            "evidence_id": "programme:deload:3",
            "observation_id": "ob:programme:abc",
            "category": "review",
            "source": "programme context",
            "evidence": {
              "evidence_id": "programme:deload:3",
              "source": "programme_header",
              "method": "strength_coach.features.programme.header",
              "gate": "signal",
              "n": 1,
              "limitations": ["A policy suggestion, not a measured requirement."]
            }
          }
        }
        """
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let response = try decoder.decode(NudgeResponse.self, from: Data(json.utf8))
        XCTAssertEqual(response.nudge?.key, "nudge:programme:deload")
        XCTAssertEqual(response.nudge?.family, "programme")
        XCTAssertEqual(response.nudge?.evidenceId, "programme:deload:3")
        XCTAssertEqual(response.nudge?.evidence?.limitations?.count, 1)
        // A server that predates the list still yields one card.
        XCTAssertEqual(response.all.map(\.key), ["nudge:programme:deload"])
    }

    func testNudgeResponseDecodesTheListInServerOrder() throws {
        let json = """
        {
          "on_date": "2026-11-20",
          "nudge": null,
          "nudges": [
            {"key": "nudge:programme:deload", "family": "programme",
             "statement": "A scheduled deload is due.", "gate": "signal", "n": 1},
            {"key": "nudge:programme:competition", "family": "programme",
             "statement": "Competition peak is active.", "gate": "signal", "n": 1}
          ]
        }
        """
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let response = try decoder.decode(NudgeResponse.self, from: Data(json.utf8))
        XCTAssertEqual(
            response.all.map(\.key),
            ["nudge:programme:deload", "nudge:programme:competition"]
        )
    }

    func testNudgeClientReadsAndRecordsTheDecision() async throws {
        let session = IOSSession(
            baseURL: URL(string: "http://127.0.0.1:8000")!,
            token: "token-abc"
        )
        let responseJSON = """
        {"nudge": {"key": "nudge:programme:deload", "family": "programme",
         "statement": "A scheduled deload is due.", "gate": "signal", "n": 1,
         "evidence_id": "programme:deload:3", "observation_id": "ob:programme:abc",
         "category": "review", "source": "programme context",
         "evidence": {"evidence_id": "programme:deload:3", "limitations": []}}}
        """
        let transport = StubTransport { request in
            if request.httpMethod == "GET" {
                return (200, Data(responseJSON.utf8))
            }
            return (200, Data(#"{"nudge": null, "nudges": []}"#.utf8))
        }
        let client = IOSAPIClient(transport: transport)
        let response = try await client.nudge(session: session)
        XCTAssertEqual(response.nudge?.key, "nudge:programme:deload")

        let after = try await client.recordNudge(
            key: "nudge:programme:deload",
            action: "dismiss",
            evidenceId: "programme:deload:3",
            date: "2026-11-20",
            session: session
        )
        XCTAssertNil(after.nudge)
        XCTAssertTrue(after.all.isEmpty)
        let post = try XCTUnwrap(transport.requests.last)
        XCTAssertEqual(post.url?.path, "/api/nudge")
        let body = String(data: try XCTUnwrap(post.httpBody), encoding: .utf8) ?? ""
        XCTAssertTrue(body.contains(#""action":"dismiss""#))
        XCTAssertTrue(body.contains(#""evidence_id":"programme:deload:3""#))
        XCTAssertTrue(body.contains(#""date":"2026-11-20""#))
    }

    func testTodayDecodesTheProgrammeHeader() throws {
        let json = """
        {
          "date": "2026-11-20",
          "programme_header": {
            "trained_week": 3,
            "dup": {
              "enabled": true, "cycle_weeks": 4, "cycle_week": 3,
              "main_scheme": "maximal", "accessory_scheme": "accessory"
            },
            "deload": {
              "calendar_week": 3, "status": "suggested",
              "trigger": "scheduled window", "reason": "scheduled deload due",
              "event_id": "scheduled:2026-01-01:2026-02-05",
              "decision": "deferred",
              "scheduled": {
                "event_id": "scheduled:2026-01-01:2026-02-05",
                "window_starts_on": "2026-01-01",
                "window_ends_on": "2026-02-05",
                "decision": null,
                "decision_id": 7,
                "pending": true
              }
            },
            "competition": {
              "date": "2027-01-16", "days_until": 58, "window": "peak"
            }
          }
        }
        """
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let today = try decoder.decode(TodayResponse.self, from: Data(json.utf8))
        XCTAssertEqual(today.programmeHeader?.trainedWeek, 3)
        XCTAssertEqual(today.programmeHeader?.dup?.cycleWeek, 3)
        XCTAssertEqual(today.programmeHeader?.deload?.calendarWeek, 3)
        XCTAssertEqual(
            today.programmeHeader?.deload?.eventId,
            "scheduled:2026-01-01:2026-02-05"
        )
        XCTAssertEqual(today.programmeHeader?.deload?.decision, "deferred")
        XCTAssertEqual(today.programmeHeader?.competition?.daysUntil, 58)

        // The buttons read the nested block: a flat `pending` is never sent by the server.
        let deload = try XCTUnwrap(today.programmeHeader?.deload)
        XCTAssertEqual(deload.scheduled?.windowStartsOn, "2026-01-01")
        XCTAssertEqual(deload.scheduled?.pending, true)
        XCTAssertTrue(deload.isPendingDecision)
        XCTAssertEqual(deload.expectedDecisionId, 7)
        XCTAssertEqual(deload.scheduledEventId, "scheduled:2026-01-01:2026-02-05")
    }

    func testProgrammeHeaderDeloadAcceptsTheFlatFallback() throws {
        // An older payload carries the actionable fields at the top level; keep it decodable.
        let json = """
        {
          "date": "2026-11-20",
          "programme_header": {
            "deload": {
              "status": "suggested",
              "event_id": "scheduled:2026-01-01:2026-02-05",
              "decision_id": 9,
              "pending": true
            }
          }
        }
        """
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let today = try decoder.decode(TodayResponse.self, from: Data(json.utf8))
        let deload = try XCTUnwrap(today.programmeHeader?.deload)
        XCTAssertNil(deload.scheduled)
        XCTAssertTrue(deload.isPendingDecision)
        XCTAssertEqual(deload.expectedDecisionId, 9)
        XCTAssertEqual(deload.scheduledEventId, "scheduled:2026-01-01:2026-02-05")
    }

    func testFrozenTopSetStatusDecodes() throws {
        let json = """
        {
          "items": [],
          "top_set": {
            "status": "unsatisfied",
            "reason_code": "no_usable_load",
            "reason": "no usable main-lift load"
          }
        }
        """
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let plan = try decoder.decode(PrescriptionPlan.self, from: Data(json.utf8))
        XCTAssertEqual(plan.topSet?.status, "unsatisfied")
        XCTAssertEqual(plan.topSet?.reasonCode, "no_usable_load")
        XCTAssertEqual(plan.topSet?.statusLabel, "Required but unavailable")
        XCTAssertFalse(plan.topSet?.isApplied ?? true)
    }

    func testConstraintVetoIssuesBlockStarting() throws {
        let json = """
        {
          "items": [],
          "executable": false,
          "issues": [
            "CONSTRAINT_VETO:trap_bar_deadlift:hard_exclude constraint 3 (injury low_back)",
            "NO_LOAD:dumbbell_row:no working history for dumbbell_row"
          ]
        }
        """
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let plan = try decoder.decode(PrescriptionPlan.self, from: Data(json.utf8))
        XCTAssertEqual(plan.executable, false)
        XCTAssertEqual(plan.constraintVetoes, ["trap_bar_deadlift"])
        XCTAssertTrue(plan.blockedByConstraintVeto)
    }

    func testAPlanWithoutTheExecutableFieldStaysDecodable() throws {
        // Payloads issued before the field existed must not read absence as permission or
        // as a block: only the veto issues decide.
        let json = """
        {"items": [], "issues": ["CONSTRAINT_VETO:back_squat:hard_exclude constraint 1 (injury knee)"]}
        """
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let plan = try decoder.decode(PrescriptionPlan.self, from: Data(json.utf8))
        XCTAssertNil(plan.executable)
        XCTAssertTrue(plan.blockedByConstraintVeto)
    }

    func testAPlanWithNoVetoIssuesIsStartable() throws {
        let json = """
        {"items": [], "executable": true, "issues": ["NO_LOAD:dumbbell_row:no working history"]}
        """
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let plan = try decoder.decode(PrescriptionPlan.self, from: Data(json.utf8))
        XCTAssertFalse(plan.blockedByConstraintVeto)
        XCTAssertEqual(plan.constraintVetoes, [])
    }

    func testAppModelIssuesAPairingPlanWithoutAnExecutionTarget() async {
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(Fixtures.today.utf8))
            case "/api/ios/v1/prescriptions":
                return (202, Data(Fixtures.planAck.utf8))
            case "/api/ios/v1/plans/current":
                return (200, Data(Fixtures.plansReady.utf8))
            default:
                return (404, Data())
            }
        }
        let (model, defaults, suite, _) = pairedModel(transport: transport)
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()

        await model.issuePrescription(idempotencyKey: "issue-pairing")

        guard let issue = transport.requests.first(where: {
            $0.url?.path == "/api/ios/v1/prescriptions"
        }) else {
            return XCTFail("expected a prescription request")
        }
        let object = issue.httpBody.flatMap {
            try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
        } ?? [:]
        XCTAssertNil(object["execution_target"])
    }

    func testThePhoneCanAbandonAWatchOwnedSession() async {
        var abandoned = false
        let todayJSON = #"{"date":"2026-11-07","active_workout":"#
            + Fixtures.watchOwnedWorkout + "}"
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data((abandoned ? Fixtures.today : todayJSON).utf8))
            case "/api/ios/v1/workouts/workout-1/abandon":
                abandoned = true
                return (200, Data(Fixtures.watchOwnedWorkout.utf8))
            default:
                return (404, Data())
            }
        }
        let (model, defaults, suite, _) = pairedModel(transport: transport)
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        XCTAssertEqual(model.activeWorkout?.workoutId, "workout-1")

        let result = await model.abandonWorkout(idempotencyKey: "abandon-mirror")

        XCTAssertTrue(result, "abandonment is allowed from any device, not just the owner")
        await model.syncOfflineCapture()
        XCTAssertNil(model.mutationError)
        XCTAssertNil(model.activeWorkout)
        XCTAssertTrue(transport.requests.contains {
            $0.url?.path == "/api/ios/v1/workouts/workout-1/abandon"
        })
    }

    private enum StubFailure {
        case none
        /// The request never reaches the server.
        case unreachable
        /// The server answers with a 5xx.
        case serverError
    }

    /// A transport that serves the standard bundles until `failure` asks it not to.
    private func offlineSwitchableTransport(
        failure: @escaping () -> StubFailure
    ) -> StubTransport {
        StubTransport { request in
            switch failure() {
            case .unreachable: throw URLError(.notConnectedToInternet)
            case .serverError: return (500, Data())
            case .none: break
            }
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(Fixtures.today.utf8))
            case "/api/ios/v1/prescriptions":
                return (202, Data(Fixtures.planAck.utf8))
            case "/api/ios/v1/plans/current":
                return (200, Data(Fixtures.plansReady.utf8))
            case "/api/ios/v1/workouts":
                return (200, Data(Fixtures.workoutInProgress.utf8))
            default:
                return (404, Data())
            }
        }
    }

    /// A ready plan that carries an execution id, which is what an offline start binds to.
    private func readyPlanState(executionId: String) throws -> PlansStateResponse {
        let plan = try JSONDecoder().decode(
            PrescriptionPlan.self,
            from: Data(#"""
            {"items":[{"order_index":1,"exercise_id":"competition_squat",
              "sets":3,"reps_low":3,"reps_high":3,"rir_target":2}]}
            """#.utf8)
        )
        return PlansStateResponse(
            status: "ready",
            issuedPlanId: "plan-1",
            executionId: executionId,
            forDate: "2026-11-07",
            elapsedSeconds: 0,
            requestExpiresAt: nil,
            planExpiresAt: nil,
            retryAfterMs: nil,
            settings: nil,
            sessionType: nil,
            plan: plan,
            loadCatalogue: nil,
            illness: nil,
            warnings: nil,
            error: nil
        )
    }

    /// A closed start window retires the card and its cached copy instead of offering Start.
    func testExpiringThePlanRetiresTheCardAndTheCache() async throws {
        let transport = setEditTransport(offline: { false }, today: todayWithServerSet)
        let (model, defaults, suite, _) = pairedModel(transport: transport)
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        model.applyPlanState(try readyPlanState(executionId: "exec-expiry"))
        guard case .issued = model.prescriptionState else {
            return XCTFail("the ready plan should be shown")
        }
        XCTAssertNotNil(model.offlineCapture?.cachedPlan)

        model.expireIssuedPlan()

        guard case .idle = model.prescriptionState else {
            return XCTFail("an expired plan is retired")
        }
        XCTAssertNil(model.offlineCapture?.cachedPlan)
        XCTAssertNil(model.planExecutionID)
        XCTAssertEqual(
            model.mutationError,
            "The start window for this plan closed. Request a new workout."
        )

        model.expireIssuedPlan()
        XCTAssertEqual(
            model.mutationError,
            "The start window for this plan closed. Request a new workout.",
            "a second call is a no-op"
        )
    }

    /// A retry of an ambiguous start must repeat the first attempt's body, or the server
    /// refuses the same idempotency key for a different request.
    func testAnAmbiguousStartRetrySendsTheSameBody() async throws {
        var posted = false
        let planState = Fixtures.plansReady
        let today = todayWithServerSet()
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(today.utf8))
            case "/api/ios/v1/plans/current":
                return (200, Data(planState.utf8))
            case "/api/ios/v1/workouts":
                posted = true
                throw URLError(.networkConnectionLost)
            default:
                return (404, Data())
            }
        }
        let (model, defaults, suite, _) = pairedModel(transport: transport)
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        model.applyPlanState(try readyPlanState(executionId: "exec-retry"))

        let started = await model.startWorkout(idempotencyKey: "start-retry")

        XCTAssertTrue(started, "a transport failure queues the start")
        await model.syncOfflineCapture()
        XCTAssertTrue(posted, "the first attempt must have reached the transport")
        guard case .start(let queued)? = model.pendingOfflineOperations.first?.body else {
            return XCTFail("the start should be queued")
        }
        XCTAssertNil(
            queued.startedAt,
            "the retry must not add a started_at the first attempt omitted"
        )
    }

    /// One refused entry must not freeze the writes behind it.
    func testAConflictedEntryDoesNotStopTheOutbox() async throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let workout = try decoder.decode(
            WorkoutDetail.self, from: Data(Fixtures.workoutWithSet.utf8)
        )
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("outbox-conflict-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = OfflineCaptureStore(fileURL: url)
        _ = try store.setActiveWorkout(workout)
        func add(_ id: String, localSetId: Int) -> OfflineOperation {
            OfflineOperation(
                operationId: id,
                workoutId: workout.workoutId,
                body: .addSet(AddSetRequest(
                    exerciseId: "competition_squat", loadKg: 100, reps: 3, rir: 2,
                    velocityMps: nil, setIndex: localSetId * -1, planItemIndex: 0
                )),
                createdAt: Date(),
                localSetId: localSetId
            )
        }
        _ = try store.record(add("refused", localSetId: -1))
        _ = try store.updateState(operationId: "refused", state: .conflict, error: "refused")
        _ = try store.record(add("behind", localSetId: -2))

        let transport = setEditTransport(offline: { false }, today: todayWithServerSet)
        let (model, defaults, suite, _) = pairedModel(transport: transport, offlineStore: store)
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        await model.syncOfflineCapture()

        XCTAssertEqual(
            model.pendingOfflineOperations.map(\.operationId), ["refused"],
            "the write behind the refusal is replayed and the refusal is preserved"
        )
    }

    /// A pending set whose add was attempted but never landed is still correctable offline.
    func testDiscardingALiveWorkoutOperationIsRefused() async throws {
        var offline = false
        let transport = setEditTransport(offline: { offline }, today: todayWithServerSet)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("discard-live-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let (model, defaults, suite, _) = pairedModel(
            transport: transport, offlineStore: OfflineCaptureStore(fileURL: url)
        )
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        offline = true
        _ = await model.addSet(
            AddSetRequest(
                exerciseId: "competition_squat", loadKg: 140, reps: 3,
                rir: 2, velocityMps: nil, setIndex: 2, planItemIndex: 0
            ),
            idempotencyKey: "add-live"
        )
        let operation = try XCTUnwrap(model.pendingOfflineOperations.first)

        let discarded = await model.discardOfflineOperation(operation.operationId)

        XCTAssertFalse(discarded, "a live workout's operation is not discarded on its own")
        XCTAssertEqual(model.pendingOfflineOperations.count, 1)
    }

    func testAnAttemptedPendingSetIsNotCorrectable() async throws {
        // Reads succeed and the set write fails, so the replay reaches the add and stamps an
        // attempt without landing it (the /today read dies first on an all-offline transport).
        let today = todayWithServerSet()
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(today.utf8))
            case "/api/ios/v1/plans/current":
                return (200, Data(Fixtures.plansReady.utf8))
            case "/api/ios/v1/workouts/workout-1/sets":
                throw URLError(.notConnectedToInternet)
            default:
                return (404, Data())
            }
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("pending-correct-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = OfflineCaptureStore(fileURL: url)
        let (model, defaults, suite, _) = pairedModel(transport: transport, offlineStore: store)
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        _ = await model.addSet(
            AddSetRequest(
                exerciseId: "competition_squat", loadKg: 140, reps: 3,
                rir: 2, velocityMps: nil, setIndex: 2, planItemIndex: 0
            ),
            idempotencyKey: "add-pending"
        )
        let localId = try XCTUnwrap(model.activeWorkout?.sets?.last?.setId)
        XCTAssertLessThan(localId, 0)
        // The first replay attempt fails in transport, which stamps the entry without landing it.
        await model.syncOfflineCapture()
        XCTAssertNotNil(model.pendingOfflineOperations.first?.attemptedAt)

        let attempted = try XCTUnwrap(model.pendingOfflineOperations.first)
        XCTAssertNotNil(attempted.attemptedAt)

        let corrected = model.correctPendingSet(
            localSetId: localId,
            body: UpdateSetRequest(setId: localId, loadKg: 155, reps: 4, rir: 1)
        )

        XCTAssertFalse(corrected, "an attempted add must not change body under its key")
        XCTAssertEqual(
            model.mutationError,
            "This set has already been sent. Wait for the sync to finish, then correct it."
        )
        guard case .addSet(let queued)? = model.pendingOfflineOperations.first?.body else {
            return XCTFail("the original add should still be queued")
        }
        XCTAssertEqual(queued.loadKg, 140)
        XCTAssertEqual(queued.reps, 3)
    }

    func testStartIsLocalFirstEvenWhenKnownOffline() async throws {
        var failure = StubFailure.none
        let transport = offlineSwitchableTransport(failure: { failure })
        let (model, defaults, suite, _) = pairedModel(transport: transport)
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        model.applyPlanState(try readyPlanState(executionId: "exec-offline-1"))
        failure = .unreachable
        _ = await model.refresh()

        let started = await model.startWorkout(idempotencyKey: "start-known-offline")

        XCTAssertTrue(started)
        XCTAssertEqual(model.activeWorkout?.workoutId, "exec-offline-1")
        XCTAssertEqual(model.activeWorkout?.status, "in_progress")
        XCTAssertEqual(
            model.pendingOfflineOperations.map(\.kind),
            [.start],
            "the start is durable before any network attempt"
        )
        await model.syncOfflineCapture()
        XCTAssertTrue(transport.requests.contains {
            $0.httpMethod == "POST" && $0.url?.path == "/api/ios/v1/workouts"
        }, "the drain attempts the server even when the app believed it was offline")
        XCTAssertEqual(
            model.pendingOfflineOperations.map(\.kind),
            [.start],
            "a transport failure preserves the queued start"
        )
    }

    func testHistoryAnswersImmediatelyWhileKnownOffline() async throws {
        var failure = StubFailure.none
        let transport = offlineSwitchableTransport(failure: { failure })
        let (model, defaults, suite, _) = pairedModel(transport: transport)
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        failure = .unreachable
        _ = await model.refresh()
        let historyRequestsBefore = transport.requests.filter {
            $0.url?.path == "/api/ios/v1/exercises/competition_squat/history"
        }.count

        await model.loadExerciseHistory(exerciseId: "competition_squat", reset: true)

        XCTAssertEqual(
            transport.requests.filter {
                $0.url?.path == "/api/ios/v1/exercises/competition_squat/history"
            }.count,
            historyRequestsBefore
        )
        XCTAssertNotNil(model.exerciseHistoryError)
        XCTAssertEqual(
            model.exerciseHistoryError,
            "History needs the server. It will load when it is reachable."
        )

        await model.loadExerciseHistory(
            exerciseId: "competition_squat",
            reset: true,
            forceNetwork: true
        )

        XCTAssertGreaterThan(
            transport.requests.filter {
                $0.url?.path == "/api/ios/v1/exercises/competition_squat/history"
            }.count,
            historyRequestsBefore,
            "an explicit refresh asks the server for the history it could not show"
        )
    }

    func testServerErrorKeepsTheLocalStartQueued() async throws {
        var failure = StubFailure.none
        let transport = offlineSwitchableTransport(failure: { failure })
        let (model, defaults, suite, _) = pairedModel(transport: transport)
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        model.applyPlanState(try readyPlanState(executionId: "exec-offline-1"))
        failure = .serverError
        _ = await model.refresh()
        XCTAssertTrue(model.isOffline, "the read failed, so the app still reports that")

        let started = await model.startWorkout(idempotencyKey: "start-server-error")

        XCTAssertTrue(started, "the start is recorded before any server attempt")
        XCTAssertEqual(model.activeWorkout?.workoutId, "exec-offline-1")
        await model.syncOfflineCapture()
        XCTAssertTrue(
            transport.requests.contains {
                $0.httpMethod == "POST" && $0.url?.path == "/api/ios/v1/workouts"
            },
            "a server that answered 5xx is reachable, so the start is still asked of it"
        )
        XCTAssertEqual(
            model.pendingOfflineOperations.map(\.kind),
            [.start],
            "a 5xx is transient, so the queued start is preserved for retry"
        )
        XCTAssertEqual(
            model.activeWorkout?.workoutId,
            "exec-offline-1",
            "the optimistic local session stays visible until the server accepts or refuses the start"
        )
    }

    /// A transport that serves the reference bundle plus the usual pairing reads.
    private func bundleTransport(
        exerciseIds: [String] = ["competition_squat"],
        serverId: String = "server-test",
        unreachable: @escaping () -> Bool = { false },
        statuses: @escaping () -> Int = { 200 },
        body: (() -> String?)? = nil,
        readyPlan: Bool = false
    ) -> StubTransport {
        StubTransport { request in
            if unreachable() { throw URLError(.notConnectedToInternet) }
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(Fixtures.today.utf8))
            case "/api/ios/v1/plans/current":
                // A ready plan would kick its own bundle download; these tests drive it.
                if !readyPlan {
                    return (200, Data(#"{"status":"none"}"#.utf8))
                }
                return (200, Data(Fixtures.plansReady.utf8))
            case "/api/ios/v1/reference-bundle":
                let status = statuses()
                guard status == 200 else {
                    if status == 503 {
                        return (503, Data(#"{"error":"building","code":"bundle_building"}"#.utf8))
                    }
                    return (status, Data(#"{"error":"failed","code":"internal"}"#.utf8))
                }
                if let body, let custom = body() {
                    return (200, Data(custom.utf8))
                }
                return (200, Data(self.bundleJSON(serverId: serverId, exerciseIds: exerciseIds).utf8))
            default:
                return (404, Data())
            }
        }
    }

    /// The bundle body the server serves, built from the same fixtures the endpoints use.
    /// A delta body: only the changed entries, plus the ids the server dropped.
    private func deltaJSON(
        serverId: String = "server-test",
        changed: [String] = ["competition_squat"],
        removed: [String] = []
    ) -> String {
        var entries: [String: Any] = [:]
        for id in changed {
            entries[id] = [
                "detail": try! JSONSerialization.jsonObject(
                    with: Data(ReferenceFixture.detailJSON(id: id).utf8)
                ),
                "history": try! JSONSerialization.jsonObject(
                    with: Data(ReferenceFixture.historyJSON(id: id).utf8)
                ),
            ]
        }
        let object: [String: Any] = [
            "bundle_version": "reference-bundle/v1",
            "server_id": serverId,
            "as_of": "2026-12-15T09:00:00.000+00:00",
            "delta": true,
            "entries": entries,
            "removed": removed,
        ]
        let data = try! JSONSerialization.data(withJSONObject: object)
        return String(decoding: data, as: UTF8.self)
    }
    private func bundleJSON(
        serverId: String = "server-test",
        exerciseIds: [String] = ["competition_squat"]
    ) -> String {
        var entries: [String: Any] = [:]
        for id in exerciseIds {
            entries[id] = [
                "detail": try! JSONSerialization.jsonObject(
                    with: Data(ReferenceFixture.detailJSON(id: id).utf8)
                ),
                "history": try! JSONSerialization.jsonObject(
                    with: Data(ReferenceFixture.historyJSON(id: id).utf8)
                ),
            ]
        }
        let object: [String: Any] = [
            "bundle_version": "reference-bundle/v1",
            "server_id": serverId,
            "as_of": "2026-12-14T08:00:00+00:00",
            "entries": entries,
        ]
        let data = try! JSONSerialization.data(withJSONObject: object)
        return String(decoding: data, as: UTF8.self)
    }

    private func bundleRequestCount(_ transport: StubTransport) -> Int {
        transport.requests.filter {
            $0.url?.path == "/api/ios/v1/reference-bundle"
        }.count
    }

    private func temporaryReferenceCache() -> (ExerciseReferenceCache, URL) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("reference-\(UUID().uuidString).json")
        return (ExerciseReferenceCache(fileURL: url), url)
    }

    func testTheReferenceBundleDownloadsOnceAndServesOffline() async throws {
        var offline = false
        let transport = bundleTransport(unreachable: { offline })
        let (cache, cacheURL) = temporaryReferenceCache()
        defer { try? FileManager.default.removeItem(at: cacheURL) }
        let (model, defaults, suite, _) = pairedModel(
            transport: transport, exerciseReferenceCache: cache
        )
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()

        XCTAssertEqual(
            bundleRequestCount(transport), 1,
            "one download at launch, not one per exercise"
        )
        XCTAssertEqual(cache.load(serverId: "server-test")?.bundle.entries.count, 1)

        offline = true
        _ = await model.refresh()
        await model.loadExerciseHistory(exerciseId: "competition_squat", reset: true)
        await model.loadExerciseDetail(exerciseId: "competition_squat")

        XCTAssertEqual(bundleRequestCount(transport), 1)
        XCTAssertEqual(model.exerciseHistorySessions.first?.sessionId, "session-1")
        XCTAssertEqual(model.exerciseDetail?.exercise.id, "competition_squat")
    }

    func testAnUnchangedBundleIsNotRewritten() async throws {
        var calls = 0
        let transport = bundleTransport(statuses: {
            calls += 1
            return calls == 1 ? 200 : 304
        })
        let (cache, cacheURL) = temporaryReferenceCache()
        defer { try? FileManager.default.removeItem(at: cacheURL) }
        let (model, defaults, suite, _) = pairedModel(
            transport: transport, exerciseReferenceCache: cache
        )
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()

        let held = cache.load(serverId: "server-test")?.bundle.asOf
        await model.downloadReferenceBundle()
        await model.downloadReferenceBundle()

        XCTAssertEqual(bundleRequestCount(transport), 3)
        XCTAssertEqual(
            cache.load(serverId: "server-test")?.bundle.asOf, held,
            "a 304 leaves the held bundle exactly as it was"
        )
    }

    func testADeltaMergesIntoTheHeldBundle() async throws {
        var override: String?
        let transport = bundleTransport(
            exerciseIds: ["competition_squat", "ssb_squat"],
            body: { override }
        )
        let (cache, cacheURL) = temporaryReferenceCache()
        defer { try? FileManager.default.removeItem(at: cacheURL) }
        let (model, defaults, suite, _) = pairedModel(
            transport: transport, exerciseReferenceCache: cache
        )
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        await model.downloadReferenceBundle()
        XCTAssertEqual(
            Set((cache.load(serverId: "server-test")?.bundle.entries ?? [:]).keys),
            ["competition_squat", "ssb_squat"]
        )

        override = deltaJSON(changed: ["competition_squat"], removed: ["ssb_squat"])
        await model.downloadReferenceBundle(force: true)

        let last = transport.requests.last {
            $0.url?.path == "/api/ios/v1/reference-bundle"
        }
        XCTAssertEqual(
            last?.url?.query?.contains("since="), true,
            "a refresh names the held bundle so the server can answer with a delta"
        )

        let merged = try XCTUnwrap(cache.load(serverId: "server-test")?.bundle)
        XCTAssertEqual(Set(merged.entries.keys), ["competition_squat"])
        XCTAssertEqual(merged.asOf, "2026-12-15T09:00:00.000+00:00")
    }
    func testAFailedDownloadLeavesThePreviousBundle() async throws {
        var status = 200
        let transport = bundleTransport(statuses: { status })
        let (cache, cacheURL) = temporaryReferenceCache()
        defer { try? FileManager.default.removeItem(at: cacheURL) }
        let (model, defaults, suite, _) = pairedModel(
            transport: transport, exerciseReferenceCache: cache
        )
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        XCTAssertEqual(cache.load(serverId: "server-test")?.bundle.entries.count, 1)
        XCTAssertNotNil(model.referencePreparedAt, "the status line can say the library is ready")

        status = 500
        await model.downloadReferenceBundle(force: true)

        XCTAssertEqual(bundleRequestCount(transport), 2)
        XCTAssertEqual(
            cache.load(serverId: "server-test")?.bundle.entries.count, 1,
            "a failed download changes nothing"
        )
        XCTAssertNotNil(
            model.referenceDiagnostic,
            "a failure is shown instead of a row that silently disappears"
        )
    }

    func testTheBundleWaitStateIsRetried() async throws {
        var responses = [503, 200]
        let transport = bundleTransport(statuses: {
            responses.isEmpty ? 200 : responses.removeFirst()
        })
        let (cache, cacheURL) = temporaryReferenceCache()
        defer { try? FileManager.default.removeItem(at: cacheURL) }
        let (model, defaults, suite, _) = pairedModel(
            transport: transport, exerciseReferenceCache: cache
        )
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()

        XCTAssertEqual(
            bundleRequestCount(transport), 2,
            "503 bundle_building is a wait, so the download is retried"
        )
        XCTAssertEqual(cache.load(serverId: "server-test")?.bundle.entries.count, 1)
    }

    func testManualRefreshDownloadsTheReferenceBundle() async throws {
        let transport = bundleTransport()
        let (cache, cacheURL) = temporaryReferenceCache()
        defer { try? FileManager.default.removeItem(at: cacheURL) }
        let (model, defaults, suite, _) = pairedModel(
            transport: transport, exerciseReferenceCache: cache
        )
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()

        await model.manualRefresh()

        XCTAssertEqual(
            cache.load(serverId: "server-test")?.bundle.entries.count, 1,
            "the athlete's refresh repairs the offline reference data"
        )
    }

    func testOfflineDetailComesFromTheBundle() async throws {
        var offline = false
        let transport = bundleTransport(unreachable: { offline })
        let (cache, cacheURL) = temporaryReferenceCache()
        defer { try? FileManager.default.removeItem(at: cacheURL) }
        let (model, defaults, suite, _) = pairedModel(
            transport: transport, exerciseReferenceCache: cache
        )
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        await model.downloadReferenceBundle()
        let afterDownload = bundleRequestCount(transport)

        offline = true
        _ = await model.refresh()
        await model.loadExerciseDetail(exerciseId: "competition_squat")

        XCTAssertEqual(bundleRequestCount(transport), afterDownload)
        XCTAssertEqual(model.exerciseDetail?.exercise.id, "competition_squat")
        XCTAssertNil(model.exerciseDetailError)
    }

    func testOfflineSubstitutionQueuesAndReplays() async throws {
        var offline = false
        let transport = setEditTransport(offline: { offline }, today: todayWithServerSet)
        let (model, defaults, suite, _) = pairedModel(transport: transport)
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        offline = true
        _ = await model.refresh()
        let before = transport.requests.filter {
            $0.url?.path == "/api/ios/v1/workouts/workout-1/execution"
        }.count

        let recorded = await model.recordExecutionChange(
            workoutId: "workout-1",
            planItemIndex: 0,
            exerciseId: "front_squat",
            idempotencyKey: "change-offline"
        )

        XCTAssertTrue(recorded)
        XCTAssertEqual(model.pendingOfflineOperations.map(\.kind), [.executionChange])
        XCTAssertEqual(
            transport.requests.filter {
                $0.url?.path == "/api/ios/v1/workouts/workout-1/execution"
            }.count,
            before,
            "a known-offline change is queued instead of attempted"
        )
        XCTAssertTrue(model.executionRows.contains { $0.change?.localState == "pending" })

        offline = false
        await model.syncOfflineCapture()

        XCTAssertTrue(model.pendingOfflineOperations.isEmpty)
        XCTAssertTrue(transport.requests.contains {
            $0.url?.path == "/api/ios/v1/workouts/workout-1/execution"
        })
        XCTAssertFalse(model.executionRows.contains { $0.change?.localState == "pending" })
    }

    func testRepeatedOfflineSubstitutionsCoalesceForTheSameSlot() async throws {
        var offline = false
        let transport = setEditTransport(offline: { offline }, today: todayWithServerSet)
        let (model, defaults, suite, _) = pairedModel(transport: transport)
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        offline = true
        _ = await model.refresh()

        _ = await model.recordExecutionChange(
            workoutId: "workout-1",
            planItemIndex: 0,
            exerciseId: "front_squat",
            idempotencyKey: "change-one"
        )
        _ = await model.recordExecutionChange(
            workoutId: "workout-1",
            planItemIndex: 0,
            exerciseId: "safety_bar_squat",
            idempotencyKey: "change-two"
        )

        XCTAssertEqual(model.pendingOfflineOperations.map(\.kind), [.executionChange])
        guard case .executionChange(let queued)? = model.pendingOfflineOperations.first?.body else {
            return XCTFail("the queued change should still be there")
        }
        XCTAssertEqual(queued.exerciseId, "safety_bar_squat")
    }

    func testReplacingAnOfflineSubstitutionKeepsTheReplacementEffective() async throws {
        var offline = false
        var accepted = "front_squat"
        let transport = StubTransport { request in
            if offline { throw URLError(.notConnectedToInternet) }
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(self.todayWithServerSet().utf8))
            case "/api/ios/v1/plans/current":
                return (200, Data(Fixtures.plansReady.utf8))
            case "/api/ios/v1/workouts/workout-1/execution":
                if let body = request.httpBody,
                   let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                   let exercise = object["exercise_id"] as? String {
                    accepted = exercise
                }
                return (200, Data(
                    #"{"execution":{"workout_id":"workout-1","watermark":1,"substitutions":[{"event_id":1,"kind":"substitution","plan_item_index":0,"exercise_id":"\#(accepted)"}],"additions":[]}}"#.utf8
                ))
            default:
                return (404, Data())
            }
        }
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("substitution-replace-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: storeURL) }
        let captureStore = OfflineCaptureStore(fileURL: storeURL)
        let (model, defaults, suite, _) = pairedModel(
            transport: transport, offlineStore: captureStore
        )
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        offline = true
        _ = await model.refresh()

        _ = await model.recordExecutionChange(
            workoutId: "workout-1", planItemIndex: 0, exerciseId: "front_squat",
            idempotencyKey: "change-one"
        )
        _ = await model.recordExecutionChange(
            workoutId: "workout-1", planItemIndex: 0, exerciseId: "safety_bar_squat",
            idempotencyKey: "change-two"
        )

        XCTAssertEqual(model.pendingOfflineOperations.count, 1)
        XCTAssertEqual(
            model.offlineCapture?.localExecutionChanges?.compactMap(\.localOperationId),
            ["change-two"],
            "the replaced substitution's optimistic row is dropped with its operation"
        )
        XCTAssertEqual(model.executionRow(forPlanIndex: 0)?.exerciseId, "safety_bar_squat")

        offline = false
        await model.syncOfflineCapture()

        XCTAssertTrue(model.pendingOfflineOperations.isEmpty)
        XCTAssertNil(model.offlineCapture?.localExecutionChanges)
        XCTAssertEqual(
            model.executionRow(forPlanIndex: 0)?.exerciseId, "safety_bar_squat",
            "the acknowledged replacement stays the effective substitution"
        )

        // Relaunch: the persisted capture must not resurrect the replaced row and override the
        // server's answer.
        let (relaunched, relaunchDefaults, relaunchSuite, _) = pairedModel(
            transport: transport, offlineStore: captureStore
        )
        defer { relaunchDefaults.removePersistentDomain(forName: relaunchSuite) }
        await relaunched.onLaunch()
        XCTAssertNil(relaunched.offlineCapture?.localExecutionChanges)
        XCTAssertTrue(relaunched.pendingOfflineOperations.isEmpty)
    }

    func testOfflineAdditionsDoNotCoalesce() async throws {
        var offline = false
        let transport = setEditTransport(offline: { offline }, today: todayWithServerSet)
        let (model, defaults, suite, _) = pairedModel(transport: transport)
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        offline = true
        _ = await model.refresh()

        _ = await model.recordExecutionChange(
            workoutId: "workout-1",
            afterItemIndex: 0,
            exerciseId: "dumbbell_row",
            repsLow: 10,
            repsHigh: 10,
            rirTarget: 2,
            idempotencyKey: "add-one"
        )
        _ = await model.recordExecutionChange(
            workoutId: "workout-1",
            afterItemIndex: 0,
            exerciseId: "face_pull",
            repsLow: 12,
            repsHigh: 12,
            rirTarget: 3,
            idempotencyKey: "add-two"
        )

        XCTAssertEqual(
            model.pendingOfflineOperations.map(\.kind),
            [.executionChange, .executionChange],
            "two different added exercises are two pieces of work"
        )
    }

    func testChangeReplaysInTheOrderTheAthleteAuthoredIt() async throws {
        var offline = false
        let transport = setEditTransport(offline: { offline }, today: todayWithServerSet)
        let (model, defaults, suite, _) = pairedModel(transport: transport)
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        offline = true
        _ = await model.refresh()

        _ = await model.addSet(
            AddSetRequest(
                exerciseId: "competition_squat", loadKg: 140, reps: 3, rir: 2,
                velocityMps: nil, setIndex: 2, planItemIndex: 0
            ),
            idempotencyKey: "set-first"
        )
        _ = await model.recordExecutionChange(
            workoutId: "workout-1",
            planItemIndex: 0,
            exerciseId: "front_squat",
            idempotencyKey: "change-second"
        )

        XCTAssertEqual(
            model.pendingOfflineOperations.map(\.kind),
            [.addSet, .executionChange],
            "creation order is the replay order, so a change never overtakes the sets before it"
        )
    }

    /// One queued add-set for a named workout, as the outbox stores it.
    private func outboxAddSet(
        workoutId: String,
        id: String,
        localSetId: Int,
        setIndex: Int = 1
    ) -> OfflineOperation {
        OfflineOperation(
            operationId: id,
            workoutId: workoutId,
            body: .addSet(AddSetRequest(
                exerciseId: "competition_squat",
                loadKg: 140,
                reps: 3,
                rir: 2,
                velocityMps: nil,
                setIndex: setIndex,
                planItemIndex: 0
            )),
            createdAt: Date(),
            localSetId: localSetId,
            deviceId: "device-1"
        )
    }

    /// A transport that serves a workout already holding server set 1, plus the set-write
    /// endpoints, so a correction and a removal have a real server identity to address.
    private func setEditTransport(
        offline: @escaping () -> Bool,
        today: @escaping () -> String
    ) -> StubTransport {
        StubTransport { request in
            if offline() { throw URLError(.notConnectedToInternet) }
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(today().utf8))
            case "/api/ios/v1/plans/current":
                return (200, Data(Fixtures.plansReady.utf8))
            case "/api/ios/v1/workouts/workout-1/sets",
                 "/api/ios/v1/workouts/workout-1/update-set",
                 "/api/ios/v1/workouts/workout-1/remove-set":
                return (200, Data(Fixtures.workoutWithSet.utf8))
            case "/api/ios/v1/workouts/workout-1/execution":
                return (200, Data(#"{"execution":{"workout_id":"workout-1","watermark":1,"substitutions":[{"event_id":1,"kind":"substitution","plan_item_index":0,"exercise_id":"front_squat"}],"additions":[]}}"#.utf8))
            default:
                return (404, Data())
            }
        }
    }

    private func todayWithServerSet() -> String {
        #"{"date":"2026-11-07","active_workout":"# + Fixtures.workoutWithSet + "}"
    }

    func testOfflineCorrectionQueuesAppliesAndReplays() async throws {
        var offline = false
        let transport = setEditTransport(offline: { offline }, today: todayWithServerSet)
        let (model, defaults, suite, _) = pairedModel(transport: transport)
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        let setId = try XCTUnwrap(model.activeWorkout?.sets?.first?.setId)
        offline = true

        let saved = await model.updateSet(
            workoutId: "workout-1",
            body: UpdateSetRequest(setId: setId, loadKg: 150, reps: 3, rir: 1, velocityMps: 0.7),
            idempotencyKey: "correct-offline"
        )

        XCTAssertTrue(saved, "a correction the network refused is queued, not lost")
        XCTAssertTrue(model.pendingSetCorrections.contains(setId))
        XCTAssertEqual(model.activeWorkout?.sets?.first?.loadKg, 150)
        XCTAssertEqual(model.pendingOfflineOperations.map(\.kind), [.updateSet])

        offline = false
        await model.syncOfflineCapture()

        XCTAssertFalse(model.pendingSetCorrections.contains(setId))
        XCTAssertTrue(model.pendingOfflineOperations.isEmpty)
        XCTAssertTrue(transport.requests.contains {
            $0.url?.path == "/api/ios/v1/workouts/workout-1/update-set"
        })
    }

    func testOfflineRemovalDropsTheRowAndReplays() async throws {
        var offline = false
        let transport = setEditTransport(offline: { offline }, today: todayWithServerSet)
        let (model, defaults, suite, _) = pairedModel(transport: transport)
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        let setId = try XCTUnwrap(model.activeWorkout?.sets?.first?.setId)
        offline = true

        let removed = await model.removeSet(
            workoutId: "workout-1", setId: setId, idempotencyKey: "remove-offline"
        )

        XCTAssertTrue(removed)
        XCTAssertTrue(model.activeWorkout?.sets?.isEmpty == true)
        XCTAssertEqual(model.pendingOfflineOperations.map(\.kind), [.removeSet])

        offline = false
        await model.syncOfflineCapture()

        XCTAssertTrue(model.pendingOfflineOperations.isEmpty)
        XCTAssertTrue(transport.requests.contains {
            $0.url?.path == "/api/ios/v1/workouts/workout-1/remove-set"
        })
    }

    func testRepeatedOfflineCorrectionsCoalesceIntoOne() async throws {
        var offline = false
        let transport = setEditTransport(offline: { offline }, today: todayWithServerSet)
        let (model, defaults, suite, _) = pairedModel(transport: transport)
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        let setId = try XCTUnwrap(model.activeWorkout?.sets?.first?.setId)
        offline = true

        _ = await model.updateSet(
            workoutId: "workout-1",
            body: UpdateSetRequest(setId: setId, loadKg: 145, reps: 3, rir: 2),
            idempotencyKey: "correct-one"
        )
        _ = await model.updateSet(
            workoutId: "workout-1",
            body: UpdateSetRequest(setId: setId, loadKg: 150, reps: 3, rir: 1),
            idempotencyKey: "correct-two"
        )

        XCTAssertEqual(
            model.pendingOfflineOperations.map(\.kind), [.updateSet],
            "the newer correction replaces the queued one"
        )
        guard case .updateSet(let queued)? = model.pendingOfflineOperations.first?.body else {
            return XCTFail("the queued correction should still be there")
        }
        XCTAssertEqual(queued.loadKg, 150)
        XCTAssertEqual(queued.rir, 1)
        XCTAssertEqual(model.activeWorkout?.sets?.first?.loadKg, 150)
    }

    func testCorrectingAPendingSetRewritesTheQueuedAdd() async throws {
        var offline = false
        let transport = setEditTransport(offline: { offline }, today: todayWithServerSet)
        let (model, defaults, suite, _) = pairedModel(transport: transport)
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        offline = true
        _ = await model.addSet(
            AddSetRequest(
                exerciseId: "competition_squat", loadKg: 140, reps: 3, rir: 2,
                velocityMps: nil, setIndex: 2, planItemIndex: 0
            ),
            idempotencyKey: "add-offline"
        )
        let localId = try XCTUnwrap(model.activeWorkout?.sets?.last?.setId)
        XCTAssertLessThan(localId, 0)

        let corrected = model.correctPendingSet(
            localSetId: localId,
            body: UpdateSetRequest(setId: localId, loadKg: 155, reps: 4, rir: 1)
        )

        XCTAssertTrue(corrected)
        XCTAssertEqual(
            model.pendingOfflineOperations.map(\.kind), [.addSet],
            "a queued set is corrected in place, not through a dependent update"
        )
        guard case .addSet(let queued)? = model.pendingOfflineOperations.first?.body else {
            return XCTFail("the queued add should still be there")
        }
        XCTAssertEqual(queued.loadKg, 155)
        XCTAssertEqual(queued.reps, 4)
        XCTAssertEqual(queued.rir, 1)
        XCTAssertEqual(
            model.activeWorkout?.sets?.first { $0.setId == localId }?.loadKg, 155
        )
    }

    func testQueuedSetIsAttemptedAfterTheWorkoutCompletedElsewhere() async throws {
        var offline = false
        var today = todayWithServerSet()
        let transport = setEditTransport(offline: { offline }, today: { today })
        let (model, defaults, suite, _) = pairedModel(transport: transport)
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        offline = true
        _ = await model.addSet(
            AddSetRequest(
                exerciseId: "competition_squat", loadKg: 140, reps: 3, rir: 2,
                velocityMps: nil, setIndex: 2, planItemIndex: 0
            ),
            idempotencyKey: "late-set"
        )
        // The session is completed elsewhere: no active workout, but the window may be open.
        today = Fixtures.today
        offline = false
        let before = transport.requests.filter { $0.url?.path == "/api/ios/v1/workouts/workout-1/sets" }.count

        await model.syncOfflineCapture()

        XCTAssertGreaterThan(
            transport.requests.filter { $0.url?.path == "/api/ios/v1/workouts/workout-1/sets" }.count,
            before,
            "a completed session's queued set is attempted instead of refused locally"
        )
    }

    func testAHeldWatchSetIsFlushedOnceOnReconnect() async throws {
        var offline = false
        let transport = setEditTransport(offline: { offline }, today: todayWithServerSet)
        let (model, defaults, suite, _) = pairedModel(transport: transport)
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        let body = AddSetRequest(
            exerciseId: "competition_squat",
            loadKg: 150,
            reps: 3,
            rir: 1,
            velocityMps: nil,
            setIndex: 2,
            planItemIndex: 0
        )

        let held = await model.watchPairing.holdAddSet?(
            body, "watch-held-1", "watch-1", "workout-1"
        )

        guard case .held? = held else {
            return XCTFail("the phone takes ownership of the watch's set")
        }
        XCTAssertEqual(
            model.pendingOfflineOperations.map(\.operationId), ["watch-held-1"],
            "the set is stored under the watch's own operation id"
        )
        XCTAssertEqual(
            model.activeWorkout?.sets?.last?.originDeviceId, "watch-1",
            "provenance stays with the device that captured it"
        )

        offline = false
        let before = transport.requests.filter {
            $0.url?.path == "/api/ios/v1/workouts/workout-1/sets"
        }.count
        await model.syncOfflineCapture()

        XCTAssertEqual(
            transport.requests.filter {
                $0.url?.path == "/api/ios/v1/workouts/workout-1/sets"
            }.count,
            before + 1,
            "the held set reaches the server exactly once"
        )
        XCTAssertTrue(model.pendingOfflineOperations.isEmpty)
    }

    func testAQueuedAdditionIsAttemptedAfterTheCompletion() async throws {
        var offline = false
        var today = todayWithServerSet()
        let transport = setEditTransport(offline: { offline }, today: { today })
        let (model, defaults, suite, _) = pairedModel(transport: transport)
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        offline = true
        _ = await model.refresh()

        _ = await model.recordExecutionChange(
            workoutId: "workout-1",
            afterItemIndex: 0,
            exerciseId: "dumbbell_row",
            repsLow: 10,
            repsHigh: 10,
            rirTarget: 2,
            idempotencyKey: "late-addition"
        )
        XCTAssertEqual(model.pendingOfflineOperations.map(\.kind), [.executionChange])

        // The phone finished while this device was offline.
        today = Fixtures.today
        offline = false
        let before = transport.requests.filter {
            $0.url?.path == "/api/ios/v1/workouts/workout-1/execution"
        }.count

        await model.syncOfflineCapture()

        XCTAssertGreaterThan(
            transport.requests.filter {
                $0.url?.path == "/api/ios/v1/workouts/workout-1/execution"
            }.count,
            before,
            "a queued addition is attempted after completion, not refused locally"
        )
        XCTAssertTrue(
            model.pendingOfflineOperations.isEmpty,
            "the accepted addition leaves the ledger"
        )
    }

    func testAHeldWatchSetAfterTheFinishIsCommittedOnce() async throws {
        var offline = false
        var finished = false
        let transport = StubTransport { request in
            if offline { throw URLError(.notConnectedToInternet) }
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data((finished ? Fixtures.today : self.todayWithServerSet()).utf8))
            case "/api/ios/v1/plans/current":
                return (200, Data(Fixtures.plansReady.utf8))
            case "/api/ios/v1/workouts/workout-1/complete":
                finished = true
                return (200, Data(Fixtures.workoutCompleted.utf8))
            case "/api/ios/v1/workouts/workout-1/sets":
                return (200, Data(Fixtures.workoutCompleted.utf8))
            default:
                return (404, Data())
            }
        }
        let (model, defaults, suite, _) = pairedModel(transport: transport)
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        let outcome = await model.completeWorkoutWithOutcome(
            CompleteWorkoutRequest(
                sessionRpe: 7, notRecorded: false, durationMin: 45, notes: nil
            ),
            idempotencyKey: "finish-online"
        )
        XCTAssertNotNil(outcome)
        await model.syncOfflineCapture()
        XCTAssertNil(model.activeWorkout)

        offline = true
        _ = await model.refresh()
        let held = await model.watchPairing.holdAddSet?(
            AddSetRequest(
                exerciseId: "competition_squat", loadKg: 150, reps: 3, rir: 1,
                velocityMps: nil, setIndex: 2, planItemIndex: 0
            ),
            "watch-late-1",
            "watch-1",
            "workout-1"
        )
        guard case .held(let body)? = held else {
            return XCTFail("the phone must hold work for the session it just finished")
        }
        XCTAssertNil(body, "a finished session has no snapshot to hand back")
        XCTAssertEqual(model.pendingOfflineOperations.map(\.kind), [.addSet])
        XCTAssertEqual(model.pendingOfflineOperations.first?.workoutId, "workout-1")

        offline = false
        let before = transport.requests.filter {
            $0.url?.path == "/api/ios/v1/workouts/workout-1/sets"
        }.count
        await model.syncOfflineCapture()

        XCTAssertEqual(
            transport.requests.filter {
                $0.url?.path == "/api/ios/v1/workouts/workout-1/sets"
            }.count,
            before + 1,
            "the late set is committed once"
        )
        XCTAssertTrue(model.pendingOfflineOperations.isEmpty)
        XCTAssertNil(
            model.activeWorkout,
            "the completed session is not reopened on screen"
        )
    }

    func testAHeldFormAndTelemetryAfterTheFinishAreHeld() async throws {
        var offline = false
        var finished = false
        let transport = StubTransport { request in
            if offline { throw URLError(.notConnectedToInternet) }
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data((finished ? Fixtures.today : self.todayWithServerSet()).utf8))
            case "/api/ios/v1/plans/current":
                return (200, Data(Fixtures.plansReady.utf8))
            case "/api/ios/v1/workouts/workout-1/complete":
                finished = true
                return (200, Data(Fixtures.workoutCompleted.utf8))
            default:
                return (404, Data())
            }
        }
        let (model, defaults, suite, _) = pairedModel(transport: transport)
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        _ = await model.completeWorkoutWithOutcome(
            CompleteWorkoutRequest(
                sessionRpe: 7, notRecorded: false, durationMin: 45, notes: nil
            ),
            idempotencyKey: "finish-form"
        )
        await model.syncOfflineCapture()
        offline = true
        _ = await model.refresh()

        let form = await model.watchPairing.holdRateForm?(
            FormRatingRequest(exerciseId: "competition_squat", rating: 4, note: nil),
            "watch-form-1",
            "watch-1",
            "workout-1"
        )
        guard case .held(let formBody)? = form else {
            return XCTFail("a form rating for the finished session is held")
        }
        XCTAssertNil(formBody)

        let events = await model.watchPairing.holdExecutionEvents?(
            [ExecutionEvent(eventType: .exerciseStarted)],
            "watch-events-1",
            "workout-1"
        )
        XCTAssertEqual(events, true)

        XCTAssertEqual(
            model.pendingOfflineOperations.map(\.kind),
            [.rateForm, .executionEvents]
        )
    }

    private func pairedModel(
        transport: HTTPTransport,
        journal: MutationJournal? = nil,
        healthKit: (any HealthKitBodyweightProviding)? = nil,
        healthKitEnabled: Bool = false,
        offlineStore: OfflineCaptureStore? = nil,
        phoneHealthKitWriter: (any PhoneHealthKitWorkoutWriting)? = nil,
        exerciseCatalogueCache: ExerciseCatalogueCache? = nil,
        exerciseReferenceCache: ExerciseReferenceCache? = nil,
        serverId: String? = "server-test"
    ) -> (AppModel, UserDefaults, String, InMemoryTokenStore) {
        let (defaults, suite) = makeDefaults()
        if healthKitEnabled {
            defaults.set(true, forKey: "healthKitReadinessEnabled")
        }
        let store = PairedStore(defaults: defaults)
        if let serverId {
            store.serverId = serverId
        }
        store.serverURL = "http://127.0.0.1:8000"
        store.device = PairingDevice(deviceID: "device-1", label: "iPhone")
        let tokens = InMemoryTokenStore(token: "token-abc")
        let offlineURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("app-model-offline-\(UUID().uuidString).json")
        let captureStore = offlineStore ?? OfflineCaptureStore(fileURL: offlineURL)
        // Never the live writer: its save path asks HealthKit for workout-write authorisation,
        // which presents a sheet in the simulator that nothing can dismiss. The HealthKit client
        // queue then blocks forever and every later HealthKit call in the suite hangs.
        let model = AppModel(
            client: IOSAPIClient(transport: transport, journal: journal),
            tokens: tokens,
            store: store,
            healthKit: healthKit,
            healthKitDefaults: defaults,
            offlineStore: captureStore,
            exerciseCatalogueCache: exerciseCatalogueCache,
            exerciseReferenceCache: exerciseReferenceCache,
            phoneHealthKitWriter: phoneHealthKitWriter ?? FakePhoneHealthKitWorkoutWriter()
        )
        return (model, defaults, suite, tokens)
    }

    func testIssueStartSetAndCompleteFlow() async {
        var originDeviceID: String?
        var completionEndedAt: String?
        var completed = false
        let activeToday = #"{"date":"2026-11-07","active_workout":"# + Fixtures.workoutInProgress + "}"
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data((completed ? Fixtures.today : activeToday).utf8))
            case "/api/ios/v1/prescriptions":
                return (202, Data(Fixtures.planAck.utf8))
            case "/api/ios/v1/plans/current":
                return (200, Data(Fixtures.plansReady.utf8))
            case "/api/ios/v1/workouts":
                return (200, Data(Fixtures.workoutInProgress.utf8))
            case "/api/ios/v1/workouts/workout-1/sets":
                originDeviceID = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()))
                    .flatMap { ($0 as? [String: Any])?["origin_device_id"] as? String }
                return (200, Data(Fixtures.workoutWithSet.utf8))
            case "/api/ios/v1/workouts/workout-1/complete":
                let object = request.httpBody.flatMap {
                    try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
                }
                completionEndedAt = object?["ended_at"] as? String
                completed = true
                return (200, Data(Fixtures.workoutCompleted.utf8))
            case "/api/ios/v1/history":
                return (200, Data(Fixtures.history.utf8))
            default:
                return (404, Data())
            }
        }
        let hkWriter = FakePhoneHealthKitWorkoutWriter()
        let (model, defaults, suite, tokens) = pairedModel(
            transport: transport, phoneHealthKitWriter: hkWriter
        )
        defer { defaults.removePersistentDomain(forName: suite) }

        await model.onLaunch()
        XCTAssertEqual(model.phase, .paired)
        XCTAssertTrue(model.canWrite)

        await model.issuePrescription(
            idempotencyKey: "issue-1"
        )
        guard case .issued(let issued) = model.prescriptionState else {
            return XCTFail("expected an issued plan")
        }
        XCTAssertEqual(issued.issuedPlanId, "plan-1")

        let started = await model.startWorkout(idempotencyKey: "start-1")
        XCTAssertTrue(started)
        await model.syncOfflineCapture()
        XCTAssertEqual(model.activeWorkout?.workoutId, "workout-1")
        XCTAssertEqual(model.activeWorkout?.status, "in_progress")
        if case .issued = model.prescriptionState {
            XCTFail("a started plan must not remain on the ready card")
        }

        let added = await model.addSet(
            AddSetRequest(
                exerciseId: "competition_squat", loadKg: 140, reps: 3,
                rir: 2, velocityMps: 0.62, setIndex: 1, planItemIndex: 0
            ),
            idempotencyKey: "set-1"
        )
        XCTAssertTrue(added)
        await model.syncOfflineCapture()
        XCTAssertEqual(originDeviceID, "device-1")
        XCTAssertEqual(model.activeWorkout?.sets?.count, 1)
        XCTAssertEqual(model.activeWorkout?.sets?.first?.velocity, 0.62)

        let completionOutcome = await model.completeWorkoutWithOutcome(
            CompleteWorkoutRequest(
                sessionRpe: 7, notRecorded: false, durationMin: 45, notes: "test"
            ),
            idempotencyKey: "complete-1"
        )
        guard case .durablyQueued? = completionOutcome else {
            return XCTFail("a local-first finish is durably queued before the drain")
        }
        await model.syncOfflineCapture()
        XCTAssertFalse(model.offlineFinishPending)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        XCTAssertNotNil(completionEndedAt.flatMap(formatter.date(from:)))
        XCTAssertNil(model.activeWorkout)
        XCTAssertGreaterThanOrEqual(model.sessions.count, 1)
        XCTAssertNotNil(tokens.token)
        XCTAssertEqual(hkWriter.saves.count, 1, "the phone saves one HealthKit workout at finish")
        XCTAssertEqual(hkWriter.saves.first?.workoutID, "workout-1")
        XCTAssertNil(model.healthKitWorkoutNotice, "a saved workout needs no notice")
    }

    func testConcurrentDuplicateAddSetCallsOnlySendOneMutation() async {
        let transport = AsyncStubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(Fixtures.today.utf8))
            case "/api/ios/v1/prescriptions":
                return (202, Data(Fixtures.planAck.utf8))
            case "/api/ios/v1/plans/current":
                return (200, Data(Fixtures.plansReady.utf8))
            case "/api/ios/v1/workouts":
                return (200, Data(Fixtures.workoutInProgress.utf8))
            case "/api/ios/v1/workouts/workout-1/sets":
                try await Task.sleep(nanoseconds: 200_000_000)
                return (200, Data(Fixtures.workoutWithSet.utf8))
            default:
                return (404, Data())
            }
        }
        let (model, defaults, suite, _) = pairedModel(transport: transport)
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        await model.issuePrescription(
            idempotencyKey: "issue-duplicate"
        )
        let started = await model.startWorkout(idempotencyKey: "start-duplicate")
        XCTAssertTrue(started)
        await model.syncOfflineCapture()

        let body = AddSetRequest(
            exerciseId: "competition_squat", loadKg: 140, reps: 3,
            rir: 2, velocityMps: 0.62, setIndex: 1, planItemIndex: 0
        )
        async let first = model.addSet(body, idempotencyKey: "set-duplicate")
        async let second = model.addSet(body, idempotencyKey: "set-duplicate")
        let results = await [first, second]
        XCTAssertEqual(results.filter { $0 }.count, 1)
        await model.syncOfflineCapture()
        let setRequests = transport.requests.filter {
            $0.url?.path == "/api/ios/v1/workouts/workout-1/sets"
        }
        XCTAssertEqual(setRequests.count, 1)
        XCTAssertEqual(setRequests.first?.value(forHTTPHeaderField: "Idempotency-Key"),
                       "set-duplicate")
    }

    func testTransientSetFailureIsQueuedForOfflineCapture() async {
        let transport = AsyncStubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(Fixtures.today.utf8))
            case "/api/ios/v1/prescriptions":
                return (202, Data(Fixtures.planAck.utf8))
            case "/api/ios/v1/plans/current":
                return (200, Data(Fixtures.plansReady.utf8))
            case "/api/ios/v1/workouts":
                return (200, Data(Fixtures.workoutInProgress.utf8))
            case "/api/ios/v1/workouts/workout-1/sets":
                return (500, Data())
            default:
                return (404, Data())
            }
        }
        let (model, defaults, suite, _) = pairedModel(transport: transport)
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        await model.issuePrescription(
            idempotencyKey: "issue-ambiguous"
        )
        let started = await model.startWorkout(idempotencyKey: "start-ambiguous")
        XCTAssertTrue(started)
        await model.syncOfflineCapture()
        let body = AddSetRequest(
            exerciseId: "competition_squat", loadKg: 140, reps: 3,
            rir: 2, velocityMps: nil, setIndex: 1, planItemIndex: 0
        )
        let result = await model.addSet(body, idempotencyKey: "set-ambiguous")
        XCTAssertTrue(result)
        XCTAssertFalse(model.mutationFailureAmbiguous)
        XCTAssertTrue(model.hasPendingOfflineCapture)
        XCTAssertEqual(model.activeWorkout?.sets?.last?.setId ?? 0, -1)
    }

    func testLaunchReplaysAPendingAddSetFromTheJournal() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("app-model-journal-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let journal = MutationJournal(fileURL: url)
        let pending = PendingMutation(
            operationId: "pending-set",
            deviceId: "device-1",
            serverURL: "http://127.0.0.1:8000",
            kind: .addSet,
            targetId: "workout-1",
            path: "api/ios/v1/workouts/workout-1/sets",
            bodyData: Data(#"{"exercise_id":"competition_squat","load_kg":140,"reps":3,"rir":2,"velocity_mps":0.62,"set_index":1,"plan_item_index":0}"#.utf8),
            createdAt: Date(),
            state: .pending
        )
        try journal.record(pending)

        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(Fixtures.today.utf8))
            case "/api/ios/v1/workouts/workout-1/sets":
                return (200, Data(Fixtures.workoutWithSet.utf8))
            default:
                return (404, Data())
            }
        }
        let (model, defaults, suite, _) = pairedModel(
            transport: transport, journal: journal
        )
        defer { defaults.removePersistentDomain(forName: suite) }

        await model.onLaunch()

        XCTAssertEqual(model.activeWorkout?.workoutId, "workout-1")
        XCTAssertEqual(model.activeWorkout?.sets?.count, 1)
        XCTAssertTrue(model.pendingMutations.isEmpty)
        XCTAssertNil(model.recoveryMessage)
        XCTAssertTrue(
            journal.all(for: "device-1", serverURL: "http://127.0.0.1:8000").isEmpty
        )
    }

    func testReplayRefusalsAreKeptAsVisibleConflicts() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("client-conflict-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let journal = MutationJournal(fileURL: url)
        let session = IOSSession(
            baseURL: URL(string: "http://127.0.0.1:8000")!,
            token: "token-abc",
            deviceID: "device-1"
        )
        let conflict = PendingMutation(
            operationId: "conflict-op",
            deviceId: "device-1",
            serverURL: "http://127.0.0.1:8000",
            kind: .addSet,
            targetId: "workout-1",
            path: "api/ios/v1/workouts/workout-1/sets",
            bodyData: Data("{}".utf8),
            createdAt: Date(),
            state: .pending
        )
        let terminal = PendingMutation(
            operationId: "terminal-op",
            deviceId: "device-1",
            serverURL: "http://127.0.0.1:8000",
            kind: .addSet,
            targetId: "workout-1",
            path: "api/ios/v1/workouts/workout-1/sets",
            bodyData: Data("{}".utf8),
            createdAt: Date(),
            state: .pending
        )
        try journal.record(conflict)
        try journal.record(terminal)

        let transport = StubTransport { request in
            let key = request.value(forHTTPHeaderField: "Idempotency-Key")
            if key == "conflict-op" {
                return (409, Data(#"{"error":"operation conflict","code":"idempotency_conflict"}"#.utf8))
            }
            return (409, Data(#"{"error":"workout is not active","code":"workout_not_active"}"#.utf8))
        }
        let client = IOSAPIClient(transport: transport, journal: journal)
        do {
            let _: WorkoutDetail = try await client.replay(conflict, session: session)
            XCTFail("expected a conflict")
        } catch {}
        XCTAssertEqual(
            journal.all(for: "device-1", serverURL: "http://127.0.0.1:8000")
                .first(where: { $0.operationId == "conflict-op" })?.state,
            .conflict
        )

        do {
            let _: WorkoutDetail = try await client.replay(terminal, session: session)
            XCTFail("expected a terminal conflict")
        } catch {}
        XCTAssertEqual(
            journal.all(for: "device-1", serverURL: "http://127.0.0.1:8000")
                .first(where: { $0.operationId == "terminal-op" })?.state,
            .conflict,
            "a definitive refusal keeps captured work visible for the athlete to discard"
        )
    }

    func testConflictedJournalQuarantinesOnlyItsWorkoutOutboxWork() async throws {
        let journalURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("issue34-journal-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: journalURL) }
        let journal = MutationJournal(fileURL: journalURL)
        let conflict = PendingMutation(
            operationId: "journal-conflict",
            deviceId: "device-1",
            serverURL: "http://127.0.0.1:8000",
            kind: .executionChange,
            targetId: "workout-1",
            path: "api/ios/v1/workouts/workout-1/execution",
            bodyData: Data("{}".utf8),
            createdAt: Date(),
            state: .conflict
        )
        try journal.record(conflict)
        let workout2 = Fixtures.workoutWithSet.replacingOccurrences(
            of: #""workout_id": "workout-1""#, with: #""workout_id": "workout-2""#
        )
        let noActiveToday = #"{"date":"2026-11-07","active_workout":null}"#
        let base = setEditTransport(offline: { false }, today: { noActiveToday })
        let transport = StubTransport { request in
            if request.url?.path == "/api/ios/v1/workouts/workout-2/sets" {
                return (200, Data(workout2.utf8))
            }
            return try base.handler(request)
        }
        let (model, defaults, suite, _) = pairedModel(
            transport: transport, journal: journal
        )
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        _ = try model.offline.record(
            outboxAddSet(workoutId: "workout-1", id: "op-blocked", localSetId: -11)
        )
        _ = try model.offline.record(
            outboxAddSet(workoutId: "workout-2", id: "op-free", localSetId: -12)
        )

        await model.syncOfflineCapture()

        var sentKeys = transport.requests
            .filter { $0.url?.path.hasSuffix("/sets") == true }
            .compactMap { $0.value(forHTTPHeaderField: "Idempotency-Key") }
        XCTAssertEqual(sentKeys, ["op-free"], "unrelated workout work still drains")
        XCTAssertEqual(model.pendingOfflineOperations.map(\.operationId), ["op-blocked"])

        model.discardPendingMutation(conflict)
        await model.syncOfflineCapture()
        sentKeys = transport.requests
            .filter { $0.url?.path.hasSuffix("/sets") == true }
            .compactMap { $0.value(forHTTPHeaderField: "Idempotency-Key") }
        XCTAssertEqual(sentKeys, ["op-free", "op-blocked"])
        XCTAssertTrue(model.pendingOfflineOperations.isEmpty)
    }

    func testNonWorkoutJournalConflictDoesNotBlockOutboxWork() async throws {
        let journalURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("issue34-journal-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: journalURL) }
        let journal = MutationJournal(fileURL: journalURL)
        try journal.record(PendingMutation(
            operationId: "non-workout-conflict",
            deviceId: "device-1",
            serverURL: "http://127.0.0.1:8000",
            kind: .prescription,
            targetId: nil,
            path: "api/ios/v1/prescriptions",
            bodyData: Data("{}".utf8),
            createdAt: Date(),
            state: .conflict
        ))
        let transport = setEditTransport(offline: { false }, today: todayWithServerSet)
        let (model, defaults, suite, _) = pairedModel(
            transport: transport, journal: journal
        )
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        _ = try model.offline.record(
            outboxAddSet(workoutId: "workout-1", id: "op-set", localSetId: -13)
        )

        await model.syncOfflineCapture()

        let sentKeys = transport.requests
            .filter { $0.url?.path.hasSuffix("/sets") == true }
            .compactMap { $0.value(forHTTPHeaderField: "Idempotency-Key") }
        XCTAssertEqual(sentKeys, ["op-set"])
        XCTAssertTrue(model.pendingOfflineOperations.isEmpty)
        XCTAssertTrue(
            model.pendingMutations.contains { $0.operationId == "non-workout-conflict" }
        )
    }

    func testLaunchSurfacesServerActiveWorkoutForRecovery() async {
        let activeToday = #"{"date":"2026-11-07","active_workout":"# + Fixtures.workoutInProgress + "}"
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(activeToday.utf8))
            default:
                return (404, Data())
            }
        }
        let (model, defaults, suite, _) = pairedModel(transport: transport)
        defer { defaults.removePersistentDomain(forName: suite) }

        await model.onLaunch()

        guard case .serverActiveWorkout(let workoutId, let sessionType) = model.recoveryIssue else {
            return XCTFail("expected a server active workout recovery state")
        }
        XCTAssertEqual(workoutId, "workout-1")
        XCTAssertEqual(sessionType, "squat")
        XCTAssertEqual(model.activeWorkout?.workoutId, "workout-1")
    }

    func testRefreshSurfacesWorkoutEndedElsewhere() async {
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(Fixtures.today.utf8))
            case "/api/ios/v1/prescriptions":
                return (202, Data(Fixtures.planAck.utf8))
            case "/api/ios/v1/plans/current":
                return (200, Data(Fixtures.plansReady.utf8))
            case "/api/ios/v1/workouts":
                return (200, Data(Fixtures.workoutInProgress.utf8))
            default:
                return (404, Data())
            }
        }
        let (model, defaults, suite, _) = pairedModel(transport: transport)
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        await model.issuePrescription(
            idempotencyKey: "issue-ended"
        )
        let started = await model.startWorkout(idempotencyKey: "start-ended")
        XCTAssertTrue(started)
        await model.syncOfflineCapture()
        XCTAssertEqual(model.activeWorkout?.workoutId, "workout-1")

        await model.refresh()

        guard case .workoutEndedElsewhere(let workoutId) = model.recoveryIssue else {
            return XCTFail("expected a workout-ended recovery state")
        }
        XCTAssertEqual(workoutId, "workout-1")
        XCTAssertNil(model.activeWorkout)
    }

    func testStartSurfacesConsumedPrescriptionRecovery() async {
        // A consumed plan is no longer the device's live row, so the authoritative read must
        // stop reporting it once start fails; a static "ready" would resurrect the preview.
        var consumed = false
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(Fixtures.today.utf8))
            case "/api/ios/v1/prescriptions":
                return (202, Data(Fixtures.planAck.utf8))
            case "/api/ios/v1/plans/current":
                return consumed
                    ? (200, Data(#"{"status":"none"}"#.utf8))
                    : (200, Data(Fixtures.plansReady.utf8))
            case "/api/ios/v1/workouts":
                consumed = true
                return (410, Data(#"{"error":"issued plan has already been used","code":"plan_consumed"}"#.utf8))
            default:
                return (404, Data())
            }
        }
        let (model, defaults, suite, _) = pairedModel(transport: transport)
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        await model.issuePrescription(
            idempotencyKey: "issue-consumed"
        )
        let started = await model.startWorkout(idempotencyKey: "start-consumed")
        XCTAssertTrue(started, "the start is durable before the drain reads the server's refusal")
        await model.syncOfflineCapture()
        // Issue #6: `plan_consumed` without details verifies against the execution read;
        // the stub answers 404 there, so the manual-save offer replaces the duplicate
        // prescription-unavailable recovery state.
        XCTAssertEqual(model.drain.manualSaveOffer?.refusalCode, "plan_consumed")
        XCTAssertNil(model.recoveryIssue)
        guard case .idle = model.prescriptionState else {
            return XCTFail("the unusable prescription should be cleared")
        }
    }

    func testStartSurfacesPlanNotBindableAndClearsThePlan() async {
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(Fixtures.today.utf8))
            case "/api/ios/v1/prescriptions":
                return (202, Data(Fixtures.planAck.utf8))
            case "/api/ios/v1/plans/current":
                return (200, Data(Fixtures.plansReady.utf8))
            case "/api/ios/v1/workouts":
                return (409, Data(#"{"error":"plan has no execution id","code":"plan_not_bindable"}"#.utf8))
            default:
                return (404, Data())
            }
        }
        let (model, defaults, suite, _) = pairedModel(transport: transport)
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        await model.issuePrescription(
            idempotencyKey: "issue-unbindable"
        )
        let started = await model.startWorkout(idempotencyKey: "start-unbindable")
        XCTAssertTrue(started, "the start is durable before the drain reads the server's refusal")
        await model.syncOfflineCapture()
        // Issue #6: the eligible refusal derives the manual-save offer instead of the
        // duplicate prescription-unavailable recovery state.
        XCTAssertEqual(model.drain.manualSaveOffer?.refusalCode, "plan_not_bindable")
        XCTAssertNil(model.recoveryIssue)
        guard case .idle = model.prescriptionState else {
            return XCTFail("the unusable prescription should be cleared")
        }
    }

    /// The server's refusal while an episode is active is a decision the athlete must make, not
    /// an error: it becomes a state the Today alert can present.
    func testIllnessDecisionBecomesState() async {
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(Fixtures.today.utf8))
            case "/api/ios/v1/prescriptions":
                return (409, Data(Fixtures.illnessDecisionRequired.utf8))
            default:
                return (404, Data())
            }
        }
        let (model, defaults, suite, _) = pairedModel(transport: transport)
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        await model.issuePrescription(
            idempotencyKey: "illness-decision"
        )
        guard case .illnessDecisionRequired(let details) = model.prescriptionState else {
            return XCTFail("expected illnessDecisionRequired")
        }
        XCTAssertEqual(details["illness"]?.objectValue?["active"]?.boolValue, true)
        XCTAssertEqual(
            details["illness"]?.objectValue?["started_on"]?.stringValue, "2026-12-04"
        )
        XCTAssertEqual(details["can_recover"]?.boolValue, true)
        XCTAssertNil(model.mutationError)
    }

    /// The chosen illness decision must reach the server as the flag the contract names, and
    /// only the chosen flag: the two are mutually exclusive answers to one question.
    func testIllnessRecoveryChoiceReachesTheServer() async {
        var issueBodies: [[String: Any]] = []
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(Fixtures.today.utf8))
            case "/api/ios/v1/prescriptions":
                let body = request.httpBody.flatMap {
                    try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
                }
                issueBodies.append(body ?? [:])
                return (409, Data(Fixtures.illnessDecisionRequired.utf8))
            default:
                return (404, Data())
            }
        }
        let (model, defaults, suite, _) = pairedModel(transport: transport)
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        await model.issuePrescription(
            illnessRecovery: true,
            idempotencyKey: "illness-recover"
        )
        let body = issueBodies.last
        XCTAssertEqual(body?["illness_recovery"] as? Bool, true)
        XCTAssertNil(body?["illness_ack"])

        await model.issuePrescription(
            illnessAck: true,
            idempotencyKey: "illness-train"
        )
        let trainingBody = issueBodies.last
        XCTAssertEqual(trainingBody?["illness_ack"] as? Bool, true)
        XCTAssertNil(trainingBody?["illness_recovery"])
    }

    /// A blackholed setup-note save stays visible locally, journals its exact body, and replays
    /// to the server once the connection returns without touching the workout outbox.
    func testQueuedExerciseNoteSavesOptimisticallyAndReplays() async throws {
        let journalURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("note-journal-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: journalURL) }
        let journal = MutationJournal(fileURL: journalURL)
        let cacheDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("note-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: cacheDirectory) }
        let referenceCache = ExerciseReferenceCache(
            fileURL: cacheDirectory.appendingPathComponent("exercise-references.json")
        )
        var offline = true
        var requestBodies: [[String: Any]] = []
        var requestKeys: [String] = []
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/exercises/competition_squat/note":
                if offline { throw URLError(.notConnectedToInternet) }
                requestKeys.append(
                    request.value(forHTTPHeaderField: "Idempotency-Key") ?? ""
                )
                requestBodies.append(
                    request.httpBody.flatMap {
                        try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
                    } ?? [:]
                )
                return (200, Data("""
                {"exercise_id":"competition_squat","note":"rack pin 7",
                 "updated_at":"2026-12-20T12:00:00.000+00:00"}
                """.utf8))
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(Fixtures.today.utf8))
            default:
                return (404, Data())
            }
        }
        let (model, defaults, suite, _) = pairedModel(
            transport: transport,
            journal: journal,
            exerciseReferenceCache: referenceCache
        )
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()

        let outcome = await model.mutations.saveExerciseNote(
            exerciseId: "competition_squat", note: "  rack pin 7  "
        )
        XCTAssertEqual(outcome, .queued)
        XCTAssertEqual(
            model.mutations.exerciseNote(for: "competition_squat"), "rack pin 7"
        )
        XCTAssertEqual(model.pendingMutations.map(\.kind), [.exerciseNote])
        XCTAssertTrue(model.pendingOfflineOperations.isEmpty)

        offline = false
        await model.recoverPendingMutations()

        XCTAssertEqual(requestBodies.count, 1)
        XCTAssertEqual(requestBodies.first?["note"] as? String, "rack pin 7")
        XCTAssertEqual(requestKeys.count, 1)
        XCTAssertFalse(requestKeys.first?.isEmpty ?? true)
        XCTAssertTrue(model.pendingMutations.isEmpty)
        XCTAssertEqual(
            model.mutations.exerciseNote(for: "competition_squat"), "rack pin 7"
        )
    }

    /// A queued illness write is replayed like any other mutation. It used to have no replay
    /// case, which both broke the build's exhaustive switch and would have stranded the entry,
    /// blocking every later write.
    func testQueuedIllnessWriteReplaysAndClearsTheJournal() async {
        let journalURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("illness-journal-\(UUID().uuidString).json")
        let journal = MutationJournal(fileURL: journalURL)
        var offline = true
        var replayKeys: [String] = []
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/illness":
                if offline { throw URLError(.notConnectedToInternet) }
                replayKeys.append(request.value(forHTTPHeaderField: "Idempotency-Key") ?? "")
                return (200, Data(Fixtures.illnessStarted.utf8))
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(Fixtures.today.utf8))
            default:
                return (404, Data())
            }
        }
        let (model, defaults, suite, _) = pairedModel(transport: transport, journal: journal)
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()

        await model.recordIllness("start", idempotencyKey: "illness-offline")
        XCTAssertEqual(model.pendingMutations.count, 1)
        XCTAssertEqual(model.pendingMutations.first?.kind, .illness)

        offline = false
        await model.recoverPendingMutations()

        XCTAssertEqual(replayKeys, ["illness-offline"])
        XCTAssertTrue(model.pendingMutations.isEmpty)
    }

    func testProgressLoadsIntoModel() async {
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(Fixtures.today.utf8))
            case "/api/ios/v1/progress":
                return (200, Data(Fixtures.progress.utf8))
            default:
                return (404, Data())
            }
        }
        let (model, defaults, suite, _) = pairedModel(transport: transport)
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        await model.loadProgress(weeks: 8)
        XCTAssertTrue(model.hasLoadedProgress)
        XCTAssertEqual(model.progress?.coverage.sessions, 2)
        XCTAssertEqual(model.progress?.volume.first?.pattern, "squat")
        XCTAssertNil(model.progressError)
    }

    /// A start captured while every request fails is durable immediately, keeps the optimistic
    /// session, and commits when the transport returns.
    func testBlackholedTransportRecordsStartLocallyAndLaterCommits() async throws {
        var blackhole = false
        var startedOnServer = false
        let transport = StubTransport { request in
            if blackhole { throw URLError(.notConnectedToInternet) }
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(Fixtures.today.utf8))
            case "/api/ios/v1/workouts":
                startedOnServer = true
                return (200, Data(Fixtures.workoutInProgress.utf8))
            case "/api/ios/v1/history":
                return (200, Data(Fixtures.history.utf8))
            default:
                return (404, Data())
            }
        }
        let (model, defaults, suite, _) = pairedModel(transport: transport)
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        model.applyPlanState(try readyPlanState(executionId: "workout-1"))
        blackhole = true

        let started = await model.startWorkout(idempotencyKey: "blackhole-start")

        XCTAssertTrue(started)
        XCTAssertEqual(model.activeWorkout?.workoutId, "workout-1")
        XCTAssertEqual(model.activeWorkout?.status, "in_progress")
        XCTAssertEqual(model.pendingOfflineOperations.map(\.kind), [.start])
        XCTAssertFalse(startedOnServer, "the local write does not wait for the network")

        blackhole = false
        await model.syncOfflineCapture()

        XCTAssertTrue(startedOnServer)
        XCTAssertTrue(model.pendingOfflineOperations.isEmpty)
        XCTAssertEqual(model.activeWorkout?.workoutId, "workout-1")
    }

    /// Every non-terminal phone mutation is recorded locally with the transport blackholed and
    /// then replayed in order once it recovers. Finish is the terminal part of the same pass.
    func testBlackholedTransportRecordsEveryMutationKindAndLaterCommits() async throws {
        var blackhole = false
        var finished = false
        var requestedPaths: [String] = []
        let twoSetsWorkout = Fixtures.workoutInProgress.replacingOccurrences(
            of: #""sets": [],"#,
            with: #""sets": [{"set_id": 1, "exercise_id": "competition_squat", "set_index": 1, "plan_item_index": 0, "load_kg": 140.0, "reps": 3, "rir": 2, "velocity": 0.62, "source": "manual"}, {"set_id": 2, "exercise_id": "competition_squat", "set_index": 2, "plan_item_index": 0, "load_kg": 145.0, "reps": 3, "rir": 2, "velocity": 0.60, "source": "manual"}],"#
        )
        let activeToday = #"{"date":"2026-11-07","active_workout":"# + twoSetsWorkout + "}"
        let transport = StubTransport { request in
            if blackhole { throw URLError(.notConnectedToInternet) }
            let path = request.url?.path ?? ""
            requestedPaths.append(path)
            switch path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data((finished ? Fixtures.today : activeToday).utf8))
            case "/api/ios/v1/workouts/workout-1/sets",
                 "/api/ios/v1/workouts/workout-1/update-set",
                 "/api/ios/v1/workouts/workout-1/remove-set",
                 "/api/ios/v1/workouts/workout-1/form":
                return (200, Data(twoSetsWorkout.utf8))
            case "/api/ios/v1/workouts/workout-1/execution":
                return (200, Data(#"{"execution":{"workout_id":"workout-1","watermark":1,"substitutions":[],"additions":[]}}"#.utf8))
            case "/api/ios/v1/workouts/workout-1/execution-events":
                return (200, Data(#"{"workout_id":"workout-1","accepted":[],"duplicates":[],"received_at":"2026-11-07T11:00:00Z"}"#.utf8))
            case "/api/ios/v1/workouts/workout-1/complete":
                finished = true
                return (200, Data(Fixtures.workoutCompleted.utf8))
            case "/api/ios/v1/history":
                return (200, Data(Fixtures.history.utf8))
            default:
                return (404, Data())
            }
        }
        let (model, defaults, suite, _) = pairedModel(transport: transport)
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        XCTAssertEqual(model.activeWorkout?.sets?.count, 2)
        blackhole = true
        let pathsBeforeMutations = requestedPaths.count

        let added = await model.addSet(
            AddSetRequest(
                exerciseId: "competition_squat", loadKg: 150, reps: 3, rir: 1,
                velocityMps: nil, setIndex: 3, planItemIndex: 0
            ),
            idempotencyKey: "blackhole-add"
        )
        let corrected = await model.updateSet(
            workoutId: "workout-1",
            body: UpdateSetRequest(setId: 1, loadKg: 150, reps: 3, rir: 1),
            idempotencyKey: "blackhole-update"
        )
        let removed = await model.removeSet(
            workoutId: "workout-1", setId: 2, idempotencyKey: "blackhole-remove"
        )
        let rated = await model.rateForm(
            FormRatingRequest(exerciseId: "competition_squat", rating: 4, note: nil),
            idempotencyKey: "blackhole-form"
        )
        let changed = await model.recordExecutionChange(
            workoutId: "workout-1", planItemIndex: 0, exerciseId: "front_squat",
            idempotencyKey: "blackhole-change"
        )
        let telemetry = model.recordExecutionEvent(ExecutionEvent(
            eventType: .exerciseStarted,
            occurredAt: "2026-11-07T10:15:00Z",
            planItemIndex: 0,
            payload: ["exercise_id": .string("competition_squat")]
        ))
        let finishedOutcome = await model.completeWorkoutWithOutcome(
            CompleteWorkoutRequest(
                sessionRpe: 7, notRecorded: false, durationMin: 45, notes: nil
            ),
            idempotencyKey: "blackhole-finish"
        )

        XCTAssertTrue(added)
        XCTAssertTrue(corrected)
        XCTAssertTrue(removed)
        XCTAssertTrue(rated)
        XCTAssertTrue(changed)
        XCTAssertTrue(telemetry)
        guard case .durablyQueued? = finishedOutcome else {
            return XCTFail("finish is durably queued before the drain")
        }
        XCTAssertEqual(
            model.pendingOfflineOperations.map(\.kind),
            [.addSet, .updateSet, .removeSet, .rateForm, .executionChange,
             .executionEvents, .completeWorkout]
        )
        XCTAssertEqual(model.activeWorkout?.sets?.first { $0.setId == 1 }?.loadKg, 150)
        XCTAssertNil(model.activeWorkout?.sets?.first { $0.setId == 2 })
        XCTAssertEqual(model.formRating(forExerciseId: "competition_squat")?.rating, 4)
        XCTAssertTrue(model.effectiveExecutionView.substitutions.contains {
            $0.localState == "pending"
        })
        XCTAssertEqual(
            requestedPaths.count, pathsBeforeMutations,
            "no mutation waits for a blackholed network"
        )

        blackhole = false
        await model.syncOfflineCapture()

        XCTAssertTrue(model.pendingOfflineOperations.isEmpty)
        XCTAssertNil(model.activeWorkout)
        for suffix in ["/sets", "/update-set", "/remove-set", "/form",
                       "/execution", "/execution-events", "/complete"] {
            XCTAssertTrue(requestedPaths.contains { $0.hasSuffix(suffix) },
                          "expected replay of \(suffix)")
        }
    }

    /// Abandon is queued locally before the session clears and committed on recovery.
    func testBlackholedTransportRecordsAbandonLocallyAndLaterCommits() async throws {
        var blackhole = false
        var abandoned = false
        var abandonRequests = 0
        let activeToday = #"{"date":"2026-11-07","active_workout":"# + Fixtures.workoutInProgress + "}"
        let transport = StubTransport { request in
            if blackhole { throw URLError(.notConnectedToInternet) }
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data((abandoned ? Fixtures.today : activeToday).utf8))
            case "/api/ios/v1/workouts/workout-1/abandon":
                abandonRequests += 1
                abandoned = true
                return (200, Data(Fixtures.workoutInProgress.utf8))
            case "/api/ios/v1/history":
                return (200, Data(Fixtures.history.utf8))
            default:
                return (404, Data())
            }
        }
        let (model, defaults, suite, _) = pairedModel(transport: transport)
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        blackhole = true

        let result = await model.abandonWorkout(idempotencyKey: "blackhole-abandon")

        XCTAssertTrue(result)
        XCTAssertNil(model.activeWorkout)
        XCTAssertEqual(model.pendingOfflineOperations.map(\.kind), [.abandon])
        XCTAssertEqual(abandonRequests, 0)

        blackhole = false
        await model.syncOfflineCapture()

        XCTAssertEqual(abandonRequests, 1)
        XCTAssertTrue(model.pendingOfflineOperations.isEmpty)
        XCTAssertNil(model.activeWorkout)
    }

    /// Abandon keeps every earlier queued operation and the session stays ended while those
    /// operations and the abandon itself replay.
    func testAbandonWaitsBehindEarlierQueuedWorkAndKeepsTheSessionEnded() async throws {
        var blackhole = false
        var abandoned = false
        var paths: [String] = []
        let activeToday = #"{"date":"2026-11-07","active_workout":"# + Fixtures.workoutInProgress + "}"
        let transport = StubTransport { request in
            if blackhole { throw URLError(.notConnectedToInternet) }
            let path = request.url?.path ?? ""
            paths.append(path)
            switch path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data((abandoned ? Fixtures.today : activeToday).utf8))
            case "/api/ios/v1/workouts/workout-1/sets":
                return (200, Data(Fixtures.workoutWithSet.utf8))
            case "/api/ios/v1/workouts/workout-1/abandon":
                abandoned = true
                return (200, Data(Fixtures.workoutInProgress.utf8))
            case "/api/ios/v1/history":
                return (200, Data(Fixtures.history.utf8))
            default:
                return (404, Data())
            }
        }
        let (model, defaults, suite, _) = pairedModel(transport: transport)
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        blackhole = true

        let added = await model.addSet(
            AddSetRequest(
                exerciseId: "competition_squat", loadKg: 140, reps: 3, rir: 2,
                velocityMps: nil, setIndex: 1, planItemIndex: 0
            ),
            idempotencyKey: "abandon-earlier-set"
        )
        let abandonedLocally = await model.abandonWorkout(idempotencyKey: "abandon-after-set")

        XCTAssertTrue(added)
        XCTAssertTrue(abandonedLocally)
        XCTAssertNil(model.activeWorkout)
        XCTAssertEqual(model.pendingOfflineOperations.map(\.kind), [.addSet, .abandon])
        XCTAssertNil(model.offlineCapture?.activeWorkout)

        blackhole = false
        await model.syncOfflineCapture()

        XCTAssertTrue(model.pendingOfflineOperations.isEmpty)
        XCTAssertNil(model.activeWorkout)
        XCTAssertNil(model.offlineCapture?.activeWorkout)
        let setPosition = paths.firstIndex(of: "/api/ios/v1/workouts/workout-1/sets")
        let abandonPosition = paths.firstIndex(of: "/api/ios/v1/workouts/workout-1/abandon")
        XCTAssertNotNil(setPosition)
        XCTAssertNotNil(abandonPosition)
        if let setPosition, let abandonPosition {
            XCTAssertLessThan(setPosition, abandonPosition)
        }
    }

    /// Definitive server refusals preserve the phone's queued corrections and removals with their
    /// messages instead of silently dropping them.
    func testDefinitiveRejectionsArePreservedWithTheirMessages() async throws {
        let twoSetsWorkout = Fixtures.workoutInProgress.replacingOccurrences(
            of: #""sets": [],"#,
            with: #""sets": [{"set_id": 1, "exercise_id": "competition_squat", "set_index": 1, "plan_item_index": 0, "load_kg": 140.0, "reps": 3, "rir": 2, "velocity": 0.62, "source": "manual"}, {"set_id": 2, "exercise_id": "competition_squat", "set_index": 2, "plan_item_index": 0, "load_kg": 145.0, "reps": 3, "rir": 2, "velocity": 0.60, "source": "manual"}],"#
        )
        let activeToday = #"{"date":"2026-11-07","active_workout":"# + twoSetsWorkout + "}"
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(activeToday.utf8))
            case "/api/ios/v1/workouts/workout-1/update-set":
                return (409, Data(#"{"error":"This set was removed.","code":"late_event_rejected"}"#.utf8))
            case "/api/ios/v1/workouts/workout-1/remove-set":
                return (409, Data(#"{"error":"The reconciliation window has closed.","code":"reconciliation_window_closed"}"#.utf8))
            default:
                return (404, Data())
            }
        }
        let (model, defaults, suite, _) = pairedModel(transport: transport)
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.onLaunch()
        XCTAssertEqual(model.activeWorkout?.sets?.count, 2)

        let corrected = await model.updateSet(
            workoutId: "workout-1",
            body: UpdateSetRequest(setId: 1, loadKg: 150, reps: 3, rir: 1),
            idempotencyKey: "reject-update"
        )
        let removed = await model.removeSet(
            workoutId: "workout-1", setId: 2, idempotencyKey: "reject-remove"
        )
        XCTAssertTrue(corrected)
        XCTAssertTrue(removed)
        XCTAssertEqual(model.activeWorkout?.sets?.first { $0.setId == 1 }?.loadKg, 150)
        XCTAssertNil(model.activeWorkout?.sets?.first { $0.setId == 2 })

        await model.syncOfflineCapture()

        XCTAssertEqual(
            model.pendingOfflineOperations.map(\.kind), [.updateSet, .removeSet]
        )
        XCTAssertEqual(
            model.pendingOfflineOperations.first { $0.operationId == "reject-update" }?.state,
            .conflict
        )
        XCTAssertEqual(
            model.pendingOfflineOperations.first { $0.operationId == "reject-remove" }?.state,
            .conflict
        )
        XCTAssertTrue(model.offlineSyncError?.contains("removal") == true)
        XCTAssertTrue(model.mutationError?.contains("removal") == true)
    }

    /// The manual-recovery save (issue #6) posts the snake_case contract body to the
    /// phone-only route with the derived idempotency key and the preserved-pairing
    /// header, is not journaled, and decodes the detail-plus-provenance response
    /// tolerantly in either envelope shape.
    func testManualRecoveryBodyHeadersAndResponse() async throws {
        let session = IOSSession(
            baseURL: URL(string: "http://127.0.0.1:8000")!,
            token: "token",
            deviceID: "device-1"
        )
        let journalURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("manual-recovery-journal-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: journalURL) }
        let journal = MutationJournal(fileURL: journalURL)
        let transport = StubTransport { _ in
            (200, Data("""
            {"workout_id":"workout-1","status":"completed","sets":[],"forms":[],
             "provenance":"manual_recovery","recovered_from":"plan-1",
             "already_recovered":true}
            """.utf8))
        }
        let client = IOSAPIClient(transport: transport, journal: journal)
        let request = ManualRecoveryRequest(
            issuedPlanId: "plan-1",
            executionId: "workout-1",
            refusalCode: "plan_expired",
            startedAt: "2026-11-07T16:00:00.000Z",
            endedAt: "2026-11-07T17:00:00.000Z",
            sessionType: "squat",
            forDate: "2026-11-07",
            durationMin: 55,
            sessionRpe: 8,
            notRecorded: false,
            notes: nil,
            productivity: nil,
            pendingDevices: ["watch-1"],
            sourceOperationIds: ["op-start", "op-add"],
            sets: [ManualRecoverySet(
                exerciseId: "competition_squat",
                loadKg: 140,
                reps: 3,
                rir: 2,
                velocityMps: 0.62,
                setIndex: 1,
                performedAt: "2026-11-07T16:10:00.000Z",
                originDeviceId: "watch-1",
                sourceOperationId: "op-add",
                repVelocities: [RepVelocity(repIndex: 1, velocityMps: 0.65)],
                planItemIndex: 0
            )],
            formRatings: [ManualRecoveryFormRating(
                exerciseId: "competition_squat",
                rating: 4,
                note: "solid",
                originDeviceId: "phone-1",
                sourceOperationId: "op-form"
            )],
            executionEvents: [ExecutionEvent(
                eventId: "event-1",
                eventType: .setCompleted,
                occurredAt: "2026-11-07T16:10:30.000Z"
            )],
            executionChanges: []
        )
        let response = try await client.manualRecovery(
            body: request,
            session: session,
            idempotencyKey: "manual-key",
            preservedPairingDeviceId: "old-phone-1"
        )
        XCTAssertEqual(response.workout.workoutId, "workout-1")
        XCTAssertEqual(response.workout.status, "completed")
        XCTAssertTrue(response.alreadyRecovered)
        XCTAssertEqual(response.provenance?.stringValue, "manual_recovery")
        XCTAssertEqual(response.recoveredFrom?.stringValue, "plan-1")

        let sent = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(sent.url?.path, "/api/ios/v1/workouts/manual-recovery")
        XCTAssertEqual(sent.httpMethod, "POST")
        XCTAssertEqual(sent.value(forHTTPHeaderField: "Idempotency-Key"), "manual-key")
        XCTAssertEqual(
            sent.value(forHTTPHeaderField: "X-Preserved-Pairing"), "old-phone-1"
        )
        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: XCTUnwrap(sent.httpBody))
                as? [String: Any]
        )
        XCTAssertEqual(json["issued_plan_id"] as? String, "plan-1")
        XCTAssertEqual(json["execution_id"] as? String, "workout-1")
        XCTAssertEqual(json["refusal_code"] as? String, "plan_expired")
        XCTAssertEqual(json["started_at"] as? String, "2026-11-07T16:00:00.000Z")
        XCTAssertEqual(json["ended_at"] as? String, "2026-11-07T17:00:00.000Z")
        XCTAssertEqual(json["session_type"] as? String, "squat")
        XCTAssertEqual(json["for_date"] as? String, "2026-11-07")
        XCTAssertEqual(json["duration_min"] as? Double, 55)
        XCTAssertEqual(json["session_rpe"] as? Double, 8)
        XCTAssertEqual(json["not_recorded"] as? Bool, false)
        XCTAssertEqual(json["pending_devices"] as? [String], ["watch-1"])
        XCTAssertEqual(
            json["source_operation_ids"] as? [String], ["op-start", "op-add"]
        )
        let sets = try XCTUnwrap(json["sets"] as? [[String: Any]])
        XCTAssertEqual(sets.first?["exercise_id"] as? String, "competition_squat")
        XCTAssertEqual(sets.first?["load_kg"] as? Double, 140)
        XCTAssertEqual(sets.first?["velocity_mps"] as? Double, 0.62)
        XCTAssertEqual(sets.first?["set_index"] as? Int, 1)
        XCTAssertEqual(sets.first?["origin_device_id"] as? String, "watch-1")
        XCTAssertEqual(sets.first?["source_operation_id"] as? String, "op-add")
        XCTAssertEqual(sets.first?["plan_item_index"] as? Int, 0)
        let forms = try XCTUnwrap(json["form_ratings"] as? [[String: Any]])
        XCTAssertEqual(forms.first?["rating"] as? Int, 4)
        XCTAssertEqual(forms.first?["source_operation_id"] as? String, "op-form")
        let events = try XCTUnwrap(json["execution_events"] as? [[String: Any]])
        XCTAssertEqual(events.first?["event_id"] as? String, "event-1")
        XCTAssertEqual(events.first?["event_type"] as? String, "set_completed")
        XCTAssertNotNil(json["execution_changes"])
        // Journaling is off, like start replay: the outbox operation is the record.
        XCTAssertTrue(
            journal.all(for: nil, serverURL: "http://127.0.0.1:8000").isEmpty
        )
        XCTAssertTrue(MutationKind.manualRecovery.honoursPreservedPairing)

        // The nested envelope shape decodes too, with provenance absent.
        let nestedTransport = StubTransport { _ in
            (200, Data("""
            {"workout":{"workout_id":"workout-1","status":"completed",
             "sets":[],"forms":[]}}
            """.utf8))
        }
        let nested = try await IOSAPIClient(transport: nestedTransport).manualRecovery(
            body: request, session: session, idempotencyKey: "manual-key-2"
        )
        XCTAssertEqual(nested.workout.workoutId, "workout-1")
        XCTAssertFalse(nested.alreadyRecovered)
        XCTAssertNil(nested.provenance)

        // Phone-only: a watch client refuses locally and sends nothing.
        let watchClient = IOSAPIClient(transport: nestedTransport)
        watchClient.requiresPhoneRelay = true
        do {
            _ = try await watchClient.manualRecovery(
                body: request, session: session, idempotencyKey: "manual-key-3"
            )
            XCTFail("expected the watch client to refuse the manual save")
        } catch let error as APIError {
            XCTAssertTrue(error.isTransport)
        }
        XCTAssertEqual(nestedTransport.requests.count, 1)
    }
}
