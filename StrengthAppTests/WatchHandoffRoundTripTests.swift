import XCTest
import WatchConnectivity

@testable import StrengthApp
import StrengthCore

/// End-to-end WP1/WP2 seam: a real `WatchExecutionEngine` produces handoff envelopes and consumes
/// acknowledgements, a real `WatchPairingCoordinator` receives them through the same
/// WatchConnectivity-shaped callback the app uses, and a server double records idempotent receipt
/// commits. This catches protocol/ack body mismatches that per-side unit tests cannot.
@MainActor
final class WatchHandoffRoundTripTests: XCTestCase {
    private var defaultsSuite: String!
    private var captureURL: URL!
    private var clock: Date!
    private let baseURL = "http://home.local:8000"

    override func setUp() async throws {
        try await super.setUp()
        defaultsSuite = "WatchHandoffRoundTrip-\(UUID().uuidString)"
        captureURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("watch-handoff-roundtrip-\(UUID().uuidString).json")
        clock = ServerClock.parse("2026-11-07T16:00:00+00:00")!
    }

    override func tearDown() async throws {
        UserDefaults(suiteName: defaultsSuite)?.removePersistentDomain(forName: defaultsSuite)
        try? FileManager.default.removeItem(at: captureURL)
        try await super.tearDown()
    }

    func testWatchStartSetFinishRoundTripsThroughThePhoneToTheServer() async throws {
        let server = RoundTripServer(baseURL: baseURL)
        let (engine, coordinator, connectivity, bridge) = makeStack(server: server)
        defer { coordinator.stop() }
        let session = watchSession()

        let started = await engine.start(issuedPlanID: "plan-1", session: session)
        XCTAssertTrue(started)
        await waitFor("the start acknowledgement") {
            engine.pending.isEmpty && engine.pendingCount == 0
        }
        XCTAssertEqual(engine.phase, .active)
        XCTAssertEqual(server.committedRoutes.map(\.path), ["/api/ios/v1/workouts"])

        try engine.selectItem(0)
        try engine.beginSet(loadKg: 140, reps: 3)
        let captured = engine.recordSet(WatchExecutionEngine.SetEntry(
            exerciseId: "competition_squat",
            planItemIndex: 0,
            setIndex: 1,
            loadKg: 140,
            reps: 3,
            rir: 2,
            velocityMps: 0.62
        ))
        XCTAssertTrue(captured.persisted)
        await waitFor("the set and telemetry acknowledgements") {
            engine.pending.isEmpty && engine.pendingCount == 0
        }
        XCTAssertEqual(engine.completedSetCount, 1)
        XCTAssertEqual(engine.workout?.sets?.map(\.setId), [42])
        XCTAssertEqual(engine.lastConfirmedSetID, 42)
        XCTAssertEqual(engine.lastConfirmedSet?.setIndex, 1)

        _ = await engine.finish(sessionRpe: 7.5, session: session)
        await waitFor("the finish acknowledgement") {
            engine.phase == .finished && engine.pending.isEmpty
        }
        XCTAssertEqual(engine.sessionRecord?.finish?.deliveryState, .serverCommitted)
        XCTAssertEqual(engine.sessionRecord?.finish?.isServerCommitted, true)
        XCTAssertFalse(engine.isFinishAwaitingServerCommit)
        XCTAssertEqual(engine.workout?.status, "completed")

        // Every committed request has one key; order is start/write/finish. The server double
        // stores receipts by key, so a duplicate key with the same parsed body is one commit.
        let uniqueKeys = Set(server.committed.map(\.key))
        XCTAssertEqual(uniqueKeys.count, server.committed.count)
        let routes = server.committedRoutes.map(\.path)
        let startIndex = try XCTUnwrap(routes.firstIndex(of: "/api/ios/v1/workouts"))
        let finishIndex = try XCTUnwrap(routes.firstIndex(of: "/api/ios/v1/workouts/workout-1/complete"))
        let setIndex = try XCTUnwrap(routes.firstIndex(of: "/api/ios/v1/workouts/workout-1/sets"))
        XCTAssertLessThan(startIndex, setIndex)
        XCTAssertLessThan(setIndex, finishIndex)
        XCTAssertTrue(connectivity.capabilities.contains { $0.supported })
        XCTAssertTrue(connectivity.acks.allSatisfy { $0.status == .accepted })
        _ = bridge
    }

