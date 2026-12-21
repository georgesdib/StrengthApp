import XCTest

@testable import StrengthApp
import StrengthCore

/// Phase 6.3b: the execution engine's lifecycle, persistence and flush rules against a stub
/// server. No watch target, HealthKit or SwiftUI is involved.
@MainActor
final class WatchExecutionEngineTests: XCTestCase {
    private var fileURL: URL!
    private var clock: Date!
    private var store: OfflineCaptureStore!

    override func setUp() async throws {
        try await super.setUp()
        fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("watch-engine-\(UUID().uuidString).json")
        clock = ServerClock.parse("2026-11-07T16:00:00+00:00")!
        store = OfflineCaptureStore(fileURL: fileURL, now: { [unowned self] in self.clock })
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: fileURL)
        try await super.tearDown()
    }

    func testWatchSetCaptureGateAllowsLocalCaptureWithoutCredential() {
        XCTAssertEqual(
            WatchSetCapturePolicy.decision(
                hasSelectedExercise: true, hasCredential: false
            ),
            .captureLocally
        )
        XCTAssertEqual(
            WatchSetCapturePolicy.decision(
                hasSelectedExercise: true, hasCredential: true
            ),
            .captureLocally
        )
        XCTAssertEqual(
            WatchSetCapturePolicy.decision(
                hasSelectedExercise: false, hasCredential: false
            ),
            .noSelectedExercise
        )
    }

    // MARK: - Start

    func testStartPersistsTheSessionAndDerivesTheClockOffsetFromStartedAt() async throws {
        // Server started_at is one hour behind the (fast) watch clock.
        clock = try XCTUnwrap(ServerClock.parse("2026-11-07T16:00:00+00:00"))
            .addingTimeInterval(3_600)
        let transport = AsyncStubTransport { _ in
            (200, Data(Self.watchWorkout.utf8))
        }
        let engine = makeEngine(transport: transport)

        let started = await engine.start(issuedPlanID: "plan-1", session: session())

        XCTAssertTrue(started)
        XCTAssertEqual(engine.phase, .active)
        XCTAssertEqual(engine.workout?.workoutId, "workout-1")
        let record = try XCTUnwrap(engine.sessionRecord)
        XCTAssertEqual(record.clockOffsetSeconds ?? 0, -3_600, accuracy: 1)
        XCTAssertEqual(try XCTUnwrap(store.load().session).sessionUUID, record.sessionUUID)
    }

    func testPlanConsumedWithoutWorkoutIdentityShowsUnsupportedServerMessage() async throws {
        let transport = AsyncStubTransport { _ in
            (410, Data(#"{"error":"issued plan has already been used","code":"plan_consumed"}"#.utf8))
        }
        let engine = makeEngine(transport: transport)
        engine.cachedPlan = cachedPlan()

        let started = await engine.start(issuedPlanID: "plan-1", session: session())

        XCTAssertFalse(started)
        XCTAssertTrue(engine.lastError?.contains("did not identify the workout") == true)
        let operation = try XCTUnwrap(store.load().operations.first)
        XCTAssertEqual(operation.state, .conflict)
        XCTAssertEqual(operation.lastErrorCode, "plan_consumed_details_required")
    }

    func testStartFailureStaysReadyAndKeepsTheError() async {
        let transport = AsyncStubTransport { _ in (500, Data()) }
        let engine = makeEngine(transport: transport)

        let started = await engine.start(issuedPlanID: "plan-1", session: session())

        XCTAssertFalse(started)
        XCTAssertEqual(engine.phase, .ready)
        XCTAssertNotNil(engine.lastError)
        XCTAssertNil(try? store.load().session)
    }

    func testOfflineStartUsesTheCachedPlanExecutionID() async throws {
        let transport = AsyncStubTransport { _ in throw APIError.transport("offline") }
        let engine = makeEngine(transport: transport)
        let plan = PrescriptionPlan(
            forDate: "2026-11-07",
            sessionType: "squat",
            sessionLabel: "Squat",
            items: [
                PrescriptionItem(
                    orderIndex: 0, exerciseId: "competition_squat", sets: 3,
                    repsLow: 5, repsHigh: 5, loadKg: 140, loadBasis: "external",
                    rirTarget: 2, effortModel: "rir", refs: nil, restS: 180,
                    essential: true
                )
            ],
            warnings: nil, issues: nil
        )
        engine.cachedPlan = WatchPlanCache(
            issuedPlanId: "plan-1",
            executionId: "exec-1",
            forDate: "2026-11-07",
            sessionType: "squat",
            expiresAt: "2026-11-07T17:00:00Z",
            plan: plan
        )

        let started = await engine.start(issuedPlanID: "plan-1", session: session())

        XCTAssertTrue(started)
        XCTAssertEqual(engine.phase, .active)
        XCTAssertEqual(engine.workout?.workoutId, "exec-1")
        let capture = try store.load()
        XCTAssertEqual(capture.session?.sessionUUID.count, 36)
        XCTAssertEqual(capture.operations.first?.kind, .start)
        guard case .start(let body) = capture.operations.first?.body else {
            return XCTFail("expected a queued start")
        }
        XCTAssertEqual(body.executionId, "exec-1")
        XCTAssertEqual(body.issuedPlanId, "plan-1")
        XCTAssertNotNil(body.startedAt)
    }

    func testCredentialArrivalStampsAnEmptyWatchLedgerImmediately() throws {
        let suite = "WatchExecutionEngineTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let credentials = WatchCredentialStore(
            defaults: defaults, tokens: InMemoryTokenStore()
        )
        _ = try credentials.apply(WatchCredentialContext(
            epoch: 1, configVersion: 1, homeBaseURL: "http://home.local:8000",
            deviceID: "watch-1", serverId: "server-a", pairingDeviceId: "phone-a",
            token: "token-a", issuedAt: "2026-11-07T16:00:00Z"
        ))
        let engine = makeEngine(
            transport: AsyncStubTransport { _ in throw APIError.transport("offline") },
            credentialStore: credentials
        )

        XCTAssertNil(engine.refreshCredentialOwnership())
        XCTAssertEqual(try store.load().serverId, "server-a")
        XCTAssertEqual(try store.load().pairingDeviceId, "phone-a")
    }

    func testWatchLedgerIsQuarantinedWhenRepairedToAnotherServer() async throws {
        let suite = "WatchExecutionEngineTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let credentials = WatchCredentialStore(
            defaults: defaults, tokens: InMemoryTokenStore()
        )
        _ = try credentials.apply(WatchCredentialContext(
            epoch: 1, configVersion: 1, homeBaseURL: "http://home.local:8000",
            deviceID: "watch-1", serverId: "server-a", pairingDeviceId: "phone-a",
            token: "token-a", issuedAt: "2026-11-07T16:00:00Z"
        ))
        let engine = makeEngine(
            transport: AsyncStubTransport { _ in throw APIError.transport("offline") },
            credentialStore: credentials
        )
        engine.cachedPlan = cachedPlan()
        let started = await engine.start(issuedPlanID: "plan-1", session: session())
        XCTAssertTrue(started)
        XCTAssertEqual(try store.load().serverId, "server-a")
        XCTAssertEqual(try store.load().pairingDeviceId, "phone-a")

        _ = try credentials.apply(WatchCredentialContext(
            epoch: 1, configVersion: 1, homeBaseURL: "http://other.local:8000",
            deviceID: "watch-2", serverId: "server-b", pairingDeviceId: "phone-b",
            token: "token-b", issuedAt: "2026-11-07T16:01:00Z"
        ))
        let stop = await engine.flush(session: session(deviceID: "watch-2"))

        guard case .conflict(let code, _) = stop else {
            return XCTFail("a cross-server re-pair must quarantine the old ledger")
        }
        XCTAssertEqual(code, "capture_server_mismatch")
        XCTAssertEqual(try store.load().operations.first?.state, .conflict)
        XCTAssertEqual(try store.load().serverId, "server-a")

        // Re-pairing to the ledger's original server restores only our quarantine conflicts.
        _ = try credentials.apply(WatchCredentialContext(
            epoch: 1, configVersion: 1, homeBaseURL: "http://home.local:8000",
            deviceID: "watch-3", serverId: "server-a", pairingDeviceId: "phone-c",
            token: "token-c", issuedAt: "2026-11-07T16:02:00Z"
        ))
        XCTAssertNil(engine.refreshCredentialOwnership())
        XCTAssertEqual(try store.load().operations.first?.state, .pending)
    }

    func testSameServerRePairKeepsWatchLedgerReplayable() async throws {
        let suite = "WatchExecutionEngineTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let credentials = WatchCredentialStore(
            defaults: defaults, tokens: InMemoryTokenStore()
        )
        _ = try credentials.apply(WatchCredentialContext(
            epoch: 1, configVersion: 1, homeBaseURL: "http://home.local:8000",
            deviceID: "watch-1", serverId: "server-a", pairingDeviceId: "phone-a",
            token: "token-a", issuedAt: "2026-11-07T16:00:00Z"
        ))
        let engine = makeEngine(
            transport: AsyncStubTransport { _ in throw APIError.transport("offline") },
            credentialStore: credentials
        )
        engine.cachedPlan = cachedPlan()
        // Sessionless start queues the work without an immediate network attempt, so the start
        // stays unattempted and follows the same-server re-pair's new watch identity.
        let started = await engine.start(
            issuedPlanID: "plan-1", session: nil, deviceID: "watch-1"
        )
        XCTAssertTrue(started)

        _ = try credentials.apply(WatchCredentialContext(
            epoch: 1, configVersion: 1, homeBaseURL: "http://home-away.local:8000",
            deviceID: "watch-2", serverId: "server-a", pairingDeviceId: "phone-2",
            token: "token-b", issuedAt: "2026-11-07T16:01:00Z"
        ))
        let stop = await engine.flush(session: session(deviceID: "watch-2"))

        XCTAssertTrue(stop.isRetryable)
        XCTAssertEqual(try store.load().operations.first?.state, .pending)
        XCTAssertEqual(try store.load().operations.first?.deviceId, "watch-2")
        XCTAssertEqual(try store.load().serverId, "server-a")
        XCTAssertEqual(try store.load().pairingDeviceId, "phone-a")
    }

    func testDirectWatchAddSetSurfacesDroppedPlanAttribution() async throws {
        var response = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(Self.watchWorkout.utf8)) as? [String: Any]
        )
        response["attribution_dropped"] = [
            "exercise_id": "competition_squat",
            "plan_item_index": 5,
            "set_index": 1
        ]
        let responseData = try JSONSerialization.data(withJSONObject: response)
        let transport = AsyncStubTransport { request in
            if request.url?.path.hasSuffix("/workouts") == true {
                return (200, Data(Self.watchWorkout.utf8))
            }
            if request.url?.path.hasSuffix("/sets") == true {
                return (200, responseData)
            }
            if request.url?.path.hasSuffix("/execution-events") == true {
                return (200, Data(Self.eventsAccepted.utf8))
            }
            return (404, Data())
        }
        let engine = makeEngine(transport: transport)
        let started = await engine.start(issuedPlanID: "plan-1", session: session())
        XCTAssertTrue(started)
        let captured = engine.recordSet(entry(setIndex: 1))
        XCTAssertTrue(captured.persisted)

        let stop = await engine.flush(session: session())

        XCTAssertEqual(stop, .allSent)
        XCTAssertTrue(engine.lastError?.contains("saved as extra work") == true)
    }

    // MARK: - Sets

    func testAddSetIsPerformedWhenTheSetStartedNotWhenItWasSaved() async throws {
        let transport = AsyncStubTransport { request in
            if request.url?.path.hasSuffix("/workouts") == true {
                return (200, Data(Self.watchWorkout.utf8))
            }
            throw APIError.transport("offline")
        }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        try engine.selectItem(0)

        let started = engine.currentStamp()
        try engine.beginSet(loadKg: 140, reps: 3)
        // The RIR/velocity sheet takes 90 s; none of it belongs to the set.
        clock = clock.addingTimeInterval(90)
        let completed = engine.currentStamp()

        let result = await engine.logSet(
            WatchExecutionEngine.SetEntry(
                exerciseId: "competition_squat",
                planItemIndex: 0,
                setIndex: 1,
                loadKg: 140,
                reps: 3,
                rir: 2,
                completedAt: completed
            ),
            session: session()
        )

        XCTAssertTrue(result.persisted)
        let operation = try XCTUnwrap(try store.load().operations.first { $0.kind == .addSet })
        guard case .addSet(let body) = operation.body else {
            return XCTFail("expected an add-set operation")
        }
        XCTAssertEqual(body.performedAt, ServerClock.encodedISO(started))
        XCTAssertEqual(operation.createdAt, completed)
    }

    func testRecordSetPersistsLocallyWithoutAnyNetworkWrite() async throws {
        let transport = AsyncStubTransport { request in
            if request.url?.path.hasSuffix("/workouts") == true {
                return (200, Data(Self.watchWorkout.utf8))
            }
            throw APIError.transport("offline")
        }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        try engine.selectItem(0)
        try engine.beginSet(loadKg: 140, reps: 3)
        let before = transport.requests.count

        let result = engine.recordSet(entry(setIndex: 1))

        XCTAssertTrue(result.persisted)
        XCTAssertEqual(transport.requests.count, before, "recordSet must not touch the network")
        XCTAssertEqual(engine.pendingCount, 1)
        XCTAssertNil(engine.activeSet, "the set is closed locally")
        XCTAssertNil(engine.lastError)
    }

    /// #42 item 7: recordSet applies the shared capture-time bounds, so a non-finite or
    /// out-of-range set is refused with the reason and nothing is stored to strand at sync.
    func testRecordSetRejectsInvalidEntriesAndStoresNothing() async throws {
        let transport = AsyncStubTransport { request in
            if request.url?.path.hasSuffix("/workouts") == true {
                return (200, Data(Self.watchWorkout.utf8))
            }
            throw APIError.transport("offline")
        }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        try engine.selectItem(0)

        let invalid: [(WatchExecutionEngine.SetEntry, SetEntryValidation.Violation)] = [
            (entry(loadKg: .infinity), .invalidLoad),
            (entry(loadKg: .nan), .invalidLoad),
            (entry(loadKg: -1), .invalidLoad),
            (entry(velocityMps: .infinity), .invalidVelocity),
            (entry(velocityMps: 0), .invalidVelocity),
            (entry(reps: -1), .negativeReps),
            (entry(rir: 7), .rirOutOfRange),
            (
                entry(repVelocities: [RepVelocity(repIndex: 1, velocityMps: .infinity)]),
                .invalidVelocity
            ),
        ]
        for (candidate, violation) in invalid {
            let result = engine.recordSet(candidate)
            XCTAssertFalse(result.persisted, "\(violation) must not persist")
            XCTAssertEqual(
                result.stop,
                .conflict(code: "invalid_set", message: violation.message)
            )
            XCTAssertEqual(engine.lastError, violation.message)
        }
        XCTAssertEqual(engine.pendingCount, 0, "no invalid set may reach the ledger")
        XCTAssertTrue(try store.load().operations.isEmpty)

        // Zero reps is valid (the server's minimum) and still records.
        let zeroReps = engine.recordSet(entry(reps: 0))
        XCTAssertTrue(zeroReps.persisted)
        XCTAssertEqual(engine.pendingCount, 1)
    }

    private func entry(
        loadKg: Double? = 140,
        reps: Int = 3,
        rir: Int? = 2,
        velocityMps: Double? = nil,
        repVelocities: [RepVelocity]? = nil
    ) -> WatchExecutionEngine.SetEntry {
        WatchExecutionEngine.SetEntry(
            exerciseId: "competition_squat",
            planItemIndex: 0,
            setIndex: 1,
            loadKg: loadKg,
            reps: reps,
            rir: rir,
            velocityMps: velocityMps,
            repVelocities: repVelocities
        )
    }

    func testRestIsAnchoredAtTheEndSetStampNotTheSaveTime() async throws {
        let transport = AsyncStubTransport { request in
            if request.url?.path.hasSuffix("/workouts") == true {
                return (200, Data(Self.watchWorkout.utf8))
            }
            throw APIError.transport("offline")
        }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        try engine.selectItem(0)
        try engine.beginSet(loadKg: 140, reps: 3)
        let endSet = engine.currentStamp()

        _ = await engine.logSet(entry(setIndex: 1), session: session())
        // The sheet closed 60 s after End set; the rest still started at End set.
        try engine.startRest(
            seconds: 120,
            planItemIndex: 0,
            startedAt: endSet.addingTimeInterval(-60)
        )

        let rest = try XCTUnwrap(engine.sessionRecord?.rest)
        XCTAssertEqual(rest.startedAt, endSet.addingTimeInterval(-60))
        XCTAssertEqual(rest.endsAt, endSet.addingTimeInterval(60))
    }

    func testWatchSetCarriesPerRepVelocitiesIntoTheQueuedOperation() async throws {
        let transport = AsyncStubTransport { request in
            if request.url?.path.hasSuffix("/workouts") == true {
                return (200, Data(Self.watchWorkout.utf8))
            }
            throw APIError.transport("offline")
        }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        try engine.selectItem(0)

        let result = await engine.logSet(
            WatchExecutionEngine.SetEntry(
                exerciseId: "competition_squat",
                planItemIndex: 0,
                setIndex: 1,
                loadKg: 140,
                reps: 3,
                rir: 2,
                repVelocities: [
                    RepVelocity(repIndex: 1, velocityMps: 0.62),
                    RepVelocity(repIndex: 2, velocityMps: 0.58),
                    RepVelocity(repIndex: 3, velocityMps: 0.55),
                ]
            ),
            session: session()
        )

        XCTAssertTrue(result.persisted)
        let capture = try store.load()
        let operation = try XCTUnwrap(capture.operations.first { $0.kind == .addSet })
        guard case .addSet(let body) = operation.body else {
            return XCTFail("expected an add-set operation, got (operation.kind)")
        }
        XCTAssertEqual(body.repVelocities?.count, 3)
        XCTAssertEqual(body.repVelocities?.first?.velocityMps, 0.62)
        XCTAssertEqual(body.repVelocities?.last?.repIndex, 3)
    }

    func testFailedSetIsPersistedWithItsOriginalTimestampAndStaysQueued() async throws {
        let transport = AsyncStubTransport { request in
            if request.url?.path.hasSuffix("/workouts") == true {
                return (200, Data(Self.watchWorkout.utf8))
            }
            throw APIError.transport("offline")
        }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())

        let result = await engine.logSet(entry(setIndex: 1), session: session())

        XCTAssertTrue(result.persisted, "stop=\(result.stop) error=\(engine.lastError ?? "nil")")
        XCTAssertTrue(result.stop.isRetryable, "stop=\(result.stop)")
        XCTAssertEqual(engine.pendingCount, 1, "stop=\(result.stop)")
        let capture = try store.load()
        let operation = try XCTUnwrap(capture.operations.first { $0.kind == .addSet })
        XCTAssertEqual(operation.state, .pending)
        // The start event is queued ahead of the set, so the first failing send is that batch.
        XCTAssertEqual(capture.operations.map(\.kind), [.executionEvents, .addSet, .executionEvents])
        XCTAssertNotNil(capture.operations.first?.attemptedAt)
        guard case .addSet(let body) = operation.body else {
            return XCTFail("expected an add-set operation")
        }
        XCTAssertEqual(body.setIndex, 1)
        XCTAssertNotNil(body.performedAt)
    }

    func testAcknowledgedSetIsRemovedAndTheSnapshotAdvances() async throws {
        let transport = AsyncStubTransport { request in
            if request.url?.path.hasSuffix("/sets") == true {
                return (200, Data(Fixtures.workoutWithSet.utf8))
            }
            if request.url?.path.hasSuffix("/execution-events") == true {
                return (200, Data(Self.eventsAccepted.utf8))
            }
            return (200, Data(Self.watchWorkout.utf8))
        }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())

        let result = await engine.logSet(entry(setIndex: 1), session: session())

        XCTAssertTrue(result.persisted)
        XCTAssertEqual(result.stop, .allSent)
        XCTAssertEqual(engine.pendingCount, 0)
        XCTAssertEqual(engine.completedSetCount, 1)
        XCTAssertEqual(engine.workout?.sets?.count, 1)
        let remaining = try store.load().operations
        XCTAssertTrue(remaining.isEmpty)
    }

    func testAnUnauthorizedFlushKeepsTheQueueAndReportsCredentialsMissing() async throws {
        let transport = AsyncStubTransport { request in
            if request.url?.path.hasSuffix("/workouts") == true {
                return (200, Data(Self.watchWorkout.utf8))
            }
            return (401, Data(#"{"error":"expired"}"#.utf8))
        }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())

        let result = await engine.logSet(entry(setIndex: 1), session: session())

        XCTAssertEqual(result.stop, .credentialsMissing)
        XCTAssertEqual(engine.pendingCount, 1)
        let operation = try XCTUnwrap(try store.load().operations.first)
        XCTAssertEqual(operation.state, .pending)
    }

    func testAForbiddenFlushKeepsTheQueueAndReportsPermissionInsteadOfMissingCredentials() async throws {
        let transport = AsyncStubTransport { request in
            if request.url?.path.hasSuffix("/workouts") == true {
                return (200, Data(Self.watchWorkout.utf8))
            }
            return (403, Data(#"{"error":"The watch may not write this session.","code":"watch_read_only"}"#.utf8))
        }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())

        let result = await engine.logSet(entry(setIndex: 1), session: session())

        XCTAssertEqual(
            result.stop,
            .permission(code: "watch_read_only", message: "The watch may not write this session.")
        )
        XCTAssertNotEqual(result.stop, .credentialsMissing)
        XCTAssertTrue(engine.lastError?.contains("watch_read_only") == true)
        let operations = try store.load().operations
        XCTAssertFalse(operations.isEmpty, "a 403 must preserve queued work")
        XCTAssertTrue(
            operations.allSatisfy { $0.state == .pending },
            "a 403 is not a conflict and must leave the work replayable"
        )
        XCTAssertEqual(
            engine.pendingCount,
            operations.filter { $0.kind != .executionEvents }.count
        )
    }

    func testARevokedDeviceFlushReportsMissingCredentialsAndKeepsTheQueue() async throws {
        let transport = AsyncStubTransport { request in
            if request.url?.path.hasSuffix("/workouts") == true {
                return (200, Data(Self.watchWorkout.utf8))
            }
            return (403, Data(#"{"error":"device revoked","code":"device_revoked"}"#.utf8))
        }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())

        let result = await engine.logSet(entry(setIndex: 1), session: session())

        XCTAssertEqual(result.stop, .credentialsMissing)
        let operations = try store.load().operations
        XCTAssertFalse(operations.isEmpty)
        XCTAssertTrue(operations.allSatisfy { $0.state == .pending })
    }

    func testAForbiddenFlushWithoutAServerCodeStillReportsPermission() async throws {
        let transport = AsyncStubTransport { request in
            if request.url?.path.hasSuffix("/workouts") == true {
                return (200, Data(Self.watchWorkout.utf8))
            }
            return (403, Data(#"{"error":"Not allowed."}"#.utf8))
        }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())

        let result = await engine.logSet(entry(setIndex: 1), session: session())

        XCTAssertEqual(result.stop, .permission(code: "forbidden", message: "Not allowed."))
        XCTAssertNotEqual(result.stop, .credentialsMissing)
        XCTAssertTrue(try store.load().operations.allSatisfy { $0.state == .pending })
    }

    func testAForbiddenReconcileKeepsTheSessionAndReportsPermission() async throws {
        let transport = AsyncStubTransport { request in
            if request.url?.path.hasSuffix("/execution") == true {
                return (403, Data(#"{"error":"The watch may not read this session.","code":"watch_read_only"}"#.utf8))
            }
            return (200, Data(Self.watchWorkout.utf8))
        }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())

        let stop = await engine.reconcile(session: session())

        XCTAssertEqual(
            stop,
            .permission(code: "watch_read_only", message: "The watch may not read this session.")
        )
        XCTAssertNotEqual(stop, .credentialsMissing)
        XCTAssertEqual(engine.phase, .active, "a permission refusal never abandons the session")
    }

    func testUndoOnlyCancelsASetThatWasNeverAttempted() async throws {
        _ = try store.setActiveWorkout(try decode(Self.watchWorkout))
        _ = try store.setSession(WatchSessionRecord(
            sessionUUID: "session-1",
            startedAt: clock,
            clockOffsetSeconds: 0
        ))
        let sent = OfflineOperation(
            operationId: "op-sent",
            workoutId: "workout-1",
            body: .addSet(addSetBody(setIndex: 1)),
            createdAt: clock,
            localSetId: -1,
            attemptedAt: clock
        )
        let unsent = OfflineOperation(
            operationId: "op-unsent",
            workoutId: "workout-1",
            body: .addSet(addSetBody(setIndex: 2)),
            createdAt: clock,
            localSetId: -2
        )
        _ = try store.record(sent)
        _ = try store.record(unsent)

        let engine = makeEngine(transport: AsyncStubTransport { _ in (200, Data()) })
        try engine.restore()

        XCTAssertEqual(engine.pendingCount, 2)
        XCTAssertTrue(engine.canUndoLastSet)
        XCTAssertTrue(engine.undoLastPendingSet(), "the newest set was never sent")
        XCTAssertEqual(engine.pendingCount, 1)
        // The attempted set may already have reached the server, so it is not cancellable.
        XCTAssertFalse(engine.canUndoLastSet)
        XCTAssertFalse(engine.undoLastPendingSet())
        XCTAssertEqual(engine.pendingCount, 1)
    }

    // MARK: - Telemetry

    func testBeginSetRecordsAnExplicitStartAndMarksTheActiveSet() async throws {
        let transport = AsyncStubTransport { request in
            (200, Data(Self.watchWorkout.utf8))
        }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        try engine.selectItem(0)

        try engine.beginSet()

        let active = try XCTUnwrap(engine.activeSet)
        XCTAssertEqual(active.planItemIndex, 0)
        XCTAssertEqual(active.setIndex, 1)
        XCTAssertEqual(engine.pendingCount, 0, "a start event is not user-facing pending work")
        XCTAssertEqual(engine.pendingEventCount, 1)

        let capture = try store.load()
        guard case .executionEvents(let events) = try XCTUnwrap(capture.operations.first).body else {
            return XCTFail("expected a queued event batch")
        }
        XCTAssertEqual(events.map(\.eventType), [.exerciseStarted, .setStarted])
        XCTAssertEqual(events.compactMap(\.localSetId), [active.localSetID])
    }

    func testLoggingASetClosesAnOpenRestWithOneDeliberateEvent() async throws {
        // The set fails, so the queue keeps its order and nothing is acknowledged away.
        let transport = AsyncStubTransport { request in
            if request.url?.path.hasSuffix("/sets") == true {
                throw APIError.transport("offline")
            }
            return (200, Data(Self.watchWorkout.utf8))
        }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        try engine.startRest(seconds: 120, planItemIndex: 0)

        _ = await engine.logSet(entry(setIndex: 1), session: session())

        let capture = try store.load()
        let types = capture.operations.flatMap { operation -> [ExecutionEventType] in
            guard case .executionEvents(let events) = operation.body else { return [] }
            return events.map(\.eventType)
        }
        XCTAssertEqual(types, [.restStarted, .restCompleted, .exerciseStarted, .setCompleted])
        XCTAssertFalse(types.contains(.restSkipped))
        XCTAssertNotNil(capture.session?.rest?.endedAt, "the rest is closed, not left open")
    }

    func testSkippingARestRecordsOneDeliberateSkipEvent() async throws {
        let transport = AsyncStubTransport { _ in (200, Data(Self.watchWorkout.utf8)) }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        try engine.startRest(seconds: 120, planItemIndex: 0)

        try engine.skipRest()

        let capture = try store.load()
        let types = capture.operations.flatMap { operation -> [ExecutionEventType] in
            guard case .executionEvents(let events) = operation.body else { return [] }
            return events.map(\.eventType)
        }
        XCTAssertEqual(types, [.restStarted, .restSkipped])
        XCTAssertEqual(capture.session?.rest?.outcome, .skipped)
        XCTAssertNotNil(capture.session?.rest?.endedAt, "the rest is closed, not left open")
    }

    func testWarmupIsAnOrdinarySetWithAReservedIndex() async throws {
        let transport = AsyncStubTransport { request in
            if request.url?.path.hasSuffix("/sets") == true {
                throw APIError.transport("offline")
            }
            return (200, Data(Self.watchWorkout.utf8))
        }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        try engine.selectItem(0)
        try engine.beginSet()

        // RIR 6 is the only warm-up marker; the index keeps the two ranges apart.
        XCTAssertEqual(engine.nextSetIndex(planItemIndex: 0, rir: 6), 1000)
        let index = engine.nextSetIndex(planItemIndex: 0, rir: 6)
        _ = await engine.logSet(
            WatchExecutionEngine.SetEntry(
                exerciseId: "competition_squat",
                planItemIndex: 0,
                setIndex: index,
                loadKg: 40,
                reps: 5,
                rir: 6
            ),
            session: session()
        )

        XCTAssertEqual(engine.setsDone(planItemIndex: 0), 0, "a warm-up is not a working set")
        XCTAssertEqual(engine.nextSetIndex(planItemIndex: 0, rir: 6), 1001)
        XCTAssertEqual(engine.nextSetIndex(planItemIndex: 0, rir: 2), 1)

        let capture = try store.load()
        let types = capture.operations.flatMap { operation -> [ExecutionEventType] in
            guard case .executionEvents(let events) = operation.body else { return [] }
            return events.map(\.eventType)
        }
        XCTAssertEqual(types, [.exerciseStarted, .setStarted, .setCompleted])
        XCTAssertNil(
            capture.session?.rest,
            "the engine opens no rest; the controller starts one for every logged set, warm-ups included"
        )
        let queuedIndex = capture.operations.compactMap { operation -> Int? in
            guard case .addSet(let body) = operation.body else { return nil }
            return body.setIndex
        }
        XCTAssertEqual(queuedIndex, [1000])

        // A second warm-up climbs above the first, and undoing it frees only its own index.
        _ = await engine.logSet(
            WatchExecutionEngine.SetEntry(
                exerciseId: "competition_squat",
                planItemIndex: 0,
                setIndex: engine.nextSetIndex(planItemIndex: 0, rir: 6),
                loadKg: 60,
                reps: 3,
                rir: 6
            ),
            session: session()
        )
        XCTAssertEqual(engine.nextSetIndex(planItemIndex: 0, rir: 6), 1002)
        XCTAssertTrue(engine.undoLastPendingSet())
        XCTAssertEqual(engine.nextSetIndex(planItemIndex: 0, rir: 6), 1001)
    }

    func testSetIndexIsUniquePerActualExerciseNotPerPlanSlot() async throws {
        let transport = AsyncStubTransport { request in
            if request.url?.path.hasSuffix("/sets") == true {
                throw APIError.transport("offline")
            }
            return (200, Data(Self.watchWorkout.utf8))
        }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        try engine.selectItem(0)

        // Extra work for the same exercise already used index 1, without a plan slot.
        _ = await engine.logSet(
            WatchExecutionEngine.SetEntry(
                exerciseId: "competition_squat",
                planItemIndex: nil,
                setIndex: 1,
                loadKg: 60,
                reps: 8,
                rir: 2
            ),
            session: session()
        )
        // A substitution for the same exercise must not reuse the extra set's identity.
        XCTAssertEqual(engine.nextSetIndex(exerciseId: "competition_squat", rir: 2), 2)
        XCTAssertEqual(engine.nextSetIndex(planItemIndex: 0, rir: 2), 2)
        XCTAssertEqual(engine.setsDone(planItemIndex: 0), 0)
    }

    func testAnAdditionCanStartItsOwnSetWithoutAPlanSlot() async throws {
        let transport = AsyncStubTransport { request in
            return (200, Data(Self.watchWorkout.utf8))
        }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        try engine.beginSet(
            exerciseId: "competition_squat",
            planItemIndex: nil,
            loadKg: 60,
            reps: 8
        )
        XCTAssertEqual(engine.activeSet?.planItemIndex, -1)
        XCTAssertEqual(engine.activeSet?.exerciseId, "competition_squat")
        XCTAssertEqual(engine.activeSet?.setIndex, 1)
    }

    func testSetCompletionCarriesTheAcknowledgedServerSetId() async throws {
        let transport = AsyncStubTransport { request in
            if request.url?.path.hasSuffix("/sets") == true {
                return (200, Data(Fixtures.workoutWithSet.utf8))
            }
            if request.url?.path.hasSuffix("/execution-events") == true {
                return (200, Data(Self.eventsAccepted.utf8))
            }
            return (200, Data(Self.watchWorkout.utf8))
        }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        try engine.selectItem(0)
        try engine.beginSet()
        let token = try XCTUnwrap(engine.activeSet?.localSetID)

        _ = await engine.logSet(entry(setIndex: 1), session: session())

        let eventsRequest = try XCTUnwrap(
            transport.requests.last { $0.url?.path.hasSuffix("/execution-events") == true }
        )
        let body = try XCTUnwrap(eventsRequest.httpBody)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let events = try XCTUnwrap(object["events"] as? [[String: Any]])
        let completed = try XCTUnwrap(events.first { ($0["event_type"] as? String) == "set_completed" })
        XCTAssertEqual(completed["set_id"] as? Int, 1)
        XCTAssertEqual(completed["local_set_id"] as? String, token)
    }

    func testExtendingARestRecordsTheAddedSeconds() async throws {
        let transport = AsyncStubTransport { request in
            (200, Data(Self.watchWorkout.utf8))
        }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        try engine.startRest(seconds: 120, planItemIndex: 0)

        try engine.extendRest(by: 15)

        let capture = try store.load()
        let rest = try XCTUnwrap(capture.session?.rest)
        XCTAssertEqual(rest.addedSeconds, 15)
        let batches = capture.operations.compactMap { operation -> [ExecutionEvent]? in
            guard case .executionEvents(let events) = operation.body else { return nil }
            return events
        }
        let extended = try XCTUnwrap(batches.last?.last)
        XCTAssertEqual(extended.eventType, .restExtended)
        guard case .number(let added)? = extended.payload?["added_s"] else {
            return XCTFail("expected added_s in the payload")
        }
        XCTAssertEqual(added, 15)
    }

    // MARK: - HealthKit finalisation state

    func testHealthKitOutcomeAndDismissalPersist() async throws {
        let transport = AsyncStubTransport { request in
            if request.url?.path.hasSuffix("/workouts") == true {
                return (200, Data(Self.watchWorkout.utf8))
            }
            throw APIError.transport("offline")
        }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        _ = await engine.finish(sessionRpe: 8, session: session())

        let input = try XCTUnwrap(engine.healthKitInput())
        XCTAssertEqual(input.state, .pending)
        XCTAssertEqual(input.attempts, 0)
        XCTAssertEqual(input.effort, 8)
        XCTAssertEqual(input.endedAt, try XCTUnwrap(engine.sessionRecord?.finish?.endedAt))

        engine.applyHealthKitOutcome(HealthKitFinalizationOutcome(
            state: .unsaved, attempts: 3, failure: "authorisation denied"
        ))

        XCTAssertEqual(engine.healthKitInput()?.state, .unsaved)
        XCTAssertEqual(engine.healthKitFailure, "authorisation denied")
        let stored = try XCTUnwrap(try store.load().session?.finish)
        XCTAssertEqual(stored.hkState, .unsaved)
        XCTAssertEqual(stored.hkAttempts, 3)

        engine.dismissHealthKitNotice()

        let relaunched = makeEngine(transport: AsyncStubTransport { _ in (200, Data()) })
        try relaunched.restore()
        XCTAssertEqual(relaunched.healthKitInput()?.dismissed, true)
    }

    // MARK: - Phase 6.4 corrective fixes

    func testAnActiveExerciseCannotBeLeftUntilItIsEnded() async throws {
        let transport = AsyncStubTransport { _ in (200, Data(Self.twoItemWorkout.utf8)) }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        try engine.selectItem(0)
        try engine.beginSet(loadKg: 140, reps: 5)

        XCTAssertFalse(engine.canLeaveExercise)
        try engine.clearSelection()
        XCTAssertEqual(engine.selectedItem?.orderIndex, 0, "the list stays out of reach")
        try engine.selectItem(1)
        XCTAssertEqual(engine.selectedItem?.orderIndex, 0, "another exercise cannot be opened")
    }

    func testTheRestrictionHoldsBetweenSetsAndAfterLogging() async throws {
        let transport = AsyncStubTransport { request in
            if request.url?.path.hasSuffix("/workouts") == true {
                return (200, Data(Self.twoItemWorkout.utf8))
            }
            throw APIError.transport("offline")
        }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        try engine.selectItem(0)
        try engine.beginSet(loadKg: 140, reps: 5)
        _ = await engine.logSet(entry(setIndex: 1), session: session())

        XCTAssertNil(engine.activeSet, "the set is logged")
        XCTAssertFalse(engine.canLeaveExercise, "the exercise is still active between sets")
        try engine.clearSelection()
        XCTAssertEqual(engine.selectedItem?.orderIndex, 0)
    }

    func testEndingTheExerciseReleasesTheListAndAllowsTheNextOne() async throws {
        let transport = AsyncStubTransport { _ in (200, Data(Self.twoItemWorkout.utf8)) }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        try engine.selectItem(0)
        try engine.beginSet(loadKg: 140, reps: 5)

        try engine.doneWithExercise()

        XCTAssertTrue(engine.canLeaveExercise)
        XCTAssertNil(engine.selectedItem)
        XCTAssertNil(engine.activeSet)
        try engine.selectItem(1)
        try engine.beginSet(loadKg: 100, reps: 8)
        XCTAssertEqual(engine.selectedItem?.orderIndex, 1)
        XCTAssertEqual(engine.activeSet?.planItemIndex, 1)
    }

    func testConcurrentFlushesSubmitEachOperationOnce() async throws {
        final class Mode { var failing = true; var setRequests = 0 }
        let mode = Mode()
        let gate = TestGate()
        let transport = AsyncStubTransport { request in
            if request.url?.path.hasSuffix("/workouts") == true {
                return (200, Data(Self.twoItemWorkout.utf8))
            }
            if request.url?.path.hasSuffix("/execution-events") == true {
                return (200, Data(Self.eventsAccepted.utf8))
            }
            if request.url?.path.hasSuffix("/sets") == true {
                mode.setRequests += 1
                if mode.failing { throw APIError.transport("offline") }
                await gate.wait()
                return (200, Data(Fixtures.workoutWithSet.utf8))
            }
            throw APIError.transport("offline")
        }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        try engine.selectItem(0)
        _ = await engine.logSet(entry(setIndex: 1), session: session())
        XCTAssertEqual(engine.pendingCount, 1)

        mode.failing = false
        mode.setRequests = 0
        let engineSession = session()
        async let first = engine.flush(session: engineSession)
        async let second = engine.flush(session: engineSession)
        // Let both flushes reach the blocked set request, then release it.
        for _ in 0..<200 where mode.setRequests == 0 {
            await Task.yield()
        }
        await gate.openGate()
        _ = await (first, second)

        XCTAssertEqual(engine.pendingCount, 0)
        XCTAssertEqual(mode.setRequests, 1, "one submission for the single queued set")
    }

    func testRevisionIsNotAppliedWhenTheQueueCannotFlush() async throws {
        let transport = AsyncStubTransport { request in
            if request.url?.path.hasSuffix("/execution") == true {
                return (200, Data(Self.executionPayload(revision: 1, loadKg: 150).utf8))
            }
            if request.url?.path.hasSuffix("/workouts") == true {
                return (200, Data(Self.watchWorkout.utf8))
            }
            throw APIError.transport("offline")
        }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        try engine.selectItem(0)
        try engine.beginSet(loadKg: 140, reps: 5)

        _ = await engine.reconcile(session: session())
        XCTAssertFalse(engine.planUpdated, "a failed flush must not fetch a snapshot")
        XCTAssertEqual(engine.workout?.plan?.items.first?.loadKg, 140)

        _ = await engine.logSet(entry(setIndex: 1), session: session())

        XCTAssertEqual(engine.pendingCount, 1, "the set is still queued")
        XCTAssertEqual(
            engine.workout?.plan?.items.first?.loadKg,
            140,
            "the revision waits for a clean flush"
        )
        XCTAssertFalse(engine.planUpdated)
        guard case .addSet(let queued)? = try store.load().operations.first(where: {
            $0.kind == .addSet
        })?.body else {
            return XCTFail("the offline set is preserved")
        }
        XCTAssertEqual(queued.planItemIndex, 0)
        XCTAssertNotNil(queued.performedAt)
    }

    func testCancellingTheActiveSetAlsoAppliesTheDeferredRevision() async throws {
        let transport = AsyncStubTransport { request in
            if request.url?.path.hasSuffix("/execution") == true {
                return (200, Data(Self.executionPayload(revision: 1, loadKg: 150).utf8))
            }
            if request.url?.path.hasSuffix("/execution-events") == true {
                return (200, Data(Self.eventsAccepted.utf8))
            }
            return (200, Data(Self.watchWorkout.utf8))
        }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        try engine.selectItem(0)
        try engine.beginSet(loadKg: 140, reps: 5)
        _ = await engine.reconcile(session: session())
        XCTAssertTrue(engine.planUpdated)

        try engine.cancelActiveSet()

        XCTAssertNil(engine.activeSet)
        XCTAssertEqual(engine.workout?.plan?.items.first?.loadKg, 150)
        XCTAssertFalse(engine.planUpdated)
    }

    func testExecutionEnvelopeDecodesTheOwner() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let payload = Self.executionPayload(owner: "watch-1", revision: 1)
        let response = try decoder.decode(
            ExecutionAnalyticsResponse.self, from: Data(payload.utf8)
        )
        XCTAssertEqual(response.ownerDeviceId, "watch-1", payload)
        XCTAssertEqual(response.planRevision, 1)
        XCTAssertNotNil(response.plan)
    }

    func testSetDurationAndRestUseTheServerClock() throws {
        let serverStart = Date(timeIntervalSince1970: 1_800_000_000)
        for offset in [0.0, 300.0, -300.0] {
            var record = WatchSessionRecord(
                sessionUUID: "session-\(offset)",
                startedAt: serverStart,
                clockOffsetSeconds: offset
            )
            record.activeSet = ActiveSet(
                localSetID: "set-1", planItemIndex: 0, setIndex: 1, startedAt: serverStart
            )
            record.rest = RestInterval(startedAt: serverStart, prescribedSeconds: 120)
            // Sixty server seconds after the start, expressed in the local clock.
            let localNow = serverStart.addingTimeInterval(60 - offset)

            XCTAssertEqual(record.serverNow(at: localNow), serverStart.addingTimeInterval(60))
            XCTAssertEqual(
                record.setDuration(setStartedAt: serverStart, at: localNow), 60, accuracy: 0.01,
                "set duration with offset \(offset)"
            )
            XCTAssertEqual(
                record.restRemaining(at: localNow) ?? -1, 60, accuracy: 0.01,
                "rest countdown with offset \(offset)"
            )
            XCTAssertFalse(record.restIsComplete(at: localNow))
            XCTAssertTrue(
                record.restIsComplete(at: serverStart.addingTimeInterval(121 - offset)),
                "rest finishes on time with offset \(offset)"
            )
        }
    }

    func testMissingOwnershipDoesNotBlockWriting() async throws {
        let transport = AsyncStubTransport { request in
            if request.url?.path.hasSuffix("/execution") == true {
                return (200, Data(Self.executionPayload(owner: nil).utf8))
            }
            return (200, Data(Self.watchWorkout.utf8))
        }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        try engine.selectItem(0)

        _ = await engine.reconcile(session: session())

        XCTAssertEqual(engine.phase, .active)
        let result = await engine.logSet(entry(setIndex: 1), session: session())
        XCTAssertTrue(result.persisted)
    }

    func testPhoneOwnedSessionDoesNotBlockWatchWriting() async throws {
        let transport = AsyncStubTransport { request in
            if request.url?.path.hasSuffix("/execution") == true {
                return (200, Data(Self.executionPayload(owner: "phone-1").utf8))
            }
            return (200, Data(Self.watchWorkout.utf8))
        }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        try engine.selectItem(0)

        _ = await engine.reconcile(session: session())

        XCTAssertEqual(engine.phase, .active)
        let result = await engine.logSet(entry(setIndex: 1), session: session())
        XCTAssertTrue(result.persisted)
    }

    func testPlanRevisionAppliesRegardlessOfOwner() async throws {
        let transport = AsyncStubTransport { request in
            if request.url?.path.hasSuffix("/execution") == true {
                return (200, Data(Self.executionPayload(
                    owner: "phone-1", revision: 1
                ).utf8))
            }
            return (200, Data(Self.watchWorkout.utf8))
        }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())

        _ = await engine.reconcile(session: session())

        XCTAssertEqual(engine.phase, .active)
        XCTAssertEqual(engine.workout?.planRevision, 1)
    }

    // MARK: - Phase 6.6 corrections

    func testPlanRowsAreReadOnlyAndDoNotBypassTheExerciseLock() async throws {
        let transport = AsyncStubTransport { _ in (200, Data(Self.twoItemWorkout.utf8)) }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        try engine.selectItem(0)
        try engine.beginSet(loadKg: 140, reps: 5)
        let active = engine.activeSet
        let selected = engine.selectedItem?.orderIndex

        let rows = engine.planRows

        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0].status, .current)
        XCTAssertEqual(rows[1].status, .upcoming)
        XCTAssertEqual(engine.activeSet, active)
        XCTAssertEqual(engine.selectedItem?.orderIndex, selected)
        try engine.selectItem(1)
        XCTAssertEqual(engine.selectedItem?.orderIndex, selected, "Plan cannot switch exercises")
        XCTAssertEqual(engine.activeSet, active)
    }

    func testSessionSummaryCountsPlannedSetsAndAverageRir() async throws {
        let sets = #"""
        [{"set_id": 1, "exercise_id": "competition_squat", "set_index": 1, "plan_item_index": 0, "load_kg": 140.0, "reps": 5, "rir": 2, "source": "manual"},
         {"set_id": 2, "exercise_id": "competition_squat", "set_index": 2, "plan_item_index": 0, "load_kg": 60.0, "reps": 5, "rir": 6, "source": "manual"},
         {"set_id": 3, "exercise_id": "bench_press", "set_index": 1, "plan_item_index": 1, "load_kg": 100.0, "reps": 8, "rir": 3, "source": "manual"}]
        """#
        let workout = Self.twoItemWorkout.replacingOccurrences(
            of: #""sets": []"#,
            with: #""sets": \#(sets)"#
        )
        let transport = AsyncStubTransport { _ in
            (200, Data(workout.utf8))
        }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())

        XCTAssertEqual(engine.plannedSetCount, 2)
        let average = try XCTUnwrap(engine.averageRir)
        XCTAssertEqual(average, 2.5, accuracy: 0.0001, "RIR 6 warm-ups are excluded")
    }

    func testPlanRowsDistinguishCompletedAndNextExercise() async throws {
        let completedWorkout = Self.twoItemWorkout.replacingOccurrences(
            of: #""sets": []"#,
            with: #""sets": [{"set_id": 1, "exercise_id": "competition_squat", "set_index": 1, "plan_item_index": 0, "load_kg": 140.0, "reps": 5, "rir": 2, "source": "manual"}]"#
        )
        let transport = AsyncStubTransport { _ in
            (200, Data(completedWorkout.utf8))
        }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())

        let rows = engine.planRows
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0].status, .completed)
        XCTAssertEqual(rows[1].status, .upcoming)
        XCTAssertEqual(engine.nextPlanItem?.orderIndex, 1)
    }

    func testReconcileStopsWhenTheFlushFails() async throws {
        final class Probe { var fetchedExecution = false }
        let probe = Probe()
        let transport = AsyncStubTransport { request in
            if request.url?.path.hasSuffix("/workouts") == true {
                return (200, Data(Self.twoItemWorkout.utf8))
            }
            if request.url?.path.hasSuffix("/execution") == true {
                probe.fetchedExecution = true
                return (200, Data(Self.executionPayload(loadKg: 150).utf8))
            }
            throw APIError.transport("offline")
        }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        try engine.selectItem(0)
        _ = await engine.logSet(entry(setIndex: 1), session: session())
        XCTAssertEqual(engine.pendingCount, 1, "the set stays queued with its events")

        let stop = await engine.reconcile(session: session())

        XCTAssertTrue(stop.isRetryable)
        XCTAssertFalse(probe.fetchedExecution, "a failed flush must not apply a snapshot")
        XCTAssertEqual(engine.pendingCount, 1)
        XCTAssertEqual(engine.workout?.plan?.items.first?.loadKg, 140)
    }

    func testAFailedReadKeepsTheSessionAndMarksTheWatchOffline() async throws {
        let transport = AsyncStubTransport { request in
            if request.url?.path.hasSuffix("/execution") == true {
                throw URLError(.notConnectedToInternet)
            }
            return (200, Data(Self.watchWorkout.utf8))
        }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())

        _ = await engine.reconcile(session: session())

        XCTAssertEqual(engine.phase, .active, "a failed read never discards the session")
        XCTAssertEqual(
            engine.network, .offline,
            "the wrist says it is not synced instead of pretending the data is current"
        )
        XCTAssertNil(
            engine.lastError,
            "an unreachable server is a sync status, not a red action error"
        )
    }

    func testACompletedSnapshotEndsTheSessionAndNamesThePhone() async throws {
        let transport = AsyncStubTransport { request in
            if request.url?.path.hasSuffix("/execution") == true {
                return (200, Data(Self.executionPayload(status: "completed").utf8))
            }
            return (200, Data(Self.watchWorkout.utf8))
        }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())

        _ = await engine.reconcile(session: session())

        XCTAssertEqual(engine.phase, .ended(.completed))
        XCTAssertEqual(WatchEndedReason.completed.title, "Ended on your iPhone")
    }

    func testAbandonedStatusMapsToAnExplicitReason() async throws {
        let transport = AsyncStubTransport { request in
            if request.url?.path.hasSuffix("/execution") == true {
                return (200, Data(Self.executionPayload(status: "abandoned").utf8))
            }
            return (200, Data(Self.watchWorkout.utf8))
        }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())

        _ = await engine.reconcile(session: session())

        XCTAssertEqual(engine.phase, .ended(.abandoned))
        XCTAssertEqual(WatchEndedReason.abandoned.title, "Workout abandoned elsewhere")
        XCTAssertTrue(WatchEndedReason.abandoned.message.contains("abandoned on another device"))
        XCTAssertEqual(WatchEndedReason(status: "completed"), .completed)
    }

    func testStaleFlagFromTheAuthoritativeSnapshotIsExposed() async throws {
        let payload = Self.executionPayload()
            .replacingOccurrences(of: #""stale":false"#, with: #""stale":true"#)
        let transport = AsyncStubTransport { request in
            if request.url?.path.hasSuffix("/execution") == true {
                return (200, Data(payload.utf8))
            }
            return (200, Data(Self.watchWorkout.utf8))
        }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())

        _ = await engine.reconcile(session: session())

        XCTAssertTrue(engine.isStale)
    }

    // MARK: - Revision and mismatch

    func testANewerRevisionIsAppliedWhenIdle() async throws {
        let transport = AsyncStubTransport { request in
            if request.url?.path.hasSuffix("/execution") == true {
                return (200, Data(Self.executionPayload(revision: 1, loadKg: 150).utf8))
            }
            return (200, Data(Self.watchWorkout.utf8))
        }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())

        _ = await engine.reconcile(session: session())

        XCTAssertEqual(engine.workout?.plan?.items.first?.loadKg, 150)
        XCTAssertEqual(engine.sessionRecord?.planRevision, 1)
        XCTAssertFalse(engine.planUpdated)
        XCTAssertFalse(try store.load().operations.contains { $0.kind == .executionEvents })
    }

    func testANewerRevisionWaitsForAnIdlePoint() async throws {
        let transport = AsyncStubTransport { request in
            if request.url?.path.hasSuffix("/execution") == true {
                return (200, Data(Self.executionPayload(revision: 1, loadKg: 150).utf8))
            }
            if request.url?.path.hasSuffix("/execution-events") == true {
                return (200, Data(Self.eventsAccepted.utf8))
            }
            if request.url?.path.hasSuffix("/sets") == true {
                return (200, Data(Fixtures.workoutWithSet.utf8))
            }
            return (200, Data(Self.watchWorkout.utf8))
        }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        try engine.selectItem(0)
        try engine.beginSet(loadKg: 140, reps: 5)

        _ = await engine.reconcile(session: session())

        XCTAssertEqual(engine.workout?.plan?.items.first?.loadKg, 140, "not under the lifter's hands")
        XCTAssertTrue(engine.planUpdated)
        XCTAssertNotNil(engine.activeSet, "refresh preserves the running set")
        XCTAssertEqual(engine.selectedItem?.orderIndex, 0, "refresh preserves the exercise")

        _ = await engine.logSet(entry(setIndex: 1), session: session())

        XCTAssertEqual(engine.workout?.plan?.items.first?.loadKg, 150)
        XCTAssertFalse(engine.planUpdated)
    }

    func testAnOlderRevisionIsIgnored() async throws {
        let transport = AsyncStubTransport { request in
            if request.url?.path.hasSuffix("/execution") == true {
                return (200, Data(Self.executionPayload(revision: 0, loadKg: 999).utf8))
            }
            return (200, Data(Self.watchWorkout.utf8))
        }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        try engine.selectItem(0)

        _ = await engine.reconcile(session: session())

        XCTAssertEqual(engine.workout?.plan?.items.first?.loadKg, 140)
        XCTAssertNotEqual(engine.workout?.plan?.items.first?.loadKg, 999)
    }

    func testLegacyPlanItemMismatchRetriesOffPlanAndKeepsTheSet() async throws {
        final class SetCounter { var attempts = 0 }
        let counter = SetCounter()
        let transport = AsyncStubTransport { request in
            if request.url?.path.hasSuffix("/sets") == true {
                counter.attempts += 1
                if counter.attempts == 1 {
                    let body = "{\"error\":\"the plan item changed\",\"code\":\"plan_item_mismatch\"}"
                    return (409, Data(body.utf8))
                }
                return (200, Data(Fixtures.workoutWithSet.utf8))
            }
            if request.url?.path.hasSuffix("/execution-events") == true {
                return (200, Data(Self.eventsAccepted.utf8))
            }
            return (200, Data(Self.watchWorkout.utf8))
        }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        try engine.selectItem(0)

        let result = await engine.logSet(entry(setIndex: 1), session: session())

        XCTAssertTrue(result.persisted)
        XCTAssertEqual(result.stop, .allSent)
        XCTAssertEqual(counter.attempts, 2, "exactly one off-plan retry")
        XCTAssertEqual(engine.workout?.sets?.count, 1, "the set is preserved")
        XCTAssertEqual(engine.sessionRecord?.offPlanNoted, true)
        XCTAssertEqual(engine.pendingCount, 0)

        let eventsRequest = try XCTUnwrap(
            transport.requests.last { $0.url?.path.hasSuffix("/execution-events") == true }
        )
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try XCTUnwrap(eventsRequest.httpBody))
                as? [String: Any]
        )
        let events = try XCTUnwrap(object["events"] as? [[String: Any]])
        let completed = try XCTUnwrap(
            events.first { ($0["event_type"] as? String) == "set_completed" }
        )
        XCTAssertNil(completed["plan_item_index"])
        let payload = try XCTUnwrap(completed["payload"] as? [String: Any])
        XCTAssertEqual(payload["original_plan_item_index"] as? Int, 0)
    }

    func testPlanConsumedStartReplayKeepsTheSessionAndSendsQueuedSets() async throws {
        final class Counter { var starts = 0; var sets = 0 }
        let counter = Counter()
        let transport = AsyncStubTransport { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/workouts") {
                counter.starts += 1
                let body = #"{"error":"issued plan has already been used","code":"plan_consumed","details":{"workout_id":"workout-1","status":"completed"}}"#
                return (410, Data(body.utf8))
            }
            if path.hasSuffix("/sets") {
                counter.sets += 1
                return (200, Data(Fixtures.workoutWithSet.utf8))
            }
            if path.hasSuffix("/execution-events") {
                return (200, Data(Self.eventsAccepted.utf8))
            }
            return (404, Data())
        }
        let engine = makeEngine(transport: transport)
        engine.cachedPlan = cachedPlan()

        let started = await engine.start(issuedPlanID: "plan-1", session: session())
        XCTAssertTrue(started)
        try engine.selectItem(0)
        let result = await engine.logSet(entry(setIndex: 1), session: session())

        XCTAssertTrue(result.persisted)
        XCTAssertEqual(result.stop, .allSent)
        XCTAssertEqual(counter.starts, 1)
        XCTAssertEqual(counter.sets, 1)
        XCTAssertEqual(engine.phase, .active)
        XCTAssertNotNil(engine.sessionRecord)
        XCTAssertEqual(engine.workout?.sets?.count, 1)
        XCTAssertTrue(engine.conflicts.isEmpty)
    }

    func testRetriedStartSuccessRecreatesTheSessionAndDrainsQueuedSets() async throws {
        final class Counter { var starts = 0; var sets = 0 }
        let counter = Counter()
        let transport = AsyncStubTransport { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/workouts") {
                counter.starts += 1
                if counter.starts == 1 { return (500, Data()) }
                if counter.starts == 2 {
                    return (
                        410,
                        Data(#"{"error":"issued plan expired","code":"plan_expired"}"#.utf8)
                    )
                }
                return (200, Data(Self.watchWorkout.utf8))
            }
            if path.hasSuffix("/sets") {
                counter.sets += 1
                return (200, Data(Fixtures.workoutWithSet.utf8))
            }
            if path.hasSuffix("/execution-events") {
                return (200, Data(Self.eventsAccepted.utf8))
            }
            return (404, Data())
        }
        let engine = makeEngine(transport: transport)
        engine.cachedPlan = cachedPlan()
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        try engine.selectItem(0)

        let queued = await engine.logSet(entry(setIndex: 1), session: session())

        XCTAssertTrue(queued.persisted)
        XCTAssertEqual(engine.phase, .ready)
        XCTAssertNil(engine.sessionRecord)
        XCTAssertNil(engine.workout)
        let startConflict = try XCTUnwrap(engine.conflicts.first { $0.kind == .start })
        XCTAssertTrue(engine.retryConflict(startConflict.operationId))
        let retried = try XCTUnwrap(
            try store.load().operations.first { $0.operationId == startConflict.operationId }
        )
        XCTAssertEqual(retried.retryAdoptsStartReceipt, true)

        try engine.restore()
        let stop = await engine.flush(session: session())

        XCTAssertEqual(stop, .allSent)
        XCTAssertEqual(counter.starts, 3)
        XCTAssertGreaterThanOrEqual(counter.sets, 1)
        XCTAssertEqual(engine.phase, .active)
        XCTAssertNotNil(engine.sessionRecord)
        XCTAssertEqual(engine.workout?.workoutId, "workout-1")
        XCTAssertEqual(engine.workout?.sets?.count, 1)
        XCTAssertEqual(engine.pendingCount, 0)
        XCTAssertTrue(engine.conflicts.isEmpty)
    }

    // MARK: - Selection

    func testSelectingAnExerciseEmitsNothingUntilASetStarts() async throws {
        let transport = AsyncStubTransport { request in
            (200, Data(Self.watchWorkout.utf8))
        }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())

        try engine.selectItem(0)

        XCTAssertEqual(engine.selectedItem?.orderIndex, 0)
        XCTAssertEqual(engine.pendingEventCount, 0)
        XCTAssertNil(engine.exerciseItemIndex)
    }

    func testSwitchingExerciseIsBlockedUntilTheActiveOneEnds() async throws {
        let transport = AsyncStubTransport { request in
            if request.url?.path.hasSuffix("/workouts") == true {
                return (200, Data(Self.twoItemWorkout.utf8))
            }
            throw APIError.transport("offline")
        }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        try engine.selectItem(0)
        try engine.beginSet(loadKg: 140, reps: 5)

        try engine.selectItem(1)
        XCTAssertEqual(engine.selectedItem?.orderIndex, 0, "the active exercise wins")
        XCTAssertEqual(engine.exerciseItemIndex, 0)

        try engine.doneWithExercise()
        try engine.selectItem(1)
        try engine.beginSet(loadKg: 100, reps: 8)
        XCTAssertEqual(engine.selectedItem?.orderIndex, 1)
        XCTAssertEqual(engine.exerciseItemIndex, 1)

        let capture = try store.load()
        let types = capture.operations.flatMap { operation -> [ExecutionEventType] in
            guard case .executionEvents(let events) = operation.body else { return [] }
            return events.map(\.eventType)
        }
        // Ending an exercise during an unlogged set cancels that set, so its start event is gone.
        XCTAssertEqual(types, [
            .exerciseStarted, .exerciseCompleted,
            .exerciseStarted, .setStarted,
        ])
    }

    func testBackToListClearsTheSelection() async throws {
        let transport = AsyncStubTransport { request in
            (200, Data(Self.watchWorkout.utf8))
        }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        try engine.selectItem(0)

        try engine.clearSelection()

        XCTAssertNil(engine.selectedItem)
        XCTAssertNil(try store.load().session?.selectedItemIndex)
    }

    // MARK: - Fixups: rest at finish, drafts, exercise lifecycle

    func testFinishClosesAnOpenRestWithATerminalEvent() async throws {
        let transport = AsyncStubTransport { request in
            if request.url?.path.hasSuffix("/workouts") == true {
                return (200, Data(Self.watchWorkout.utf8))
            }
            throw APIError.transport("offline")
        }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        try engine.startRest(seconds: 120, planItemIndex: 0)

        let stop = await engine.finish(sessionRpe: 8, session: session())

        XCTAssertTrue(stop.isRetryable)
        XCTAssertEqual(engine.phase, .finishing)
        let capture = try store.load()
        XCTAssertNotNil(capture.session?.rest?.endedAt, "the rest is closed, not deleted")
        let types = capture.operations.flatMap { operation -> [ExecutionEventType] in
            guard case .executionEvents(let events) = operation.body else { return [] }
            return events.map(\.eventType)
        }
        XCTAssertEqual(types.filter { $0 == .restCompleted }.count, 1)
        XCTAssertFalse(types.contains(.restSkipped))
    }

    func testFinishDropsTheStartEventOfASetThatWasNeverLogged() async throws {
        let transport = AsyncStubTransport { request in
            (200, Data(Self.watchWorkout.utf8))
        }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        try engine.selectItem(0)
        try engine.beginSet(loadKg: 140, reps: 5)
        let token = try XCTUnwrap(engine.activeSet?.localSetID)

        _ = await engine.finish(sessionRpe: 8, session: session())

        let capture = try store.load()
        XCTAssertNil(capture.session?.activeSet)
        let locals = capture.operations.flatMap { operation -> [String?] in
            guard case .executionEvents(let events) = operation.body else { return [] }
            return events.map(\.localSetId)
        }
        XCTAssertFalse(locals.contains(token), "a set that never happened leaves no start event")
    }

    func testSetDraftSurvivesARelaunch() async throws {
        let transport = AsyncStubTransport { request in
            (200, Data(Self.watchWorkout.utf8))
        }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        try engine.selectItem(0)
        try engine.beginSet(loadKg: 140, reps: 5)
        try engine.updateActiveSetDraft(loadKg: 142.5, reps: 4)

        let relaunched = makeEngine(transport: transport)
        try relaunched.restore()

        let active = try XCTUnwrap(relaunched.activeSet)
        XCTAssertEqual(active.loadKg, 142.5)
        XCTAssertEqual(active.reps, 4)
        XCTAssertEqual(relaunched.phase, .active)
    }

    func testElapsedTimeUsesThePersistedServerOffset() throws {
        let started = Date(timeIntervalSince1970: 1_800_000_000)
        let record = WatchSessionRecord(
            sessionUUID: "session-1",
            startedAt: started,
            clockOffsetSeconds: -300
        )
        // The local clock runs five minutes ahead, so 360 local seconds are 60 server seconds.
        XCTAssertEqual(record.elapsedSeconds(at: started.addingTimeInterval(360)), 60, accuracy: 0.5)
    }

    func testExerciseEventsStartOnTheFirstSetAndEndOnDone() async throws {
        let transport = AsyncStubTransport { request in
            if request.url?.path.hasSuffix("/workouts") == true {
                return (200, Data(Self.twoItemWorkout.utf8))
            }
            throw APIError.transport("offline")
        }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())

        try engine.selectItem(0)
        try engine.beginSet(loadKg: 140, reps: 5)
        _ = await engine.logSet(
            WatchExecutionEngine.SetEntry(
                exerciseId: "competition_squat",
                planItemIndex: 0,
                setIndex: 1,
                loadKg: 140,
                reps: 5,
                rir: 2
            ),
            session: session()
        )
        try engine.doneWithExercise()
        try engine.selectItem(1)
        try engine.beginSet(loadKg: 100, reps: 8)
        try engine.doneWithExercise()

        let capture = try store.load()
        let events = capture.operations.flatMap { operation -> [ExecutionEvent] in
            guard case .executionEvents(let batch) = operation.body else { return [] }
            return batch
        }
        XCTAssertEqual(events.map(\.eventType), [
            .exerciseStarted, .setStarted, .setCompleted,
            .exerciseCompleted, .exerciseStarted,
            .exerciseCompleted,
        ])
        XCTAssertEqual(events.map(\.planItemIndex), [0, 0, 0, 0, 1, 1])
    }

    // MARK: - Finish and discard

    func testFinishQueuesAValidUUIDIdempotencyKey() async throws {
        let transport = AsyncStubTransport { request in
            if request.url?.path.hasSuffix("/workouts") == true {
                return (200, Data(Self.watchWorkout.utf8))
            }
            throw APIError.transport("offline")
        }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())

        _ = await engine.finish(sessionRpe: 7, session: session())

        let capture = try store.load()
        let operation = try XCTUnwrap(capture.operations.first { $0.kind == .completeWorkout })
        XCTAssertNotNil(
            UUID(uuidString: operation.operationId),
            "the server rejects a non-UUID idempotency key: \(operation.operationId)"
        )
    }

    func testFinishPersistsTheIntentBeforeTheServerCallAndQueuesIt() async throws {
        let transport = AsyncStubTransport { request in
            if request.url?.path.hasSuffix("/workouts") == true {
                return (200, Data(Self.watchWorkout.utf8))
            }
            throw APIError.transport("offline")
        }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        let endedAt = try XCTUnwrap(engine.sessionRecord?.startedAt)

        let stop = await engine.finish(sessionRpe: 8, session: session())

        XCTAssertTrue(stop.isRetryable)
        XCTAssertEqual(engine.phase, .finishing)
        let record = try XCTUnwrap(try store.load().session)
        let finish = try XCTUnwrap(record.finish)
        XCTAssertEqual(finish.deliveryState, .pending)
        XCTAssertEqual(finish.sessionRpe, 8)
        let expectedEnd = clock.addingTimeInterval(record.clockOffsetSeconds ?? 0)
        XCTAssertEqual(finish.endedAt.timeIntervalSince(expectedEnd), 0, accuracy: 1)
        XCTAssertGreaterThan(finish.endedAt, endedAt.addingTimeInterval(-1))
        XCTAssertEqual(engine.pendingCount, 1)
    }

    func testDiscardClearsTheLocalRecord() async throws {
        var abandonRequests = 0
        let transport = AsyncStubTransport { request in
            if request.url?.path.hasSuffix("/abandon") == true {
                abandonRequests += 1
                return (200, Data(Fixtures.workoutCompleted.utf8))
            }
            return (200, Data(Self.watchWorkout.utf8))
        }
        let engine = makeEngine(transport: transport)
        _ = await engine.start(issuedPlanID: "plan-1", session: session())

        await engine.discard(session: session())

        XCTAssertEqual(engine.phase, .abandoned)
        XCTAssertNil(engine.workout)
        XCTAssertEqual(abandonRequests, 1, "discard drains its queued abandon once")
        let capture = try store.load()
        XCTAssertNil(capture.session)
        XCTAssertNil(capture.activeWorkout)
        XCTAssertTrue(capture.operations.isEmpty, "the acknowledged abandon leaves the ledger")
    }

    // MARK: - Relaunch

    func testRelaunchRestoresAnActiveSessionAndItsQueue() async throws {
        _ = try store.setActiveWorkout(try decode(Self.watchWorkout))
        _ = try store.setSession(WatchSessionRecord(
            sessionUUID: "session-1",
            startedAt: clock,
            planRevision: 0,
            clockOffsetSeconds: 0
        ))
        _ = try store.record(OfflineOperation(
            operationId: "op-1",
            workoutId: "workout-1",
            body: .addSet(addSetBody(setIndex: 1)),
            createdAt: clock,
            localSetId: -1
        ))

        let engine = makeEngine(transport: AsyncStubTransport { _ in (200, Data()) })
        try engine.restore()

        XCTAssertEqual(engine.phase, .active)
        XCTAssertEqual(engine.pendingCount, 1)
        XCTAssertEqual(engine.workout?.workoutId, "workout-1")
    }

    // MARK: - Helpers

    private func makeEngine(
        transport: HTTPTransport,
        credentialStore: WatchCredentialStore? = nil
    ) -> WatchExecutionEngine {
        WatchExecutionEngine(
            client: IOSAPIClient(transport: transport),
            store: store,
            credentialStore: credentialStore,
            now: { [unowned self] in self.clock }
        )
    }

    /// A valid local-first plan cache bound to the shared workout fixture's execution id.
    private func cachedPlan() -> WatchPlanCache {
        let plan = PrescriptionPlan(
            forDate: "2026-11-07",
            sessionType: "squat",
            sessionLabel: "Squat",
            items: [
                PrescriptionItem(
                    orderIndex: 0, exerciseId: "competition_squat", sets: 3,
                    repsLow: 5, repsHigh: 5, loadKg: 140, loadBasis: "external",
                    rirTarget: 2, effortModel: "rir", refs: nil, restS: 180,
                    essential: true
                )
            ],
            warnings: nil, issues: nil
        )
        return WatchPlanCache(
            issuedPlanId: "plan-1",
            executionId: "workout-1",
            forDate: "2026-11-07",
            sessionType: "squat",
            expiresAt: "2026-11-07T17:00:00Z",
            plan: plan
        )
    }

    private static let twoItemWorkout = #"""
    {
      "workout_id": "workout-1",
      "for_date": "2026-11-07",
      "session_type": "squat",
      "status": "in_progress",
      "plan": {
        "for_date": "2026-11-07",
        "session_type": "squat",
        "items": [
          {"order_index": 0, "exercise_id": "competition_squat", "sets": 1,
           "reps_low": 5, "load_kg": 140.0, "rir_target": 2, "rest_s": 120},
          {"order_index": 1, "exercise_id": "bench_press", "sets": 1,
           "reps_low": 8, "load_kg": 100.0, "rir_target": 2, "rest_s": 120}
        ]
      },
      "sets": [],
      "forms": [],
      "owner_device_id": "watch-1",
      "started_at": "2026-11-07T16:00:00+00:00"
    }
    """#

    private static func executionPayload(
        status: String = "in_progress",
        owner: String? = "watch-1",
        revision: Int? = 0,
        loadKg: Double = 140
    ) -> String {
        let ownerJSON = owner.map { "\"\($0)\"" } ?? "null"
        let revisionJSON = revision.map(String.init) ?? "null"
        let endedJSON = status == "in_progress" ? "null" : "\"2026-11-07T17:00:00+00:00\""
        return """
        {"workout_id":"workout-1","status":"\(status)",
         "started_at":"2026-11-07T16:00:00+00:00","ended_at":\(endedJSON),
         "total_elapsed_s":0,"events":[],"sets":[],"rests":[],"exercises":[],
         "summary":{"active_lifting_s":0,"recorded_recovery_s":0,
           "exercise_transition_s":0,"unclassified_s":0,"total_elapsed_s":0},
         "data_quality":{"event_count":0,"sets_with_duration":0,
           "rests_with_actual":0,"rests_without_prescribed":0,"workout_has_end":false},
         "owner_device_id":\(ownerJSON),"plan_revision":\(revisionJSON),
         "last_activity_at":"2026-11-07T16:00:00+00:00","stale":false,
         "plan":{"for_date":"2026-11-07","session_type":"squat",
           "items":[{"order_index":0,"exercise_id":"competition_squat","sets":3,
             "reps_low":5,"load_kg":\(loadKg),"rir_target":2}]}}
        """
    }

    private static let eventsAccepted = #"""
    {"workout_id":"workout-1","accepted":[],"duplicates":[],
     "received_at":"2026-11-07T16:00:01+00:00"}
    """#

    func testCorrectLastSetUsesTheMappedServerIdentity() async throws {
        let workout = try decode(Self.watchWorkout)
        _ = try store.setActiveWorkout(workout)
        _ = try store.setSession(WatchSessionRecord(
            sessionUUID: "session-1",
            startedAt: clock,
            eventSetIDs: ["local-1": 42],
            lastConfirmedLocalSetID: "local-1"
        ))
        var seenPaths: [String] = []
        var seenSetIDs: [Int] = []
        var seenKeys: [String] = []
        let transport = AsyncStubTransport { request in
            seenPaths.append(request.url?.path ?? "")
            seenKeys.append(request.value(forHTTPHeaderField: "Idempotency-Key") ?? "")
            let object = request.httpBody.flatMap {
                try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
            }
            seenSetIDs.append(object?["set_id"] as? Int ?? 0)
            return (200, Data(Self.watchWorkout.utf8))
        }
        let engine = makeEngine(transport: transport)
        try engine.restore()
        let stop = await engine.correctLastSet(
            loadKg: 145, reps: 3, rir: 1, velocityMps: nil, session: session()
        )
        XCTAssertEqual(stop, .allSent)
        XCTAssertEqual(seenPaths, ["/api/ios/v1/workouts/workout-1/update-set"])
        XCTAssertEqual(seenSetIDs, [42])
        // The ledger owns a unique idempotency key per edit, not the old set-id-only derivation.
        XCTAssertNotEqual(seenKeys.first, OperationID.derived("watch-update:42"))
        XCTAssertNotNil(UUID(uuidString: try XCTUnwrap(seenKeys.first)))
        XCTAssertEqual(engine.lastConfirmedSetID, 42, "a correction keeps the confirmed mapping")

        _ = await engine.correctLastSet(
            loadKg: 150, reps: 2, rir: 2, velocityMps: nil, session: session()
        )
        XCTAssertEqual(seenPaths.count, 2)
        XCTAssertEqual(seenSetIDs, [42, 42])
        XCTAssertNotEqual(seenKeys[0], seenKeys[1], "a second edit is a new operation")
    }

    func testRemoveLastSetUsesTheMappedServerIdentity() async throws {
        let workout = try decode(Self.watchWorkout)
        _ = try store.setActiveWorkout(workout)
        _ = try store.setSession(WatchSessionRecord(
            sessionUUID: "session-1",
            startedAt: clock,
            eventSetIDs: ["local-1": 42],
            lastConfirmedLocalSetID: "local-1"
        ))
        var seenPaths: [String] = []
        var seenSetIDs: [Int] = []
        var seenKeys: [String] = []
        let transport = AsyncStubTransport { request in
            seenPaths.append(request.url?.path ?? "")
            seenKeys.append(request.value(forHTTPHeaderField: "Idempotency-Key") ?? "")
            let object = request.httpBody.flatMap {
                try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
            }
            seenSetIDs.append(object?["set_id"] as? Int ?? 0)
            return (200, Data(Self.watchWorkout.utf8))
        }
        let engine = makeEngine(transport: transport)
        try engine.restore()
        let stop = await engine.removeLastSet(session: session())
        XCTAssertEqual(stop, .allSent)
        XCTAssertEqual(seenPaths, ["/api/ios/v1/workouts/workout-1/remove-set"])
        XCTAssertEqual(seenSetIDs, [42])
        XCTAssertNotEqual(seenKeys.first, OperationID.derived("watch-remove:42"))
        XCTAssertNotNil(UUID(uuidString: try XCTUnwrap(seenKeys.first)))
        XCTAssertNil(engine.lastConfirmedSetID, "a removal clears the confirmed mapping")

        // No silent fallback to an older confirmed set: a second removal has no target.
        let second = await engine.removeLastSet(session: session())
        XCTAssertEqual(
            second,
            .conflict(code: "no_confirmed_set", message: "There is no confirmed set to remove.")
        )
        XCTAssertEqual(seenPaths.count, 1)
    }

    func testLateCorrectionIsRefusedWithoutRetry() async throws {
        let workout = try decode(Self.watchWorkout)
        _ = try store.setActiveWorkout(workout)
        _ = try store.setSession(WatchSessionRecord(
            sessionUUID: "session-1",
            startedAt: clock,
            eventSetIDs: ["local-1": 42],
            lastConfirmedLocalSetID: "local-1"
        ))
        let transport = AsyncStubTransport { _ in
            (409, Data(#"{"error":"set was removed","code":"late_event_rejected"}"#.utf8))
        }
        let engine = makeEngine(transport: transport)
        try engine.restore()
        let stop = await engine.correctLastSet(
            loadKg: 145, reps: 3, rir: 1, velocityMps: nil, session: session()
        )
        XCTAssertEqual(stop, .conflict(code: "late_event_rejected", message: "set was removed"))
        let stored = try XCTUnwrap(
            try store.load().operations.first(where: { $0.kind == .updateSet })
        )
        XCTAssertEqual(stored.state, .conflict, "a rejected correction is preserved, not dropped")
        XCTAssertEqual(stored.lastError, "set was removed")
        XCTAssertEqual(engine.lastError, "set was removed (late_event_rejected)")
        XCTAssertEqual(engine.lastConfirmedSetID, 42)
    }

    func testClosedReconciliationWindowIsRefusedWithoutRetry() async throws {
        let workout = try decode(Self.watchWorkout)
        _ = try store.setActiveWorkout(workout)
        _ = try store.setSession(WatchSessionRecord(
            sessionUUID: "session-1",
            startedAt: clock,
            eventSetIDs: ["local-1": 42],
            lastConfirmedLocalSetID: "local-1"
        ))
        let transport = AsyncStubTransport { _ in
            (409, Data(#"{"error":"window closed","code":"reconciliation_window_closed"}"#.utf8))
        }
        let engine = makeEngine(transport: transport)
        try engine.restore()
        let stop = await engine.removeLastSet(session: session())
        XCTAssertEqual(stop, .conflict(code: "reconciliation_window_closed", message: "window closed"))
        let stored = try XCTUnwrap(
            try store.load().operations.first(where: { $0.kind == .removeSet })
        )
        XCTAssertEqual(stored.state, .conflict, "a rejected removal is preserved, not dropped")
        XCTAssertEqual(stored.lastError, "window closed")
        XCTAssertNil(engine.lastConfirmedSetID)
    }

    /// The shared workout fixture, owned by this watch rather than the phone. The phone suites
    /// need a phone-owned copy because mirror mode blocks their writes.
    private static var watchWorkout: String {
        Fixtures.workoutInProgress.replacingOccurrences(
            of: #""owner_device_id": "device-1""#,
            with: #""owner_device_id": "watch-1""#
        )
    }

    private func session(deviceID: String = "watch-1") -> IOSSession {
        IOSSession(baseURL: URL(string: "http://home.local:8000")!, token: "token", deviceID: deviceID)
    }

    private func entry(setIndex: Int) -> WatchExecutionEngine.SetEntry {
        WatchExecutionEngine.SetEntry(
            exerciseId: "competition_squat",
            planItemIndex: 0,
            setIndex: setIndex,
            loadKg: 140,
            reps: 3,
            rir: 2
        )
    }

    private func addSetBody(setIndex: Int) -> AddSetRequest {
        AddSetRequest(
            exerciseId: "competition_squat",
            loadKg: 140,
            reps: 3,
            rir: 2,
            velocityMps: nil,
            setIndex: setIndex,
            planItemIndex: 0,
            performedAt: "2026-11-07T16:05:00.000Z"
        )
    }

    private func decode(_ json: String) throws -> WorkoutDetail {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(WorkoutDetail.self, from: Data(json.utf8))
    }
}
