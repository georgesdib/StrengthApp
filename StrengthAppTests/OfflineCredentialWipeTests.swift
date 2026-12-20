import XCTest

@testable import StrengthApp
import StrengthCore

/// Credential-wipe preservation, 403 permission handling, session-less capture and ownership
/// quarantine (issue #13).
@MainActor
final class OfflineCredentialWipeTests: XCTestCase {
    private func makeDefaults() -> (UserDefaults, String) {
        let suite = "com.georgesdibpersonalteam.StrengthApp.credential-wipe.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    private func workout() -> WorkoutDetail {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try! decoder.decode(
            WorkoutDetail.self, from: Data(Fixtures.workoutInProgress.utf8)
        )
    }

    private func addSetOperation(id: String = "op-add") -> OfflineOperation {
        OfflineOperation(
            operationId: id,
            workoutId: workout().workoutId,
            body: .addSet(AddSetRequest(
                exerciseId: "competition_squat",
                loadKg: 140,
                reps: 3,
                rir: 2,
                velocityMps: nil,
                setIndex: 1,
                planItemIndex: 0,
                originDeviceId: "device-1"
            )),
            createdAt: Date(),
            deviceId: "device-1"
        )
    }

    private func captureStore() -> (OfflineCaptureStore, URL) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("credential-wipe-\(UUID().uuidString).json")
        return (OfflineCaptureStore(fileURL: url), url)
    }

    private func journalStore() -> (MutationJournal, URL) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("credential-wipe-journal-\(UUID().uuidString).json")
        return (MutationJournal(fileURL: url), url)
    }

    private func seedCapture(
        _ store: OfflineCaptureStore,
        serverId: String = "server-1",
        pairingDeviceId: String = "device-1",
        withWorkout: Bool = true,
        withCachedPlan: Bool = false
    ) throws {
        let cached = withCachedPlan ? CachedIssuedPlan(
            issuedPlanId: "plan-1",
            executionId: "workout-1",
            forDate: "2026-11-07",
            sessionType: "squat",
            expiresAt: "2099-01-01T00:00:00+00:00",
            plan: workout().plan!
        ) : nil
        _ = try store.perform { capture in
            capture.serverId = serverId
            capture.pairingDeviceId = pairingDeviceId
            capture.activeWorkout = withWorkout ? self.workout() : nil
            capture.operations = withWorkout ? [self.addSetOperation()] : []
            capture.cachedPlan = cached
        }
    }

    private func seedJournal(
        _ journal: MutationJournal,
        deviceId: String = "device-1",
        serverURL: String = "http://127.0.0.1:8000"
    ) throws {
        try journal.record(PendingMutation(
            operationId: "journal-op",
            deviceId: deviceId,
            serverURL: serverURL,
            kind: .addSet,
            targetId: workout().workoutId,
            path: "/api/ios/v1/workouts/\(workout().workoutId)/sets",
            bodyData: Data("{}".utf8),
            createdAt: Date()
        ))
    }

    func test401ReadPreservesCaptureOutboxAndJournal() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PairedStore(defaults: defaults)
        store.serverURL = "http://127.0.0.1:8000"
        store.serverId = "server-1"
        store.device = PairingDevice(deviceID: "device-1", label: "iPhone")
        let (capture, captureURL) = captureStore()
        defer { try? FileManager.default.removeItem(at: captureURL) }
        try seedCapture(capture)
        let (journal, journalURL) = journalStore()
        defer { try? FileManager.default.removeItem(at: journalURL) }
        try seedJournal(journal)
        let tokens = InMemoryTokenStore(token: "token-abc")
        let transport = StubTransport { _ in (401, Data()) }
        let model = AppModel(
            client: IOSAPIClient(transport: transport, journal: journal),
            tokens: tokens,
            store: store,
            offlineStore: capture
        )

        await model.onLaunch()

        XCTAssertEqual(model.phase, .pairing)
        XCTAssertNil(tokens.token)
        XCTAssertEqual(try capture.load().operations.map(\.operationId), ["op-add"])
        XCTAssertNotNil(try capture.load().activeWorkout)
        XCTAssertEqual(journal.preservedCount(serverId: "server-1"), 1)
        XCTAssertEqual(
            journal.all(
                for: "device-1",
                serverURL: "http://127.0.0.1:8000",
                preservedServerId: "server-1"
            ).map(\.operationId),
            ["journal-op"]
        )
    }

    func test403ReadKeepsCredentialsAndCapturedWork() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PairedStore(defaults: defaults)
        store.serverURL = "http://127.0.0.1:8000"
        store.serverId = "server-1"
        store.device = PairingDevice(deviceID: "device-1", label: "iPhone")
        let (capture, captureURL) = captureStore()
        defer { try? FileManager.default.removeItem(at: captureURL) }
        try seedCapture(capture)
        let (journal, journalURL) = journalStore()
        defer { try? FileManager.default.removeItem(at: journalURL) }
        try seedJournal(journal)
        let tokens = InMemoryTokenStore(token: "token-abc")
        let transport = StubTransport { _ in
            (403, Data(#"{"error":"permission denied","code":"forbidden"}"#.utf8))
        }
        let model = AppModel(
            client: IOSAPIClient(transport: transport, journal: journal),
            tokens: tokens,
            store: store,
            offlineStore: capture
        )

        await model.onLaunch()

        XCTAssertEqual(model.phase, .paired)
        XCTAssertEqual(tokens.token, "token-abc")
        XCTAssertEqual(store.device?.deviceID, "device-1")
        XCTAssertEqual(try capture.load().operations.map(\.operationId), ["op-add"])
        XCTAssertEqual(journal.preservedCount(serverId: "server-1"), 0)
        XCTAssertEqual(
            journal.all(
                for: "device-1",
                serverURL: "http://127.0.0.1:8000"
            ).map(\.operationId),
            ["journal-op"]
        )
        XCTAssertTrue(model.errorMessage?.contains("permission denied") == true)
    }

    /// A coded device_revoked 403 is credential death, not an ordinary permission refusal: the
    /// pairing is forgotten through the same preservation path while captured work stays intact.
    func testDeviceRevoked403ReadForgetsThePairingAndPreservesWork() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PairedStore(defaults: defaults)
        store.serverURL = "http://127.0.0.1:8000"
        store.serverId = "server-1"
        store.device = PairingDevice(deviceID: "device-1", label: "iPhone")
        let (capture, captureURL) = captureStore()
        defer { try? FileManager.default.removeItem(at: captureURL) }
        try seedCapture(capture)
        let (journal, journalURL) = journalStore()
        defer { try? FileManager.default.removeItem(at: journalURL) }
        try seedJournal(journal)
        let tokens = InMemoryTokenStore(token: "token-abc")
        let transport = StubTransport { _ in
            (403, Data(#"{"error":"device revoked","code":"device_revoked"}"#.utf8))
        }
        let model = AppModel(
            client: IOSAPIClient(transport: transport, journal: journal),
            tokens: tokens,
            store: store,
            offlineStore: capture
        )

        await model.onLaunch()

        XCTAssertEqual(model.phase, .pairing)
        XCTAssertNil(tokens.token)
        XCTAssertNil(store.device)
        XCTAssertEqual(
            model.pairingError, APIError.unauthorized.errorDescription
        )
        XCTAssertEqual(try capture.load().operations.map(\.operationId), ["op-add"])
        XCTAssertNotNil(try capture.load().activeWorkout)
        XCTAssertEqual(journal.preservedCount(serverId: "server-1"), 1)
    }

    /// A mutation returning 401 wipes the pairing through the coordinator while keeping the
    /// capture and journal, and leaves no stuck saving state or stale mutation error.
    func testMutation401ForgetsThePairingAndPreservesWork() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PairedStore(defaults: defaults)
        store.serverURL = "http://127.0.0.1:8000"
        store.serverId = "server-1"
        store.device = PairingDevice(deviceID: "device-1", label: "iPhone")
        let (capture, captureURL) = captureStore()
        defer { try? FileManager.default.removeItem(at: captureURL) }
        try seedCapture(capture)
        let (journal, journalURL) = journalStore()
        defer { try? FileManager.default.removeItem(at: journalURL) }
        let tokens = InMemoryTokenStore(token: "token-abc")
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap", "/api/ios/v1/today":
                return (200, Data(Fixtures.bootstrap.utf8))
            case "/api/ios/v1/illness":
                return (401, Data())
            default:
                return (404, Data())
            }
        }
        let model = AppModel(
            client: IOSAPIClient(transport: transport, journal: journal),
            tokens: tokens,
            store: store,
            offlineStore: capture
        )
        await model.onLaunch()
        XCTAssertEqual(model.phase, .paired)

        // Seed the preserved journal after launch so the tested mutation is not gated by the
        // recovery replay of an unrelated pending entry.
        try seedJournal(journal)

        await model.recordIllness("start", idempotencyKey: "illness-401")

        XCTAssertEqual(model.phase, .pairing)
        XCTAssertNil(tokens.token)
        XCTAssertNil(store.device)
        XCTAssertEqual(model.pairingError, APIError.unauthorized.errorDescription)
        XCTAssertNil(model.mutationError)
        XCTAssertFalse(model.isSaving)
        XCTAssertEqual(try capture.load().operations.map(\.operationId), ["op-add"])
        XCTAssertNotNil(model.activeWorkout)
        // The pre-existing journal entry and the just-attempted illness request are both kept.
        XCTAssertEqual(journal.preservedCount(serverId: "server-1"), 2)
    }

    /// A mutation returning 403 is a permission failure: the pairing and captured work stay,
    /// the server message is shown, and no journal entry is preserved.
    func testMutation403KeepsThePairingAndReportsPermission() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PairedStore(defaults: defaults)
        store.serverURL = "http://127.0.0.1:8000"
        store.serverId = "server-1"
        store.device = PairingDevice(deviceID: "device-1", label: "iPhone")
        let (capture, captureURL) = captureStore()
        defer { try? FileManager.default.removeItem(at: captureURL) }
        try seedCapture(capture)
        let (journal, journalURL) = journalStore()
        defer { try? FileManager.default.removeItem(at: journalURL) }
        let tokens = InMemoryTokenStore(token: "token-abc")
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap", "/api/ios/v1/today":
                return (200, Data(Fixtures.bootstrap.utf8))
            case "/api/ios/v1/illness":
                return (403, Data(#"{"error":"permission denied","code":"forbidden"}"#.utf8))
            default:
                return (404, Data())
            }
        }
        let model = AppModel(
            client: IOSAPIClient(transport: transport, journal: journal),
            tokens: tokens,
            store: store,
            offlineStore: capture
        )
        await model.onLaunch()
        XCTAssertEqual(model.phase, .paired)

        try seedJournal(journal)

        await model.recordIllness("start", idempotencyKey: "illness-403")

        XCTAssertEqual(model.phase, .paired)
        XCTAssertEqual(tokens.token, "token-abc")
        XCTAssertEqual(store.device?.deviceID, "device-1")
        XCTAssertNil(model.pairingError)
        XCTAssertTrue(model.mutationError?.contains("permission denied") == true)
        XCTAssertFalse(model.isSaving)
        XCTAssertEqual(try capture.load().operations.map(\.operationId), ["op-add"])
        XCTAssertEqual(journal.preservedCount(serverId: "server-1"), 0)
    }
    /// The watch relay's 401 callback reaches the coordinator moved in #27 and preserves work.
    func testWatchAuthenticationFailureCallbackForgetsAndPreservesWork() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PairedStore(defaults: defaults)
        store.serverURL = "http://127.0.0.1:8000"
        store.serverId = "server-1"
        store.device = PairingDevice(deviceID: "device-1", label: "iPhone")
        let (capture, captureURL) = captureStore()
        defer { try? FileManager.default.removeItem(at: captureURL) }
        try seedCapture(capture)
        let (journal, journalURL) = journalStore()
        defer { try? FileManager.default.removeItem(at: journalURL) }
        try seedJournal(journal)
        let tokens = InMemoryTokenStore(token: "token-abc")
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap", "/api/ios/v1/today":
                return (200, Data(Fixtures.bootstrap.utf8))
            default:
                return (404, Data())
            }
        }
        let model = AppModel(
            client: IOSAPIClient(transport: transport, journal: journal),
            tokens: tokens,
            store: store,
            offlineStore: capture
        )
        await model.onLaunch()
        XCTAssertEqual(model.phase, .paired)

        // Seed the journal after launch so the paired launch does not replay it away before
        // the watch callback triggers the forget under test.
        try seedJournal(journal)
        model.watchPairing.onAuthenticationFailure?("The Apple Watch relay was refused.")

        XCTAssertEqual(model.phase, .pairing)
        XCTAssertNil(tokens.token)
        XCTAssertNil(store.device)
        XCTAssertEqual(model.pairingError, "The Apple Watch relay was refused.")
        XCTAssertEqual(try capture.load().operations.map(\.operationId), ["op-add"])
        XCTAssertNotNil(model.activeWorkout)
        XCTAssertEqual(journal.preservedCount(serverId: "server-1"), 1)
    }

    /// A direct exercise-catalogue 401 uses the coordinator's 401-only policy and preserves work.
    func testExerciseCatalogue401ForgetsAndPreservesWork() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PairedStore(defaults: defaults)
        store.serverURL = "http://127.0.0.1:8000"
        store.serverId = "server-1"
        store.device = PairingDevice(deviceID: "device-1", label: "iPhone")
        let (capture, captureURL) = captureStore()
        defer { try? FileManager.default.removeItem(at: captureURL) }
        try seedCapture(capture)
        let (journal, journalURL) = journalStore()
        defer { try? FileManager.default.removeItem(at: journalURL) }
        try seedJournal(journal)
        let tokens = InMemoryTokenStore(token: "token-abc")
        var exercisesUnauthorized = false
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap", "/api/ios/v1/today":
                return (200, Data(Fixtures.bootstrap.utf8))
            case "/api/ios/v1/exercises":
                return exercisesUnauthorized ? (401, Data()) : (404, Data())
            default:
                return (404, Data())
            }
        }
        let model = AppModel(
            client: IOSAPIClient(transport: transport, journal: journal),
            tokens: tokens,
            store: store,
            offlineStore: capture
        )
        await model.onLaunch()
        XCTAssertEqual(model.phase, .paired)
        // Seed the journal after launch so the paired launch does not replay it away before
        // the catalogue read triggers the forget under test.
        try seedJournal(journal)
        exercisesUnauthorized = true

        await model.loadExerciseCatalogue(force: true)

        XCTAssertEqual(model.phase, .pairing)
        XCTAssertNil(tokens.token)
        XCTAssertNil(store.device)
        XCTAssertEqual(model.pairingError, APIError.unauthorized.errorDescription)
        XCTAssertNil(model.exerciseCatalogueError)
        XCTAssertEqual(try capture.load().operations.map(\.operationId), ["op-add"])
        XCTAssertNotNil(model.activeWorkout)
        XCTAssertEqual(journal.preservedCount(serverId: "server-1"), 1)
    }

    func testSessionlessCaptureStartsFromCachedPlanAndContinues() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PairedStore(defaults: defaults)
        store.serverURL = "http://127.0.0.1:8000"
        store.serverId = "server-1"
        let (capture, captureURL) = captureStore()
        defer { try? FileManager.default.removeItem(at: captureURL) }
        try seedCapture(capture, withWorkout: false, withCachedPlan: true)
        let transport = StubTransport { _ in (500, Data()) }
        let model = AppModel(
            client: IOSAPIClient(transport: transport),
            tokens: InMemoryTokenStore(),
            store: store,
            offlineStore: capture
        )

        await model.onLaunch()

        XCTAssertEqual(model.phase, .pairing)
        XCTAssertTrue(model.hasAnyPreservedCaptureWork)
        XCTAssertTrue(model.hasValidCachedPlan)
        let started = await model.startWorkout(idempotencyKey: "start-1")
        XCTAssertTrue(started)
        XCTAssertNotNil(model.activeWorkout)
        XCTAssertEqual(
            try capture.load().operations.first(where: { $0.kind == .start })?.deviceId,
            "device-1"
        )
        let added = await model.addSet(
            AddSetRequest(
                exerciseId: "competition_squat",
                loadKg: 140,
                reps: 3,
                rir: 2,
                velocityMps: nil,
                setIndex: 1,
                planItemIndex: 0
            ),
            idempotencyKey: "set-1"
        )
        XCTAssertTrue(added)
        let saved = try capture.load()
        XCTAssertEqual(saved.operations.map(\.kind), [.start, .addSet])
        XCTAssertEqual(saved.operations.last?.deviceId, "device-1")
        XCTAssertEqual(saved.pairingDeviceId, "device-1")
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testForgetPreservesWorkAndDifferentServerQuarantinesIt() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PairedStore(defaults: defaults)
        store.serverURL = "http://127.0.0.1:8000"
        store.serverId = "server-1"
        store.device = PairingDevice(deviceID: "device-1", label: "iPhone")
        let (capture, captureURL) = captureStore()
        defer { try? FileManager.default.removeItem(at: captureURL) }
        try seedCapture(capture)
        let (journal, journalURL) = journalStore()
        defer { try? FileManager.default.removeItem(at: journalURL) }
        try seedJournal(journal)
        let tokens = InMemoryTokenStore(token: "token-abc")
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap", "/api/ios/v1/today":
                return (200, Data(Fixtures.bootstrap.utf8))
            case "/api/ios/v1/workouts/workout-1/sets":
                // A transient failure keeps the journal entry until the forget assertion.
                return (503, Data())
            default:
                return (404, Data())
            }
        }
        let model = AppModel(
            client: IOSAPIClient(transport: transport, journal: journal),
            tokens: tokens,
            store: store,
            offlineStore: capture
        )
        await model.onLaunch()

        model.forgetDevice()

        XCTAssertEqual(model.phase, .pairing)
        XCTAssertNil(tokens.token)
        XCTAssertNil(store.device)
        XCTAssertEqual(try capture.load().operations.map(\.operationId), ["op-add"])
        XCTAssertNotNil(model.activeWorkout)
        XCTAssertEqual(journal.preservedCount(serverId: "server-1"), 1)

        let continued = await model.addSet(
            AddSetRequest(
                exerciseId: "competition_squat",
                loadKg: 142.5,
                reps: 3,
                rir: 2,
                velocityMps: nil,
                setIndex: 2,
                planItemIndex: 0
            ),
            idempotencyKey: "offline-continue"
        )
        XCTAssertTrue(continued, "preserved active work can continue without a session")
        XCTAssertEqual(try capture.load().operations.count, 2)

        // Pointing the pairing at a different server keeps the work quarantined and never
        // replays it. Explicit discard is the only deletion path.
        store.serverId = "server-2"
        let relaunched = AppModel(
            client: IOSAPIClient(transport: transport, journal: journal),
            tokens: InMemoryTokenStore(token: "token-2"),
            store: store,
            offlineStore: capture
        )
        await relaunched.onLaunch()

        XCTAssertTrue(relaunched.isOfflineCaptureQuarantined)
        let before = transport.requests.count
        await relaunched.syncOfflineCapture()
        XCTAssertEqual(transport.requests.count, before)
        XCTAssertTrue(try capture.load().operations.contains { $0.operationId == "op-add" })

        let discarded = await relaunched.discardAllOfflineCapture()
        XCTAssertTrue(discarded)
        XCTAssertTrue(try capture.load().operations.isEmpty)
        XCTAssertNil(try capture.load().activeWorkout)
        XCTAssertEqual(journal.preservedCount(serverId: "server-1"), 0)
    }

    func testPreservedJournalReplaysWithHeaderOnSameServerOnly() async throws {
        let (journal, journalURL) = journalStore()
        defer { try? FileManager.default.removeItem(at: journalURL) }
        let oldSession = IOSSession(
            baseURL: URL(string: "http://127.0.0.1:8000")!,
            token: "old",
            deviceID: "device-1"
        )
        let newSession = IOSSession(
            baseURL: URL(string: "http://127.0.0.1:8000")!,
            token: "new",
            deviceID: "device-2"
        )
        var failWith401 = true
        let transport = StubTransport { request in
            if failWith401 { return (401, Data()) }
            XCTAssertEqual(
                request.value(forHTTPHeaderField: "X-Preserved-Pairing"),
                "device-1"
            )
            return (200, Data(Fixtures.workoutInProgress.utf8))
        }
        let client = IOSAPIClient(transport: transport, journal: journal)
        do {
            _ = try await client.startWorkout(
                issuedPlanId: "plan-1",
                session: oldSession,
                idempotencyKey: "preserved-op"
            )
            XCTFail("expected the first request to fail with 401")
        } catch is APIError {
            // The journal entry must survive the credential failure.
        }
        XCTAssertEqual(
            client.pendingMutations(for: oldSession).map(\.operationId),
            ["preserved-op"]
        )
        client.preserveJournal(for: oldSession, serverId: "server-1")
        XCTAssertTrue(client.pendingMutations(for: newSession, preservedServerId: "server-1")
            .contains(where: { $0.operationId == "preserved-op" }))
        XCTAssertTrue(client.pendingMutations(for: newSession, preservedServerId: "server-2").isEmpty)
        failWith401 = false
        let entry = try XCTUnwrap(
            client.pendingMutations(for: newSession, preservedServerId: "server-1").first
        )
        let _: WorkoutDetail = try await client.replay(
            entry, session: newSession, preservedServerId: "server-1"
        )
        XCTAssertTrue(client.pendingMutations(for: newSession, preservedServerId: "server-1").isEmpty)
    }

    func testPreservedJournalEntryDoesNotExpire() {
        let old = Date().addingTimeInterval(-60 * 24 * 60 * 60)
        let entry = PendingMutation(
            operationId: "old-op",
            deviceId: "device-1",
            serverURL: "http://127.0.0.1:8000",
            kind: .addSet,
            targetId: "workout-1",
            path: "/sets",
            bodyData: Data("{}".utf8),
            createdAt: old,
            preserved: true,
            preservedPairingDeviceId: "device-1"
        )
        XCTAssertTrue(entry.isReplayable)
        let unpreserved = PendingMutation(
            operationId: "old-op-2",
            deviceId: "device-1",
            serverURL: "http://127.0.0.1:8000",
            kind: .addSet,
            targetId: "workout-1",
            path: "/sets",
            bodyData: Data("{}".utf8),
            createdAt: old
        )
        XCTAssertFalse(unpreserved.isReplayable)
    }
}