    func testALostAckResendIsAbsorbedByTheServerReceiptAndKeepsOneSet() async throws {
        let server = RoundTripServer(baseURL: baseURL)
        let (engine, coordinator, connectivity, _) = makeStack(server: server)
        defer { coordinator.stop() }
        let session = watchSession()

        let started = await engine.start(issuedPlanID: "plan-1", session: session)
        XCTAssertTrue(started)
        await waitFor("the start acknowledgement") {
            engine.pending.isEmpty && engine.pendingCount == 0
        }
        // Drop the first accepted add-set acknowledgement (the one with a WorkoutDetail body);
        // the watch keeps the operation and re-sends it.
        var dropped = false
        connectivity.shouldDropAck = { ack in
            guard !dropped, ack.status == .accepted, ack.result != nil else { return false }
            dropped = true
            return true
        }
        try engine.selectItem(0)
        try engine.beginSet(loadKg: 140, reps: 3)
        _ = engine.recordSet(WatchExecutionEngine.SetEntry(
            exerciseId: "competition_squat",
            planItemIndex: 0,
            setIndex: 1,
            loadKg: 140,
            reps: 3,
            rir: 2,
            velocityMps: 0.62
        ))
        await waitFor("the server to commit the set") {
            server.committedRoutes.contains { $0.path.hasSuffix("/sets") }
        }
        XCTAssertTrue(dropped)
        XCTAssertEqual(engine.pendingSetCount, 1, "the lost ack left the set pending on the watch")
        XCTAssertEqual(engine.completedSetCount, 1)
        let addSetKey = try XCTUnwrap(
            server.committed.first { $0.path.hasSuffix("/sets") }?.key
        )
        let postsBeforeResend = server.postKeys.filter { $0 == addSetKey }.count
        XCTAssertEqual(postsBeforeResend, 1)

        connectivity.shouldDropAck = nil
        engine.handoffPendingOperations(force: true)
        await waitFor("the resent set acknowledgement") {
            engine.pending.isEmpty && engine.pendingCount == 0
        }
        XCTAssertEqual(engine.completedSetCount, 1)
        XCTAssertEqual(engine.workout?.sets?.map(\.setId), [42], "no duplicate set")
        XCTAssertEqual(server.committedRoutes.filter { $0.path.hasSuffix("/sets") }.count, 1)
        XCTAssertEqual(server.postKeys.filter { $0 == addSetKey }.count, 2,
                       "the resend repeated the same idempotency key")
        XCTAssertEqual(server.receipts[addSetKey]?.replays, 1,
                       "the second request replayed the stored receipt")
    }

