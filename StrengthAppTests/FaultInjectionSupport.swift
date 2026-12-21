import Foundation
import WatchConnectivity
import XCTest
@testable import StrengthApp
import StrengthCore

// Shared fault-injection test support for the offline execution matrix.
// Production types stay untouched: these doubles implement the existing transport and clock seams.

// MARK: - Clock

/// A thread-safe clock injected through the existing `now:` seams of the capture store, watch
/// engine, handoff inbox and in-memory server. Tests advance it explicitly instead of sleeping.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ date: Date) {
        self.current = date
    }

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(by seconds: TimeInterval) {
        lock.lock()
        current = current.addingTimeInterval(seconds)
        lock.unlock()
    }

    func set(_ date: Date) {
        lock.lock()
        current = date
        lock.unlock()
    }

    /// A closure suitable for the `now:` parameter of the time-seamed test doubles.
    var provider: () -> Date {
        { [weak self] in self?.now ?? Date() }
    }
}

// MARK: - WatchConnectivity and handoff fault transport

/// A deterministic dual-role WatchConnectivity double.
///
/// On the phone side it implements `WatchConnectivitySession`, recording queued user-info, file
/// and application-context transfers; on the watch side it implements the durable `WatchHandoffTransport`.
/// Deliveries can be held, flushed later, duplicated, dropped or delivered straight to the paired
/// side, so the fault matrix never needs timers or sleeps to coordinate a transfer.
/// `isWatchAppInstalled` defaults to false on purpose: a personal-team direct install reports that,
/// so acks and capability advertisements must not depend on it.
@MainActor
final class FaultWatchConnectivity: WatchConnectivitySession, WatchHandoffTransport {
    weak var delegate: WatchConnectivitySessionDelegate?
    var isSupported = true
    var isPaired = true
    var isWatchAppInstalled = false
    var isReachable = true
    var activationState: WCSessionActivationState = .activated
    var receivedApplicationContext: [String: Any] = [:]
    private(set) var updates: [[String: Any]] = []
    /// Phone-to-watch user-info transfers in the order they were queued (acks and capabilities).
    private(set) var userInfos: [[String: Any]] = []
    private(set) var fileTransfers: [(URL, [String: Any])] = []

    // Watch-side handoff transport.
    var supportsDurableHandoff = true
    var supportedHandoffOperations: Set<WatchRelayOperation> = WatchHandoffOperationSupport.full
    /// When false, watch handoffs stay queued until `deliverQueuedHandoffsToPhone()` is called.
    var deliversToPhone = true
    /// When false, a queued phone acknowledgement is recorded but never applied to the watch.
    var deliversAcksToWatch = true
    /// Per-ack hold/drop hook for modelling a lost acknowledgement.
    var shouldDropAck: ((WatchHandoffAck) -> Bool)?
    /// Applies a delivered acknowledgement to the watch engine under test.
    var onAck: ((WatchHandoffAck) -> Void)?

    /// Watch-to-phone user-info and file transfers in the order they were handed to the transport.
    private(set) var sentUserInfos: [[String: Any]] = []
    private(set) var sentFiles: [(data: Data, metadata: [String: Any])] = []
    /// Every acknowledgement the phone queued, including ones the watch never received.
    private(set) var deliveredAcks: [WatchHandoffAck] = []

    private enum QueuedHandoff {
        case userInfo([String: Any])
        case file(data: Data, metadata: [String: Any])
    }

