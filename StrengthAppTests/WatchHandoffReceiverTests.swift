import XCTest
import WatchConnectivity
@testable import StrengthApp
import StrengthCore

// MARK: - Transport fakes

/// A fake WatchConnectivity session that records every queued user-info, file and context call.
/// `isWatchAppInstalled` defaults to false on purpose: a personal-team direct install reports that,
/// so acks and capability advertisements must not depend on it.
@MainActor
private final class HandoffWatchConnectivity: WatchConnectivitySession {
    weak var delegate: WatchConnectivitySessionDelegate?
    var isSupported = true
    var isPaired = true
    var isWatchAppInstalled = false
    var isReachable = true
    var activationState: WCSessionActivationState = .activated
    var receivedApplicationContext: [String: Any] = [:]
    private(set) var updates: [[String: Any]] = []
    private(set) var userInfos: [[String: Any]] = []
    private(set) var fileTransfers: [(URL, [String: Any])] = []

    func activate() {
        activationState = .activated
        delegate?.watchConnectivityDidChange()
    }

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

    /// The phone-side acknowledgements in the order they were queued.
    var acks: [WatchHandoffAck] {
        userInfos.compactMap(WatchHandoffAck.decode)
    }

    /// The capability advertisements the phone queued.
    var capabilities: [WatchHandoffCapability] {
        userInfos.compactMap(WatchHandoffCapability.decode)
    }

    func receiveUserInfo(_ userInfo: [String: Any]) {
        delegate?.watchConnectivityDidReceiveUserInfo(userInfo)
    }

    func receiveFile(_ fileURL: URL, metadata: [String: Any]) {
        delegate?.watchConnectivityDidReceiveFile(fileURL, metadata: metadata)
    }

    /// Drops every captured message, modelling an acknowledgement lost on the way to the watch.
    func clearMessages() {
        userInfos.removeAll()
        updates.removeAll()
        fileTransfers.removeAll()
    }
}

/// An in-memory Home Server for handoff tests. It mirrors the real server's idempotent receipt
/// rules (same key and same body replays the stored response; a changed body returns
/// `idempotency_conflict`), records commit order, and can be switched offline or gated mid-request.
@MainActor
private final class HandoffTestServer: HTTPTransport {
    struct Receipt {
        let route: String
        let body: String
        let status: Int
        let data: Data
    }

    struct Mutation {
        let key: String
        let path: String
        let body: Data
    }

    let baseURL = "http://home.local:8000"
    private(set) var requests: [URLRequest] = []
    private(set) var committed: [Mutation] = []
    private(set) var receipts: [String: Receipt] = [:]
    var activeWorkout: WorkoutDetail?
    var offline = false
    var offlinePosts = false
    /// Forces one POST path to answer with a fixed status/body without storing a receipt.
    var forcedPostResponse: (pathContains: String, status: Int, body: Data)?
    /// Runs just before a forced POST response is returned, so a test can model the server state
    /// change that accompanied the refusal (for example a session that already ended).
    var onForcedPostResponse: (() -> Void)?
    /// When set, the POST carrying this Idempotency-Key waits on `gateRelease`.
    var gateKey: String?
    private(set) var gatedRequestArrived = false
    let gateArrived = TestGate()
    let gateRelease = TestGate()
    private var nextSetId: Int
    private let fallbackPlan: PrescriptionPlan
    private let decoder: JSONDecoder
    private let encoder: JSONEncoder

    init(activeWorkoutJSON: String? = nil) {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        self.decoder = decoder
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        self.encoder = encoder
        let base = activeWorkoutJSON.map(Self.decodeWorkout) ?? Self.decodeWorkout(Fixtures.workoutInProgress)
        self.activeWorkout = activeWorkoutJSON == nil ? nil : base
        self.fallbackPlan = base.plan ?? PrescriptionPlan(
            forDate: "2026-11-07",
            sessionType: "squat",
            sessionLabel: "Squat",
            items: [],
            warnings: nil,
            issues: nil
        )
        self.nextSetId = ((base.sets ?? []).compactMap(\.setId).max() ?? 0) + 1
    }

    nonisolated static func decodeWorkout(_ json: String) -> WorkoutDetail {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let workout = try? decoder.decode(WorkoutDetail.self, from: Data(json.utf8)) else {
            preconditionFailure("the fixture must decode as a WorkoutDetail")
        }
        return workout
    }

    /// Every POST's Idempotency-Key in request order, including failed or replayed attempts.
    var postKeys: [String] {
        requests.filter { $0.httpMethod == "POST" }.map {
            $0.value(forHTTPHeaderField: "Idempotency-Key") ?? ""
        }
    }

    /// Every POST's path in request order, including failed or replayed attempts.
    var postPaths: [String] {
        requests.filter { $0.httpMethod == "POST" }.compactMap { $0.url?.path }
    }

    /// The keys that actually committed, in the order the server first accepted them.
    var committedKeys: [String] { committed.map(\.key) }

    func key(ofMutationAt index: Int) -> String? {
        committed.indices.contains(index) ? committed[index].key : nil
    }

    func body(forKey key: String) -> Data? {
        committed.first { $0.key == key }?.body
    }

    func committedSetRequest(forKey key: String) -> AddSetRequest? {
        guard let body = body(forKey: key) else { return nil }
        return try? decoder.decode(AddSetRequest.self, from: body)
    }

    func committedUpdateSetRequest(forKey key: String) -> UpdateSetRequest? {
        guard let body = body(forKey: key) else { return nil }
        return try? decoder.decode(UpdateSetRequest.self, from: body)
    }