    func testWatchCorrectionRemovalAndAbandonRoundTripThroughThePhone() async throws {
        let server = RoundTripServer(baseURL: baseURL)
        let (engine, coordinator, _, _) = makeStack(server: server)
        defer { coordinator.stop() }
        let session = watchSession()

        let started = await engine.start(issuedPlanID: "plan-1", session: session)
        XCTAssertTrue(started)
        await waitFor("the start acknowledgement") {
            engine.pending.isEmpty && engine.pendingCount == 0
        }
        try engine.selectItem(0)
        try engine.beginSet(loadKg: 140, reps: 3)
        _ = engine.recordSet(WatchExecutionEngine.SetEntry(
            exerciseId: "competition_squat",
            planItemIndex: 0,
            setIndex: 1,
            loadKg: 140,
            reps: 3,
            rir: 2,
            velocityMps: 0.62
        ))
        await waitFor("the set acknowledgement") {
            engine.pending.isEmpty && engine.pendingCount == 0
        }
        XCTAssertEqual(engine.lastConfirmedSetID, 42)

        // A correction is queued in the watch ledger and committed by the phone, not by the wrist.
        let correction = await engine.correctLastSet(
            loadKg: 145,
            reps: 3,
            rir: 1,
            velocityMps: 0.55,
            session: session
        )
        XCTAssertNotEqual(correction, .credentialsMissing)
        await waitFor("the correction acknowledgement") {
            server.committedRoutes.contains { $0.path.hasSuffix("/update-set") }
                && engine.pending.isEmpty
        }
        XCTAssertEqual(server.activeWorkout?.sets?.first { $0.setId == 42 }?.loadKg, 145)
        XCTAssertEqual(server.activeWorkout?.sets?.first { $0.setId == 42 }?.rir, 1)
        XCTAssertEqual(engine.workout?.sets?.first { $0.setId == 42 }?.loadKg, 145)
        XCTAssertEqual(engine.lastConfirmedSetID, 42)

        // A removal drops the row optimistically and the phone commits the tombstone.
        let removal = await engine.removeLastSet(session: session)
        XCTAssertNotEqual(removal, .credentialsMissing)
        await waitFor("the removal acknowledgement") {
            server.committedRoutes.contains { $0.path.hasSuffix("/remove-set") }
                && engine.pending.isEmpty
        }
        XCTAssertEqual(server.activeWorkout?.sets?.count, 0)
        XCTAssertEqual(engine.workout?.sets?.count, 0)
        XCTAssertNil(engine.lastConfirmedSetID)

        // Abandon is durable on the watch first and the phone closes the server session.
        _ = await engine.discard(session: session)
        await waitFor("the abandon acknowledgement") {
            server.committedRoutes.contains { $0.path.hasSuffix("/abandon") }
                && engine.pending.isEmpty
        }
        XCTAssertEqual(engine.phase, .abandoned)
        XCTAssertNil(engine.workout)
        XCTAssertNil(engine.sessionRecord)
        XCTAssertEqual(server.activeWorkout?.status, "abandoned")

        let routes = server.committedRoutes.map(\.path)
        let correctionIndex = try XCTUnwrap(routes.firstIndex {
            $0.hasSuffix("/update-set")
        })
        let removalIndex = try XCTUnwrap(routes.firstIndex {
            $0.hasSuffix("/remove-set")
        })
        let abandonIndex = try XCTUnwrap(routes.firstIndex {
            $0.hasSuffix("/abandon")
        })
        XCTAssertLessThan(correctionIndex, removalIndex)
        XCTAssertLessThan(removalIndex, abandonIndex)
        XCTAssertEqual(
            server.committedRoutes.filter { $0.path.hasSuffix("/abandon") }.count, 1,
            "abandon commits exactly once"
        )
    }

    // MARK: - Stack

    private func makeStack(
        server: RoundTripServer
    ) -> (
        WatchExecutionEngine,
        WatchPairingCoordinator,
        RoundTripConnectivity,
        RoundTripBridge
    ) {
        let defaults = UserDefaults(suiteName: defaultsSuite)!
        let store = PairedStore(defaults: defaults)
        store.homeServerURL = baseURL
        store.serverURL = baseURL
        store.device = PairingDevice(deviceID: "phone-1", label: "iPhone")
        store.watchLink = PairedWatch(
            deviceID: "watch-1",
            label: "Apple Watch",
            epoch: 1,
            ackEpoch: 1,
            configVersion: 1,
            revoked: false,
            lastAckAt: nil,
            homeBaseURL: baseURL
        )
        let connectivity = RoundTripConnectivity()
        let coordinator = WatchPairingCoordinator(
            client: IOSAPIClient(transport: server),
            store: store,
            connectivity: connectivity,
            defaults: defaults
        )
        let bridge = RoundTripBridge()
        bridge.coordinator = coordinator

        let capture = OfflineCaptureStore(fileURL: captureURL, now: { [unowned self] in clock })
        let watchClient = IOSAPIClient(transport: AsyncStubTransport { _ in
            throw APIError.transport("the watch has no server connection")
        })
        let engine = WatchExecutionEngine(
            client: watchClient,
            store: capture,
            relay: nil,
            requiresPhoneRelay: true,
            now: { [unowned self] in clock }
        )
        engine.handoffTransport = bridge
        engine.cachedPlan = WatchPlanCache(
            issuedPlanId: "plan-1",
            executionId: "workout-1",
            forDate: "2026-11-07",
            sessionType: "squat",
            expiresAt: "2026-11-07T17:00:00Z",
            plan: plan()
        )
        connectivity.onAck = { [weak engine] ack in
            _ = engine?.applyHandoffAck(ack)
        }
        coordinator.start(
            session: IOSSession(
                baseURL: URL(string: baseURL)!,
                token: "phone-token",
                deviceID: "phone-1"
            ),
            homeBaseURL: baseURL
        )
        return (engine, coordinator, connectivity, bridge)
    }