    private var queuedHandoffs: [QueuedHandoff] = []
    private var ackWaiters: [(count: Int, continuation: CheckedContinuation<[WatchHandoffAck], Never>)] = []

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
            if deliversAcksToWatch, shouldDropAck?(ack) != true {
                deliveredAcks.append(ack)
                onAck?(ack)
            }
        }
        resumeAckWaiters()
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

    func sendHandoffUserInfo(_ userInfo: [String: Any]) {
        sentUserInfos.append(userInfo)
        if deliversToPhone {
            delegate?.watchConnectivityDidReceiveUserInfo(userInfo)
        } else {
            queuedHandoffs.append(.userInfo(userInfo))
        }
    }

    func sendHandoffFile(_ data: Data, metadata: [String: Any]) {
        sentFiles.append((data: data, metadata: metadata))
        if deliversToPhone {
            deliverFileToPhone(data: data, metadata: metadata)
        } else {
            queuedHandoffs.append(.file(data: data, metadata: metadata))
        }
    }

    /// Delivers every held watch-to-phone transfer in its original order and clears the queue.
    func deliverQueuedHandoffsToPhone() {
        let transfers = queuedHandoffs
        queuedHandoffs.removeAll()
        for transfer in transfers {
            switch transfer {
            case .userInfo(let userInfo):
                delegate?.watchConnectivityDidReceiveUserInfo(userInfo)
            case .file(let data, let metadata):
                deliverFileToPhone(data: data, metadata: metadata)
            }
        }
    }

    private func deliverFileToPhone(data: Data, metadata: [String: Any]) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("fault-handoff-\(UUID().uuidString).json")
        guard (try? data.write(to: url)) != nil else { return }
        delegate?.watchConnectivityDidReceiveFile(url, metadata: metadata)
        try? FileManager.default.removeItem(at: url)
    }

    /// The phone-side acknowledgements in the order they were queued.
    var acks: [WatchHandoffAck] {
        userInfos.compactMap(WatchHandoffAck.decode)
    }

    /// The capability advertisements the phone queued.
    var capabilities: [WatchHandoffCapability] {
        userInfos.compactMap(WatchHandoffCapability.decode)
    }

    /// Waits without polling until at least `count` acknowledgements have been recorded.
    func waitForAcks(count: Int) async -> [WatchHandoffAck] {
        if acks.count >= count { return acks }
        return await withCheckedContinuation { continuation in
            ackWaiters.append((count, continuation))
        }
    }

    private func resumeAckWaiters() {
        let ready = ackWaiters.filter { acks.count >= $0.count }
        ackWaiters.removeAll { acks.count >= $0.count }
        for waiter in ready {
            waiter.continuation.resume(returning: acks)
        }
    }

    func receiveUserInfo(_ userInfo: [String: Any]) {
        delegate?.watchConnectivityDidReceiveUserInfo(userInfo)
    }

    func receiveFile(_ fileURL: URL, metadata: [String: Any]) {
        delegate?.watchConnectivityDidReceiveFile(fileURL, metadata: metadata)
    }

    /// Delivers a watch acknowledgement or context to the phone side.
    func receiveApplicationContext(_ context: [String: Any]) {
        receivedApplicationContext = context
        delegate?.watchConnectivityDidReceive(context)
    }

    /// Drops every captured message, modelling an acknowledgement lost on the way to the watch.
    func clearMessages() {
        userInfos.removeAll()
        updates.removeAll()
        fileTransfers.removeAll()
        deliveredAcks.removeAll()
    }
}

// MARK: - HTTP fault transport

/// Wraps any `HTTPTransport` and injects a scheduled fault on the first matching request.
///
/// Faults cover a transport failure before the server answers, a forced 4xx/5xx response, and a
/// response lost after the underlying server committed (so the next retry exercises idempotent
/// replay). Requests are recorded in order for assertions.
@MainActor
final class FaultHTTPTransport: HTTPTransport {
    enum Fault {
        /// The request never reaches the server.
        case transport(Error)
        /// The server answers with this status and body without touching the underlying server.
        case status(Int, Data)
        /// The underlying server handles and commits the request, then the response is lost.
        case forwardThenTransport(Error)
    }

    private let base: any HTTPTransport
    private var scheduled: [(match: (URLRequest) -> Bool, fault: Fault)] = []
    private var persistent: [(match: (URLRequest) -> Bool, fault: Fault)] = []
    private(set) var requests: [URLRequest] = []

    init(base: any HTTPTransport) {
        self.base = base
    }

    /// Schedules one fault for the next request matching `match` (any request by default).
    func schedule(_ fault: Fault, when match: @escaping (URLRequest) -> Bool = { _ in true }) {
        scheduled.append((match, fault))
    }

    /// Schedules a fault that keeps firing for every matching request until faults are cleared.
    func schedulePersistent(
        _ fault: Fault,
        when match: @escaping (URLRequest) -> Bool = { _ in true }
    ) {
        persistent.append((match, fault))
    }

    /// Removes every fault that has not fired yet.
    func removeAllFaults() {
        scheduled.removeAll()
        persistent.removeAll()
    }