    func committedRemoveSetRequest(forKey key: String) -> RemoveSetRequest? {
        guard let body = body(forKey: key) else { return nil }
        return try? decoder.decode(RemoveSetRequest.self, from: body)
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        let path = request.url?.path ?? ""
        let method = request.httpMethod ?? "GET"
        if offline { throw URLError(.notConnectedToInternet) }
        if method == "POST" {
            if offlinePosts { throw URLError(.notConnectedToInternet) }
            if let gateKey,
               request.value(forHTTPHeaderField: "Idempotency-Key") == gateKey {
                gatedRequestArrived = true
                await gateArrived.openGate()
                await gateRelease.wait()
            }
            if let forced = forcedPostResponse, path.contains(forced.pathContains) {
                onForcedPostResponse?()
                return respond(request, status: forced.status, data: forced.body)
            }
            return try mutate(request, path: path)
        }
        switch path {
        case "/api/ios/v1/bootstrap":
            return respond(request, status: 200, data: Data(Fixtures.bootstrapPhase2.utf8))
        case "/api/ios/v1/today":
            let active: String
            if let activeWorkout, let data = try? encoder.encode(activeWorkout) {
                active = String(decoding: data, as: UTF8.self)
            } else {
                active = "null"
            }
            return respond(
                request,
                status: 200,
                data: Data("{\"date\":\"2026-11-07\",\"active_workout\":\(active)}".utf8)
            )
        case "/api/ios/v1/history":
            return respond(
                request,
                status: 200,
                data: Data(#"{"total":0,"limit":50,"offset":0,"sessions":[]}"#.utf8)
            )
        default:
            return respond(request, status: 404, data: Data())
        }
    }

    private func mutate(_ request: URLRequest, path: String) throws -> (Data, HTTPURLResponse) {
        let key = request.value(forHTTPHeaderField: "Idempotency-Key") ?? ""
        let body = request.httpBody ?? Data()
        let canonical = Self.canonicalBody(body)
        if let existing = receipts[key] {
            guard existing.route == path, existing.body == canonical else {
                let conflict = #"{"error":"Idempotency-Key was already used for a different request","code":"idempotency_conflict"}"#
                return respond(request, status: 409, data: Data(conflict.utf8))
            }
            return respond(request, status: existing.status, data: existing.data)
        }
        let (status, data) = try execute(body, path: path)
        // Like the real server, a refused mutation stores no receipt: a retry with the same key
        // and a corrected body is therefore allowed.
        if status < 400 {
            receipts[key] = Receipt(route: path, body: canonical, status: status, data: data)
            committed.append(Mutation(key: key, path: path, body: body))
        }
        return respond(request, status: status, data: data)
    }

    private func execute(_ body: Data, path: String) throws -> (Int, Data) {
        if path == "/api/ios/v1/workouts" {
            let start = try? decoder.decode(StartWorkoutRequest.self, from: body)
            let workoutId = start?.executionId ?? "workout-1"
            let detail = WorkoutDetail(
                workoutId: workoutId,
                prescriptionId: start?.issuedPlanId ?? "plan-1",
                forDate: "2026-11-07",
                sessionType: "squat",
                status: "in_progress",
                plan: activeWorkout?.plan ?? fallbackPlan,
                sets: [],
                forms: [],
                elapsedSeconds: 0,
                sessionRpe: nil,
                startedAt: start?.startedAt ?? "2026-11-07T16:00:00+00:00",
                ownerDeviceId: "device-1",
                planRevision: 0
            )
            activeWorkout = detail
            return (200, try encoder.encode(detail))
        }
        if path.hasSuffix("/sets") {
            let request = try decoder.decode(AddSetRequest.self, from: body)
            let current = activeWorkout ?? Self.decodeWorkout(Fixtures.workoutInProgress)
            var sets = current.sets ?? []
            let requestedIndex: Int
            if let setIndex = request.setIndex {
                requestedIndex = setIndex
            } else {
                let highest = sets
                    .filter { $0.exerciseId == request.exerciseId }
                    .compactMap(\.setIndex)
                    .max() ?? 0
                requestedIndex = highest + 1
            }
            if let existing = sets.first(where: {
                $0.exerciseId == request.exerciseId && $0.setIndex == requestedIndex
            }) {
                let samePayload = existing.loadKg == request.loadKg
                    && existing.reps == request.reps
                    && existing.rir == request.rir
                    && existing.velocity == request.velocityMps
                    && existing.planItemIndex == request.planItemIndex
                    && existing.originDeviceId == request.originDeviceId
                if samePayload {
                    return (200, try encoder.encode(current))
                }
                let conflict = #"{"error":"set_index_conflict: a different set already uses this exercise and index","code":"validation_failed"}"#
                return (400, Data(conflict.utf8))
            }
            let set = WorkoutSet(
                setId: nextSetId,
                exerciseId: request.exerciseId,
                setIndex: requestedIndex,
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
            sets.append(set)
            let updated = current.replacing(sets: sets)
            activeWorkout = updated
            return (200, try encoder.encode(updated))
        }
        if path.hasSuffix("/update-set") {
            let request = try decoder.decode(UpdateSetRequest.self, from: body)
            guard let current = activeWorkout, current.status == "in_progress" else {
                return (409, Data(
                    #"{"error":"workout is not in progress","code":"workout_not_active"}"#.utf8
                ))
            }
            var sets = current.sets ?? []
            guard let index = sets.firstIndex(where: { $0.setId == request.setId }) else {
                return (404, Data(
                    #"{"error":"set not found","code":"set_not_found"}"#.utf8
                ))
            }
            sets[index] = sets[index].corrected(
                loadKg: request.loadKg,
                reps: request.reps,
                rir: request.rir,
                velocity: request.velocityMps
            )
            let updated = replacingSets(current, sets: sets)
            activeWorkout = updated
            return (200, try encoder.encode(updated))
        }
        if path.hasSuffix("/remove-set") {
            let request = try decoder.decode(RemoveSetRequest.self, from: body)
            guard let current = activeWorkout, current.status == "in_progress" else {
                return (409, Data(
                    #"{"error":"workout is not in progress","code":"workout_not_active"}"#.utf8
                ))
            }
            let updated = replacingSets(
                current,
                sets: (current.sets ?? []).filter { $0.setId != request.setId }
            )
            activeWorkout = updated
            return (200, try encoder.encode(updated))
        }
        if path.hasSuffix("/form") {
            let request = try decoder.decode(FormRatingRequest.self, from: body)
            let current = activeWorkout ?? Self.decodeWorkout(Fixtures.workoutInProgress)
            let form = WorkoutForm(
                formId: 1,
                workoutId: current.workoutId,
                exerciseId: request.exerciseId,
                rating: request.rating,
                note: request.note
            )
            var forms = (current.forms ?? []).filter { $0.exerciseId != request.exerciseId }
            forms.append(form)
            let updated = current.replacing(forms: forms)
            activeWorkout = updated
            return (200, try encoder.encode(updated))
        }
        if path.hasSuffix("/execution-events") {
            let request = try decoder.decode(ExecutionEventsRequest.self, from: body)
            let object: [String: Any] = [
                "workout_id": activeWorkout?.workoutId ?? "workout-1",
                "accepted": request.events.map(\.eventId),
                "duplicates": [String](),
                "received_at": "2026-11-07T16:10:00+00:00",
            ]
            return (200, try JSONSerialization.data(withJSONObject: object))
        }
        if path.hasSuffix("/complete") {
            let request = try decoder.decode(CompleteWorkoutRequest.self, from: body)
            let current = activeWorkout ?? Self.decodeWorkout(Fixtures.workoutInProgress)
            let completed = WorkoutDetail(
                workoutId: current.workoutId,
                prescriptionId: current.prescriptionId,
                forDate: current.forDate,
                sessionType: current.sessionType,
                status: "completed",
                plan: current.plan,
                sets: current.sets,
                forms: current.forms,
                elapsedSeconds: 2700,
                sessionRpe: request.sessionRpe,
                startedAt: current.startedAt,
                ownerDeviceId: current.ownerDeviceId,
                planRevision: current.planRevision
            )
            activeWorkout = nil
            return (200, try encoder.encode(completed))
        }
        if path.hasSuffix("/abandon") {
            guard let current = activeWorkout, current.status == "in_progress" else {
                return (409, Data(
                    #"{"error":"workout is not in progress","code":"workout_not_active"}"#.utf8
                ))
            }
            let updated = abandoned(current)
            activeWorkout = nil
            return (200, try encoder.encode(updated))
        }
        return (404, Data())
    }

    /// A copy of the server workout with replaced sets, keeping the provenance and revision the
    /// phone's stale-receipt guard and optimistic view read.
    private func replacingSets(
        _ current: WorkoutDetail,
        sets: [WorkoutSet]
    ) -> WorkoutDetail {
        WorkoutDetail(
            workoutId: current.workoutId,
            prescriptionId: current.prescriptionId,
            forDate: current.forDate,
            sessionType: current.sessionType,
            status: current.status,
            plan: current.plan,
            sets: sets,
            forms: current.forms,
            elapsedSeconds: current.elapsedSeconds,
            sessionRpe: current.sessionRpe,
            startedAt: current.startedAt,
            ownerDeviceId: current.ownerDeviceId,
            planRevision: current.planRevision,
            lastActivityAt: current.lastActivityAt
        )
    }

    /// The server's terminal snapshot once a workout is abandoned.
    private func abandoned(_ current: WorkoutDetail) -> WorkoutDetail {
        WorkoutDetail(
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
            planRevision: current.planRevision,
            lastActivityAt: current.lastActivityAt
        )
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

    /// Whitespace- and key-order-independent JSON, matching the real server's receipt hash.
    private static func canonicalBody(_ data: Data) -> String {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let canonical = try? JSONSerialization.data(
                  withJSONObject: object, options: [.sortedKeys]
              ),
              let text = String(data: canonical, encoding: .utf8) else {
            return String(decoding: data, as: UTF8.self)
        }
        return text
    }
}

// MARK: - Test data

private enum HandoffTestData {
    static let baseURL = "http://home.local:8000"
    static let phoneDeviceID = "phone-1"
    static let watchDeviceID = "watch-1"
    static let clock = ServerClock.parse("2026-11-07T16:00:00.000Z")!

    static func watchLink(deviceID: String = watchDeviceID, revoked: Bool = false) -> PairedWatch {
        PairedWatch(
            deviceID: deviceID,
            label: "Apple Watch",
            epoch: 1,
            ackEpoch: 1,
            configVersion: 1,
            revoked: revoked,
            lastAckAt: nil,
            homeBaseURL: baseURL
        )
    }

    static func message(
        _ operations: [WatchHandoffOperation],
        deviceID: String? = watchDeviceID
    ) -> [String: Any] {
        WatchHandoffEnvelope(watchDeviceId: deviceID, operations: operations).message!
    }

    static func file(
        _ operations: [WatchHandoffOperation],
        deviceID: String? = watchDeviceID
    ) throws -> (url: URL, metadata: [String: Any]) {
        let envelope = WatchHandoffEnvelope(watchDeviceId: deviceID, operations: operations)
        let data = try XCTUnwrap(WatchHandoffCoding.encodeEnvelope(envelope))
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("watch-handoff-test-\(UUID().uuidString).json")
        try data.write(to: url)
        return (url, envelope.fileMetadata)
    }

    static func addSetOperation(
        id: String = UUID().uuidString.lowercased(),
        workoutId: String = "workout-1",
        loadKg: Double = 150,
        reps: Int = 3,
        rir: Int? = 1,
        setIndex: Int = 2,
        planItemIndex: Int? = 0,
        watchLocalSetId: Int? = -5,
        deviceSeq: Int? = 9,
        createdAt: Date = clock,
        originDeviceId: String? = nil
    ) -> WatchHandoffOperation {
        let entry = OfflineOperation(
            operationId: id,
            workoutId: workoutId,
            body: .addSet(AddSetRequest(
                exerciseId: "competition_squat",
                loadKg: loadKg,
                reps: reps,
                rir: rir,
                velocityMps: 0.62,
                setIndex: setIndex,
                planItemIndex: planItemIndex,
                performedAt: "2026-11-07T16:05:00.000Z",
                originDeviceId: originDeviceId
            )),
            createdAt: createdAt,
            localSetId: watchLocalSetId,
            deviceId: watchDeviceID,
            deviceSeq: deviceSeq,
            createdAtLocal: createdAt.addingTimeInterval(-2),
            clockOffsetSeconds: 30,
            planWatermark: 2
        )
        return WatchHandoffOperation.make(from: entry, fallbackDeviceId: watchDeviceID)!
    }

    static func updateSetOperation(
        id: String = UUID().uuidString.lowercased(),
        workoutId: String = "workout-1",
        setId: Int = 1,
        loadKg: Double = 155,
        reps: Int = 5,
        rir: Int? = 1,
        velocityMps: Double? = 0.7,
        deviceSeq: Int? = 10,
        createdAt: Date = clock.addingTimeInterval(300)
    ) -> WatchHandoffOperation {
        let entry = OfflineOperation(
            operationId: id,
            workoutId: workoutId,
            body: .updateSet(UpdateSetRequest(
                setId: setId,
                loadKg: loadKg,
                reps: reps,
                rir: rir,
                velocityMps: velocityMps
            )),
            createdAt: createdAt,
            deviceId: watchDeviceID,
            deviceSeq: deviceSeq,
            createdAtLocal: createdAt.addingTimeInterval(-2),
            clockOffsetSeconds: 30,
            planWatermark: 2
        )
        return WatchHandoffOperation.make(from: entry, fallbackDeviceId: watchDeviceID)!
    }

    static func removeSetOperation(
        id: String = UUID().uuidString.lowercased(),
        workoutId: String = "workout-1",
        setId: Int = 1,
        deviceSeq: Int? = 11,
        createdAt: Date = clock.addingTimeInterval(360)
    ) -> WatchHandoffOperation {
        let entry = OfflineOperation(
            operationId: id,
            workoutId: workoutId,
            body: .removeSet(RemoveSetRequest(setId: setId)),
            createdAt: createdAt,
            deviceId: watchDeviceID,
            deviceSeq: deviceSeq,
            createdAtLocal: createdAt.addingTimeInterval(-2),
            clockOffsetSeconds: 30,
            planWatermark: 2
        )
        return WatchHandoffOperation.make(from: entry, fallbackDeviceId: watchDeviceID)!
    }

    static func abandonOperation(
        id: String = UUID().uuidString.lowercased(),
        workoutId: String = "workout-1",
        deviceSeq: Int? = 12,
        createdAt: Date = clock.addingTimeInterval(420)
    ) -> WatchHandoffOperation {
        let entry = OfflineOperation(
            operationId: id,
            workoutId: workoutId,
            body: .abandon,
            createdAt: createdAt,
            deviceId: watchDeviceID,
            deviceSeq: deviceSeq,
            createdAtLocal: createdAt.addingTimeInterval(-2),
            clockOffsetSeconds: 30,
            planWatermark: 2
        )
        return WatchHandoffOperation.make(from: entry, fallbackDeviceId: watchDeviceID)!
    }

    static func startOperation(
        id: String = UUID().uuidString.lowercased(),
        workoutId: String = "workout-1",
        issuedPlanId: String = "plan-1",
        startedAt: String? = "2026-11-07T16:00:00.000Z",
        watchLocalSetId: Int? = nil,
        deviceSeq: Int? = 1,
        createdAt: Date = clock
    ) -> WatchHandoffOperation {
        let entry = OfflineOperation(
            operationId: id,
            workoutId: workoutId,
            body: .start(StartWorkoutRequest(
                issuedPlanId: issuedPlanId,
                executionId: workoutId,
                startedAt: startedAt
            )),
            createdAt: createdAt,
            localSetId: watchLocalSetId,
            deviceId: watchDeviceID,
            deviceSeq: deviceSeq,
            createdAtLocal: createdAt.addingTimeInterval(-2),
            clockOffsetSeconds: 30,
            planWatermark: 0
        )
        return WatchHandoffOperation.make(from: entry, fallbackDeviceId: watchDeviceID)!
    }

    static func finishOperation(
        id: String = UUID().uuidString.lowercased(),
        workoutId: String = "workout-1",
        sessionRpe: Double? = 8,
        endedAt: String = "2026-11-07T17:00:00.000Z",
        deviceSeq: Int? = 5,
        createdAt: Date = clock.addingTimeInterval(3600)
    ) -> WatchHandoffOperation {
        let entry = OfflineOperation(
            operationId: id,
            workoutId: workoutId,
            body: .completeWorkout(CompleteWorkoutRequest(
                sessionRpe: sessionRpe,
                notRecorded: false,
                durationMin: 42,
                notes: nil,
                endedAt: endedAt
            )),
            createdAt: createdAt,
            deviceId: watchDeviceID,
            deviceSeq: deviceSeq,
            createdAtLocal: createdAt.addingTimeInterval(-2),
            clockOffsetSeconds: 30,
            planWatermark: 0
        )
        return WatchHandoffOperation.make(from: entry, fallbackDeviceId: watchDeviceID)!
    }

    static func formOperation(
        id: String = UUID().uuidString.lowercased(),
        watchLocalFormId: Int? = -3,
        deviceSeq: Int? = 6,
        createdAt: Date = clock.addingTimeInterval(1800)
    ) -> WatchHandoffOperation {
        let entry = OfflineOperation(
            operationId: id,
            workoutId: "workout-1",
            body: .rateForm(FormRatingRequest(
                exerciseId: "competition_squat",
                rating: 4,
                note: nil
            )),
            createdAt: createdAt,
            localFormId: watchLocalFormId,
            deviceId: watchDeviceID,
            deviceSeq: deviceSeq,
            createdAtLocal: createdAt.addingTimeInterval(-2),
            clockOffsetSeconds: 30,
            planWatermark: 2
        )
        return WatchHandoffOperation.make(from: entry, fallbackDeviceId: watchDeviceID)!
    }

    static func eventsOperation(
        id: String = UUID().uuidString.lowercased(),
        eventId: String = "event-1",
        deviceSeq: Int? = 7,
        createdAt: Date = clock.addingTimeInterval(120)
    ) -> WatchHandoffOperation {
        let event = ExecutionEvent(
            eventId: eventId,
            eventType: .setCompleted,
            occurredAt: "2026-11-07T16:05:05.000Z",
            planItemIndex: 0,
            localSetId: "local-set-1"
        )
        let entry = OfflineOperation(
            operationId: id,
            workoutId: "workout-1",
            body: .executionEvents([event]),
            createdAt: createdAt,
            deviceId: watchDeviceID,
            deviceSeq: deviceSeq,
            createdAtLocal: createdAt.addingTimeInterval(-2),
            clockOffsetSeconds: 30,
            planWatermark: 2
        )
        return WatchHandoffOperation.make(from: entry, fallbackDeviceId: watchDeviceID)!
    }

    static func cachedPlan() -> CachedIssuedPlan {
        let plan = HandoffTestServer.decodeWorkout(Fixtures.workoutInProgress).plan!
        return CachedIssuedPlan(
            issuedPlanId: "plan-1",
            executionId: "workout-1",
            forDate: "2026-11-07",
            sessionType: "squat",
            expiresAt: "2099-01-01T00:00:00Z",
            plan: plan,
            warnings: [],
            loadCatalogue: nil
        )
    }
}

// MARK: - Harnesses and waiting

@MainActor
private final class HandoffCoordinatorHarness {
    let defaults: UserDefaults
    let suite: String
    let store: PairedStore
    let server: HandoffTestServer
    let connectivity: HandoffWatchConnectivity
    let coordinator: WatchPairingCoordinator

    init(
        server: HandoffTestServer,
        link: PairedWatch? = HandoffTestData.watchLink(),
        connectivity: HandoffWatchConnectivity? = nil
    ) {
        let connectivity = connectivity ?? HandoffWatchConnectivity()
        let suite = "WatchHandoffReceiverTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let store = PairedStore(defaults: defaults)
        store.homeServerURL = server.baseURL
        store.serverURL = server.baseURL
        store.watchLink = link
        let coordinator = WatchPairingCoordinator(
            client: IOSAPIClient(transport: server),
            store: store,
            connectivity: connectivity,
            defaults: defaults
        )
        self.suite = suite
        self.defaults = defaults
        self.store = store
        self.server = server
        self.connectivity = connectivity
        self.coordinator = coordinator
        coordinator.start(
            session: IOSSession(
                baseURL: URL(string: server.baseURL)!,
                token: "token-abc",
                deviceID: HandoffTestData.phoneDeviceID
            ),
            homeBaseURL: server.baseURL
        )
    }

    func cleanUp() {
        coordinator.stop()
        defaults.removePersistentDomain(forName: suite)
    }
}

@MainActor
private final class HandoffModelHarness {
    let defaults: UserDefaults
    let suite: String
    let settings: UserDefaults
    let settingsSuite: String
    let store: PairedStore
    let captureStore: OfflineCaptureStore
    let captureURL: URL
    let server: HandoffTestServer
    let connectivity: HandoffWatchConnectivity
    let model: AppModel

    init(
        server: HandoffTestServer,
        cachedPlan: CachedIssuedPlan? = nil,
        link: PairedWatch = HandoffTestData.watchLink(),
        connectivity: HandoffWatchConnectivity? = nil
    ) throws {
        let connectivity = connectivity ?? HandoffWatchConnectivity()
        let suite = "WatchHandoffReceiverTests-\(UUID().uuidString)"
        let settingsSuite = "WatchHandoffReceiverSettings-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let settings = UserDefaults(suiteName: settingsSuite)!
        defaults.removePersistentDomain(forName: suite)
        settings.removePersistentDomain(forName: settingsSuite)
        let store = PairedStore(defaults: defaults)
        store.serverURL = server.baseURL
        store.homeServerURL = server.baseURL
        store.serverId = "server-handoff"
        store.device = PairingDevice(deviceID: "device-1", label: "iPhone")
        store.watchLink = link
        // The app persists its open-exercise session and remembered handoff indexes in the
        // standard defaults; clear leftovers from an earlier test so runs stay independent.
        UserDefaults.standard.removeObject(forKey: "workout.activeExercises")
        UserDefaults.standard.removeObject(forKey: "watch.handoff.addSetIndexes.v1")
        let captureURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("watch-handoff-\(UUID().uuidString).json")
        let captureStore = OfflineCaptureStore(fileURL: captureURL)
        if let cachedPlan {
            _ = try captureStore.setCachedPlan(cachedPlan)
        }
        let model = AppModel(
            client: IOSAPIClient(transport: server),
            tokens: InMemoryTokenStore(token: "token-abc"),
            store: store,
            healthKitDefaults: settings,
            offlineStore: captureStore,
            watchConnectivity: connectivity,
            phoneHealthKitWriter: FakePhoneHealthKitWorkoutWriter()
        )
        self.suite = suite
        self.defaults = defaults
        self.settingsSuite = settingsSuite
        self.settings = settings
        self.store = store
        self.captureStore = captureStore
        self.captureURL = captureURL
        self.server = server
        self.connectivity = connectivity
        self.model = model
    }

    func launch() async {
        await model.onLaunch()
    }

    func cleanUp() {
        model.watchPairing.stop()
        defaults.removePersistentDomain(forName: suite)
        settings.removePersistentDomain(forName: settingsSuite)
        UserDefaults.standard.removeObject(forKey: "workout.activeExercises")
        UserDefaults.standard.removeObject(forKey: "watch.handoff.addSetIndexes.v1")
        try? FileManager.default.removeItem(at: captureURL)
    }
}

/// Builds a fresh `AppModel` over an existing pairing defaults suite and capture file, as a phone
/// relaunch does. Used by the kill-after-commit and kill-after-receive tests.
@MainActor
private func makeRelaunchModel(
    server: HandoffTestServer,
    harness: HandoffModelHarness,
    connectivity: HandoffWatchConnectivity? = nil
) -> AppModel {
    let connectivity = connectivity ?? HandoffWatchConnectivity()
    let store = PairedStore(defaults: harness.defaults)
    return AppModel(
        client: IOSAPIClient(transport: server),
        tokens: InMemoryTokenStore(token: "token-abc"),
        store: store,
        healthKitDefaults: harness.settings,
        offlineStore: harness.captureStore,
        watchConnectivity: connectivity,
        phoneHealthKitWriter: FakePhoneHealthKitWorkoutWriter()
    )
}

@MainActor
private func waitForAcks(
    _ connectivity: HandoffWatchConnectivity,
    count: Int,
    timeout: TimeInterval = 5,
    file: StaticString = #filePath,
    line: UInt = #line
) async -> [WatchHandoffAck] {
    let deadline = Date().addingTimeInterval(timeout)
    while connectivity.acks.count < count && Date() < deadline {
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    let acks = connectivity.acks
    XCTAssertGreaterThanOrEqual(
        acks.count, count, "timed out waiting for \(count) acknowledgement(s)", file: file, line: line
    )
    return acks
}

private func waitUntil(
    timeout: TimeInterval = 5,
    _ condition: () -> Bool
) async {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() && Date() < deadline {
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
}

private func decodeWorkout(_ data: Data) throws -> WorkoutDetail {
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    return try decoder.decode(WorkoutDetail.self, from: data)
}

private func decodeAddSet(_ data: Data) throws -> AddSetRequest {
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    return try decoder.decode(AddSetRequest.self, from: data)
}

// MARK: - Tests

@MainActor
final class WatchHandoffReceiverTests: XCTestCase {
    // MARK: Capability and existing channel handling

    func testCapabilityIsSentOnActivationWithoutWatchAppInstalled() throws {
        let server = HandoffTestServer()
        let connectivity = HandoffWatchConnectivity()
        connectivity.activationState = .notActivated
        let harness = HandoffCoordinatorHarness(server: server, connectivity: connectivity)
        defer { harness.cleanUp() }

        XCTAssertFalse(connectivity.isWatchAppInstalled)
        let capability = try XCTUnwrap(connectivity.capabilities.last)
        XCTAssertTrue(capability.supported)
        XCTAssertEqual(capability.deviceId, HandoffTestData.watchDeviceID)
        XCTAssertEqual(
            capability.operations,
            WatchHandoffOperationSupport.names(WatchHandoffOperationSupport.full)
        )
        XCTAssertEqual(
            WatchHandoffOperationSupport.operations(in: capability),
            WatchHandoffOperationSupport.full
        )
        XCTAssertTrue(server.requests.isEmpty, "capability is local and needs no server call")
    }

    func testStatusAndHealthHandlingStillWorksAlongsideHandoff() throws {
        let server = HandoffTestServer()
        let harness = HandoffCoordinatorHarness(server: server)
        defer { harness.cleanUp() }
        var receivedStatus: WatchWorkoutStatus?
        var receivedHealth: WatchHealthUnsaved?
        harness.coordinator.onWatchStatus = { receivedStatus = $0 }
        harness.coordinator.onHealthUnsaved = { receivedHealth = $0 }

        let status = WatchWorkoutStatus(
            workoutId: "workout-1",
            sessionId: "session-1",
            pendingCount: 0,
            phase: "active",
            finishAcknowledged: false,
            build: "abc1234",
            handoffVersion: nil
        )
        harness.connectivity.receiveUserInfo(try XCTUnwrap(status.message))
        XCTAssertEqual(receivedStatus, status)
        XCTAssertEqual(harness.coordinator.watchBuild, "abc1234")
        // A watch that reports no handoff version gets the capability again.
        XCTAssertGreaterThanOrEqual(harness.connectivity.capabilities.count, 2)

        let report = WatchHealthUnsaved(
            workoutID: "workout-1",
            sessionID: "session-1",
            startedAt: "2026-12-07T10:00:00Z",
            endedAt: "2026-12-07T11:00:00Z",
            failure: "HealthKit refused"
        )
        harness.connectivity.receiveUserInfo(try XCTUnwrap(report.message))
        XCTAssertEqual(receivedHealth, report)
    }

    // MARK: Coordinator commit, rejection and file paths

    func testCommittedSetIsAcknowledgedWithItsWorkout() async throws {
        let server = HandoffTestServer(activeWorkoutJSON: Fixtures.workoutInProgress)
        let harness = HandoffCoordinatorHarness(server: server)
        defer { harness.cleanUp() }
        let operation = HandoffTestData.addSetOperation()

        harness.connectivity.receiveUserInfo(HandoffTestData.message([operation]))
        let acks = await waitForAcks(harness.connectivity, count: 1)
        let ack = try XCTUnwrap(acks.first)
        XCTAssertEqual(ack.operationId, operation.operationId)
        XCTAssertEqual(ack.status, .accepted)
        XCTAssertEqual(ack.held, false)
        let detail = try decodeWorkout(try XCTUnwrap(ack.result))
        XCTAssertEqual(detail.workoutId, "workout-1")
        XCTAssertEqual(detail.sets?.last?.originDeviceId, HandoffTestData.watchDeviceID)
        XCTAssertEqual(server.committedKeys, [operation.operationId])
    }

    func testFileDeliveredEnvelopeIsProcessedInOrder() async throws {
        let server = HandoffTestServer()
        let harness = HandoffCoordinatorHarness(server: server)
        defer { harness.cleanUp() }
        let start = HandoffTestData.startOperation(workoutId: "workout-2")
        let set = HandoffTestData.addSetOperation(workoutId: "workout-2", setIndex: 1)
        let file = try HandoffTestData.file([start, set])
        defer { try? FileManager.default.removeItem(at: file.url) }

        harness.connectivity.receiveFile(file.url, metadata: file.metadata)
        let acks = await waitForAcks(harness.connectivity, count: 2)
        XCTAssertEqual(acks.map(\.operationId), [start.operationId, set.operationId])
        XCTAssertEqual(acks.map(\.status), [.accepted, .accepted])
        XCTAssertNotNil(acks[0].result)
        XCTAssertNotNil(acks[1].result)
        XCTAssertEqual(server.committedKeys, [start.operationId, set.operationId])
    }

    func testStaleRevokedAndMissingSenderEnvelopesAreDropped() async throws {
        let server = HandoffTestServer(activeWorkoutJSON: Fixtures.workoutInProgress)
        let harness = HandoffCoordinatorHarness(server: server)
        defer { harness.cleanUp() }
        var holdCalls = 0
        harness.coordinator.holdHandoffOperation = { _, _ in
            holdCalls += 1
            return .declined
        }
        let operation = HandoffTestData.addSetOperation()
        let newOperations = [
            HandoffTestData.updateSetOperation(),
            HandoffTestData.removeSetOperation(),
            HandoffTestData.abandonOperation(),
        ]

        harness.connectivity.receiveUserInfo(
            HandoffTestData.message([operation], deviceID: "watch-stale")
        )
        harness.connectivity.receiveUserInfo(
            HandoffTestData.message([operation], deviceID: nil)
        )
        harness.connectivity.receiveUserInfo(
            HandoffTestData.message(newOperations, deviceID: "watch-stale")
        )
        harness.connectivity.receiveUserInfo(
            HandoffTestData.message(newOperations, deviceID: nil)
        )
        try? await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertTrue(harness.connectivity.acks.isEmpty)
        XCTAssertTrue(server.requests.isEmpty)
        XCTAssertEqual(holdCalls, 0)

        let revokedServer = HandoffTestServer()
        let revoked = HandoffCoordinatorHarness(
            server: revokedServer, link: HandoffTestData.watchLink(revoked: true)
        )
        defer { revoked.cleanUp() }
        revoked.connectivity.receiveUserInfo(HandoffTestData.message([operation]))
        revoked.connectivity.receiveUserInfo(HandoffTestData.message(newOperations))
        try? await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertTrue(revoked.connectivity.acks.isEmpty)
        XCTAssertTrue(revokedServer.requests.isEmpty)
    }

    func testADefinitive4xxRejectionIsNotHeldAndCarriesCodeAndMessage() async throws {
        let server = HandoffTestServer(activeWorkoutJSON: Fixtures.workoutInProgress)
        server.forcedPostResponse = (
            pathContains: "/sets",
            status: 409,
            body: Data(#"{"error":"The reconciliation window has closed.","code":"reconciliation_window_closed"}"#.utf8)
        )
        let harness = HandoffCoordinatorHarness(server: server)
        defer { harness.cleanUp() }
        var holdCalls = 0
        harness.coordinator.holdHandoffOperation = { _, _ in
            holdCalls += 1
            return .declined
        }
        let operation = HandoffTestData.addSetOperation()

        harness.connectivity.receiveUserInfo(HandoffTestData.message([operation]))
        let acks = await waitForAcks(harness.connectivity, count: 1)
        let ack = try XCTUnwrap(acks.first)
        XCTAssertEqual(ack.status, .rejected)
        XCTAssertEqual(ack.errorCode, "reconciliation_window_closed")
        XCTAssertTrue(ack.errorMessage?.contains("reconciliation window") == true)
        XCTAssertNil(ack.held)
        XCTAssertEqual(holdCalls, 0, "a deterministic refusal is never held")
        XCTAssertTrue(server.committed.isEmpty)
    }

    // MARK: AppModel: hold, provenance, recovery and duplicates

    func testHeldWatchSetKeepsOriginalProvenanceAndReplaysOnce() async throws {
        let server = HandoffTestServer(activeWorkoutJSON: Fixtures.workoutInProgress)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        await harness.launch()
        server.offlinePosts = true
        let operation = HandoffTestData.addSetOperation()

        harness.connectivity.receiveUserInfo(HandoffTestData.message([operation]))
        let acks = await waitForAcks(harness.connectivity, count: 1)
        let ack = try XCTUnwrap(acks.first)
        XCTAssertEqual(ack.status, .accepted)
        XCTAssertEqual(ack.held, true)
        XCTAssertNil(ack.result)

        let queued = try XCTUnwrap(harness.model.pendingOfflineOperations.first)
        XCTAssertEqual(queued.operationId, operation.operationId)
        XCTAssertEqual(queued.workoutId, "workout-1")
        XCTAssertEqual(queued.deviceId, HandoffTestData.watchDeviceID)
        XCTAssertEqual(queued.deviceSeq, 9)
        XCTAssertEqual(queued.clockOffsetSeconds, 30)
        XCTAssertEqual(queued.planWatermark, 2)
        XCTAssertEqual(queued.createdAt.timeIntervalSince1970, HandoffTestData.clock.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(
            queued.createdAtLocal?.timeIntervalSince1970 ?? 0,
            HandoffTestData.clock.addingTimeInterval(-2).timeIntervalSince1970,
            accuracy: 0.001
        )
        XCTAssertEqual(queued.localSetId, -1, "the phone mints its own negative id")
        guard case .addSet(let queuedBody) = queued.body else {
            return XCTFail("expected a queued add-set")
        }
        XCTAssertEqual(queuedBody.originDeviceId, HandoffTestData.watchDeviceID)
        XCTAssertEqual(queuedBody.performedAt, "2026-11-07T16:05:00.000Z")
        XCTAssertEqual(
            harness.model.activeWorkout?.sets?.last?.setId, -1,
            "the optimistic phone row uses the phone-local id"
        )
        XCTAssertEqual(
            harness.model.activeWorkout?.sets?.last?.originDeviceId,
            HandoffTestData.watchDeviceID
        )
        XCTAssertTrue(server.committed.isEmpty, "nothing was committed while the server was unavailable")

        server.offlinePosts = false
        await harness.model.syncOfflineCapture()
        await waitUntil { harness.model.pendingOfflineOperations.isEmpty }
        XCTAssertEqual(server.committedKeys, [operation.operationId])
        XCTAssertEqual(
            server.committedSetRequest(forKey: operation.operationId)?.originDeviceId,
            HandoffTestData.watchDeviceID
        )
        XCTAssertTrue(harness.model.pendingOfflineOperations.isEmpty)
    }

    func testWatchStartSetsAndFinishReplayInOrder() async throws {
        let server = HandoffTestServer()
        let harness = try HandoffModelHarness(server: server, cachedPlan: HandoffTestData.cachedPlan())
        defer { harness.cleanUp() }
        await harness.launch()
        server.offlinePosts = true
        let start = HandoffTestData.startOperation(workoutId: "workout-1")
        let first = HandoffTestData.addSetOperation(setIndex: 1, deviceSeq: 2)
        let second = HandoffTestData.addSetOperation(setIndex: 2, deviceSeq: 3)
        let finish = HandoffTestData.finishOperation(deviceSeq: 4)

        for operation in [start, first, second, finish] {
            harness.connectivity.receiveUserInfo(HandoffTestData.message([operation]))
            _ = await waitForAcks(harness.connectivity, count: harness.connectivity.acks.count + 1)
        }
        let acks = harness.connectivity.acks
        XCTAssertEqual(acks.map(\.status), [.accepted, .accepted, .accepted, .accepted])
        XCTAssertEqual(acks.map(\.held), [true, true, true, true])
        XCTAssertEqual(
            harness.model.pendingOfflineOperations.map(\.operationId),
            [start.operationId, first.operationId, second.operationId, finish.operationId]
        )
        XCTAssertEqual(harness.model.activeWorkout?.workoutId, "workout-1")
        XCTAssertEqual(harness.model.activeWorkout?.ownerDeviceId, HandoffTestData.watchDeviceID)
        XCTAssertEqual(harness.model.activeWorkout?.sets?.map(\.setId), [-1, -2])
        XCTAssertTrue(server.committed.isEmpty)

        server.offlinePosts = false
        await harness.model.syncOfflineCapture()
        await waitUntil { harness.model.pendingOfflineOperations.isEmpty }
        XCTAssertEqual(
            server.committedKeys,
            [start.operationId, first.operationId, second.operationId, finish.operationId]
        )
        XCTAssertEqual(
            server.committed.map(\.path),
            [
                "/api/ios/v1/workouts",
                "/api/ios/v1/workouts/workout-1/sets",
                "/api/ios/v1/workouts/workout-1/sets",
                "/api/ios/v1/workouts/workout-1/complete",
            ]
        )
        XCTAssertNil(harness.model.activeWorkout)
    }

    func testWatchStartWithoutAPlanIsHeldAndReplayed() async throws {
        let server = HandoffTestServer()
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        await harness.launch()
        XCTAssertNil(harness.model.activeWorkout)
        server.offlinePosts = true
        let start = HandoffTestData.startOperation(workoutId: "workout-3")
        let set = HandoffTestData.addSetOperation(workoutId: "workout-3", setIndex: 1)
        let finish = HandoffTestData.finishOperation(workoutId: "workout-3")

        for operation in [start, set, finish] {
            harness.connectivity.receiveUserInfo(HandoffTestData.message([operation]))
            _ = await waitForAcks(harness.connectivity, count: harness.connectivity.acks.count + 1)
        }
        XCTAssertNil(harness.model.activeWorkout, "no plan means no optimistic workout")
        XCTAssertEqual(
            harness.model.pendingOfflineOperations.map(\.operationId),
            [start.operationId, set.operationId, finish.operationId]
        )
        XCTAssertEqual(harness.model.pendingOfflineOperations.map(\.kind), [.start, .addSet, .completeWorkout])

        server.offlinePosts = false
        await harness.model.syncOfflineCapture()
        await waitUntil { harness.model.pendingOfflineOperations.isEmpty }
        XCTAssertEqual(
            server.committedKeys,
            [start.operationId, set.operationId, finish.operationId]
        )
        XCTAssertEqual(
            server.committed.map(\.path),
            [
                "/api/ios/v1/workouts",
                "/api/ios/v1/workouts/workout-3/sets",
                "/api/ios/v1/workouts/workout-3/complete",
            ]
        )
    }

    func testPhoneQueuedSetCommitsBeforeAHeldWatchSet() async throws {
        let server = HandoffTestServer(activeWorkoutJSON: Fixtures.workoutInProgress)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        await harness.launch()
        server.offline = true
        _ = await harness.model.refresh()
        let phoneSaved = await harness.model.addSet(
            AddSetRequest(
                exerciseId: "competition_squat",
                loadKg: 140,
                reps: 5,
                rir: 2,
                velocityMps: nil,
                setIndex: 1,
                planItemIndex: 0
            ),
            idempotencyKey: "phone-set-1"
        )
        XCTAssertTrue(phoneSaved)
        XCTAssertEqual(harness.model.pendingOfflineOperations.map(\.operationId), ["phone-set-1"])

        let watchSet = HandoffTestData.addSetOperation(setIndex: 2)
        harness.connectivity.receiveUserInfo(HandoffTestData.message([watchSet]))
        let acks = await waitForAcks(harness.connectivity, count: 1)
        let ack = try XCTUnwrap(acks.first)
        XCTAssertEqual(ack.status, .accepted)
        XCTAssertEqual(ack.held, true)
        XCTAssertEqual(
            harness.model.pendingOfflineOperations.map(\.operationId),
            ["phone-set-1", watchSet.operationId]
        )

        server.offline = false
        await harness.model.syncOfflineCapture()
        await waitUntil { harness.model.pendingOfflineOperations.isEmpty }
        XCTAssertEqual(server.committedKeys, ["phone-set-1", watchSet.operationId])
        XCTAssertEqual(
            server.committedSetRequest(forKey: watchSet.operationId)?.originDeviceId,
            HandoffTestData.watchDeviceID
        )
        XCTAssertEqual(
            server.committedSetRequest(forKey: "phone-set-1")?.originDeviceId,
            "device-1"
        )
    }

    func testDuplicateWatchDeliveryIsAppliedOnce() async throws {
        let server = HandoffTestServer(activeWorkoutJSON: Fixtures.workoutInProgress)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        await harness.launch()
        let operation = HandoffTestData.addSetOperation(setIndex: 1)
        let message = HandoffTestData.message([operation])

        harness.connectivity.receiveUserInfo(message)
        _ = await waitForAcks(harness.connectivity, count: 1)
        harness.connectivity.receiveUserInfo(message)
        let acks = await waitForAcks(harness.connectivity, count: 2)
        XCTAssertEqual(acks.map(\.status), [.accepted, .accepted])
        XCTAssertEqual(server.committedKeys, [operation.operationId])
        XCTAssertEqual(server.receipts.count, 1)
        XCTAssertEqual(harness.model.activeWorkout?.sets?.count, 1)
        XCTAssertTrue(harness.model.pendingOfflineOperations.isEmpty)
    }

    func testLostAckResendIsAbsorbedByTheServerReceipt() async throws {
        let server = HandoffTestServer(activeWorkoutJSON: Fixtures.workoutInProgress)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        await harness.launch()
        let operation = HandoffTestData.addSetOperation(setIndex: 1)
        let message = HandoffTestData.message([operation])

        harness.connectivity.receiveUserInfo(message)
        _ = await waitForAcks(harness.connectivity, count: 1)
        XCTAssertEqual(server.committedKeys, [operation.operationId])
        // The watch never saw that acknowledgement; it resends the same operation.
        harness.connectivity.clearMessages()
        harness.connectivity.receiveUserInfo(message)
        let acks = await waitForAcks(harness.connectivity, count: 1)
        let ack = try XCTUnwrap(acks.first)
        XCTAssertEqual(ack.status, .accepted)
        XCTAssertEqual(ack.held, false)
        XCTAssertNotNil(ack.result)
        XCTAssertEqual(server.committedKeys, [operation.operationId], "the receipt absorbed the resend")
        XCTAssertEqual(harness.model.activeWorkout?.sets?.count, 1)
        XCTAssertTrue(harness.model.pendingOfflineOperations.isEmpty)
    }

    func testPhoneKilledAfterCommitBeforeAckStillCommitsOnce() async throws {
        // One set already at index 1 makes the watch's index-1 set collide, exercising the phone's
        // remembered merge index across a relaunch so the resent body still matches the receipt.
        let server = HandoffTestServer(activeWorkoutJSON: Fixtures.workoutWithSet)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        await harness.launch()
        let operation = HandoffTestData.addSetOperation(setIndex: 1)
        let message = HandoffTestData.message([operation])

        harness.connectivity.receiveUserInfo(message)
        let firstAcks = await waitForAcks(harness.connectivity, count: 1)
        let firstAck = try XCTUnwrap(firstAcks.first)
        XCTAssertEqual(firstAck.status, .accepted)
        let firstDetail = try decodeWorkout(try XCTUnwrap(firstAck.result))
        XCTAssertEqual(firstDetail.sets?.last?.setIndex, 2, "the colliding index was merged")
        XCTAssertEqual(server.committedKeys, [operation.operationId])
        XCTAssertEqual(harness.model.activeWorkout?.sets?.count, 2)

        // The phone dies before that acknowledgement reaches the watch. A fresh model over the
        // same capture file and pairing sees the watch resend the same operation.
        let relaunchedConnectivity = HandoffWatchConnectivity()
        let relaunched = makeRelaunchModel(
            server: server, harness: harness, connectivity: relaunchedConnectivity
        )
        await relaunched.onLaunch()
        relaunchedConnectivity.receiveUserInfo(message)
        let relaunchedAcks = await waitForAcks(relaunchedConnectivity, count: 1)
        let ack = try XCTUnwrap(relaunchedAcks.first)
        XCTAssertEqual(ack.status, .accepted)
        XCTAssertEqual(ack.held, false)
        XCTAssertEqual(server.committedKeys, [operation.operationId], "one committed operation")
        XCTAssertEqual(relaunched.activeWorkout?.sets?.count, 2)
        XCTAssertTrue(relaunched.pendingOfflineOperations.isEmpty)
        relaunched.watchPairing.stop()
    }

    func testPhoneKilledAfterReceiveBeforeCommitReplaysOnce() async throws {
        let server = HandoffTestServer(activeWorkoutJSON: Fixtures.workoutInProgress)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        await harness.launch()
        server.offlinePosts = true
        let operation = HandoffTestData.addSetOperation(setIndex: 1)
        harness.connectivity.receiveUserInfo(HandoffTestData.message([operation]))
        let heldAcks = await waitForAcks(harness.connectivity, count: 1)
        let heldAck = try XCTUnwrap(heldAcks.first)
        XCTAssertEqual(heldAck.status, .accepted)
        XCTAssertEqual(heldAck.held, true)
        XCTAssertEqual(harness.model.pendingOfflineOperations.map(\.operationId), [operation.operationId])
        // Let the hold-triggered offline replay attempt settle before the phone dies and the server
        // recovers, so the relaunch is what commits the operation.
        try? await Task.sleep(nanoseconds: 120_000_000)

        server.offlinePosts = false
        let relaunched = makeRelaunchModel(server: server, harness: harness)
        await relaunched.onLaunch()
        await waitUntil { relaunched.pendingOfflineOperations.isEmpty }
        XCTAssertEqual(server.committedKeys, [operation.operationId])
        XCTAssertTrue(relaunched.pendingOfflineOperations.isEmpty)
        relaunched.watchPairing.stop()
    }

    func testHeldOperationAcceptedDuringInFlightSyncIsDrainedByFollowUp() async throws {
        let server = HandoffTestServer(activeWorkoutJSON: Fixtures.workoutInProgress)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        await harness.launch()
        server.offline = true
        _ = await harness.model.refresh()
        let phoneSaved = await harness.model.addSet(
            AddSetRequest(
                exerciseId: "competition_squat",
                loadKg: 140,
                reps: 5,
                rir: 2,
                velocityMps: nil,
                setIndex: 1,
                planItemIndex: 0
            ),
            idempotencyKey: "phone-sync"
        )
        XCTAssertTrue(phoneSaved)
        server.offline = false
        server.gateKey = "phone-sync"
        let syncTask = Task { await harness.model.syncOfflineCapture() }
        await waitUntil { server.gatedRequestArrived }
        XCTAssertTrue(server.gatedRequestArrived, "the phone's own set is in flight")

        let watchSet = HandoffTestData.addSetOperation(setIndex: 2)
        harness.connectivity.receiveUserInfo(HandoffTestData.message([watchSet]))
        let acks = await waitForAcks(harness.connectivity, count: 1)
        let ack = try XCTUnwrap(acks.first)
        XCTAssertEqual(ack.status, .accepted)
        XCTAssertEqual(ack.held, true)
        XCTAssertEqual(
            harness.model.pendingOfflineOperations.map(\.operationId),
            ["phone-sync", watchSet.operationId]
        )

        await server.gateRelease.openGate()
        await syncTask.value
        // No explicit second sync: the follow-up pass requested while the first was in flight must
        // drain the watch operation.
        await waitUntil { harness.model.pendingOfflineOperations.isEmpty }
        XCTAssertEqual(server.committedKeys, ["phone-sync", watchSet.operationId])
    }

    func testDefinitiveRejectionLeavesNoOutboxEntry() async throws {
        let server = HandoffTestServer(activeWorkoutJSON: Fixtures.workoutInProgress)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        await harness.launch()
        server.forcedPostResponse = (
            pathContains: "/sets",
            status: 409,
            body: Data(#"{"error":"This set was removed.","code":"late_event_rejected"}"#.utf8)
        )
        let operation = HandoffTestData.addSetOperation(setIndex: 1)

        harness.connectivity.receiveUserInfo(HandoffTestData.message([operation]))
        let acks = await waitForAcks(harness.connectivity, count: 1)
        let ack = try XCTUnwrap(acks.first)
        XCTAssertEqual(ack.status, .rejected)
        XCTAssertEqual(ack.errorCode, "late_event_rejected")
        XCTAssertTrue(ack.errorMessage?.contains("removed") == true)
        XCTAssertNil(ack.held)
        XCTAssertTrue(harness.model.pendingOfflineOperations.isEmpty)
        XCTAssertTrue(server.committed.isEmpty)
    }

    func testWatchFormAndTelemetryKeepOriginalOperationData() async throws {
        let server = HandoffTestServer(activeWorkoutJSON: Fixtures.workoutInProgress)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        await harness.launch()
        server.offlinePosts = true
        let events = HandoffTestData.eventsOperation()
        let form = HandoffTestData.formOperation()

        harness.connectivity.receiveUserInfo(HandoffTestData.message([events, form]))
        let acks = await waitForAcks(harness.connectivity, count: 2)
        XCTAssertEqual(acks.map(\.status), [.accepted, .accepted])
        let queued = harness.model.pendingOfflineOperations
        XCTAssertEqual(queued.map(\.operationId), [events.operationId, form.operationId])
        guard case .executionEvents(let queuedEvents) = queued[0].body else {
            return XCTFail("expected execution events")
        }
        XCTAssertEqual(queuedEvents.map(\.eventId), ["event-1"])
        XCTAssertEqual(queuedEvents.first?.occurredAt, "2026-11-07T16:05:05.000Z")
        XCTAssertEqual(queued[1].localFormId, -1, "the phone mints its own negative form id")
        XCTAssertEqual(harness.model.activeWorkout?.formRating(for: "competition_squat")?.rating, 4)
        XCTAssertEqual(harness.model.formRating(forExerciseId: "competition_squat")?.source, .watch)

        server.offlinePosts = false
        await harness.model.syncOfflineCapture()
        await waitUntil { harness.model.pendingOfflineOperations.isEmpty }
        XCTAssertEqual(server.committedKeys, [events.operationId, form.operationId])
    }

    func testDuplicateWithinOneEnvelopeIsProcessedOnce() async throws {
        let server = HandoffTestServer(activeWorkoutJSON: Fixtures.workoutInProgress)
        let harness = HandoffCoordinatorHarness(server: server)
        defer { harness.cleanUp() }
        let operation = HandoffTestData.addSetOperation(setIndex: 1)

        harness.connectivity.receiveUserInfo(HandoffTestData.message([operation, operation]))
        let acks = await waitForAcks(harness.connectivity, count: 1)
        try? await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(acks.map(\.operationId), [operation.operationId])
        XCTAssertEqual(harness.connectivity.acks.count, 1)
        XCTAssertEqual(server.committedKeys, [operation.operationId])
    }

    func testDuplicateDeliveryWhileHeldIsStoredOnce() async throws {
        let server = HandoffTestServer(activeWorkoutJSON: Fixtures.workoutInProgress)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        await harness.launch()
        server.offlinePosts = true
        let operation = HandoffTestData.addSetOperation(setIndex: 1)
        let message = HandoffTestData.message([operation])

        harness.connectivity.receiveUserInfo(message)
        let firstAcks = await waitForAcks(harness.connectivity, count: 1)
        XCTAssertEqual(firstAcks.first?.status, .accepted)
        XCTAssertEqual(firstAcks.first?.held, true)
        harness.connectivity.receiveUserInfo(message)
        let acks = await waitForAcks(harness.connectivity, count: 2)
        XCTAssertEqual(acks.map(\.status), [.accepted, .accepted])
        XCTAssertEqual(acks.map(\.held), [true, true])
        XCTAssertEqual(
            harness.model.pendingOfflineOperations.map(\.operationId),
            [operation.operationId]
        )
        XCTAssertTrue(server.committed.isEmpty)

        server.offlinePosts = false
        await harness.model.syncOfflineCapture()
        await waitUntil { harness.model.pendingOfflineOperations.isEmpty }
        XCTAssertEqual(server.committedKeys, [operation.operationId])
    }

    func testA5xxHoldsTheWatchSetAndAcksAcceptedHeld() async throws {
        let server = HandoffTestServer(activeWorkoutJSON: Fixtures.workoutInProgress)
        server.forcedPostResponse = (
            pathContains: "/sets",
            status: 503,
            body: Data(#"{"error":"the server is unavailable"}"#.utf8)
        )
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        await harness.launch()
        let operation = HandoffTestData.addSetOperation(setIndex: 1)

        harness.connectivity.receiveUserInfo(HandoffTestData.message([operation]))
        let acks = await waitForAcks(harness.connectivity, count: 1)
        XCTAssertEqual(acks.first?.status, .accepted)
        XCTAssertEqual(acks.first?.held, true)
        XCTAssertEqual(
            harness.model.pendingOfflineOperations.map(\.operationId),
            [operation.operationId]
        )
        XCTAssertTrue(server.committed.isEmpty)
    }
    // MARK: Replay-time add-set renumbering

    func testColdBackgroundInboxCollisionIsRenumberedOnReplay() async throws {
        let server = HandoffTestServer(activeWorkoutJSON: Fixtures.workoutWithSet)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        _ = try harness.captureStore.setActiveWorkout(
            HandoffTestServer.decodeWorkout(Fixtures.workoutWithSet)
        )
        let inboxConnectivity = HandoffWatchConnectivity()
        let inbox = WatchHandoffInbox(
            store: harness.store,
            captureStore: harness.captureStore,
            connectivity: inboxConnectivity
        )
        let operation = HandoffTestData.addSetOperation(setIndex: 1)
        inbox.handleUserInfo(HandoffTestData.message([operation]))
        let heldAck = try XCTUnwrap(inboxConnectivity.acks.first)
        XCTAssertEqual(heldAck.status, .accepted)
        XCTAssertEqual(heldAck.held, true)
        let stored = try XCTUnwrap(harness.captureStore.load().operations.first)
        guard case .addSet(let storedBody) = stored.body else {
            return XCTFail("expected a queued add-set")
        }
        XCTAssertEqual(storedBody.setIndex, 1, "the inbox keeps the watch's raw index")

        await harness.launch()
        await waitUntil { harness.model.pendingOfflineOperations.isEmpty }
        XCTAssertEqual(server.committedKeys, [operation.operationId])
        XCTAssertEqual(
            server.committedSetRequest(forKey: operation.operationId)?.setIndex, 2,
            "the replay merged the colliding index before the first send"
        )
        XCTAssertTrue(harness.model.pendingOfflineOperations.isEmpty)
    }

    func testRenumberedReplayAcceptsDuplicateHandoffResend() async throws {
        let server = HandoffTestServer(activeWorkoutJSON: Fixtures.workoutWithSet)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        _ = try harness.captureStore.setActiveWorkout(
            HandoffTestServer.decodeWorkout(Fixtures.workoutWithSet)
        )
        let inboxConnectivity = HandoffWatchConnectivity()
        let inbox = WatchHandoffInbox(
            store: harness.store,
            captureStore: harness.captureStore,
            connectivity: inboxConnectivity
        )
        let operation = HandoffTestData.addSetOperation(setIndex: 1)
        let message = HandoffTestData.message([operation])
        inbox.handleUserInfo(message)
        XCTAssertEqual(inboxConnectivity.acks.first?.status, .accepted)

        await harness.launch()
        await waitUntil { harness.model.pendingOfflineOperations.isEmpty }
        XCTAssertEqual(server.committedKeys, [operation.operationId])
        XCTAssertEqual(server.committedSetRequest(forKey: operation.operationId)?.setIndex, 2)

        // The watch resends the same operation after a lost acknowledgement. The remembered
        // renumbered index must make the body identical to the committed receipt.
        harness.connectivity.receiveUserInfo(message)
        let acks = await waitForAcks(harness.connectivity, count: 1)
        let ack = try XCTUnwrap(acks.first)
        XCTAssertEqual(ack.status, .accepted)
        XCTAssertEqual(ack.held, false)
        XCTAssertNotNil(ack.result)
        XCTAssertEqual(server.committedKeys, [operation.operationId], "the receipt absorbed the resend")
        XCTAssertEqual(server.receipts.count, 1)
        XCTAssertEqual(harness.model.activeWorkout?.sets?.count, 2)
        XCTAssertTrue(harness.model.pendingOfflineOperations.isEmpty)
    }

    func testQueuedPhoneSetAndInboxSetSharingAnIndexBothCommit() async throws {
        let server = HandoffTestServer(activeWorkoutJSON: Fixtures.workoutInProgress)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        await harness.launch()
        server.offline = true
        _ = await harness.model.refresh()
        let inboxConnectivity = HandoffWatchConnectivity()
        let inbox = WatchHandoffInbox(
            store: harness.store,
            captureStore: harness.captureStore,
            connectivity: inboxConnectivity
        )
        let watchSet = HandoffTestData.addSetOperation(setIndex: 1)
        inbox.handleUserInfo(HandoffTestData.message([watchSet]))
        XCTAssertEqual(inboxConnectivity.acks.first?.held, true)

        let phoneSaved = await harness.model.addSet(
            AddSetRequest(
                exerciseId: "competition_squat",
                loadKg: 140,
                reps: 5,
                rir: 2,
                velocityMps: nil,
                setIndex: 1,
                planItemIndex: 0
            ),
            idempotencyKey: "phone-replay-collision"
        )
        XCTAssertTrue(phoneSaved)
        XCTAssertEqual(
            harness.model.pendingOfflineOperations.map(\.operationId),
            [watchSet.operationId, "phone-replay-collision"]
        )

        server.offline = false
        await harness.model.syncOfflineCapture()
        await waitUntil { harness.model.pendingOfflineOperations.isEmpty }
        XCTAssertEqual(
            server.committedKeys,
            [watchSet.operationId, "phone-replay-collision"]
        )
        XCTAssertEqual(
            server.committedSetRequest(forKey: watchSet.operationId)?.setIndex, 2,
            "the watch set moves past the phone set already in its optimistic view"
        )
        XCTAssertEqual(
            server.committedSetRequest(forKey: "phone-replay-collision")?.setIndex, 1,
            "the phone set keeps the free index"
        )
        XCTAssertEqual(harness.model.activeWorkout?.sets?.count, 2)
    }
    // MARK: Background inbox

    func testBackgroundInboxStoresAcksAndRelaunchReplaysOnce() async throws {
        let server = HandoffTestServer()
        let suite = "WatchHandoffReceiverTests-\(UUID().uuidString)"
        let settingsSuite = "WatchHandoffReceiverSettings-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let settings = UserDefaults(suiteName: settingsSuite)!
        defaults.removePersistentDomain(forName: suite)
        settings.removePersistentDomain(forName: settingsSuite)
        let store = PairedStore(defaults: defaults)
        store.serverURL = server.baseURL
        store.homeServerURL = server.baseURL
        store.serverId = "server-handoff"
        store.device = PairingDevice(deviceID: "device-1", label: "iPhone")
        store.watchLink = HandoffTestData.watchLink()
        let captureURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("watch-handoff-inbox-\(UUID().uuidString).json")
        let captureStore = OfflineCaptureStore(fileURL: captureURL)
        let connectivity = HandoffWatchConnectivity()
        let inbox = WatchHandoffInbox(
            store: store, captureStore: captureStore, connectivity: connectivity
        )
        defer {
            defaults.removePersistentDomain(forName: suite)
            settings.removePersistentDomain(forName: settingsSuite)
            try? FileManager.default.removeItem(at: captureURL)
        }
        let operation = HandoffTestData.addSetOperation(setIndex: 1)

        inbox.handleUserInfo(HandoffTestData.message([operation]))
        let ack = try XCTUnwrap(connectivity.acks.first)
        XCTAssertEqual(ack.status, .accepted)
        XCTAssertEqual(ack.held, true)
        XCTAssertEqual(connectivity.acks.count, 1)
        let stored = try XCTUnwrap(captureStore.load().operations.first)
        XCTAssertEqual(stored.operationId, operation.operationId)
        XCTAssertEqual(stored.deviceId, HandoffTestData.watchDeviceID)
        XCTAssertEqual(stored.localSetId, -1)
        guard case .addSet(let storedBody) = stored.body else {
            return XCTFail("expected a queued add-set")
        }
        XCTAssertEqual(storedBody.originDeviceId, HandoffTestData.watchDeviceID)

        // A fresh AppModel over the same stores drains the inbox-written outbox once.
        let model = AppModel(
            client: IOSAPIClient(transport: server),
            tokens: InMemoryTokenStore(token: "token-abc"),
            store: PairedStore(defaults: defaults),
            healthKitDefaults: settings,
            offlineStore: captureStore,
            watchConnectivity: HandoffWatchConnectivity(),
            phoneHealthKitWriter: FakePhoneHealthKitWorkoutWriter()
        )
        await model.onLaunch()
        await waitUntil { model.pendingOfflineOperations.isEmpty }
        XCTAssertEqual(server.committedKeys, [operation.operationId])
        XCTAssertTrue(model.pendingOfflineOperations.isEmpty)
        model.watchPairing.stop()
    }

    func testBackgroundInboxDuplicateDeliveryIsStoredOnce() throws {
        let suite = "WatchHandoffReceiverTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PairedStore(defaults: defaults)
        store.homeServerURL = HandoffTestData.baseURL
        store.watchLink = HandoffTestData.watchLink()
        let captureURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("watch-handoff-inbox-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: captureURL) }
        let captureStore = OfflineCaptureStore(fileURL: captureURL)
        let connectivity = HandoffWatchConnectivity()
        let inbox = WatchHandoffInbox(
            store: store, captureStore: captureStore, connectivity: connectivity
        )
        let operation = HandoffTestData.addSetOperation()
        let message = HandoffTestData.message([operation])

        inbox.handleUserInfo(message)
        inbox.handleUserInfo(message)
        XCTAssertEqual(try captureStore.load().operations.count, 1)
        let acks = connectivity.acks
        XCTAssertEqual(acks.count, 2)
        XCTAssertEqual(acks.map(\.status), [.accepted, .accepted])
        XCTAssertEqual(acks.map(\.held), [true, true])
    }

    func testBackgroundInboxFileDeliveryIsStored() throws {
        let suite = "WatchHandoffReceiverTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PairedStore(defaults: defaults)
        store.homeServerURL = HandoffTestData.baseURL
        store.watchLink = HandoffTestData.watchLink()
        let captureURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("watch-handoff-inbox-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: captureURL) }
        let captureStore = OfflineCaptureStore(fileURL: captureURL)
        let connectivity = HandoffWatchConnectivity()
        let inbox = WatchHandoffInbox(
            store: store, captureStore: captureStore, connectivity: connectivity
        )
        let operation = HandoffTestData.addSetOperation()
        let file = try HandoffTestData.file([operation])
        defer { try? FileManager.default.removeItem(at: file.url) }

        inbox.handleFile(file.url, metadata: file.metadata)
        XCTAssertEqual(try captureStore.load().operations.map(\.operationId), [operation.operationId])
        XCTAssertEqual(connectivity.acks.count, 1)
        XCTAssertEqual(connectivity.acks.first?.status, .accepted)
        XCTAssertEqual(connectivity.acks.first?.held, true)
    }

    func testBackgroundInboxStorageFailureReturnsRetryNeverAccepted() throws {
        let suite = "WatchHandoffReceiverTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PairedStore(defaults: defaults)
        store.homeServerURL = HandoffTestData.baseURL
        store.watchLink = HandoffTestData.watchLink()
        let blockedURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("watch-handoff-blocked-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: blockedURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: blockedURL) }
        let captureStore = OfflineCaptureStore(fileURL: blockedURL)
        let connectivity = HandoffWatchConnectivity()
        let inbox = WatchHandoffInbox(
            store: store, captureStore: captureStore, connectivity: connectivity
        )
        let operations = [
            HandoffTestData.addSetOperation(setIndex: 1),
            HandoffTestData.addSetOperation(setIndex: 2),
        ]

        inbox.handleUserInfo(HandoffTestData.message(operations))
        let acks = connectivity.acks
        XCTAssertEqual(acks.map(\.operationId), operations.map(\.operationId))
        XCTAssertEqual(acks.map(\.status), [.retry, .retry])
        XCTAssertFalse(acks.contains { $0.status == .accepted })
    }

    func testBackgroundInboxDropsStaleRevokedAndMissingSenders() throws {
        let suite = "WatchHandoffReceiverTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PairedStore(defaults: defaults)
        store.homeServerURL = HandoffTestData.baseURL
        store.watchLink = HandoffTestData.watchLink()
        let captureURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("watch-handoff-inbox-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: captureURL) }
        let captureStore = OfflineCaptureStore(fileURL: captureURL)
        let connectivity = HandoffWatchConnectivity()
        let inbox = WatchHandoffInbox(
            store: store, captureStore: captureStore, connectivity: connectivity
        )
        let operation = HandoffTestData.addSetOperation()
        let newOperations = [
            HandoffTestData.updateSetOperation(),
            HandoffTestData.removeSetOperation(),
            HandoffTestData.abandonOperation(),
        ]

        inbox.handleUserInfo(HandoffTestData.message([operation], deviceID: "watch-stale"))
        inbox.handleUserInfo(HandoffTestData.message([operation], deviceID: nil))
        inbox.handleUserInfo(HandoffTestData.message(newOperations, deviceID: "watch-stale"))
        inbox.handleUserInfo(HandoffTestData.message(newOperations, deviceID: nil))
        XCTAssertTrue(connectivity.acks.isEmpty)
        XCTAssertTrue(try captureStore.load().operations.isEmpty)

        let revokedDefaultsSuite = "WatchHandoffReceiverTests-\(UUID().uuidString)"
        let revokedDefaults = UserDefaults(suiteName: revokedDefaultsSuite)!
        revokedDefaults.removePersistentDomain(forName: revokedDefaultsSuite)
        defer { revokedDefaults.removePersistentDomain(forName: revokedDefaultsSuite) }
        let revokedStore = PairedStore(defaults: revokedDefaults)
        revokedStore.homeServerURL = HandoffTestData.baseURL
        revokedStore.watchLink = HandoffTestData.watchLink(revoked: true)
        let revokedConnectivity = HandoffWatchConnectivity()
        let revokedInbox = WatchHandoffInbox(
            store: revokedStore, captureStore: captureStore, connectivity: revokedConnectivity
        )
        revokedInbox.handleUserInfo(HandoffTestData.message([operation]))
        revokedInbox.handleUserInfo(HandoffTestData.message(newOperations))
        XCTAssertTrue(revokedConnectivity.acks.isEmpty)
        XCTAssertTrue(try captureStore.load().operations.isEmpty)
    }

    // MARK: Corrections, removals and abandon (WP4, D-R8)

    func testCommittedCorrectionRemovalAndAbandonThroughHandoffCarryResults() async throws {
        let server = HandoffTestServer(activeWorkoutJSON: Fixtures.workoutWithSet)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        await harness.launch()
        let update = HandoffTestData.updateSetOperation()
        let removal = HandoffTestData.removeSetOperation()
        let abandon = HandoffTestData.abandonOperation()

        harness.connectivity.receiveUserInfo(HandoffTestData.message([update]))
        var acks = await waitForAcks(harness.connectivity, count: 1)
        var ack = try XCTUnwrap(acks.first)
        XCTAssertEqual(ack.operationId, update.operationId)
        XCTAssertEqual(ack.status, .accepted)
        XCTAssertEqual(ack.held, false)
        var detail = try decodeWorkout(try XCTUnwrap(ack.result))
        XCTAssertEqual(detail.sets?.first?.loadKg, 155)
        XCTAssertEqual(detail.sets?.first?.reps, 5)
        XCTAssertEqual(detail.sets?.first?.rir, 1)
        XCTAssertEqual(detail.sets?.first?.velocity, 0.7)
        XCTAssertEqual(harness.model.activeWorkout?.sets?.first?.loadKg, 155)
        XCTAssertEqual(server.committedKeys, [update.operationId])
        XCTAssertEqual(
            server.committedUpdateSetRequest(forKey: update.operationId)?.setId, 1
        )

        harness.connectivity.receiveUserInfo(HandoffTestData.message([removal]))
        acks = await waitForAcks(harness.connectivity, count: 2)
        ack = try XCTUnwrap(acks.last)
        XCTAssertEqual(ack.operationId, removal.operationId)
        XCTAssertEqual(ack.status, .accepted)
        XCTAssertEqual(ack.held, false)
        detail = try decodeWorkout(try XCTUnwrap(ack.result))
        XCTAssertTrue((detail.sets ?? []).isEmpty)
        XCTAssertTrue((harness.model.activeWorkout?.sets ?? []).isEmpty)
        XCTAssertEqual(server.committedKeys, [update.operationId, removal.operationId])
        XCTAssertEqual(
            server.committedRemoveSetRequest(forKey: removal.operationId)?.setId, 1
        )

        harness.connectivity.receiveUserInfo(HandoffTestData.message([abandon]))
        acks = await waitForAcks(harness.connectivity, count: 3)
        ack = try XCTUnwrap(acks.last)
        XCTAssertEqual(ack.operationId, abandon.operationId)
        XCTAssertEqual(ack.status, .accepted)
        XCTAssertEqual(ack.held, false)
        detail = try decodeWorkout(try XCTUnwrap(ack.result))
        XCTAssertEqual(detail.status, "abandoned")
        XCTAssertEqual(
            server.committedKeys,
            [update.operationId, removal.operationId, abandon.operationId]
        )
        XCTAssertEqual(
            server.committed.map(\.path),
            [
                "/api/ios/v1/workouts/workout-1/update-set",
                "/api/ios/v1/workouts/workout-1/remove-set",
                "/api/ios/v1/workouts/workout-1/abandon",
            ]
        )
        XCTAssertNil(harness.model.activeWorkout)
        XCTAssertNil(try harness.captureStore.load().activeWorkout)
        await waitUntil { harness.model.today?.activeWorkout == nil }
    }

    func testHeldWatchCorrectionKeepsProvenanceAndReplaysOnce() async throws {
        let server = HandoffTestServer(activeWorkoutJSON: Fixtures.workoutWithSet)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        await harness.launch()
        server.offlinePosts = true
        let operation = HandoffTestData.updateSetOperation()

        harness.connectivity.receiveUserInfo(HandoffTestData.message([operation]))
        let acks = await waitForAcks(harness.connectivity, count: 1)
        let ack = try XCTUnwrap(acks.first)
        XCTAssertEqual(ack.status, .accepted)
        XCTAssertEqual(ack.held, true)
        XCTAssertNil(ack.result)

        let queued = try XCTUnwrap(harness.model.pendingOfflineOperations.first)
        XCTAssertEqual(queued.operationId, operation.operationId)
        XCTAssertEqual(queued.kind, .updateSet)
        XCTAssertEqual(queued.deviceId, HandoffTestData.watchDeviceID)
        XCTAssertEqual(queued.deviceSeq, 10)
        XCTAssertEqual(queued.clockOffsetSeconds, 30)
        XCTAssertEqual(queued.planWatermark, 2)
        XCTAssertEqual(
            queued.createdAt.timeIntervalSince1970,
            HandoffTestData.clock.addingTimeInterval(300).timeIntervalSince1970,
            accuracy: 0.001
        )
        XCTAssertEqual(
            queued.createdAtLocal?.timeIntervalSince1970 ?? 0,
            HandoffTestData.clock.addingTimeInterval(298).timeIntervalSince1970,
            accuracy: 0.001
        )
        guard case .updateSet(let queuedBody) = queued.body else {
            return XCTFail("expected a queued correction")
        }
        XCTAssertEqual(queuedBody.setId, 1)
        XCTAssertEqual(queuedBody.loadKg, 155)
        XCTAssertEqual(queuedBody.reps, 5)
        XCTAssertEqual(queuedBody.rir, 1)
        XCTAssertEqual(queuedBody.velocityMps, 0.7)
        XCTAssertEqual(harness.model.activeWorkout?.sets?.first?.loadKg, 155)
        XCTAssertEqual(harness.model.activeWorkout?.sets?.first?.reps, 5)
        XCTAssertTrue(harness.model.pendingSetCorrections.contains(1))
        XCTAssertTrue(server.committed.isEmpty)

        server.offlinePosts = false
        await harness.model.syncOfflineCapture()
        await waitUntil { harness.model.pendingOfflineOperations.isEmpty }
        XCTAssertEqual(server.committedKeys, [operation.operationId])
        XCTAssertEqual(
            server.committedUpdateSetRequest(forKey: operation.operationId)?.loadKg, 155
        )
        XCTAssertEqual(harness.model.activeWorkout?.sets?.first?.loadKg, 155)
        XCTAssertFalse(harness.model.pendingSetCorrections.contains(1))
    }

    func testHeldWatchRemovalReplaysAndPushesRemovedSetId() async throws {
        let server = HandoffTestServer(activeWorkoutJSON: Fixtures.workoutWithSet)
        let connectivity = HandoffWatchConnectivity()
        connectivity.isWatchAppInstalled = true
        let harness = try HandoffModelHarness(server: server, connectivity: connectivity)
        defer { harness.cleanUp() }
        await harness.launch()
        server.offlinePosts = true
        let operation = HandoffTestData.removeSetOperation()

        harness.connectivity.receiveUserInfo(HandoffTestData.message([operation]))
        let acks = await waitForAcks(harness.connectivity, count: 1)
        let ack = try XCTUnwrap(acks.first)
        XCTAssertEqual(ack.status, .accepted)
        XCTAssertEqual(ack.held, true)
        XCTAssertNil(ack.result)

        let queued = try XCTUnwrap(harness.model.pendingOfflineOperations.first)
        XCTAssertEqual(queued.operationId, operation.operationId)
        XCTAssertEqual(queued.kind, .removeSet)
        XCTAssertEqual(queued.deviceId, HandoffTestData.watchDeviceID)
        XCTAssertEqual(queued.deviceSeq, 11)
        XCTAssertEqual(queued.clockOffsetSeconds, 30)
        XCTAssertEqual(queued.planWatermark, 2)
        XCTAssertTrue((harness.model.activeWorkout?.sets ?? []).isEmpty)
        XCTAssertNil(
            harness.model.offlineCapture?.removedServerSetIds,
            "an uncommitted removal must not tell the watch to drop the row"
        )
        XCTAssertTrue(server.committed.isEmpty)

        server.offlinePosts = false
        await harness.model.syncOfflineCapture()
        await waitUntil { harness.model.pendingOfflineOperations.isEmpty }
        XCTAssertEqual(server.committedKeys, [operation.operationId])
        XCTAssertEqual(
            server.committedRemoveSetRequest(forKey: operation.operationId)?.setId, 1
        )
        XCTAssertTrue((harness.model.activeWorkout?.sets ?? []).isEmpty)
        XCTAssertEqual(harness.model.offlineCapture?.removedServerSetIds, [1])
        let pushed = harness.connectivity.userInfos
            .compactMap { $0["execution"] as? String }
            .compactMap(RemoteExecutionPayload.decode)
            .last { $0.removedSetIds?.contains(1) == true }
        XCTAssertNotNil(pushed, "the acknowledged removal must reach the watch")
    }

    func testHeldUpdateRemovalAndAbandonKeepOrderAndReplayOnce() async throws {
        let server = HandoffTestServer(activeWorkoutJSON: Fixtures.workoutWithSet)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        await harness.launch()
        server.offlinePosts = true
        let update = HandoffTestData.updateSetOperation()
        let removal = HandoffTestData.removeSetOperation()
        let abandon = HandoffTestData.abandonOperation()

        for (index, operation) in [update, removal, abandon].enumerated() {
            harness.connectivity.receiveUserInfo(HandoffTestData.message([operation]))
            let acks = await waitForAcks(harness.connectivity, count: index + 1)
            XCTAssertEqual(acks[index].operationId, operation.operationId)
            XCTAssertEqual(acks[index].status, .accepted)
            XCTAssertEqual(acks[index].held, true)
            XCTAssertNil(acks[index].result)
        }

        XCTAssertEqual(
            harness.model.pendingOfflineOperations.map(\.operationId),
            [update.operationId, removal.operationId, abandon.operationId]
        )
        XCTAssertEqual(
            harness.model.pendingOfflineOperations.map(\.kind),
            [.updateSet, .removeSet, .abandon]
        )
        XCTAssertNil(harness.model.activeWorkout)
        XCTAssertNil(try harness.captureStore.load().activeWorkout)
        XCTAssertTrue(server.committed.isEmpty)

        server.offlinePosts = false
        await harness.model.syncOfflineCapture()
        await waitUntil { harness.model.pendingOfflineOperations.isEmpty }
        XCTAssertEqual(
            server.committedKeys,
            [update.operationId, removal.operationId, abandon.operationId]
        )
        XCTAssertEqual(
            server.committed.map(\.path),
            [
                "/api/ios/v1/workouts/workout-1/update-set",
                "/api/ios/v1/workouts/workout-1/remove-set",
                "/api/ios/v1/workouts/workout-1/abandon",
            ]
        )
        XCTAssertNil(harness.model.activeWorkout)
        XCTAssertNil(try harness.captureStore.load().activeWorkout)
    }

    func testPhoneQueuedWorkCommitsBeforeWatchCorrectionRemovalAndAbandon() async throws {
        let server = HandoffTestServer(activeWorkoutJSON: Fixtures.workoutWithSet)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        await harness.launch()
        server.offline = true
        _ = await harness.model.refresh()
        let phoneSaved = await harness.model.addSet(
            AddSetRequest(
                exerciseId: "competition_squat",
                loadKg: 140,
                reps: 5,
                rir: 2,
                velocityMps: nil,
                setIndex: 2,
                planItemIndex: 0
            ),
            idempotencyKey: "phone-set-1"
        )
        XCTAssertTrue(phoneSaved)
        let update = HandoffTestData.updateSetOperation()
        let removal = HandoffTestData.removeSetOperation()
        let abandon = HandoffTestData.abandonOperation()

        for operation in [update, removal, abandon] {
            harness.connectivity.receiveUserInfo(HandoffTestData.message([operation]))
            let acks = await waitForAcks(
                harness.connectivity, count: harness.connectivity.acks.count + 1
            )
            XCTAssertEqual(acks.last?.operationId, operation.operationId)
            XCTAssertEqual(acks.last?.status, .accepted)
            XCTAssertEqual(acks.last?.held, true)
        }
        XCTAssertEqual(
            harness.model.pendingOfflineOperations.map(\.operationId),
            ["phone-set-1", update.operationId, removal.operationId, abandon.operationId]
        )
        XCTAssertNil(harness.model.activeWorkout)
        XCTAssertTrue(server.committed.isEmpty)

        server.offline = false
        await harness.model.syncOfflineCapture()
        await waitUntil { harness.model.pendingOfflineOperations.isEmpty }
        XCTAssertEqual(
            server.committedKeys,
            ["phone-set-1", update.operationId, removal.operationId, abandon.operationId]
        )
        XCTAssertNil(harness.model.activeWorkout)
    }

    func testDuplicateAndLostAckResendsForUpdateRemovalAndAbandonAreAbsorbed() async throws {
        let server = HandoffTestServer(activeWorkoutJSON: Fixtures.workoutWithSet)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        await harness.launch()
        let update = HandoffTestData.updateSetOperation()
        let removal = HandoffTestData.removeSetOperation()
        let abandon = HandoffTestData.abandonOperation()
        let messages = [
            (update, HandoffTestData.message([update])),
            (removal, HandoffTestData.message([removal])),
            (abandon, HandoffTestData.message([abandon])),
        ]

        for (operation, message) in messages {
            harness.connectivity.receiveUserInfo(message)
            var acks = await waitForAcks(harness.connectivity, count: 1)
            XCTAssertEqual(acks.first?.status, .accepted)
            XCTAssertEqual(acks.first?.held, false)
            XCTAssertNotNil(acks.first?.result)
            // The watch never saw that acknowledgement and resends the same operation.
            harness.connectivity.clearMessages()
            harness.connectivity.receiveUserInfo(message)
            acks = await waitForAcks(harness.connectivity, count: 1)
            let ack = try XCTUnwrap(acks.first)
            XCTAssertEqual(ack.operationId, operation.operationId)
            XCTAssertEqual(ack.status, .accepted)
            XCTAssertEqual(ack.held, false)
            XCTAssertNotNil(ack.result)
            harness.connectivity.clearMessages()
        }
        XCTAssertEqual(
            server.committedKeys,
            [update.operationId, removal.operationId, abandon.operationId]
        )
        XCTAssertEqual(server.receipts.count, 3)
        XCTAssertNil(harness.model.activeWorkout)
        XCTAssertTrue(harness.model.pendingOfflineOperations.isEmpty)
        await waitUntil { harness.model.today?.activeWorkout == nil }
    }

    func testDuplicateHeldUpdateIsStoredOnce() async throws {
        let server = HandoffTestServer(activeWorkoutJSON: Fixtures.workoutWithSet)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        await harness.launch()
        server.offlinePosts = true
        let operation = HandoffTestData.updateSetOperation()
        let message = HandoffTestData.message([operation])

        harness.connectivity.receiveUserInfo(message)
        _ = await waitForAcks(harness.connectivity, count: 1)
        harness.connectivity.receiveUserInfo(message)
        let acks = await waitForAcks(harness.connectivity, count: 2)
        XCTAssertEqual(acks.map(\.status), [.accepted, .accepted])
        XCTAssertEqual(acks.map(\.held), [true, true])
        XCTAssertEqual(
            harness.model.pendingOfflineOperations.map(\.operationId),
            [operation.operationId]
        )
        XCTAssertEqual(harness.model.activeWorkout?.sets?.first?.loadKg, 155)
        XCTAssertTrue(server.committed.isEmpty)
    }

    func testAbandonWithNoActiveWorkoutSettlesWithoutSending() async throws {
        let server = HandoffTestServer()
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        let inboxConnectivity = HandoffWatchConnectivity()
        let inbox = WatchHandoffInbox(
            store: harness.store,
            captureStore: harness.captureStore,
            connectivity: inboxConnectivity
        )
        let abandon = HandoffTestData.abandonOperation()
        inbox.handleUserInfo(HandoffTestData.message([abandon]))
        XCTAssertEqual(inboxConnectivity.acks.first?.status, .accepted)
        XCTAssertEqual(inboxConnectivity.acks.first?.held, true)

        await harness.launch()
        await waitUntil { harness.model.pendingOfflineOperations.isEmpty }
        XCTAssertTrue(harness.model.pendingOfflineOperations.isEmpty)
        XCTAssertNil(harness.model.activeWorkout)
        XCTAssertNil(harness.model.offlineSyncError)
        XCTAssertNil(try harness.captureStore.load().activeWorkout)
        XCTAssertTrue(
            server.postPaths.isEmpty,
            "the pre-check settled the abandon without sending it"
        )
    }

    func testAbandonReplaySettlesWhenServerSaysNotActiveOrNotFound() async throws {
        let cases = [
            (code: "workout_not_active", status: 409),
            (code: "workout_not_found", status: 404),
        ]
        for testCase in cases {
            let server = HandoffTestServer(activeWorkoutJSON: Fixtures.workoutWithSet)
            let harness = try HandoffModelHarness(server: server)
            defer { harness.cleanUp() }
            let inboxConnectivity = HandoffWatchConnectivity()
            let inbox = WatchHandoffInbox(
                store: harness.store,
                captureStore: harness.captureStore,
                connectivity: inboxConnectivity
            )
            let abandon = HandoffTestData.abandonOperation()
            inbox.handleUserInfo(HandoffTestData.message([abandon]))
            XCTAssertEqual(inboxConnectivity.acks.first?.status, .accepted)
            server.forcedPostResponse = (
                pathContains: "/abandon",
                status: testCase.status,
                body: Data(
                    #"{"error":"ended","code":"\#(testCase.code)"}"#.utf8
                )
            )
            server.onForcedPostResponse = { [weak server] in
                // The refusal means the session already ended elsewhere: the next read must
                // reflect that rather than advertising the ended workout as active.
                server?.activeWorkout = nil
            }

            await harness.launch()
            await waitUntil { harness.model.pendingOfflineOperations.isEmpty }
            XCTAssertTrue(
                harness.model.pendingOfflineOperations.isEmpty,
                "\(testCase.code) should settle the abandon"
            )
            XCTAssertNil(harness.model.activeWorkout)
            XCTAssertNil(harness.model.offlineSyncError)
            XCTAssertNil(try harness.captureStore.load().activeWorkout)
            XCTAssertTrue(server.committed.isEmpty)
        }
    }

    func testBackgroundInboxAppliesUpdateRemovalAndAbandonOptimistically() async throws {
        let server = HandoffTestServer(activeWorkoutJSON: Fixtures.workoutWithSet)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        _ = try harness.captureStore.setActiveWorkout(
            HandoffTestServer.decodeWorkout(Fixtures.workoutWithSet)
        )
        let connectivity = HandoffWatchConnectivity()
        let inbox = WatchHandoffInbox(
            store: harness.store,
            captureStore: harness.captureStore,
            connectivity: connectivity
        )
        let update = HandoffTestData.updateSetOperation()
        let removal = HandoffTestData.removeSetOperation()
        let abandon = HandoffTestData.abandonOperation()

        inbox.handleUserInfo(HandoffTestData.message([update]))
        var capture = try harness.captureStore.load()
        let stored = try XCTUnwrap(capture.operations.last)
        XCTAssertEqual(stored.operationId, update.operationId)
        XCTAssertEqual(stored.kind, .updateSet)
        XCTAssertEqual(stored.deviceId, HandoffTestData.watchDeviceID)
        XCTAssertEqual(stored.deviceSeq, 10)
        XCTAssertEqual(capture.activeWorkout?.sets?.first?.loadKg, 155)
        XCTAssertEqual(capture.activeWorkout?.sets?.first?.reps, 5)

        inbox.handleUserInfo(HandoffTestData.message([removal]))
        capture = try harness.captureStore.load()
        XCTAssertEqual(
            capture.operations.map(\.operationId),
            [update.operationId, removal.operationId]
        )
        XCTAssertTrue((capture.activeWorkout?.sets ?? []).isEmpty)
        XCTAssertNil(capture.removedServerSetIds)

        inbox.handleUserInfo(HandoffTestData.message([abandon]))
        capture = try harness.captureStore.load()
        XCTAssertEqual(
            capture.operations.map(\.operationId),
            [update.operationId, removal.operationId, abandon.operationId]
        )
        XCTAssertNil(
            capture.activeWorkout,
            "abandon clears the session while keeping earlier queued work"
        )
        XCTAssertNil(capture.removedServerSetIds)
        XCTAssertEqual(connectivity.acks.count, 3)
        XCTAssertEqual(connectivity.acks.map(\.status), [.accepted, .accepted, .accepted])
        XCTAssertEqual(connectivity.acks.map(\.held), [true, true, true])
        XCTAssertTrue(server.committed.isEmpty)

        await harness.launch()
        await waitUntil { harness.model.pendingOfflineOperations.isEmpty }
        XCTAssertEqual(
            server.committedKeys,
            [update.operationId, removal.operationId, abandon.operationId]
        )
        XCTAssertNil(harness.model.activeWorkout)
    }

    func testBackgroundInboxDuplicateUpdateRemovalAndAbandonStoredOnce() throws {
        let server = HandoffTestServer(activeWorkoutJSON: Fixtures.workoutWithSet)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        _ = try harness.captureStore.setActiveWorkout(
            HandoffTestServer.decodeWorkout(Fixtures.workoutWithSet)
        )
        let connectivity = HandoffWatchConnectivity()
        let inbox = WatchHandoffInbox(
            store: harness.store,
            captureStore: harness.captureStore,
            connectivity: connectivity
        )
        let update = HandoffTestData.updateSetOperation()
        let removal = HandoffTestData.removeSetOperation()
        let abandon = HandoffTestData.abandonOperation()
        for operation in [update, removal, abandon] {
            let message = HandoffTestData.message([operation])
            inbox.handleUserInfo(message)
            inbox.handleUserInfo(message)
        }
        let capture = try harness.captureStore.load()
        XCTAssertEqual(
            capture.operations.map(\.operationId),
            [update.operationId, removal.operationId, abandon.operationId]
        )
        XCTAssertNil(capture.activeWorkout)
        XCTAssertEqual(connectivity.acks.count, 6)
        XCTAssertEqual(
            connectivity.acks.map(\.status),
            Array(repeating: WatchHandoffAckStatus.accepted, count: 6)
        )
        XCTAssertEqual(
            connectivity.acks.map(\.held),
            Array(repeating: true, count: 6)
        )
    }

    func testBackgroundInboxStorageFailureForUpdateRemovalAndAbandonReturnsRetry() throws {
        let server = HandoffTestServer(activeWorkoutJSON: Fixtures.workoutWithSet)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        let blockedURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("watch-handoff-blocked-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: blockedURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: blockedURL) }
        let blockedStore = OfflineCaptureStore(fileURL: blockedURL)
        let connectivity = HandoffWatchConnectivity()
        let inbox = WatchHandoffInbox(
            store: harness.store, captureStore: blockedStore, connectivity: connectivity
        )
        let operations = [
            HandoffTestData.updateSetOperation(),
            HandoffTestData.removeSetOperation(),
            HandoffTestData.abandonOperation(),
        ]

        inbox.handleUserInfo(HandoffTestData.message(operations))
        let acks = connectivity.acks
        XCTAssertEqual(acks.map(\.operationId), operations.map(\.operationId))
        XCTAssertEqual(acks.map(\.status), [.retry, .retry, .retry])
        XCTAssertFalse(acks.contains { $0.status == .accepted })
    }

    func testPendingAbandonCannotBeCancelled() async throws {
        let server = HandoffTestServer()
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        let abandon = HandoffTestData.abandonOperation()
        let entry = try XCTUnwrap(
            abandon.outboxOperation(stampingOriginDeviceId: HandoffTestData.watchDeviceID)
        )
        _ = try harness.captureStore.record(entry)
        let model = AppModel(
            client: IOSAPIClient(transport: server),
            tokens: InMemoryTokenStore(token: "token-abc"),
            store: PairedStore(defaults: harness.defaults),
            healthKitDefaults: harness.settings,
            offlineStore: harness.captureStore,
            phoneHealthKitWriter: FakePhoneHealthKitWorkoutWriter()
        )

        let cancelled = await model.cancelOfflineOperation(abandon.operationId)
        XCTAssertFalse(cancelled)
        XCTAssertEqual(
            model.mutationError,
            "The watch already ended this workout. The iPhone must finish discarding it."
        )
        XCTAssertEqual(
            try harness.captureStore.load().operations.map(\.operationId),
            [abandon.operationId]
        )
    }

    func testConflictedAbandonCanBeDiscarded() async throws {
        let server = HandoffTestServer(activeWorkoutJSON: Fixtures.workoutWithSet)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        let abandon = HandoffTestData.abandonOperation()
        let entry = try XCTUnwrap(
            abandon.outboxOperation(stampingOriginDeviceId: HandoffTestData.watchDeviceID)
        )
        _ = try harness.captureStore.record(entry)
        server.forcedPostResponse = (
            pathContains: "/abandon",
            status: 400,
            body: Data(#"{"error":"invalid abandon","code":"validation_failed"}"#.utf8)
        )

        await harness.launch()
        let queued = try XCTUnwrap(harness.model.pendingOfflineOperations.first)
        XCTAssertEqual(queued.kind, .abandon)
        XCTAssertEqual(queued.state, .conflict)
        XCTAssertNotNil(harness.model.offlineSyncError)
        XCTAssertNil(harness.model.activeWorkout)

        let discarded = await harness.model.discardOfflineOperation(abandon.operationId)
        XCTAssertTrue(discarded)
        XCTAssertTrue(harness.model.pendingOfflineOperations.isEmpty)
        XCTAssertNil(harness.model.offlineSyncError)
        XCTAssertNil(harness.model.activeWorkout)
    }
}