    private func watchSession() -> IOSSession {
        IOSSession(
            baseURL: URL(string: baseURL)!,
            token: "watch-token",
            deviceID: "watch-1"
        )
    }

    private func plan() -> PrescriptionPlan {
        PrescriptionPlan(
            forDate: "2026-11-07",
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
    }

    private func waitFor(
        _ what: String,
        timeout: TimeInterval = 4,
        _ condition: @escaping @MainActor () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("timed out waiting for \(what)")
    }
}

// MARK: - WatchConnectivity fakes

@MainActor
private final class RoundTripConnectivity: WatchConnectivitySession {
    weak var delegate: WatchConnectivitySessionDelegate?
    var isSupported = true
    var isPaired = true
    /// A personal-team direct install reports false; acknowledgements must not require it.
    var isWatchAppInstalled = false
    var isReachable = true
    var activationState: WCSessionActivationState = .activated
    var receivedApplicationContext: [String: Any] = [:]
    private(set) var userInfos: [[String: Any]] = []
    private(set) var updates: [[String: Any]] = []
    var onAck: ((WatchHandoffAck) -> Void)?
    var shouldDropAck: ((WatchHandoffAck) -> Bool)?

    var acks: [WatchHandoffAck] { userInfos.compactMap(WatchHandoffAck.decode) }
    var capabilities: [WatchHandoffCapability] {
        userInfos.compactMap(WatchHandoffCapability.decode)
    }

    func activate() {
        activationState = .activated
        delegate?.watchConnectivityDidChange()
    }

    func updateApplicationContext(_ context: [String: Any]) throws {
        updates.append(context)
    }

    func transferUserInfo(_ userInfo: [String: Any]) {
        userInfos.append(userInfo)
        if let ack = WatchHandoffAck.decode(userInfo) {
            if shouldDropAck?(ack) == true { return }
            onAck?(ack)
        }
    }

    func transferFile(_ fileURL: URL, metadata: [String: Any]) {}

    func sendMessage(
        _ message: [String: Any],
        replyHandler: (([String: Any]) -> Void)?,
        errorHandler: ((Error) -> Void)?
    ) {
        replyHandler?(["kind": "spike_reply", "request_id": message["request_id"] as? String ?? ""])
    }
}

/// Delivers watch envelopes to the real phone coordinator, in the order the engine emits them.
@MainActor
private final class RoundTripBridge: WatchHandoffTransport {
    weak var coordinator: WatchPairingCoordinator?
    var supportsDurableHandoff = true
    var supportedHandoffOperations: Set<WatchRelayOperation> = WatchHandoffOperationSupport.full
    private(set) var envelopes: [WatchHandoffEnvelope] = []

    func sendHandoffUserInfo(_ userInfo: [String: Any]) {
        guard let envelope = WatchHandoffEnvelope.decodeMessage(userInfo) else { return }
        envelopes.append(envelope)
        coordinator?.watchConnectivityDidReceiveUserInfo(userInfo)
    }

