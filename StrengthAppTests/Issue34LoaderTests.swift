import XCTest

@testable import StrengthApp
import StrengthCore

/// Loader concurrency and session-scope regressions (issue #34 item 10).
@MainActor
final class Issue34LoaderTests: XCTestCase {
    private func makeModel(
        transport: HTTPTransport
    ) -> (model: AppModel, defaults: UserDefaults, suite: String, offlineURL: URL) {
        let suite = "Issue34LoaderTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let store = PairedStore(defaults: defaults)
        store.serverURL = "http://127.0.0.1:8000"
        store.homeServerURL = "http://127.0.0.1:8000"
        store.serverId = "server-test"
        store.device = PairingDevice(deviceID: "device-1", label: "iPhone")
        let offlineURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("issue34-loaders-\(UUID().uuidString).json")
        let model = AppModel(
            client: IOSAPIClient(transport: transport),
            tokens: InMemoryTokenStore(token: "token-abc"),
            store: store,
            healthKitDefaults: defaults,
            offlineStore: OfflineCaptureStore(fileURL: offlineURL),
            phoneHealthKitWriter: FakePhoneHealthKitWorkoutWriter()
        )
        return (model, defaults, suite, offlineURL)
    }

    private func cleanup(_ fixture: (model: AppModel, defaults: UserDefaults, suite: String, offlineURL: URL)) {
        fixture.defaults.removePersistentDomain(forName: fixture.suite)
        try? FileManager.default.removeItem(at: fixture.offlineURL)
    }

    func testExerciseDetailForTheNextExerciseIsNotDroppedBehindASlowLoad() async throws {
        let gate = TestGate()
        let arrived = LoaderSignal()
        let transport = AsyncStubTransport { request in
            if let base = baseLoaderResponse(request) { return base }
            switch request.url?.path {
            case "/api/ios/v1/exercises/a":
                await arrived.signal()
                await gate.wait()
                return (200, Data(detailJSON("a").utf8))
            case "/api/ios/v1/exercises/b":
                return (200, Data(detailJSON("b").utf8))
            default:
                return (404, Data())
            }
        }
        let fixture = makeModel(transport: transport)
        defer { cleanup(fixture) }
        await fixture.model.onLaunch()

        let slow = Task { await fixture.model.loadExerciseDetail(exerciseId: "a") }
        await arrived.wait()
        await fixture.model.loadExerciseDetail(exerciseId: "b")
        XCTAssertEqual(fixture.model.exerciseDetail?.exercise.id, "b")
        XCTAssertFalse(fixture.model.isLoadingExerciseDetail)

        await gate.openGate()
        await slow.value
        XCTAssertEqual(fixture.model.exerciseDetail?.exercise.id, "b")
        XCTAssertFalse(fixture.model.isLoadingExerciseDetail)
        XCTAssertNil(fixture.model.exerciseDetailError)
    }