    var hasScheduledFault: Bool { !scheduled.isEmpty }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        let fault: Fault?
        if let index = scheduled.firstIndex(where: { $0.match(request) }) {
            fault = scheduled.remove(at: index).fault
        } else {
            fault = persistent.first(where: { $0.match(request) })?.fault
        }
        guard let fault else {
            return try await base.data(for: request)
        }
        switch fault {
        case .transport(let error):
            throw error
        case .status(let status, let data):
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (data, response)
        case .forwardThenTransport(let error):
            _ = try? await base.data(for: request)
            throw error
        }
    }
}

/// An in-memory Home Server for handoff tests. It mirrors the real server's idempotent receipt
/// rules (same key and same body replays the stored response; a changed body returns
/// `idempotency_conflict`), records commit order, and can be switched offline or gated mid-request.
@MainActor
final class FaultServerTransport: HTTPTransport {
    struct Receipt {
        let scope: String
        let route: String
        let body: String
        let status: Int
        let data: Data
        let expiresAt: Date
    }

    struct Mutation {
        let key: String
        let path: String
        let body: Data
    }

    let baseURL = "http://home.local:8000"
    /// Clock used to evaluate the late-reconciliation window.
    let now: () -> Date
    /// The server's late-reconciliation window. Tests may shorten it or advance the clock.
    var reconciliationWindow: TimeInterval = 7 * 24 * 60 * 60
    /// Mirrors the server's idempotency receipt retention capability.
    var receiptRetention: TimeInterval = 30 * 24 * 60 * 60
    /// The terminal snapshot kept so late work can still be evaluated after a finish.
    private(set) var completedWorkout: WorkoutDetail?
    /// When the session completed in the injected clock's domain, if it has.
    private(set) var completedAt: Date?
    /// Late set bodies refused after the window closed, mirroring the server's preserved audit.
    private(set) var refusedLateSetBodies: [Data] = []
    private(set) var requests: [URLRequest] = []
    private(set) var committed: [Mutation] = []
    private(set) var receipts: [String: Receipt] = [:]
    var activeWorkout: WorkoutDetail?
    var offline = false
    var offlinePosts = false
    /// Forces reads to answer 401 so a test can trigger credential invalidation mid-work.
    var unauthorizedReads = false
    /// The one-time pairing code this double accepts at `/api/ios/v1/pair`.
    var pairCode = "12345678"
    /// The server identity returned by pairing; matches FaultPhoneEnvironment's paired store.
    var serverId = "server-fault"
    /// The next phone device id minted by pairing.
    var nextDeviceNumber = 2
    /// When set, POSTs must carry this `X-Preserved-Pairing` value (server option A simulation).
    var requiredPreservedPairing: String?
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