    func sendHandoffFile(_ data: Data, metadata: [String: Any]) {
        guard let envelope = WatchHandoffEnvelope.decodeFile(data) else { return }
        envelopes.append(envelope)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("roundtrip-handoff-\(UUID().uuidString).json")
        try? data.write(to: url)
        coordinator?.watchConnectivityDidReceiveFile(url, metadata: metadata)
        try? FileManager.default.removeItem(at: url)
    }
}

// MARK: - Server double

/// An in-memory server mirroring the real server's idempotent receipt rule: a repeated key with
/// the same parsed body replays the stored response; a repeated key with a different body is a
/// 409 conflict. It records commit order and counts receipt replays.
@MainActor
private final class RoundTripServer: HTTPTransport {
    struct Committed {
        let key: String
        let path: String
    }
    struct Receipt {
        let path: String
        let canonicalBody: Data
        let status: Int
        let data: Data
        var replays: Int
    }

    let baseURL: String
    private(set) var committed: [Committed] = []
    private(set) var receipts: [String: Receipt] = [:]
    private(set) var postKeys: [String] = []
    private(set) var activeWorkout: WorkoutDetail?
    private var nextSetId = 42
    private let plan: PrescriptionPlan
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    var committedRoutes: [(key: String, path: String)] {
        committed.map { ($0.key, $0.path) }
    }