    func testProgressWindowChangeDuringLoadWins() async throws {
        let gate = TestGate()
        let arrived = LoaderSignal()
        let transport = AsyncStubTransport { request in
            if let base = baseLoaderResponse(request) { return base }
            guard let url = request.url, url.path == "/api/ios/v1/progress" else { return (404, Data()) }
            let weeks = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "weeks" })?.value
            if weeks == "8" {
                await arrived.signal()
                await gate.wait()
                return (200, Data(progressJSON(sessions: 8).utf8))
            }
            return (200, Data(progressJSON(sessions: 4).utf8))
        }
        let fixture = makeModel(transport: transport)
        defer { cleanup(fixture) }
        await fixture.model.onLaunch()

        let slow = Task { await fixture.model.loadProgress(weeks: 8) }
        await arrived.wait()
        await fixture.model.loadProgress(weeks: 4)
        XCTAssertEqual(fixture.model.progress?.coverage.sessions, 4)
        XCTAssertFalse(fixture.model.isLoadingProgress)

        await gate.openGate()
        await slow.value
        XCTAssertEqual(fixture.model.progress?.coverage.sessions, 4)
        XCTAssertTrue(fixture.model.hasLoadedProgress)
    }

    func testHistoryRefreshDuringLoadWins() async throws {
        let gate = TestGate()
        let arrived = LoaderSignal()
        var calls = 0
        let transport = AsyncStubTransport { request in
            if let base = baseLoaderResponse(request) { return base }
            guard request.url?.path == "/api/ios/v1/history" else { return (404, Data()) }
            calls += 1
            if calls == 1 {
                await arrived.signal()
                await gate.wait()
                return (200, Data(historyJSON(sessionID: "old").utf8))
            }
            return (200, Data(historyJSON(sessionID: "new").utf8))
        }
        let fixture = makeModel(transport: transport)
        defer { cleanup(fixture) }
        await fixture.model.onLaunch()

        let slow = Task { await fixture.model.loadHistory(reset: true) }
        await arrived.wait()
        await fixture.model.loadHistory(reset: true)
        XCTAssertEqual(fixture.model.sessions.map(\.sessionId), ["new"])
        XCTAssertFalse(fixture.model.isLoadingHistory)

        await gate.openGate()
        await slow.value
        XCTAssertEqual(fixture.model.sessions.map(\.sessionId), ["new"])
    }

    func testStaleLoader401DoesNotUnpairANewerSession() async throws {
        let gate = TestGate()
        let arrived = LoaderSignal()
        let transport = AsyncStubTransport { request in
            if let base = baseLoaderResponse(request) { return base }
            guard request.url?.path == "/api/ios/v1/progress" else { return (404, Data()) }
            await arrived.signal()
            await gate.wait()
            return (401, Data(#"{"error":"unauthorized"}"#.utf8))
        }
        let fixture = makeModel(transport: transport)
        defer { cleanup(fixture) }
        await fixture.model.onLaunch()

        let stale = Task { await fixture.model.loadProgress(weeks: 8) }
        await arrived.wait()
        fixture.model.credentialSession = IOSSession(
            baseURL: URL(string: "http://127.0.0.1:8000")!,
            token: "new-token",
            deviceID: "device-1"
        )
        await gate.openGate()
        await stale.value

        XCTAssertEqual(fixture.model.phase, .paired)
        XCTAssertEqual(fixture.model.credentialSession?.token, "new-token")
    }

    func testCatalogueSessionChangeClearsLoadingAndStale401DoesNotUnpair() async throws {
        let gate = TestGate()
        let arrived = LoaderSignal()
        var calls = 0
        let transport = AsyncStubTransport { request in
            if let base = baseLoaderResponse(request) { return base }
            guard request.url?.path == "/api/ios/v1/exercises" else { return (404, Data()) }
            calls += 1
            if calls == 1 {
                await arrived.signal()
                await gate.wait()
                return (401, Data(#"{"error":"unauthorized"}"#.utf8))
            }
            return (200, Data(#"{"exercises":[{"id":"competition_squat","display":"Competition Squat","pattern":"squat"}]}"#.utf8))
        }
        let fixture = makeModel(transport: transport)
        defer { cleanup(fixture) }
        await fixture.model.onLaunch()

        let slow = Task { await fixture.model.loadExerciseCatalogue() }
        await arrived.wait()
        fixture.model.credentialSession = IOSSession(
            baseURL: URL(string: "http://127.0.0.1:8000")!,
            token: "new-token",
            deviceID: "device-1"
        )
        XCTAssertFalse(
            fixture.model.isLoadingExerciseCatalogue,
            "a session replacement must release the dropped load's flag"
        )
        await fixture.model.loadExerciseCatalogue()
        XCTAssertEqual(fixture.model.exerciseCatalogue.map(\.id), ["competition_squat"])
        XCTAssertFalse(fixture.model.isLoadingExerciseCatalogue)

        await gate.openGate()
        await slow.value

        XCTAssertEqual(fixture.model.phase, .paired)
        XCTAssertEqual(fixture.model.credentialSession?.token, "new-token")
        XCTAssertEqual(fixture.model.exerciseCatalogue.map(\.id), ["competition_squat"])
        XCTAssertNil(fixture.model.exerciseCatalogueError)
    }

    func testStaleLongevityErrorDoesNotLandInANewerSession() async throws {
        let gate = TestGate()
        let arrived = LoaderSignal()
        let transport = AsyncStubTransport { request in
            if let base = baseLoaderResponse(request) { return base }
            guard request.url?.path == "/api/ios/v1/intelligence/longevity" else {
                return (404, Data())
            }
            await arrived.signal()
            await gate.wait()
            return (401, Data(#"{"error":"unauthorized"}"#.utf8))
        }
        let fixture = makeModel(transport: transport)
        defer { cleanup(fixture) }
        await fixture.model.onLaunch()

        let stale = Task { await fixture.model.loadLongevity() }
        await arrived.wait()
        fixture.model.credentialSession = IOSSession(
            baseURL: URL(string: "http://127.0.0.1:8000")!,
            token: "new-token",
            deviceID: "device-1"
        )
        await gate.openGate()
        await stale.value

        XCTAssertNil(fixture.model.longevityError)
        XCTAssertEqual(fixture.model.credentialSession?.token, "new-token")
    }

    func testStaleExecutionView404DoesNotRaiseRecoveryForANewerSession() async throws {
        let gate = TestGate()
        let arrived = LoaderSignal()
        let transport = AsyncStubTransport { request in
            if let base = baseLoaderResponse(request) { return base }
            guard request.url?.path == "/api/ios/v1/workouts/workout-1/execution" else {
                return (404, Data())
            }
            await arrived.signal()
            await gate.wait()
            return (404, Data(#"{"error":"not found"}"#.utf8))
        }
        let fixture = makeModel(transport: transport)
        defer { cleanup(fixture) }
        await fixture.model.onLaunch()
        fixture.model.replayHostActiveWorkout = loaderWorkout()

        let stale = Task { await fixture.model.refreshExecutionView(workoutId: "workout-1") }
        await arrived.wait()
        fixture.model.credentialSession = IOSSession(
            baseURL: URL(string: "http://127.0.0.1:8000")!,
            token: "new-token",
            deviceID: "device-1"
        )
        await gate.openGate()
        await stale.value

        XCTAssertNil(fixture.model.recoveryIssue)
        XCTAssertEqual(fixture.model.credentialSession?.token, "new-token")
    }
}

/// A one-shot awaitable arrival signal for a request the test deliberately suspends.
private actor LoaderSignal {
    private var arrived = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        arrived = true
        let pending = waiters
        waiters = []
        for waiter in pending { waiter.resume() }
    }

    func wait() async {
        if arrived { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}

private func baseLoaderResponse(_ request: URLRequest) -> (Int, Data)? {
    switch request.url?.path {
    case "/api/ios/v1/bootstrap":
        return (200, Data(Fixtures.bootstrapPhase2.utf8))
    case "/api/ios/v1/today":
        return (200, Data(Fixtures.today.utf8))
    default:
        return nil
    }
}

private func detailJSON(_ id: String) -> String {
    "{\"exercise\":{\"id\":\"\(id)\",\"display\":\"\(id)\",\"pattern\":null,\"source\":null},\"properties\":{},\"e1rm_applicable\":false,\"e1rm\":null,\"e1rm_reason\":null}"
}

private func loaderWorkout(id: String = "workout-1") -> WorkoutDetail {
    WorkoutDetail(
        workoutId: id,
        prescriptionId: nil,
        forDate: nil,
        sessionType: nil,
        status: "in_progress",
        plan: nil,
        sets: [],
        forms: [],
        elapsedSeconds: 0,
        sessionRpe: nil,
        startedAt: nil
    )
}

private func progressJSON(sessions: Int) -> String {
    """
    {"on_date":"2026-11-07",
     "coverage":{"sessions":\(sessions),"with_srpe":1,"pct":50.0},
     "performance":{"points":[],"latest":null,"median_ratio":null,"n":0},
     "volume":[],"back":{"level":null,"date":null},
     "attendance":{"weeks":8,"from":"2026-09-12","to":"2026-11-07","completed":\(sessions),
                  "target":null,"pct":null,"note":null},"note":null}
    """
}

private func historyJSON(sessionID: String) -> String {
    "{\"total\":1,\"limit\":50,\"offset\":0,\"sessions\":[{\"session_id\":\"\(sessionID)\",\"occurred_on\":\"2026-11-07\"}]}"
}