    init(activeWorkoutJSON: String? = nil, now: @escaping () -> Date = Date.init) {
        self.now = now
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
        if method == "GET", unauthorizedReads,
           path == "/api/ios/v1/bootstrap" || path == "/api/ios/v1/today" {
            return respond(request, status: 401, data: Data())
        }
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
        if path == "/api/ios/v1/pair" {
            let code = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["code"] as? String
            guard code == pairCode else {
                return respond(request, status: 401, data: Data(#"{"error":"wrong pairing code"}"#.utf8))
            }
            let deviceId = "device-\(nextDeviceNumber)"
            nextDeviceNumber += 1
            let payload: [String: Any] = [
                "api_version": "1",
                "device": ["device_id": deviceId, "label": "iPhone"],
                "token": "token-\(deviceId)",
                "server_id": serverId,
                "server_date": "2026-11-07",
                "server_time": "2026-11-07T16:00:00+00:00",
                "utc_offset_minutes": 0,
                "server_timezone": "GMT",
            ]
            return respond(
                request, status: 200,
                data: try JSONSerialization.data(withJSONObject: payload)
            )
        }
        if let required = requiredPreservedPairing,
           request.value(forHTTPHeaderField: "X-Preserved-Pairing") != required {
            return respond(
                request, status: 403,
                data: Data(#"{"error":"origin_device_id does not belong to this workout's pairing","code":"origin_not_in_pairing"}"#.utf8)
            )
        }
        // Production receipts are scoped to the authenticated device, not globally to the
        // Idempotency-Key. Expired receipts no longer protect a replay and are removed before
        // lookup, matching the advertised server retention window.
        let scope = request.value(forHTTPHeaderField: "Authorization") ?? "anonymous"
        receipts = receipts.filter { $0.value.expiresAt > now() }
        let receiptKey = scope + "|" + key
        if let existing = receipts[receiptKey] {
            guard existing.scope == scope,
                  existing.route == path, existing.body == canonical else {
                let conflict = #"{"error":"Idempotency-Key was already used for a different request","code":"idempotency_conflict"}"#
                return respond(request, status: 409, data: Data(conflict.utf8))
            }
            return respond(request, status: existing.status, data: existing.data)
        }
        let (status, data) = try execute(body, path: path)
        // Like the real server, a refused mutation stores no receipt: a retry with the same key
        // and a corrected body is therefore allowed.
        if status < 400 {
            receipts[receiptKey] = Receipt(
                scope: scope,
                route: path,
                body: canonical,
                status: status,
                data: data,
                expiresAt: now().addingTimeInterval(receiptRetention)
            )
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
            let current = activeWorkout ?? completedWorkout ?? Self.decodeWorkout(Fixtures.workoutInProgress)
            let isLateWork = activeWorkout == nil && completedWorkout != nil
            if isLateWork, let completedAt,
               now().timeIntervalSince(completedAt) > reconciliationWindow {
                refusedLateSetBodies.append(body)
                return (409, Data(
                    #"{"error":"The reconciliation window has closed.","code":"reconciliation_window_closed"}"#.utf8
                ))
            }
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
                let conflict = #"{"error":"set_index_conflict: a different set already uses this exercise and index","code":"set_index_conflict"}"#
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
            if isLateWork {
                completedWorkout = updated
            } else {
                activeWorkout = updated
            }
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
            completedWorkout = completed
            completedAt = now()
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

enum FaultTestData {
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
        let plan = FaultServerTransport.decodeWorkout(Fixtures.workoutInProgress).plan!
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

    /// The watch-side plan snapshot matching `cachedPlan()`; starts name the same execution id.
    static func watchPlanCache() -> WatchPlanCache {
        let plan = FaultServerTransport.decodeWorkout(Fixtures.workoutInProgress).plan!
        return WatchPlanCache(
            issuedPlanId: "plan-1",
            executionId: "workout-1",
            forDate: "2026-11-07",
            sessionType: "squat",
            expiresAt: "2099-01-01T00:00:00Z",
            plan: plan
        )
    }
}

// MARK: - Capture store harness

/// Owns a temporary capture directory and store with an injected clock and a deterministic
/// storage-failure toggle. Failing writes flip the directory permissions, matching the failure
/// mode existing recovery tests prove, while leaving the already-written capture readable.
@MainActor
final class CaptureStoreHarness {
    let directory: URL
    let fileURL: URL
    let clock: TestClock
    let store: OfflineCaptureStore
    private var writesFailed = false

    init(clock: TestClock, prefix: String = "fault-capture") throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.directory = directory
        self.fileURL = directory.appendingPathComponent("capture.json")
        self.clock = clock
        self.store = OfflineCaptureStore(fileURL: fileURL, now: clock.provider)
    }

    /// Makes every later capture write fail while reads of the existing file still succeed.
    func failWrites() throws {
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o555], ofItemAtPath: directory.path
        )
        writesFailed = true
    }

    /// Restores write access so cleanup and follow-up writes can proceed.
    func restoreWrites() throws {
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: directory.path
        )
        writesFailed = false
    }

    /// Fills the capture to the queue cap with one add-set per entry for the given workout.
    func saturate(with workout: WorkoutDetail) throws {
        if try store.load().activeWorkout == nil {
            _ = try store.setActiveWorkout(workout)
        }
        try fillQueue(workoutId: workout.workoutId)
    }

    /// Appends add-set entries until the capture reaches its queue cap without replacing an
    /// existing active workout or session.
    func fillQueue(workoutId: String, startingIndex: Int = 0) throws {
        let existing = try store.load().operations.count
        for offset in 0..<max(0, OfflineCaptureStore.maxOperations - existing) {
            let index = startingIndex + offset
            _ = try store.record(OfflineOperation(
                operationId: "seed-\(index)",
                workoutId: workoutId,
                body: .addSet(AddSetRequest(
                    exerciseId: "competition_squat",
                    loadKg: 100,
                    reps: 3,
                    rir: 2,
                    velocityMps: nil,
                    setIndex: index,
                    planItemIndex: 0
                )),
                createdAt: clock.now,
                localSetId: -(index + 1)
            ))
        }
    }

    /// Restores permissions and removes the temporary directory.
    func cleanUp() {
        if writesFailed {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: directory.path
            )
        }
        try? FileManager.default.removeItem(at: directory)
    }
}
