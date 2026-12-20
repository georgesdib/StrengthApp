import XCTest

@testable import StrengthApp
import StrengthCore

/// Issue #34 item 1: the wrist must queue capture without a credential and sync after pairing.
/// The controller is watch-target code and is not linked into this test bundle, so these tests
/// exercise the engine seam it now calls (nil-session capture, re-pair identity, relay flush).
@MainActor
final class Issue34WatchSessionlessCaptureTests: XCTestCase {
    private var fileURL: URL!
    private var clock: Date!
    private var store: OfflineCaptureStore!

    override func setUp() async throws {
        try await super.setUp()
        fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("issue34-sessionless-\(UUID().uuidString).json")
        clock = ServerClock.parse("2026-11-07T16:00:00+00:00")!
        store = OfflineCaptureStore(fileURL: fileURL, now: { [unowned self] in self.clock })
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: fileURL)
        try await super.tearDown()
    }

    // MARK: - Start

    func testStartWithoutSessionUsesTheSavedPlanAndQueuesTheStart() async throws {
        let transport = AsyncStubTransport { _ in
            (200, Data(Fixtures.workoutInProgress.utf8))
        }
        let engine = makeEngine(transport: transport)
        engine.cachedPlan = planCache()

        let started = await engine.start(
            issuedPlanID: "plan-1", session: nil, deviceID: "watch-1"
        )

        XCTAssertTrue(started)
        XCTAssertEqual(engine.phase, .active)
        let capture = try store.load()
        XCTAssertEqual(capture.session?.deviceId, "watch-1")
        let operation = try XCTUnwrap(capture.operations.first { $0.kind == .start })
        XCTAssertEqual(operation.deviceId, "watch-1")
        XCTAssertTrue(transport.requests.isEmpty, "a sessionless start must not call the network")
    }

    // MARK: - Set, finish, correction, removal, form

    func testSetCapturedWithoutCredentialSyncsAfterRePairOnTheRelay() async throws {
        let relay = RecordingRelay { request in
            switch request.operation {
            case .addSet:
                return WatchRelayResponse(
                    requestId: request.requestId,
                    ok: true,
                    payload: Data(Fixtures.workoutWithSet.utf8)
                )
            case .executionEvents:
                return WatchRelayResponse(
                    requestId: request.requestId,
                    ok: true,
                    payload: Data(Self.eventsAccepted.utf8)
                )
            default:
                return WatchRelayResponse(
                    requestId: request.requestId, ok: true, payload: nil
                )
            }
        }
        let engine = makeEngine(
            transport: AsyncStubTransport { _ in throw APIError.transport("offline") },
            relay: relay,
            requiresPhoneRelay: true
        )
        try makeActiveSession(withConfirmedSet: false)
        try engine.restore()
        try engine.selectItem(0)
        try engine.beginSet(loadKg: 140, reps: 3)
        let captured = engine.recordSet(entry(setIndex: 1))
        XCTAssertTrue(captured.persisted)
        let original = try XCTUnwrap(
            try store.load().operations.first { $0.kind == .addSet }
        )
        XCTAssertEqual(original.deviceId, "watch-1")

        // A re-pair mints a new watch device id; the never-attempted set must follow it.
        let stop = await engine.flush(session: session(deviceID: "watch-2"))

        XCTAssertEqual(stop, .allSent)
        XCTAssertEqual(engine.pendingCount, 0)
        let addSet = try XCTUnwrap(relay.requests.first { $0.operation == .addSet })
        XCTAssertEqual(addSet.deviceID, "watch-2")
        XCTAssertEqual(addSet.idempotencyKey, original.operationId)
        let capture = try store.load()
        XCTAssertEqual(capture.session?.deviceId, "watch-2")
        XCTAssertTrue(capture.operations.isEmpty)
    }

    func testFinishWithoutCredentialQueuesLocally() async throws {
        let transport = AsyncStubTransport { _ in (500, Data()) }
        let engine = makeEngine(transport: transport)
        try makeActiveSession(withConfirmedSet: false)
        try engine.restore()

        let stop = await engine.finish(sessionRpe: 8, session: nil)

        XCTAssertEqual(stop, .credentialsMissing)
        XCTAssertEqual(engine.phase, .finishing)
        let capture = try store.load()
        XCTAssertEqual(capture.session?.finish?.deliveryState, .pending)
        XCTAssertTrue(capture.operations.contains { $0.kind == .completeWorkout })
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testCorrectionWithoutCredentialQueuesLocally() async throws {
        let transport = AsyncStubTransport { _ in (500, Data()) }
        let engine = makeEngine(transport: transport)
        try makeActiveSession(withConfirmedSet: true)
        try engine.restore()

        let stop = await engine.correctLastSet(
            loadKg: 150, reps: 3, rir: 1, velocityMps: nil, session: nil
        )

        XCTAssertEqual(stop, .credentialsMissing)
        XCTAssertTrue(try store.load().operations.contains { $0.kind == .updateSet })
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testRemovalWithoutCredentialQueuesLocally() async throws {
        let transport = AsyncStubTransport { _ in (500, Data()) }
        let engine = makeEngine(transport: transport)
        try makeActiveSession(withConfirmedSet: true)
        try engine.restore()

        let stop = await engine.removeLastSet(session: nil)

        XCTAssertEqual(stop, .credentialsMissing)
        XCTAssertTrue(try store.load().operations.contains { $0.kind == .removeSet })
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testRateFormWithoutCredentialQueuesLocally() async throws {
        let transport = AsyncStubTransport { _ in (500, Data()) }
        let engine = makeEngine(transport: transport)
        try makeActiveSession(withConfirmedSet: false)
        try engine.restore()

        let stop = await engine.rateForm(
            exerciseId: "competition_squat", rating: 4, session: nil
        )

        XCTAssertEqual(stop, .credentialsMissing)
        XCTAssertTrue(try store.load().operations.contains { $0.kind == .rateForm })
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testRelaySuccessWithoutABodyDoesNotConflictACommittedCorrection() async throws {
        let relay = RecordingRelay { request in
            WatchRelayResponse(requestId: request.requestId, ok: true, payload: nil)
        }
        let engine = makeEngine(
            transport: AsyncStubTransport { _ in throw APIError.transport("offline") },
            relay: relay,
            requiresPhoneRelay: true
        )
        try makeActiveSession(withConfirmedSet: true)
        try engine.restore()

        let stop = await engine.correctLastSet(
            loadKg: 150,
            reps: 3,
            rir: 1,
            velocityMps: nil,
            session: session(deviceID: "watch-1")
        )

        if case .conflict = stop {
            return XCTFail("an ok relay with no body must not become a conflict: \(stop)")
        }
        XCTAssertTrue(engine.conflicts.isEmpty)
        XCTAssertTrue(try store.load().operations.contains { $0.kind == .updateSet })
    }

    // MARK: - Helpers

    private static let eventsAccepted = #"""
    {"workout_id":"workout-1","accepted":[],"duplicates":[],
     "received_at":"2026-11-07T16:00:01+00:00"}
    """#

    private func makeActiveSession(withConfirmedSet: Bool) throws {
        let workout = try decode(Fixtures.workoutInProgress)
        _ = try store.setActiveWorkout(workout)
        let session = WatchSessionRecord(
            sessionUUID: "session-1",
            deviceId: "watch-1",
            startedAt: clock,
            planRevision: 0,
            clockOffsetSeconds: 0,
            eventSetIDs: withConfirmedSet ? ["local-1": 42] : nil,
            lastConfirmedLocalSetID: withConfirmedSet ? "local-1" : nil
        )
        _ = try store.setSession(session)
    }

    private func makeEngine(
        transport: HTTPTransport,
        relay: (any WatchRelayTransport)? = nil,
        requiresPhoneRelay: Bool = false
    ) -> WatchExecutionEngine {
        WatchExecutionEngine(
            client: IOSAPIClient(transport: transport),
            store: store,
            relay: relay,
            requiresPhoneRelay: requiresPhoneRelay,
            now: { [unowned self] in self.clock }
        )
    }

    private func planCache() -> WatchPlanCache {
        let plan = PrescriptionPlan(
            forDate: "2026-11-07",
            sessionType: "squat",
            sessionLabel: "Squat",
            items: [
                PrescriptionItem(
                    orderIndex: 0, exerciseId: "competition_squat", sets: 3,
                    repsLow: 3, repsHigh: 5, loadKg: 140, loadBasis: "external",
                    rirTarget: 2, effortModel: "rir", refs: nil, restS: 180,
                    essential: true
                )
            ],
            warnings: nil, issues: nil
        )
        return WatchPlanCache(
            issuedPlanId: "plan-1",
            executionId: "exec-1",
            forDate: "2026-11-07",
            sessionType: "squat",
            expiresAt: "2026-11-07T17:00:00Z",
            plan: plan
        )
    }

    private func session(deviceID: String) -> IOSSession {
        IOSSession(
            baseURL: URL(string: "http://home.local:8000")!,
            token: "watch-token",
            deviceID: deviceID
        )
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

    private func decode(_ json: String) throws -> WorkoutDetail {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(WorkoutDetail.self, from: Data(json.utf8))
    }
}

/// Minimal live-relay double. The phone is the only committer on the real watch, so the re-pair
/// test must prove the new watch identity reaches the relay request.
@MainActor
private final class RecordingRelay: WatchRelayTransport {
    private let handler: (WatchRelayRequest) throws -> WatchRelayResponse
    private(set) var requests: [WatchRelayRequest] = []

    init(handler: @escaping (WatchRelayRequest) throws -> WatchRelayResponse) {
        self.handler = handler
    }

    func send(_ request: WatchRelayRequest) async throws -> WatchRelayResponse {
        requests.append(request)
        return try handler(request)
    }
}