    init(baseURL: String) {
        self.baseURL = baseURL
        self.plan = PrescriptionPlan(
            forDate: "2026-11-07",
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
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        self.encoder = encoder
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        self.decoder = decoder
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let path = request.url?.path ?? ""
        let method = request.httpMethod ?? "GET"
        guard method == "POST" else {
            return respond(request, status: 404, data: Data(#"{"error":"not found"}"#.utf8))
        }
        let key = request.value(forHTTPHeaderField: "Idempotency-Key") ?? ""
        let body = request.httpBody ?? Data()
        postKeys.append(key)
        let canonical = canonicalBody(body)
        if var existing = receipts[key] {
            guard existing.path == path, existing.canonicalBody == canonical else {
                let conflict = Data(#"{"error":"different body","code":"idempotency_conflict"}"#.utf8)
                return respond(request, status: 409, data: conflict)
            }
            existing.replays += 1
            receipts[key] = existing
            return respond(request, status: existing.status, data: existing.data)
        }
        let result = try commit(path: path, key: key, body: body)
        receipts[key] = Receipt(
            path: path,
            canonicalBody: canonical,
            status: result.0,
            data: result.1,
            replays: 0
        )
        committed.append(Committed(key: key, path: path))
        return respond(request, status: result.0, data: result.1)
    }

    private func commit(
        path: String,
        key: String,
        body: Data
    ) throws -> (Int, Data) {
        switch path {
        case "/api/ios/v1/workouts":
            let start = try decoder.decode(StartWorkoutRequest.self, from: body)
            let workout = WorkoutDetail(
                workoutId: start.executionId ?? "workout-1",
                prescriptionId: start.issuedPlanId,
                forDate: "2026-11-07",
                sessionType: "squat",
                status: "in_progress",
                plan: plan,
                sets: [],
                forms: [],
                elapsedSeconds: 0,
                sessionRpe: nil,
                startedAt: start.startedAt ?? "2026-11-07T16:00:00+00:00",
                ownerDeviceId: "watch-1",
                planRevision: 0
            )
            activeWorkout = workout
            return (200, try encode(workout))
        case "/api/ios/v1/workouts/workout-1/sets":
            let request = try decoder.decode(AddSetRequest.self, from: body)
            guard let current = activeWorkout else {
                return (409, Data(#"{"error":"no active workout","code":"workout_not_active"}"#.utf8))
            }
            let set = WorkoutSet(
                setId: nextSetId,
                exerciseId: request.exerciseId,
                setIndex: request.setIndex,
                planItemIndex: request.planItemIndex,
                loadKg: request.loadKg,
                reps: request.reps,
                rir: request.rir,
                velocity: request.velocityMps,
                source: "manual",
                repsDetail: nil,
                repSummary: nil,
                substitutesPlanItemIndex: request.substitutesPlanItemIndex,
                originDeviceId: request.originDeviceId
            )
            nextSetId += 1
            let updated = current.replacing(sets: (current.sets ?? []) + [set])
            activeWorkout = updated
            return (200, try encode(updated))
        case "/api/ios/v1/workouts/workout-1/execution-events":
            let receipt = #"{"workout_id":"workout-1","accepted":[],"duplicates":[],"received_at":"2026-11-07T16:00:01+00:00"}"#
            return (200, Data(receipt.utf8))
        case "/api/ios/v1/workouts/workout-1/complete":
            let request = try decoder.decode(CompleteWorkoutRequest.self, from: body)
            guard let current = activeWorkout else {
                return (409, Data(#"{"error":"no active workout","code":"workout_not_active"}"#.utf8))
            }
            let completed = WorkoutDetail(
                workoutId: current.workoutId,
                prescriptionId: current.prescriptionId,
                forDate: current.forDate,
                sessionType: current.sessionType,
                status: "completed",
                plan: current.plan,
                sets: current.sets,
                forms: current.forms,
                elapsedSeconds: 600,
                sessionRpe: request.sessionRpe,
                startedAt: current.startedAt,
                ownerDeviceId: current.ownerDeviceId,
                planRevision: current.planRevision
            )
            activeWorkout = completed
            return (200, try encode(completed))
        case "/api/ios/v1/workouts/workout-1/update-set":
            let request = try decoder.decode(UpdateSetRequest.self, from: body)
            guard let current = activeWorkout else {
                return (409, Data(#"{"error":"no active workout","code":"workout_not_active"}"#.utf8))
            }
            let sets = (current.sets ?? []).map { set -> WorkoutSet in
                guard set.setId == request.setId else { return set }
                return set.corrected(
                    loadKg: request.loadKg,
                    reps: request.reps,
                    rir: request.rir,
                    velocity: request.velocityMps
                )
            }
            let updated = current.replacing(sets: sets)
            activeWorkout = updated
            return (200, try encode(updated))
        case "/api/ios/v1/workouts/workout-1/remove-set":
            let request = try decoder.decode(RemoveSetRequest.self, from: body)
            guard let current = activeWorkout else {
                return (409, Data(#"{"error":"no active workout","code":"workout_not_active"}"#.utf8))
            }
            let updated = current.replacing(sets: (current.sets ?? []).filter {
                $0.setId != request.setId
            })
            activeWorkout = updated
            return (200, try encode(updated))
        case "/api/ios/v1/workouts/workout-1/abandon":
            guard let current = activeWorkout else {
                return (409, Data(#"{"error":"no active workout","code":"workout_not_active"}"#.utf8))
            }
            let abandoned = WorkoutDetail(
                workoutId: current.workoutId,
                prescriptionId: current.prescriptionId,
                forDate: current.forDate,
                sessionType: current.sessionType,
                status: "abandoned",
                plan: current.plan,
                sets: current.sets,
                forms: current.forms,
                elapsedSeconds: current.elapsedSeconds,
                sessionRpe: current.sessionRpe,
                startedAt: current.startedAt,
                ownerDeviceId: current.ownerDeviceId,
                planRevision: current.planRevision
            )
            activeWorkout = abandoned
            return (200, try encode(abandoned))
        default:
            return (404, Data(#"{"error":"not found"}"#.utf8))
        }
    }

    private func encode<T: Encodable>(_ value: T) throws -> Data {
        try encoder.encode(value)
    }

    /// The server hashes the parsed body with sorted keys; compare semantically rather than by
    /// raw JSON key order, which Swift's JSONEncoder does not promise to preserve between calls.
    private func canonicalBody(_ data: Data) -> Data {
        guard !data.isEmpty,
              let object = try? JSONSerialization.jsonObject(with: data),
              let canonical = try? JSONSerialization.data(
                  withJSONObject: object, options: [.sortedKeys]
              ) else {
            return data
        }
        return canonical
    }

    private func respond(
        _ request: URLRequest,
        status: Int,
        data: Data
    ) -> (Data, HTTPURLResponse) {
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        return (data, response)
    }
}
