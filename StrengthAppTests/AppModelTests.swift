import XCTest
import WatchConnectivity

@testable import StrengthApp
import StrengthCore

@MainActor
final class AppModelTests: XCTestCase {
    private func makeDefaults() -> (UserDefaults, String) {
        let suite = "com.georgesdibpersonalteam.StrengthApp.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    func test401ClearsTheLocalPairingButKeepsTheServerURL() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PairedStore(defaults: defaults)
        store.serverURL = "http://127.0.0.1:8000"
        store.device = PairingDevice(deviceID: "device-1", label: "iPhone")
        let tokens = InMemoryTokenStore(token: "token-abc")
        let transport = StubTransport { _ in (401, Data()) }
        let model = AppModel(
            client: IOSAPIClient(transport: transport),
            tokens: tokens,
            store: store
        )

        await model.onLaunch()

        XCTAssertEqual(model.phase, .pairing)
        XCTAssertNil(tokens.token)
        XCTAssertNil(store.device)
        XCTAssertEqual(store.serverURL, "http://127.0.0.1:8000")
        XCTAssertEqual(model.serverURLText, "http://127.0.0.1:8000")
        XCTAssertEqual(model.pairingError, APIError.unauthorized.errorDescription)
    }

    func test403IsAPermissionFailureAndKeepsThePairing() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PairedStore(defaults: defaults)
        store.serverURL = "http://127.0.0.1:8000"
        store.device = PairingDevice(deviceID: "device-1", label: "iPhone")
        let tokens = InMemoryTokenStore(token: "token-abc")
        let transport = StubTransport { _ in
            (403, Data(#"{"error":"this device may not read that","code":"forbidden"}"#.utf8))
        }
        let model = AppModel(
            client: IOSAPIClient(transport: transport),
            tokens: tokens,
            store: store
        )

        await model.onLaunch()

        XCTAssertEqual(model.phase, .paired)
        XCTAssertEqual(tokens.token, "token-abc")
        XCTAssertEqual(store.device?.deviceID, "device-1")
        XCTAssertNil(model.pairingError)
        XCTAssertTrue(model.errorMessage?.contains("may not read") == true)
    }

    func testAStoredPairingIsRecoveredWhenTheKeychainBecomesReadable() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PairedStore(defaults: defaults)
        store.serverURL = "http://127.0.0.1:8000"
        store.device = PairingDevice(deviceID: "device-1", label: "iPhone")
        // The token is still on the device; only the pre-unlock read fails.
        let tokens = LockableTokenStore(token: "token-abc", isLocked: true)
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrap.utf8))
            case "/api/ios/v1/today":
                return (200, Data(Fixtures.today.utf8))
            default:
                return (404, Data())
            }
        }
        let model = AppModel(
            client: IOSAPIClient(transport: transport),
            tokens: tokens,
            store: store
        )

        await model.onLaunch()

        XCTAssertEqual(model.phase, .pairing)
        XCTAssertEqual(tokens.token, "token-abc", "a locked read must not delete the credential")

        tokens.isLocked = false
        await model.appBecameActive()

        XCTAssertEqual(model.phase, .paired)
        XCTAssertNil(model.pairingError)
        XCTAssertEqual(store.device?.deviceID, "device-1")
    }

    func testTodaySummaryFactsCarryTheSessionCompletedToday() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PairedStore(defaults: defaults)
        store.serverURL = "http://127.0.0.1:8000"
        store.device = PairingDevice(deviceID: "device-1", label: "iPhone")
        let tokens = InMemoryTokenStore(token: "token-abc")
        let history = #"""
        {
          "total": 1,
          "limit": 50,
          "offset": 0,
          "sessions": [
            {
              "session_id": "session-1",
              "occurred_on": "2026-11-07",
              "session_type": "lower",
              "workout_label": "Lower",
              "set_count": 20,
              "working_set_count": 18,
              "tonnage_kg": 5420,
              "duration_min": 52,
              "main_lifts": ["competition_squat", "bench_press"]
            }
          ]
        }
        """#
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrap.utf8))
            case "/api/ios/v1/today":
                return (200, Data(Fixtures.today.utf8))
            case "/api/ios/v1/history":
                return (200, Data(history.utf8))
            default:
                return (404, Data())
            }
        }
        let model = AppModel(
            client: IOSAPIClient(transport: transport),
            tokens: tokens,
            store: store
        )
        await model.onLaunch()

        let facts = await model.todaySummaryFacts()

        let completed = try? XCTUnwrap(facts.completedWorkout)
        XCTAssertTrue(completed?.contains("18 working sets") == true, completed ?? "nil")
        XCTAssertTrue(completed?.contains("5420 kg tonnage") == true, completed ?? "nil")
        XCTAssertTrue(completed?.contains("52 min") == true, completed ?? "nil")
        XCTAssertTrue(completed?.contains("Competition Squat") == true, completed ?? "nil")
    }

    func testPairStoresTheTokenAndLoadsToday() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PairedStore(defaults: defaults)
        let tokens = InMemoryTokenStore()
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/pair":
                return (200, Data(Fixtures.pair.utf8))
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrap.utf8))
            case "/api/ios/v1/today":
                return (200, Data(Fixtures.today.utf8))
            default:
                return (404, Data())
            }
        }
        let model = AppModel(
            client: IOSAPIClient(transport: transport),
            tokens: tokens,
            store: store
        )
        model.serverURLText = "http://127.0.0.1:8000/"
        model.pairingCodeText = "1234 5678"
        model.pairingLabelText = "Gym iPhone"

        await model.pair()

        XCTAssertEqual(model.phase, .paired)
        XCTAssertEqual(tokens.token, "token-abc")
        XCTAssertEqual(store.device?.deviceID, "device-1")
        XCTAssertEqual(store.serverURL, "http://127.0.0.1:8000")
        XCTAssertEqual(model.today?.date, "2026-11-07")
        XCTAssertNil(model.pairingError)
        XCTAssertEqual(model.pairedServerURL, "http://127.0.0.1:8000")
    }

    func testInitialPhonePairingImmediatelyEnablesWatchPairing() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PairedStore(defaults: defaults)
        let tokens = InMemoryTokenStore()
        let connectivity = RecordingWatchConnectivity()
        let model = AppModel(
            client: IOSAPIClient(transport: watchTransport()),
            tokens: tokens,
            store: store,
            watchConnectivity: connectivity
        )
        preparePhonePairing(model)

        await model.pair()

        XCTAssertEqual(model.phase, .paired)
        XCTAssertTrue(model.watchPairing.canPair)
        await model.watchPairing.pair()
        XCTAssertEqual(model.watchPairing.link?.deviceID, "watch-1")
        XCTAssertEqual(connectivity.updates.last?["token"] as? String, "watch-token")
    }

    func testExistingPairedLaunchEnablesWatchPairing() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PairedStore(defaults: defaults)
        store.serverURL = "http://127.0.0.1:8000"
        store.device = PairingDevice(deviceID: "device-1", label: "iPhone")
        let tokens = InMemoryTokenStore(token: "token-abc")
        let connectivity = RecordingWatchConnectivity()
        let model = AppModel(
            client: IOSAPIClient(transport: watchTransport()),
            tokens: tokens,
            store: store,
            watchConnectivity: connectivity
        )

        await model.onLaunch()

        XCTAssertEqual(model.phase, .paired)
        XCTAssertTrue(model.watchPairing.canPair)
    }

    func testPhoneRepairResetsAndReinitializesWatchPairing() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PairedStore(defaults: defaults)
        let tokens = InMemoryTokenStore()
        let connectivity = RecordingWatchConnectivity()
        let model = AppModel(
            client: IOSAPIClient(transport: watchTransport()),
            tokens: tokens,
            store: store,
            watchConnectivity: connectivity
        )
        preparePhonePairing(model)
        await model.pair()
        await model.watchPairing.pair()
        XCTAssertEqual(model.watchPairing.link?.deviceID, "watch-1")

        model.forgetDevice()
        preparePhonePairing(model)
        await model.pair()

        XCTAssertEqual(model.phase, .paired)
        XCTAssertNil(model.watchPairing.link)
        XCTAssertTrue(model.watchPairing.canPair)
    }

    func testWatchPairingFailsSafelyWhenHomeWatchEndpointIsUnavailable() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PairedStore(defaults: defaults)
        let tokens = InMemoryTokenStore()
        let connectivity = RecordingWatchConnectivity()
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/pair":
                return (200, Data(Fixtures.pair.utf8))
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrap.utf8))
            case "/api/ios/v1/today":
                return (200, Data(Fixtures.today.utf8))
            case "/api/ios/v1/devices/watch":
                throw URLError(.cannotConnectToHost)
            default:
                return (404, Data())
            }
        }
        let model = AppModel(
            client: IOSAPIClient(transport: transport),
            tokens: tokens,
            store: store,
            watchConnectivity: connectivity
        )
        preparePhonePairing(model)
        await model.pair()

        await model.watchPairing.pair()

        XCTAssertNil(model.watchPairing.link)
        XCTAssertTrue(model.watchPairing.errorMessage?.contains("Home Server") == true)
    }

    func testRepeatedForegroundDoesNotMintWithoutAPairedWatch() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PairedStore(defaults: defaults)
        let tokens = InMemoryTokenStore()
        let connectivity = RecordingWatchConnectivity()
        var watchMintCount = 0
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/pair":
                return (200, Data(Fixtures.pair.utf8))
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrap.utf8))
            case "/api/ios/v1/today":
                return (200, Data(Fixtures.today.utf8))
            case "/api/ios/v1/devices/watch":
                watchMintCount += 1
                return (201, Data("{}".utf8))
            default:
                return (404, Data())
            }
        }
        let model = AppModel(
            client: IOSAPIClient(transport: transport),
            tokens: tokens,
            store: store,
            watchConnectivity: connectivity
        )
        preparePhonePairing(model)
        await model.pair()

        await model.appBecameActive()
        await model.appBecameActive()

        XCTAssertEqual(watchMintCount, 0)
        XCTAssertNil(model.watchPairing.link)
    }

    func testOfflineExecutionChangeIsQueuedAndVisible() async {
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(executionChangeToday().utf8))
            case "/api/ios/v1/workouts/workout-1/execution":
                throw URLError(.notConnectedToInternet)
            default:
                return (404, Data())
            }
        }
        let journal = MutationJournal(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("execution-change-\(UUID().uuidString).json"))
        let (model, suite) = executionChangeModel(transport: transport, journal: journal)
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

        await model.onLaunch()
        XCTAssertEqual(model.activeWorkout?.workoutId, "workout-1")

        let recorded = await model.recordExecutionChange(
            workoutId: "workout-1",
            planItemIndex: 0,
            exerciseId: "bench_press",
            idempotencyKey: "change-offline"
        )

        XCTAssertTrue(recorded)
        XCTAssertEqual(model.pendingOfflineOperations.map(\.kind), [.executionChange])
        XCTAssertEqual(model.pendingOfflineOperations.first?.workoutId, "workout-1")
        XCTAssertNil(model.executionChangeRejection)
        XCTAssertEqual(model.effectiveExecutionView.substitutions.count, 1)
        XCTAssertEqual(model.effectiveExecutionView.substitutions.first?.localState, "pending")
        XCTAssertTrue(model.executionRows.contains { $0.change?.localState == "pending" })
    }

    func testRejectedExecutionChangeStaysVisibleAsUnresolved() async {
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(executionChangeToday().utf8))
            case "/api/ios/v1/workouts/workout-1/execution":
                return (409, Data(#"{"error":"already substituted","code":"execution_change_conflict"}"#.utf8))
            default:
                return (404, Data())
            }
        }
        let journal = MutationJournal(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("execution-change-\(UUID().uuidString).json"))
        let (model, suite) = executionChangeModel(transport: transport, journal: journal)
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

        await model.onLaunch()
        let recorded = await model.recordExecutionChange(
            workoutId: "workout-1",
            planItemIndex: 0,
            exerciseId: "bench_press",
            idempotencyKey: "change-rejected"
        )

        XCTAssertTrue(recorded, "the change is durable before the drain asks the server")
        await model.syncOfflineCapture()
        XCTAssertEqual(model.effectiveExecutionView.substitutions.first?.localState, "rejected")
        XCTAssertTrue(model.executionRows.contains { $0.change?.localState == "rejected" })
        XCTAssertNotNil(model.mutationError)
    }

    func testDiscardingAPendingExecutionChangeRemovesItsOptimisticRow() async throws {
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(executionChangeToday().utf8))
            case "/api/ios/v1/workouts/workout-1/execution":
                throw URLError(.notConnectedToInternet)
            default:
                return (404, Data())
            }
        }
        let journal = MutationJournal(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("execution-change-\(UUID().uuidString).json"))
        let (model, suite) = executionChangeModel(transport: transport, journal: journal)
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

        await model.onLaunch()
        let recorded = await model.recordExecutionChange(
            workoutId: "workout-1",
            planItemIndex: 0,
            exerciseId: "bench_press",
            idempotencyKey: "change-discard-pending"
        )
        XCTAssertTrue(recorded)
        let operation = try XCTUnwrap(model.pendingOfflineOperations.first)

        _ = await model.discardOfflineOperation(operation.operationId)

        XCTAssertTrue(model.pendingOfflineOperations.isEmpty)
        XCTAssertTrue(model.effectiveExecutionView.substitutions.isEmpty)
        XCTAssertFalse(model.executionRows.contains { $0.change != nil })
    }

    func testDiscardingARejectedExecutionChangeRevertsTheRow() async {
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(executionChangeToday().utf8))
            case "/api/ios/v1/workouts/workout-1/execution":
                return (409, Data(#"{"error":"already substituted","code":"execution_change_conflict"}"#.utf8))
            default:
                return (404, Data())
            }
        }
        let journal = MutationJournal(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("execution-change-\(UUID().uuidString).json"))
        let (model, suite) = executionChangeModel(transport: transport, journal: journal)
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

        await model.onLaunch()
        _ = await model.recordExecutionChange(
            workoutId: "workout-1",
            planItemIndex: 0,
            exerciseId: "bench_press",
            idempotencyKey: "change-discard-rejected"
        )
        await model.syncOfflineCapture()
        XCTAssertEqual(model.rejectedExecutionChanges.count, 1)

        await model.discardRejectedExecutionChanges()

        XCTAssertNil(model.executionChangeRejection)
        XCTAssertTrue(model.rejectedExecutionChanges.isEmpty)
        XCTAssertTrue(model.effectiveExecutionView.substitutions.isEmpty)
        XCTAssertFalse(model.executionRows.contains { $0.change?.localState == "rejected" })
    }

    func testAppBecameActiveReplaysAPendingExecutionChange() async {
        var offline = true
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(executionChangeToday().utf8))
            case "/api/ios/v1/workouts/workout-1/execution":
                if offline { throw URLError(.notConnectedToInternet) }
                return (200, Data(executionChangeResponse.utf8))
            default:
                return (404, Data())
            }
        }
        let journal = MutationJournal(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("execution-change-\(UUID().uuidString).json"))
        let (model, suite) = executionChangeModel(transport: transport, journal: journal)
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

        await model.onLaunch()
        let recorded = await model.recordExecutionChange(
            workoutId: "workout-1",
            planItemIndex: 0,
            exerciseId: "bench_press",
            idempotencyKey: "change-activation"
        )
        XCTAssertTrue(recorded)
        XCTAssertEqual(model.pendingOfflineOperations.map(\.kind), [.executionChange])

        offline = false
        await model.appBecameActive()

        XCTAssertTrue(model.pendingOfflineOperations.isEmpty)
        XCTAssertEqual(
            model.effectiveExecutionView.substitutions.first?.exerciseId,
            "bench_press"
        )
        XCTAssertNil(model.executionChangeRejection)
    }

    func testReplayedExecutionChangePushesThePlanAndFlagsOffPlanSets() async throws {
        let journal = MutationJournal(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("execution-change-\(UUID().uuidString).json"))
        try journal.record(pendingExecutionChange())
        let connectivity = RecordingWatchConnectivity()
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(executionChangeToday(staleSet: true).utf8))
            case "/api/ios/v1/workouts/workout-1/execution":
                return (200, Data(executionChangeResponse.utf8))
            default:
                return (404, Data())
            }
        }
        let (model, suite) = executionChangeModel(
            transport: transport, journal: journal, connectivity: connectivity
        )
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

        await model.onLaunch()

        XCTAssertEqual(model.executionView?.watermark, 1)
        XCTAssertTrue(model.pendingExecutionChanges.isEmpty)
        XCTAssertEqual(model.unlinkedWatchSets.count, 1)
        XCTAssertEqual(model.unlinkedWatchSets.first?.exerciseId, "competition_squat")

        let execution = connectivity.userInfos.compactMap { $0["execution"] as? String }
        XCTAssertEqual(execution.count, 1)
        let json = try XCTUnwrap(execution.first)
        let payload = try XCTUnwrap(RemoteExecutionPayload.decode(json))
        XCTAssertEqual(payload.workoutId, "workout-1")
        XCTAssertEqual(payload.planRevision, 1)
        XCTAssertEqual(payload.execution?.substitutions.first?.exerciseId, "bench_press")
    }

    func testSavingASetPushesTheServerSetToTheWatch() async throws {
        let connectivity = RecordingWatchConnectivity()
        let addedSets = #"[{"set_id":7,"exercise_id":"competition_squat","set_index":1,"plan_item_index":0,"load_kg":100.0,"reps":5,"rir":2,"source":"device"}]"#
        let addedWorkout = Fixtures.watchOwnedWorkout.replacingOccurrences(
            of: #""sets": [],"#,
            with: #""sets": "# + addedSets + #","#
        )
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(executionChangeToday().utf8))
            case "/api/ios/v1/workouts/workout-1/sets":
                return (200, Data(addedWorkout.utf8))
            default:
                return (404, Data())
            }
        }
        let (model, suite) = executionChangeModel(
            transport: transport, connectivity: connectivity
        )
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

        await model.onLaunch()
        let saved = await model.addSet(
            AddSetRequest(
                exerciseId: "competition_squat",
                loadKg: 100,
                reps: 5,
                rir: 2,
                velocityMps: nil,
                setIndex: 1,
                planItemIndex: 0
            ),
            idempotencyKey: "set-7"
        )
        XCTAssertTrue(saved)
        await model.syncOfflineCapture()

        // The wrist mirrors the session: a phone set must reach it without waiting for its next
        // foreground refresh.
        let payloads = connectivity.userInfos
            .compactMap { $0["execution"] as? String }
            .compactMap(RemoteExecutionPayload.decode)
        let pushed = try XCTUnwrap(payloads.last)
        XCTAssertEqual(pushed.sets?.map(\.setId), [7])
        XCTAssertEqual(pushed.sets?.first?.loadKg, 100)
        XCTAssertEqual(pushed.sets?.first?.reps, 5)
    }


    func testRemovingASetPushesTheRemovalAndPersistsIt() async throws {
        let connectivity = RecordingWatchConnectivity()
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(executionChangeToday(staleSet: true).utf8))
            case "/api/ios/v1/workouts/workout-1/remove-set":
                return (200, Data(Fixtures.watchOwnedWorkout.utf8))
            default:
                return (404, Data())
            }
        }
        let (model, suite) = executionChangeModel(
            transport: transport, connectivity: connectivity
        )
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

        await model.onLaunch()
        let setId = try XCTUnwrap(model.activeWorkout?.sets?.first?.setId)
        let removed = await model.removeSet(
            workoutId: "workout-1", setId: setId, idempotencyKey: "remove-1"
        )
        XCTAssertTrue(removed)
        await model.syncOfflineCapture()
        XCTAssertEqual(model.offlineCapture?.removedServerSetIds, [setId])

        let pushed = try XCTUnwrap(
            connectivity.userInfos
                .compactMap { $0["execution"] as? String }
                .compactMap(RemoteExecutionPayload.decode)
                .last,
            "the removal must reach the watch"
        )
        XCTAssertEqual(pushed.removedSetIds, [setId])
        XCTAssertNil(pushed.sets?.first { $0.setId == setId })
    }

    func testAnOfflineRemovalPushesToTheWatchWhenItIsAcknowledged() async throws {
        var rejectRemoval = true
        let connectivity = RecordingWatchConnectivity()
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(executionChangeToday(staleSet: true).utf8))
            case "/api/ios/v1/workouts/workout-1/remove-set":
                if rejectRemoval { throw URLError(.notConnectedToInternet) }
                return (200, Data(Fixtures.watchOwnedWorkout.utf8))
            default:
                return (404, Data())
            }
        }
        let (model, suite) = executionChangeModel(
            transport: transport, connectivity: connectivity
        )
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

        await model.onLaunch()
        let setId = try XCTUnwrap(model.activeWorkout?.sets?.first?.setId)
        let removed = await model.removeSet(
            workoutId: "workout-1", setId: setId, idempotencyKey: "remove-offline"
        )
        XCTAssertTrue(removed)
        XCTAssertEqual(model.pendingOfflineOperations.map(\.kind), [.removeSet])
        XCTAssertNil(
            model.offlineCapture?.removedServerSetIds,
            "a removal the server has not accepted must not be told to the watch"
        )

        // The replay is where the removal becomes durable. Only then may the watch drop the row.
        rejectRemoval = false
        await model.syncOfflineCapture()

        XCTAssertTrue(model.pendingOfflineOperations.isEmpty)
        XCTAssertEqual(model.offlineCapture?.removedServerSetIds, [setId])
        let pushed = try XCTUnwrap(
            connectivity.userInfos
                .compactMap { $0["execution"] as? String }
                .compactMap(RemoteExecutionPayload.decode)
                .last,
            "the acknowledged removal must reach the watch"
        )
        XCTAssertEqual(pushed.removedSetIds, [setId])
    }

    func testAWatchVisitSuppressesThePhonesOwnStartAndEndEvents() async throws {
        let connectivity = RecordingWatchConnectivity()
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(executionChangeToday().utf8))
            default:
                return (404, Data())
            }
        }
        let (model, suite) = executionChangeModel(
            transport: transport, connectivity: connectivity
        )
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        await model.onLaunch()

        let base = Date()
        // The wrist opened this exercise and already closed it.
        let visit = ExerciseVisit(
            planItemIndex: 0,
            exerciseId: "competition_squat",
            startedAt: base.addingTimeInterval(-300),
            endedAt: base.addingTimeInterval(-120)
        )
        let status = WatchWorkoutStatus(
            workoutId: "workout-1",
            sessionId: "session-1",
            pendingCount: 0,
            phase: "active",
            finishAcknowledged: false,
            visits: [visit]
        )
        connectivity.delegate?.watchConnectivityDidReceiveUserInfo(
            try XCTUnwrap(status.message)
        )
        for _ in 0..<10 { await Task.yield() }

        // The phone still shows the exercise, but its start and end belong to the visit the watch
        // already recorded, so neither is uploaded twice.
        model.startExercise(
            planItemIndex: 0,
            exerciseId: "competition_squat",
            at: base.addingTimeInterval(-180)
        )
        XCTAssertTrue(model.isExerciseActive(
            planItemIndex: 0, exerciseId: "competition_squat"
        ))
        XCTAssertTrue(model.endExercise(
            planItemIndex: 0,
            exerciseId: "competition_squat",
            at: base.addingTimeInterval(60)
        ))

        XCTAssertTrue(try exerciseEvents(model).isEmpty)
    }

    func testAPhoneVisitIsRecordedWhenTheWatchDidNotRecordIt() async throws {
        let connectivity = RecordingWatchConnectivity()
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(executionChangeToday().utf8))
            default:
                return (404, Data())
            }
        }
        let (model, suite) = executionChangeModel(
            transport: transport, connectivity: connectivity
        )
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        await model.onLaunch()

        let base = Date()
        model.startExercise(
            planItemIndex: 0,
            exerciseId: "competition_squat",
            at: base
        )
        XCTAssertTrue(model.endExercise(
            planItemIndex: 0,
            exerciseId: "competition_squat",
            at: base.addingTimeInterval(300)
        ))

        XCTAssertEqual(
            try exerciseEvents(model).map(\.eventType),
            [.exerciseStarted, .exerciseCompleted]
        )
    }

    private func exerciseEvents(_ model: AppModel) throws -> [ExecutionEvent] {
        (model.offlineCapture?.operations ?? []).flatMap { operation -> [ExecutionEvent] in
            guard case .executionEvents(let events) = operation.body else { return [] }
            return events.filter {
                $0.eventType == .exerciseStarted || $0.eventType == .exerciseCompleted
            }
        }
    }


    func testAWatchRatingSuppressesThePhonesOwnRating() async throws {
        let connectivity = RecordingWatchConnectivity()
        var rateFormPosts = 0
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(executionChangeToday().utf8))
            default:
                if request.url?.path.contains("form") == true { rateFormPosts += 1 }
                return (404, Data())
            }
        }
        let (model, suite) = executionChangeModel(
            transport: transport, connectivity: connectivity
        )
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        await model.onLaunch()

        let status = WatchWorkoutStatus(
            workoutId: "workout-1",
            sessionId: "session-1",
            pendingCount: 0,
            phase: "active",
            finishAcknowledged: false,
            ratings: [ExerciseFormRating(
                exerciseId: "competition_squat", rating: 4, source: .watch
            )]
        )
        connectivity.delegate?.watchConnectivityDidReceiveUserInfo(
            try XCTUnwrap(status.message)
        )
        for _ in 0..<10 { await Task.yield() }

        let saved = await model.rateForm(
            FormRatingRequest(exerciseId: "competition_squat", rating: 2, note: nil),
            idempotencyKey: "rating-1"
        )

        XCTAssertTrue(saved, "a rating already recorded elsewhere is accepted as done")
        XCTAssertEqual(rateFormPosts, 0, "the phone must not append a competing rating")
        XCTAssertEqual(model.formRating(forExerciseId: "competition_squat")?.rating, 4)
        XCTAssertEqual(model.formRating(forExerciseId: "competition_squat")?.source, .watch)
    }

    func testThePhoneRatingIsSentWhenNothingWasRated() async throws {
        let connectivity = RecordingWatchConnectivity()
        var rateFormPosts = 0
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(executionChangeToday().utf8))
            default:
                if request.url?.path.contains("form") == true {
                    rateFormPosts += 1
                    return (200, Data(Fixtures.watchOwnedWorkout.utf8))
                }
                return (404, Data())
            }
        }
        let (model, suite) = executionChangeModel(
            transport: transport, connectivity: connectivity
        )
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        await model.onLaunch()

        let saved = await model.rateForm(
            FormRatingRequest(exerciseId: "competition_squat", rating: 3, note: nil),
            idempotencyKey: "rating-2"
        )

        XCTAssertTrue(saved)
        await model.syncOfflineCapture()
        XCTAssertEqual(rateFormPosts, 1)
        XCTAssertEqual(model.formRating(forExerciseId: "competition_squat")?.rating, 3)
        XCTAssertEqual(model.formRating(forExerciseId: "competition_squat")?.source, .phone)
    }

    func testRejectedExecutionChangeIsKeptForTheWorkoutScreen() async throws {
        let journal = MutationJournal(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("execution-change-\(UUID().uuidString).json"))
        try journal.record(pendingExecutionChange())
        let connectivity = RecordingWatchConnectivity()
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(executionChangeToday().utf8))
            case "/api/ios/v1/workouts/workout-1/execution":
                return (400, Data(#"{"code":"validation_failed","error":"cannot substitute a plan item after sets have been logged"}"#.utf8))
            default:
                return (404, Data())
            }
        }
        let (model, suite) = executionChangeModel(
            transport: transport, journal: journal, connectivity: connectivity
        )
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

        await model.onLaunch()

        XCTAssertEqual(model.executionChangeRejection?.workoutID, "workout-1")
        XCTAssertTrue(model.executionChangeRejection?.message.contains("cannot substitute") == true)
        XCTAssertTrue(model.pendingExecutionChanges.isEmpty)
        XCTAssertFalse(connectivity.userInfos.contains { $0["execution"] != nil })
    }

    func testConflictedExecutionChangeIsNotOfferedAsQueued() async throws {
        let journal = MutationJournal(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("execution-change-\(UUID().uuidString).json"))
        let entry = pendingExecutionChange()
        try journal.record(entry)
        try journal.markConflict(entry)
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(executionChangeToday().utf8))
            default:
                return (404, Data())
            }
        }
        let (model, suite) = executionChangeModel(transport: transport, journal: journal)
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

        await model.onLaunch()

        XCTAssertEqual(model.activeWorkout?.workoutId, "workout-1")
        // A conflict cannot be replayed, so it must not be presented as a queued change with a retry.
        XCTAssertTrue(model.pendingExecutionChanges.isEmpty)
        XCTAssertEqual(model.conflictedExecutionChanges.count, 1)
        XCTAssertEqual(model.conflictedExecutionChanges.first?.targetId, "workout-1")
    }

    func testPairingInputErrorsDoNotCreateADevice() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PairedStore(defaults: defaults)
        let tokens = InMemoryTokenStore()
        let transport = StubTransport { _ in
            XCTFail("the client must not be called for invalid input")
            return (500, Data())
        }
        let model = AppModel(
            client: IOSAPIClient(transport: transport),
            tokens: tokens,
            store: store
        )
        model.serverURLText = "http://127.0.0.1:8000"
        model.pairingCodeText = "1234"

        await model.pair()

        XCTAssertEqual(model.phase, .loading)
        XCTAssertNil(tokens.token)
        XCTAssertEqual(
            model.pairingError,
            APIError.invalidPairingCode.errorDescription
        )
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testForgetDeviceKeepsTheServerURLForRePairing() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PairedStore(defaults: defaults)
        store.serverURL = "http://127.0.0.1:8000"
        store.device = PairingDevice(deviceID: "device-1", label: "iPhone")
        let tokens = InMemoryTokenStore(token: "token-abc")
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrap.utf8))
            case "/api/ios/v1/today":
                return (200, Data(Fixtures.today.utf8))
            default:
                return (404, Data())
            }
        }
        let model = AppModel(
            client: IOSAPIClient(transport: transport),
            tokens: tokens,
            store: store
        )
        await model.onLaunch()
        XCTAssertEqual(model.phase, .paired)

        model.forgetDevice()

        XCTAssertEqual(model.phase, .pairing)
        XCTAssertNil(tokens.token)
        XCTAssertNil(store.device)
        XCTAssertEqual(store.serverURL, "http://127.0.0.1:8000")
        XCTAssertNil(model.today)
        XCTAssertNil(model.pairingError)
    }

    // MARK: - Relayed watch execution

    private func cachedPlan(expiresAt: String = "2099-01-01T00:00:00Z") -> CachedIssuedPlan {
        CachedIssuedPlan(
            issuedPlanId: "plan-1",
            executionId: "exec-1",
            forDate: "2026-11-25",
            sessionType: "squat",
            expiresAt: expiresAt,
            plan: PrescriptionPlan(
                forDate: "2026-11-25",
                sessionType: "squat",
                sessionLabel: "Squat",
                items: [
                    PrescriptionItem(
                        orderIndex: 0,
                        exerciseId: "competition_squat",
                        sets: 3,
                        repsLow: 5,
                        repsHigh: 5,
                        loadKg: 140,
                        loadBasis: "external",
                        rirTarget: 2,
                        effortModel: "rir",
                        refs: nil,
                        restS: 180,
                        essential: true
                    )
                ],
                warnings: nil,
                issues: nil
            )
        )
    }

    private func sendRelay(
        _ operation: WatchRelayOperation,
        model: AppModel,
        workoutId: String? = nil,
        issuedPlanId: String? = nil,
        idempotencyKey: String? = nil,
        payload: Data? = nil
    ) async throws -> WatchRelayResponse {
        let request = WatchRelayRequest(
            operation: operation,
            baseURL: "http://127.0.0.1:8000",
            token: "watch-token",
            deviceID: "watch-1",
            workoutId: workoutId,
            issuedPlanId: issuedPlanId,
            idempotencyKey: idempotencyKey,
            payload: payload
        )
        let encoded = try XCTUnwrap(WatchRelayCoding.encodeRequest(request))
        let replied = expectation(description: "relay \(operation.rawValue)")
        var response: WatchRelayResponse?
        model.watchPairing.watchConnectivityDidReceiveMessage(
            ["kind": "relay", "request": encoded]
        ) { dictionary in
            response = (dictionary["response"] as? String)
                .flatMap(WatchRelayCoding.decodeResponse)
            replied.fulfill()
        }
        await fulfillment(of: [replied], timeout: 5)
        let value = try XCTUnwrap(response)
        XCTAssertTrue(value.ok)
        return value
    }

    func testPlanStateNoneClearsTheCachedPlan() throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PairedStore(defaults: defaults)
        let captureURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("app-model-plan-cache-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: captureURL) }
        let capture = OfflineCaptureStore(fileURL: captureURL)
        _ = try capture.setCachedPlan(cachedPlan())
        let model = AppModel(
            client: IOSAPIClient(transport: StubTransport { _ in (500, Data()) }),
            tokens: InMemoryTokenStore(),
            store: store,
            offlineStore: capture
        )
        guard case .issued = model.prescriptionState else {
            return XCTFail("the cached plan should be previewable at launch")
        }

        model.applyPlanState(.none)

        guard case .idle = model.prescriptionState else {
            return XCTFail("a consumed plan must not stay startable")
        }
        XCTAssertNil(try capture.load().cachedPlan)
    }

    /// #42 item 12: the server's retry_after_ms is a floor on the poll interval — honoured
    /// when longer than the cadence, never a speedup, and clamped when absurd.
    func testPlanPollIntervalHonoursServerRetryAfterAsAFloor() {
        XCTAssertEqual(AppModel.planPollIntervalMs(elapsedSeconds: 0), 1_000)
        XCTAssertEqual(
            AppModel.planPollIntervalMs(elapsedSeconds: 0, retryAfterMs: 2_000), 2_000
        )
        XCTAssertEqual(
            AppModel.planPollIntervalMs(elapsedSeconds: 30, retryAfterMs: 500), 2_000,
            "a shorter server hint must not speed polling past the cadence"
        )
        XCTAssertEqual(
            AppModel.planPollIntervalMs(elapsedSeconds: 30, retryAfterMs: 0), 2_000
        )
        XCTAssertEqual(
            AppModel.planPollIntervalMs(elapsedSeconds: 30, retryAfterMs: -5), 2_000
        )
        XCTAssertEqual(
            AppModel.planPollIntervalMs(elapsedSeconds: 30, retryAfterMs: 600_000), 30_000,
            "an absurd server hint is clamped"
        )
        XCTAssertEqual(AppModel.planPollIntervalMs(elapsedSeconds: 400), 10_000)
    }

    func testRelayedStartAndFinishClearThePhonePlan() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PairedStore(defaults: defaults)
        store.serverURL = "http://127.0.0.1:8000"
        store.homeServerURL = "http://127.0.0.1:8000"
        store.device = PairingDevice(deviceID: "device-1", label: "iPhone")
        store.watchLink = PairedWatch(
            deviceID: "watch-1",
            label: "Apple Watch",
            epoch: 1,
            ackEpoch: 1,
            configVersion: 1,
            revoked: false,
            lastAckAt: nil,
            homeBaseURL: "http://127.0.0.1:8000"
        )
        let captureURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("app-model-relay-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: captureURL) }
        let capture = OfflineCaptureStore(fileURL: captureURL)
        _ = try capture.setCachedPlan(cachedPlan())
        let connectivity = RecordingWatchConnectivity()
        var finished = false
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(Fixtures.today.utf8))
            case "/api/ios/v1/plans/current":
                return finished
                    ? (200, Data(#"{"status":"none"}"#.utf8))
                    : (200, Data(Fixtures.plansReady.utf8))
            case "/api/ios/v1/workouts":
                return (200, Data(Fixtures.workoutInProgress.utf8))
            case "/api/ios/v1/workouts/workout-1/complete":
                return (200, Data(Fixtures.workoutCompleted.utf8))
            case "/api/ios/v1/history":
                return (200, Data(Fixtures.history.utf8))
            default:
                return (404, Data())
            }
        }
        let model = AppModel(
            client: IOSAPIClient(transport: transport),
            tokens: InMemoryTokenStore(token: "token-abc"),
            store: store,
            offlineStore: capture,
            watchConnectivity: connectivity
        )
        await model.onLaunch()
        guard case .issued = model.prescriptionState else {
            return XCTFail("the ready plan should be previewable")
        }

        _ = try await sendRelay(
            .start,
            model: model,
            issuedPlanId: "plan-1",
            idempotencyKey: "start-1"
        )
        XCTAssertEqual(model.activeWorkout?.workoutId, "workout-1")
        guard case .idle = model.prescriptionState else {
            return XCTFail("the started plan must leave the start surface")
        }
        XCTAssertNil(try capture.load().cachedPlan)

        finished = true
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let finishBody = CompleteWorkoutRequest(
            sessionRpe: 7,
            notRecorded: false,
            durationMin: nil,
            notes: nil,
            endedAt: "2026-11-07T17:00:00+00:00"
        )
        _ = try await sendRelay(
            .finish,
            model: model,
            workoutId: "workout-1",
            idempotencyKey: "finish-1",
            payload: try encoder.encode(finishBody)
        )
        XCTAssertNil(model.activeWorkout)
        guard case .idle = model.prescriptionState else {
            return XCTFail("a finished watch session must not leave a plan")
        }
        XCTAssertNil(try capture.load().cachedPlan)
    }

    func testApplyPlanStateMapsNoSessionAvailableWithReasons() throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(
            client: IOSAPIClient(transport: StubTransport { _ in (500, Data()) }),
            tokens: InMemoryTokenStore(),
            store: PairedStore(defaults: defaults)
        )
        let object: [String: Any] = [
            "status": "error",
            "issued_plan_id": "plan-1",
            "for_date": "2026-12-05",
            "error": [
                "code": "no_session_available",
                "message": "no session type is available on 2026-12-05",
                "reasons": [
                    "squat": "slot 'bench_support': no automatically eligible candidate",
                ],
                "suggestions": [
                    "request a minimum session with an explicit session type",
                ],
            ],
        ]
        let data = try JSONSerialization.data(withJSONObject: object)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let state = try decoder.decode(PlansStateResponse.self, from: data)

        model.applyPlanState(state)

        guard case .noSessionAvailable(let availability) = model.prescriptionState else {
            return XCTFail("the async error must reach the no-session state")
        }
        XCTAssertEqual(availability.message, "no session type is available on 2026-12-05")
        XCTAssertEqual(
            availability.reasons["squat"],
            "slot 'bench_support': no automatically eligible candidate"
        )
        XCTAssertEqual(
            availability.suggestions,
            ["request a minimum session with an explicit session type"]
        )
    }

    func testApplyPlanStateKeepsGenericErrorsAsFailures() throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(
            client: IOSAPIClient(transport: StubTransport { _ in (500, Data()) }),
            tokens: InMemoryTokenStore(),
            store: PairedStore(defaults: defaults)
        )
        let object: [String: Any] = [
            "status": "error",
            "error": ["code": "build_failed", "message": "the plan could not be built"],
        ]
        let data = try JSONSerialization.data(withJSONObject: object)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase

        model.applyPlanState(try decoder.decode(PlansStateResponse.self, from: data))

        guard case .failed(let message) = model.prescriptionState else {
            return XCTFail("a generic failure must stay a plain failure")
        }
        XCTAssertEqual(message, "the plan could not be built")
    }
}

@MainActor
private final class RecordingWatchConnectivity: WatchConnectivitySession {
    weak var delegate: WatchConnectivitySessionDelegate?
    var isSupported = true
    var isPaired = true
    var isWatchAppInstalled = true
    var isReachable = true
    var activationState: WCSessionActivationState = .activated
    var receivedApplicationContext: [String: Any] = [:]
    private(set) var updates: [[String: Any]] = []
    private(set) var userInfos: [[String: Any]] = []
    private(set) var fileTransfers: [(URL, [String: Any])] = []

    func activate() {}
    func updateApplicationContext(_ context: [String: Any]) throws {
        updates.append(context)
    }
    func transferUserInfo(_ userInfo: [String: Any]) {
        userInfos.append(userInfo)
    }

    func transferFile(_ fileURL: URL, metadata: [String: Any]) {
        fileTransfers.append((fileURL, metadata))
    }

    func sendMessage(
        _ message: [String: Any],
        replyHandler: (([String: Any]) -> Void)?,
        errorHandler: ((Error) -> Void)?
    ) {
        replyHandler?([
            "kind": "spike_reply",
            "request_id": message["request_id"] as? String ?? "",
        ])
    }
}

    @MainActor
    private func watchTransport() -> StubTransport {
        StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/pair":
                return (200, Data(Fixtures.pair.utf8))
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrap.utf8))
            case "/api/ios/v1/today":
                return (200, Data(Fixtures.today.utf8))
            case "/api/ios/v1/devices/watch":
                return (201, Data("{\n  \"device\": {\n    \"device_id\": \"watch-1\",\n    \"label\": \"Apple Watch\",\n    \"kind\": \"watch\",\n    \"parent_device_id\": \"device-1\",\n    \"credential_epoch\": 1\n  },\n  \"token\": \"watch-token\",\n  \"created_at\": \"2026-11-10T20:00:00+00:00\",\n  \"replaced_device_id\": null\n}".utf8))
            default:
                return (404, Data())
            }
        }
    }

    @MainActor
    private func preparePhonePairing(_ model: AppModel) {
        model.serverURLText = "http://127.0.0.1:8000/"
        model.pairingCodeText = "1234 5678"
        model.pairingLabelText = "Gym iPhone"
    }

@MainActor
private func executionChangeModel(
    transport: HTTPTransport,
    journal: MutationJournal? = nil,
    connectivity: WatchConnectivitySession? = nil
) -> (AppModel, String) {
    let suite = "com.georgesdibpersonalteam.StrengthApp.tests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    let store = PairedStore(defaults: defaults)
    store.serverURL = "http://127.0.0.1:8000"
    store.device = PairingDevice(deviceID: "device-1", label: "iPhone")
    let tokens = InMemoryTokenStore(token: "token-abc")
    let capture = OfflineCaptureStore(fileURL: FileManager.default.temporaryDirectory
        .appendingPathComponent("execution-change-capture-\(UUID().uuidString).json"))
    let model = AppModel(
        client: IOSAPIClient(transport: transport, journal: journal),
        tokens: tokens,
        store: store,
        offlineStore: capture,
        watchConnectivity: connectivity
    )
    return (model, suite)
}

private let executionChangeResponse = #"{"execution":{"workout_id":"workout-1","watermark":1,"substitutions":[{"event_id":1,"kind":"substitution","plan_item_index":0,"exercise_id":"bench_press","reps_low":3,"reps_high":5,"rir_target":2,"prefill_load_kg":null}],"additions":[]}}"#

private func executionChangeToday(staleSet: Bool = false) -> String {
    var workout = Fixtures.watchOwnedWorkout.replacingOccurrences(
        of: "\"status\": \"in_progress\",",
        with: "\"status\": \"in_progress\", \"plan_revision\": 1,"
    )
    if staleSet {
        workout = workout.replacingOccurrences(
            of: "\"sets\": [],",
            with: "\"sets\": [{\"set_id\": 1, \"exercise_id\": \"competition_squat\", \"set_index\": 1, \"load_kg\": 140.0, \"reps\": 3, \"rir\": 2, \"source\": \"device\"}],"
        )
    }
    return #"{"date":"2026-11-07","active_workout":"# + workout + "}"
}

private func pendingExecutionChange() -> PendingMutation {
    PendingMutation(
        operationId: "change-1",
        deviceId: "device-1",
        serverURL: "http://127.0.0.1:8000",
        kind: .executionChange,
        targetId: "workout-1",
        path: "api/ios/v1/workouts/workout-1/execution",
        bodyData: Data(#"{"event_id":"change-1","change":"substitution","plan_item_index":0,"exercise_id":"bench_press","prefill_requested":false}"#.utf8),
        createdAt: Date(),
        state: .pending
    )
}
