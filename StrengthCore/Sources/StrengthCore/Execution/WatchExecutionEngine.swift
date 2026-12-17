import Foundation

/// Why the server-side session is no longer writable. The raw server status is never shown to the
/// lifter; the view renders a stable, explicit message for each case.
public enum WatchEndedReason: Equatable, Sendable {
    case completed
    case abandoned
    case unavailable

    public init(status: String) {
        switch status.lowercased() {
        case "completed": self = .completed
        case "abandoned": self = .abandoned
        default: self = .unavailable
        }
    }

    public var title: String {
        switch self {
        case .completed: return "Ended on your iPhone"
        case .abandoned: return "Workout abandoned elsewhere"
        case .unavailable: return "Workout ended elsewhere"
        }
    }

    public var message: String {
        switch self {
        case .completed:
            return "This workout was completed on your iPhone. The sets recorded on this watch are kept locally."
        case .abandoned:
            return "This workout was abandoned on another device. The sets recorded on this watch are preserved locally."
        case .unavailable:
            return "This workout is no longer active on the server. The sets recorded on this watch are preserved locally."
        }
    }
}

/// The watch's execution lifecycle; `readOnly` and `ended` accept no further writes.
public enum WatchExecutionPhase: Equatable, Sendable {
    case ready
    case starting
    case active
    case finishing
    case finished
    case abandoned
    /// The phone took ownership; the watch shows the session but cannot write.
    case readOnly
    /// The server completed, abandoned or lost the workout; the snapshot is a preserved record.
    case ended(WatchEndedReason)
}

/// The outcome of one flush pass. The caller decides when to try again; the engine never
/// schedules its own timer.
/// One read-only row on the active-session Plan screen. It carries no action.
public struct WatchPlanRow: Identifiable, Equatable, Sendable {
    /// One plan row's position relative to the lifter's progress.
    public enum Status: Equatable, Sendable {
        case completed
        case current
        case upcoming
    }

    public let orderIndex: Int
    public let exerciseId: String
    public let plannedSets: Int
    public let completedSets: Int
    public let status: Status

    public init(
        orderIndex: Int,
        exerciseId: String,
        plannedSets: Int,
        completedSets: Int,
        status: Status
    ) {
        self.orderIndex = orderIndex
        self.exerciseId = exerciseId
        self.plannedSets = plannedSets
        self.completedSets = completedSets
        self.status = status
    }

    public var id: Int { orderIndex }
}

/// The result of one flush pass; only `retry` asks the caller to try again later.
public enum WatchFlushStop: Equatable, Sendable {
    case nothingToSend
    case allSent
    case retry(at: Date)
    case retryWindowSpent
    case credentialsMissing
    case conflict(code: String, message: String)
    case storage(String)

    public var isRetryable: Bool {
        if case .retry = self { return true }
        return false
    }
}

extension WatchFlushStop: CustomStringConvertible {
    public var description: String {
        switch self {
        case .nothingToSend: return "nothingToSend"
        case .allSent: return "allSent"
        case .retry(let at): return "retry(at: \(at))"
        case .retryWindowSpent: return "retryWindowSpent"
        case .credentialsMissing: return "credentialsMissing"
        case .conflict(let code, let message): return "conflict(\(code): \(message))"
        case .storage(let message): return "storage(\(message))"
        }
    }
}

/// The watch's execution lifecycle (contract §11).
///
/// Every user action is one atomic local write: the outbox operation, the session record and the
/// telemetry events for that action move together or not at all. Network calls and HealthKit stay
/// outside this type so the rules are testable on the iPhone simulator.
@MainActor
public final class WatchExecutionEngine {
    /// One set captured on the watch, with the plan slot it fills.
    public struct SetEntry: Equatable, Sendable {
        public var exerciseId: String
        public var planItemIndex: Int?
        /// Set only when the phone substituted this plan slot: the performed exercise is the
        /// substitute and the slot is the annotation (DEC-RESOLVER-23).
        public var substitutesPlanItemIndex: Int?
        public var setIndex: Int
        public var loadKg: Double?
        public var reps: Int
        public var rir: Int?
        /// Optional mean bar velocity for the set (VBT). Descriptive only; it never decides load.
        public var velocityMps: Double?
        /// Optional per-rep velocities, in rep order. Descriptive like the mean.
        public var repVelocities: [RepVelocity]?
        /// When the lifter tapped End set, in the server clock domain. Nil means "now".
        /// VBT entry happens during the rest, so it must not move the set's completion.
        public var completedAt: Date?

        public init(
            exerciseId: String,
            planItemIndex: Int?,
            substitutesPlanItemIndex: Int? = nil,
            setIndex: Int,
            loadKg: Double?,
            reps: Int,
            rir: Int?,
            velocityMps: Double? = nil,
            repVelocities: [RepVelocity]? = nil,
            completedAt: Date? = nil
        ) {
            self.exerciseId = exerciseId
            self.planItemIndex = planItemIndex
            self.substitutesPlanItemIndex = substitutesPlanItemIndex
            self.setIndex = setIndex
            self.loadKg = loadKg
            self.reps = reps
            self.rir = rir
            self.velocityMps = velocityMps
            self.repVelocities = repVelocities
            self.completedAt = completedAt
        }
    }

    /// A local capture result, kept separate from the flush outcome: a set that failed to persist
    /// must not be treated like a set that is merely waiting for the network.
    public struct CaptureResult: Equatable, Sendable {
        public let persisted: Bool
        public let stop: WatchFlushStop

        public init(persisted: Bool, stop: WatchFlushStop) {
            self.persisted = persisted
            self.stop = stop
        }
    }

    public private(set) var phase: WatchExecutionPhase = .ready
    public private(set) var workout: WorkoutDetail?
    public private(set) var sessionRecord: WatchSessionRecord?
    public private(set) var pending: [OfflineOperation] = []
    public private(set) var lastError: String?
    public private(set) var network: HomeNetworkState = .unknown
    public private(set) var nextRetryAt: Date?
    /// A newer plan arrived while the watch was busy; it is applied at the next idle point.
    public private(set) var planUpdated = false
    /// The plan-only cache delivered by the phone. It lets a watch start with no connection and
    /// names the execution id the server will bind at first sync.
    public var cachedPlan: WatchPlanCache?
    /// True while the phone is reachable. A set committed over WatchConnectivity is provisional
    /// until the phone acknowledges it; after three seconds the watch proceeds as offline.
    public var phoneReachable: (() -> Bool)?
    /// The durable handoff transport (WatchConnectivity on the watch). While nil, or while the
    /// phone does not advertise durable-handoff support, the engine keeps its live relay path.
    public var handoffTransport: (any WatchHandoffTransport)?
    /// Why the last HealthKit save attempt failed, if it did.
    public private(set) var healthKitFailure: String?
    /// The server considers this session idle (contract §16 idle warning); display only.
    public private(set) var isStale = false

    /// The latest server-confirmed execution view (substitutions and additions).
    public var executionView: ExecutionView? { sessionRecord?.execution }

    /// The plan rows to render and log against, with substitutions applied and additions after
    /// their anchor. Order is the plan order (DEC-RESOLVER-23).
    public var executionRows: [ExecutionRow] {
        (executionView ?? .empty).rows(plan: workout?.plan)
    }

    /// The next planned group for a row, by cumulative logged sets. Nil for straight sets.
    public func group(for row: ExecutionRow, logged: Int) -> SetGroup? {
        row.group(forLoggedCount: logged)
    }

    /// Descriptive tonnage of acknowledged plus queued sets. Not a training decision.
    public var tonnageKg: Double {
        // RIR 6 is the warm-up role; it is work, but not working-set volume.
        let acknowledged = (workout?.sets ?? []).reduce(0.0) { total, set in
            guard set.rir != 6 else { return total }
            return total + (set.loadKg ?? 0) * Double(set.reps ?? 0)
        }
        let queued = pending.reduce(0.0) { total, operation in
            guard case .addSet(let body) = operation.body, body.rir != 6 else { return total }
            return total + (body.loadKg ?? 0) * Double(body.reps)
        }
        return acknowledged + queued
    }

    /// Planned working sets across the plan, as each item states them. Descriptive only.
    public var plannedSetCount: Int {
        planItems.reduce(0) { total, item in total + (item.sets ?? 0) }
    }

    /// Mean RIR of acknowledged and queued working sets, excluding RIR 6 warm-ups and sets with
    /// no rating. Descriptive only; nil when nothing carries a rating yet.
    public var averageRir: Double? {
        var total = 0
        var count = 0
        for set in workout?.sets ?? [] {
            guard let rir = set.rir, rir != 6 else { continue }
            total += rir
            count += 1
        }
        for operation in pending {
            guard case .addSet(let body) = operation.body,
                  let rir = body.rir, rir != 6 else { continue }
            total += rir
            count += 1
        }
        return count > 0 ? Double(total) / Double(count) : nil
    }

    private let client: IOSAPIClient
    private let store: OfflineCaptureStore
    private var ladder = RetryLadder()
    private var networkPolicy = HomeNetworkPolicy()
    private var deferredPlan: (revision: Int, plan: PrescriptionPlan)?
    private var flushTask: Task<WatchFlushStop, Never>?
    /// Operations already handed to WatchConnectivity in this process, keyed by operation id.
    /// The value is a semantic fingerprint of the wire operation that was sent, so a batch whose
    /// body grew in place (new execution events merged into the same operation id) is recognised
    /// as unsent again. Cleared by a retry acknowledgement, a forced resend, or when the
    /// operation leaves the ledger.
    private var handedOffOperations: [String: HandoffFingerprint] = [:]
    /// Set by a manual retry so the next durable-handoff flush resends unacknowledged work.
    private var forceHandoffOnNextFlush = false
    /// Delay before the phone's `retry` acknowledgement is retried. The controller adds its own
    /// bounded backoff; operations never expire.
    private static let handoffRetryDelay: TimeInterval = 5

    /// A stable semantic identity for one wire operation.
    ///
    /// JSON key order is not stable between encodes, so comparing raw payload bytes would treat an
    /// unchanged operation as new on every trigger. Equality is decided on the decoded request
    /// body and the envelope metadata instead.
    private struct HandoffFingerprint: Equatable {
        private let operation: WatchRelayOperation
        private let workoutId: String
        private let issuedPlanId: String?
        private let createdAt: String
        private let createdAtLocal: String?
        private let deviceId: String?
        private let deviceSeq: Int?
        private let clockOffsetSeconds: Double?
        private let planWatermark: Int?
        private let localSetId: Int?
        private let localFormId: Int?
        private let body: OfflineOperationBody?

        init(_ operation: WatchHandoffOperation) {
            self.operation = operation.operation
            self.workoutId = operation.workoutId
            self.issuedPlanId = operation.issuedPlanId
            self.createdAt = operation.createdAt
            self.createdAtLocal = operation.createdAtLocal
            self.deviceId = operation.deviceId
            self.deviceSeq = operation.deviceSeq
            self.clockOffsetSeconds = operation.clockOffsetSeconds
            self.planWatermark = operation.planWatermark
            self.localSetId = operation.localSetId
            self.localFormId = operation.localFormId
            self.body = operation.decodedBody()
        }
    }
    private let now: () -> Date

    public init(
        client: IOSAPIClient,
        store: OfflineCaptureStore,
        relay: (any WatchRelayTransport)? = nil,
        requiresPhoneRelay: Bool = false,
        now: @escaping () -> Date = Date.init
    ) {
        self.client = client
        self.store = store
        self.now = now
        client.relay = relay
        client.requiresPhoneRelay = requiresPhoneRelay
    }

    // MARK: - Derived state

    /// True when the phone advertised durable handoff support, so `flush` hands work to the
    /// phone instead of calling the server or the live relay.
    public var durableHandoffEnabled: Bool {
        handoffTransport?.supportsDurableHandoff == true
    }

    /// User-facing work only: telemetry batches are durable but are not "pending sets". A set the
    /// phone accepted-held is counted through its optimistic row until an authoritative snapshot
    /// replaces it, so phone-owned work never reads as synced.
    public var pendingCount: Int {
        pending.filter { $0.kind != .executionEvents }.count + pendingLocalSetCount
    }

    /// Held add-sets whose optimistic row is still waiting for an authoritative server snapshot.
    /// Kept separate from `pendingSetCount` so `completedSetCount` never double-counts a row.
    public var pendingLocalSetCount: Int {
        (workout?.sets ?? []).filter(\.isPendingLocal).count
    }

    public var pendingEventCount: Int {
        pending.filter { $0.kind == .executionEvents }.count
    }

    public var pendingSetCount: Int {
        pending.filter { $0.kind == .addSet }.count
    }

    public var completedSetCount: Int {
        (workout?.sets?.count ?? 0) + pendingSetCount
    }

    public var planItems: [PrescriptionItem] {
        workout?.plan?.items ?? []
    }

    /// Read-only plan rows for the active-session Plan screen. Reading them never changes the
    /// selection, active set or execution phase, so opening Plan cannot disturb the workout.
    public var planRows: [WatchPlanRow] {
        let current = sessionRecord?.selectedItemIndex
        return planItems.enumerated().map { position, item in
            let identity = item.orderIndex ?? position
            let planned = item.sets ?? 0
            let completed = setsDone(planItemIndex: identity)
            let status: WatchPlanRow.Status
            if identity == current {
                status = .current
            } else if planned > 0, completed >= planned {
                status = .completed
            } else {
                status = .upcoming
            }
            return WatchPlanRow(
                orderIndex: identity,
                exerciseId: item.exerciseId ?? "exercise",
                plannedSets: planned,
                completedSets: completed,
                status: status
            )
        }
    }

    /// The next unfinished item after the current one, falling back to the first unfinished item
    /// when the current exercise is the last one. Read-only; it never changes the selection.
    public var nextPlanItem: PrescriptionItem? {
        let items = planItems
        guard !items.isEmpty else { return nil }
        let current = sessionRecord?.selectedItemIndex
        let start = current.flatMap { index in
            items.firstIndex { ($0.orderIndex ?? -1) == index }.map { $0 + 1 }
        } ?? 0
        let ordered: [PrescriptionItem]
        if start <= 0 || start >= items.count {
            ordered = items
        } else {
            ordered = Array(items[start...]) + Array(items[..<start])
        }
        return ordered.first {
            setsDone(planItemIndex: $0.orderIndex ?? -1) < ($0.sets ?? 0)
        }
    }

    /// The current server-clock instant, so a view can stamp End set before the sheet opens.
    public func currentStamp() -> Date {
        stampedNow()
    }

    public var activeSet: ActiveSet? {
        sessionRecord?.activeSet
    }

    public var exerciseItemIndex: Int? {
        sessionRecord?.exerciseItemIndex
    }

    /// An exercise is active from its first started set until it is ended, so the list cannot be
    /// re-entered in between.
    public var canLeaveExercise: Bool {
        sessionRecord?.exerciseItemIndex == nil && sessionRecord?.activeSet == nil
    }

    /// The exercise the lifter picked from the list. Nothing can be started or logged without
    /// one, which is what keeps every set paired with an exercise.
    public var selectedItem: PrescriptionItem? {
        guard let index = sessionRecord?.selectedItemIndex else { return nil }
        return planItems.first { ($0.orderIndex ?? -1) == index }
    }

    public func plannedSets(for item: PrescriptionItem) -> Int {
        item.sets ?? 0
    }

    /// Picks an exercise. This emits nothing by itself: `exercise_started` belongs to the first
    /// set that actually starts. Leaving a started exercise closes it at that instant.
    public func selectItem(_ itemIndex: Int) throws {
        guard let workout, planItems.contains(where: { ($0.orderIndex ?? -1) == itemIndex }) else {
            return
        }
        // While an exercise is active the lifter stays in it until End exercise.
        if let active = sessionRecord?.exerciseItemIndex, active != itemIndex {
            return
        }
        let stamp = stampedNow()
        try mutate { capture in
            guard var record = capture.session else { return }
            if record.exerciseItemIndex != nil, record.exerciseItemIndex != itemIndex {
                try self.closeExercise(in: &capture, at: stamp, workout: workout)
                record = capture.session ?? record
            }
            record.selectedItemIndex = itemIndex
            capture.session = record
        }
    }

    /// Returns to the exercise list without ending the exercise; the next Start set still counts
    /// for the same exercise if it is selected again.
    public func clearSelection() throws {
        guard canLeaveExercise else { return }
        guard let workout, sessionRecord?.selectedItemIndex != nil else { return }
        let stamp = stampedNow()
        try mutate { capture in
            guard var record = capture.session else { return }
            record.selectedItemIndex = nil
            capture.session = record
            try self.closeExercise(in: &capture, at: stamp, workout: workout)
        }
    }

    public func setsDone(planItemIndex: Int) -> Int {
        let acknowledged = workout?.sets?.filter {
            ($0.planItemIndex ?? -1) == planItemIndex && $0.rir != 6
        }.count ?? 0
        let queued = pending.filter { operation in
            guard case .addSet(let body) = operation.body else { return false }
            return body.planItemIndex == planItemIndex && body.rir != 6
        }.count
        return acknowledged + queued
    }

    /// Completed working sets for an exercise added without a plan slot, counting acknowledged
    /// rows and queued or held captures together so the count stays stable when the phone accepts
    /// the set.
    public func additionSetsDone(exerciseId: String) -> Int {
        let acknowledged = (workout?.sets ?? []).filter {
            $0.exerciseId == exerciseId && $0.planItemIndex == nil && $0.rir != 6
        }.count
        let queued = pending.filter { operation in
            guard case .addSet(let body) = operation.body else { return false }
            return body.exerciseId == exerciseId
                && body.planItemIndex == nil && body.rir != 6
        }.count
        return acknowledged + queued
    }

    /// The index is decided when the set is logged, because RIR is what classifies it: a set
    /// started as a warm-up can be logged as a working set and vice versa. Warm-ups sit above
    /// the planned range so they never take a planned slot; the server classifies them by RIR 6.
    public func nextSetIndex(planItemIndex: Int, rir: Int?) -> Int {
        let row = executionRows.first {
            $0.kind != .added && $0.planItemIndex == planItemIndex
        }
        let exerciseId = row?.exerciseId
            ?? planItems.first { ($0.orderIndex ?? -1) == planItemIndex }?.exerciseId
            ?? ""
        return nextSetIndex(exerciseId: exerciseId, rir: rir)
    }

    /// The identity of a set is (exercise, index), not its plan slot: a substitute or an
    /// addition must count every set already recorded for the performed exercise.
    public func nextSetIndex(exerciseId: String, rir: Int?) -> Int {
        let acknowledged = (workout?.sets ?? []).filter { $0.exerciseId == exerciseId }
        let queued = pending.compactMap { operation -> AddSetRequest? in
            guard case .addSet(let body) = operation.body,
                  body.exerciseId == exerciseId else { return nil }
            return body
        }
        if rir == 6 {
            // Above every warm-up already logged, so undoing one cannot hand out a live index.
            let warm = acknowledged.filter { $0.rir == 6 }.compactMap(\.setIndex)
                + queued.filter { $0.rir == 6 }.compactMap(\.setIndex)
            return max(1000, (warm.max() ?? 999) + 1)
        }
        let working = acknowledged.filter { $0.rir != 6 }.compactMap(\.setIndex)
            + queued.filter { $0.rir != 6 }.compactMap(\.setIndex)
        return max(0, working.max() ?? 0) + 1
    }

    /// Now in the session's clock domain (server-adjusted when the offset is known).
    public func serverNow(_ local: Date = Date()) -> Date {
        sessionRecord?.serverNow(at: local) ?? local
    }

    public func setDuration(at local: Date) -> TimeInterval {
        guard let record = sessionRecord, let active = record.activeSet else { return 0 }
        return record.setDuration(setStartedAt: active.startedAt, at: local)
    }

    public func restRemaining(at local: Date) -> TimeInterval? {
        sessionRecord?.restRemaining(at: local)
    }

    public func restIsComplete(at local: Date) -> Bool {
        sessionRecord?.restIsComplete(at: local) ?? false
    }

    /// A set handed to WatchConnectivity may already be on its way to the phone, so it is no
    /// longer cancellable locally even before the acknowledgement arrives.
    public var canUndoLastSet: Bool {
        pending.contains {
            $0.kind == .addSet && $0.attemptedAt == nil
                && handedOffOperations[$0.operationId] == nil
        }
    }

    /// The server id of the newest acknowledged set, via the per-device local-set map.
    public var lastConfirmedSetID: Int? {
        guard let local = sessionRecord?.lastConfirmedLocalSetID,
              let setId = sessionRecord?.eventSetIDs?[local],
              setId > 0 else { return nil }
        return setId
    }

    public var lastConfirmedSet: WorkoutSet? {
        guard let setId = lastConfirmedSetID else { return nil }
        return workout?.sets?.first { $0.setId == setId }
    }

    /// One correction call for the newest confirmed set. The set keeps its server identity.
    @discardableResult
    public func correctLastSet(
        loadKg: Double?,
        reps: Int?,
        rir: Int?,
        velocityMps: Double?,
        session: IOSSession
    ) async -> WatchFlushStop {
        guard let setId = lastConfirmedSetID, let workoutId = workout?.workoutId else {
            return .conflict(code: "no_confirmed_set", message: "There is no confirmed set to correct.")
        }
        do {
            let updated = try await client.updateSet(
                workoutId: workoutId,
                body: UpdateSetRequest(
                    setId: setId,
                    loadKg: loadKg,
                    reps: reps,
                    rir: rir,
                    velocityMps: velocityMps
                ),
                session: session,
                idempotencyKey: OperationID.derived("watch-update:\(setId)")
            )
            _ = try? store.setActiveWorkout(updated)
            refresh()
            return .allSent
        } catch {
            return handleDirect(error)
        }
    }

    /// One removal for the newest confirmed set, addressed through the same map.
    @discardableResult
    public func removeLastSet(session: IOSSession) async -> WatchFlushStop {
        guard let setId = lastConfirmedSetID, let workoutId = workout?.workoutId else {
            return .conflict(code: "no_confirmed_set", message: "There is no confirmed set to remove.")
        }
        do {
            let updated = try await client.removeSet(
                workoutId: workoutId,
                body: RemoveSetRequest(setId: setId),
                session: session,
                idempotencyKey: OperationID.derived("watch-remove:\(setId)")
            )
            _ = try? store.setActiveWorkout(updated)
            if var record = sessionRecord {
                let local = record.lastConfirmedLocalSetID
                record.eventSetIDs?.removeValue(forKey: local ?? "")
                record.lastConfirmedLocalSetID = nil
                if let saved = try? store.setSession(record) { apply(saved) }
            }
            refresh()
            return .allSent
        } catch {
            return handleDirect(error)
        }
    }

    private func handleDirect(_ error: Error) -> WatchFlushStop {
        guard let api = error as? APIError else {
            return transient(error)
        }
        switch api {
        case .unauthorized, .forbidden:
            return .credentialsMissing
        case .server(let status, let code, let text, _, _):
            if status == 401 || status == 403 { return .credentialsMissing }
            if status >= 500 || status == 408 || status == 429 {
                return transient(error)
            }
            if code == "workout_not_active" || code == "workout_not_found" {
                phase = .ended(.unavailable)
            }
            return .conflict(code: code, message: text)
        case .http(let status, let text, _):
            if status == 401 || status == 403 { return .credentialsMissing }
            if status >= 500 { return transient(error) }
            return .conflict(code: "http_\(status)", message: text)
        case .transport, .decoding:
            return transient(error)
        default:
            return transient(error)
        }
    }

    public var canDiscard: Bool {
        workout != nil && (phase == .active || phase == .finishing)
    }

    // MARK: - Restore

    /// Reconciles with the server (contract §10.3/§11.5): flush pending work, then compare
    /// ownership and status. A newer plan is applied only at an idle point.
    @discardableResult
    public func reconcile(session: IOSSession) async -> WatchFlushStop {
        guard let workoutId = workout?.workoutId else { return .nothingToSend }
        switch phase {
        case .active, .finishing:
            let stop = await flush(session: session)
            // A failed flush leaves the local queue authoritative: fetching now could apply a
            // snapshot that does not yet contain the queued work. Only a clean flush may proceed.
            switch stop {
            case .allSent, .nothingToSend:
                break
            default:
                return stop
            }
        case .readOnly, .ended:
            break
        default:
            return .nothingToSend
        }
        do {
            let envelope = try await client.executionAnalytics(
                workoutId: workoutId, session: session
            )
            return apply(envelope, session: session)
        } catch let api as APIError {
            switch api {
            case .unauthorized, .forbidden:
                return .credentialsMissing
            case .server(let status, let code, _, _, _)
                where status == 404 || code == "workout_not_found":
                phase = .ended(.unavailable)
                return .nothingToSend
            default:
                return transient(api)
            }
        } catch {
            return transient(error)
        }
    }

    /// Applies a phone-pushed execution payload: newer only, idle point only, and never when the
    /// phone owns the session (contract §10.2/§10.5).
    ///
    /// A payload for a workout this watch is not running is adopted instead: a workout started on
    /// the phone must continue on the wrist without a second start, which the server refuses with
    /// `workout_active`. Adoption never replaces a live session or discards queued work.
    @discardableResult
    public func applyRemote(_ payload: RemoteExecutionPayload, deviceID: String?) -> Bool {
        guard let workout else {
            return adopt(payload, deviceID: deviceID)
        }
        guard payload.workoutId == workout.workoutId else {
            guard canAdoptOverCurrentRecord else { return false }
            return adopt(payload, deviceID: deviceID)
        }
        // Sets and exercise visits travel independently of the plan revision: a set push never
        // rewrites the plan, and a payload whose revision is not newer (or missing) must still
        // show the recorded work and the visits the phone already closed.
        let setsApplied = mergeRemoteSets(payload.sets, removing: payload.removedSetIds)
        let visitsApplied = mergeRemoteVisits(payload.visits)
        let ratingsApplied = mergeRemoteRatings(payload.ratings)
        let executionApplied = applyExecutionIfNeeded(payload.execution)
        guard payload.planRevision > (sessionRecord?.planRevision ?? 0) else {
            return setsApplied || visitsApplied || ratingsApplied || executionApplied
        }
        guard activeSet == nil else {
            deferredPlan = (payload.planRevision, payload.plan)
            planUpdated = true
            return true
        }
        apply(plan: payload.plan, revision: payload.planRevision)
        return true
    }

    /// Records a form rating for the exercise just finished, queued like any other capture.
    @discardableResult
    public func rateForm(
        exerciseId: String,
        rating: Int,
        session: IOSSession
    ) async -> WatchFlushStop {
        guard phase == .active, let workout, (1...5).contains(rating) else {
            return .conflict(code: "not_active", message: "This session cannot take a rating.")
        }
        let operation = OfflineOperation(
            operationId: UUID().uuidString.lowercased(),
            workoutId: workout.workoutId,
            body: .rateForm(FormRatingRequest(
                exerciseId: exerciseId, rating: rating, note: nil
            )),
            createdAt: now()
        )
        var queued = false
        do {
            try mutate { capture in
                guard var record = capture.session else { return }
                var ledger = self.ratingLedger(record)
                // The first rating wins: the phone may already have rated this exercise, and a
                // second value would append a competing row the report would have to choose from.
                guard ledger.record(
                    exerciseId: exerciseId, rating: rating, source: .watch
                ) else { return }
                record.formRatings = ledger.all
                capture.session = record
                try self.appendOperation(operation, to: &capture)
                queued = true
            }
        } catch {
            return .storage(message(for: error))
        }
        guard queued else { return .nothingToSend }
        return await flush(session: session)
    }

    /// The shared form ratings: one value per exercise, whichever device rated it first.
    public func formRating(exerciseId: String) -> ExerciseFormRating? {
        sessionRecord?.formRatings?.first { $0.exerciseId == exerciseId }
    }

    private func ratingLedger(_ record: WatchSessionRecord) -> ExerciseFormRatingLedger {
        ExerciseFormRatingLedger(ratings: Dictionary(
            (record.formRatings ?? []).map { ($0.exerciseId, $0) },
            uniquingKeysWith: { _, latest in latest }
        ))
    }

    /// Drops the local record without touching the server. Used when the session belongs to the
    /// phone or has already ended.
    public func clearLocal() {
        try? store.clear()
        workout = nil
        sessionRecord = nil
        pending = []
        nextRetryAt = nil
        lastError = nil
        handedOffOperations.removeAll()
        forceHandoffOnNextFlush = false
        phase = .ready
    }

    /// Adoption is only safe when no live work can be lost: never during a start/active/finishing
    /// session or with queued operations, and never over a preserved record that still has work.
    private var canAdoptOverCurrentRecord: Bool {
        guard pending.isEmpty else { return false }
        // Any retained ledger entry belongs to the previous session; adopting must not strand it.
        if let capture = try? store.load(), !capture.operations.isEmpty { return false }
        switch phase {
        case .ready, .finished, .abandoned:
            return true
        case .ended:
            return true
        case .starting, .active, .finishing, .readOnly:
            return false
        }
    }

    /// Turns a phone-started workout into this watch's session, so the wrist continues the same
    /// server workout rather than asking the server to start another one.
    private func adopt(_ payload: RemoteExecutionPayload, deviceID: String?) -> Bool {
        guard payload.status == "in_progress", canAdoptOverCurrentRecord else { return false }
        handedOffOperations.removeAll()
        forceHandoffOnNextFlush = false
        let receivedAt = now()
        // The phone's start is in the server clock domain; keep that so elapsed time and the
        // rest countdown are honest even when the watch clock differs.
        let clock = payload.startedAt
            .flatMap { ServerClock(serverTimestamp: $0, receivedAt: receivedAt) }
            .flatMap { $0.isPlausible ? $0 : nil }
        let startedAt = clock?.serverNow(from: receivedAt) ?? receivedAt
        let record = WatchSessionRecord(
            sessionUUID: UUID().uuidString.lowercased(),
            deviceId: deviceID,
            startedAt: startedAt,
            planRevision: payload.planRevision,
            clockOffsetSeconds: clock?.offset,
            execution: payload.execution,
            exerciseVisits: payload.visits,
            formRatings: payload.ratings
        )
        let detail = WorkoutDetail(
            workoutId: payload.workoutId,
            prescriptionId: nil,
            forDate: nil,
            sessionType: nil,
            status: "in_progress",
            plan: payload.plan,
            // A watch that joins mid-session shows the sets already recorded on the phone instead
            // of an empty row until its first reconcile.
            sets: payload.sets ?? [],
            forms: [],
            elapsedSeconds: 0,
            sessionRpe: nil,
            startedAt: payload.startedAt ?? ServerClock.encodedISO(startedAt),
            ownerDeviceId: payload.ownerDeviceId,
            planRevision: payload.planRevision
        )
        do {
            try mutate { capture in
                capture.session = record
                capture.activeWorkout = detail
            }
        } catch {
            lastError = message(for: error)
            return false
        }
        phase = .active
        lastError = nil
        nextRetryAt = nil
        return true
    }

    private func apply(
        _ envelope: ExecutionAnalyticsResponse,
        session: IOSSession
    ) -> WatchFlushStop {
        guard envelope.status == "in_progress" else {
            phase = .ended(WatchEndedReason(status: envelope.status))
            return .nothingToSend
        }
        _ = applyExecutionIfNeeded(envelope.execution)
        // owner_device_id is provenance only; any pairing device may write.
        if case .readOnly = phase {
            phase = .active
            lastError = nil
        }
        isStale = envelope.stale ?? false
        applyRevisionIfNeeded(envelope)
        markOnline(session)
        return .allSent
    }

    /// Merges the phone's recorded sets into this watch's copy of the workout, and drops the rows
    /// the phone names as removed.
    ///
    /// The sets are the server's rows, not local captures, so they are adopted as they arrive; the
    /// union keeps a set this watch wrote that the phone has not acknowledged yet. A union cannot
    /// express a deletion, so an id in `removing` drops that row even when the snapshot still
    /// carries it (review P2: a removal must reach the wrist). A pending local row has a negative
    /// id and is never named, so unacknowledged watch work survives.
    @discardableResult
    private func mergeRemoteSets(
        _ remote: [WorkoutSet]?,
        removing removedSetIds: [Int]?
    ) -> Bool {
        guard let workout else { return false }
        let current = workout.sets ?? []
        var merged = current
        var record: WatchSessionRecord?
        var mappingChanged = false
        if let remote, !remote.isEmpty {
            let rows = mergeSetRows(
                current: current,
                remote: remote,
                record: sessionRecord
            )
            merged = rows.sets
            record = rows.record
            mappingChanged = rows.mappingChanged
        }
        if let removedSetIds, !removedSetIds.isEmpty {
            let removed = Set(removedSetIds)
            merged.removeAll { set in
                guard let setId = set.setId else { return false }
                return removed.contains(setId)
            }
        }
        // Compare the rows, not their identities: a correction keeps the server set id and changes
        // only the values, so an id-only check would leave the old load and reps on the wrist.
        guard merged != current || mappingChanged else { return false }
        let updated = workoutWithSets(merged, from: workout)
        do {
            try mutate { capture in
                capture.activeWorkout = updated
                if mappingChanged, let record {
                    capture.session = record
                }
            }
            return true
        } catch {
            lastError = message(for: error)
            return false
        }
    }

    /// Folds an authoritative snapshot's committed rows into the current rows.
    ///
    /// A held placeholder whose committed row arrives is replaced one-for-one and learns the
    /// server set id; the union then keeps every committed row and every unmatched local row.
    /// A pending local row has a negative id, so a union alone can never delete one.
    private func mergeSetRows(
        current: [WorkoutSet],
        remote: [WorkoutSet],
        record: WatchSessionRecord?
    ) -> (sets: [WorkoutSet], record: WatchSessionRecord?, mappingChanged: Bool) {
        let committed = remote.filter { !$0.isPendingLocal }
        let existingCommittedIds = Set(
            current.filter { !$0.isPendingLocal }.compactMap(\.setId)
        )
        var claimed: Set<Int> = []
        var replacedPlaceholders: Set<Int> = []
        var updatedRecord = record
        var mappingChanged = false
        for local in current where local.isPendingLocal {
            guard let localSetId = local.setId,
                  let match = committedSetIndex(
                      for: local,
                      among: committed,
                      claimed: claimed,
                      existingCommittedIds: existingCommittedIds
                  ) else { continue }
            claimed.insert(match)
            replacedPlaceholders.insert(localSetId)
            if let serverSetId = committed[match].setId, serverSetId > 0,
               var currentRecord = updatedRecord,
               recordServerSetID(
                   placeholderSetId: localSetId,
                   serverSetId: serverSetId,
                   record: &currentRecord
               ) {
                updatedRecord = currentRecord
                mappingChanged = true
            }
        }
        let kept = current.filter { set in
            guard let setId = set.setId, setId < 0 else { return true }
            return !replacedPlaceholders.contains(setId)
        }
        return (RemoteSetMerge.merge(remote, into: kept), updatedRecord, mappingChanged)
    }

    /// Finds the committed row that replaced a held placeholder, preferring the same capturing
    /// device and set identity.
    ///
    /// A remote row that names a different capturing device is never matched: it belongs to the
    /// phone. A snapshot from an older build without provenance falls back to the exercise and set
    /// index both devices share.
    private func committedSetIndex(
        for local: WorkoutSet,
        among remote: [WorkoutSet],
        claimed: Set<Int>,
        existingCommittedIds: Set<Int>
    ) -> Int? {
        let origin = local.originDeviceId
        func matches(_ index: Int, sameOrigin: Bool, sameIndex: Bool) -> Bool {
            guard !claimed.contains(index) else { return false }
            let candidate = remote[index]
            guard candidate.exerciseId == local.exerciseId else { return false }
            if sameOrigin, candidate.originDeviceId != origin { return false }
            if sameIndex {
                guard let localIndex = local.setIndex,
                      candidate.setIndex == localIndex else { return false }
            }
            return true
        }
        func isAlreadyCommitted(_ index: Int) -> Bool {
            guard let setId = remote[index].setId else { return false }
            return existingCommittedIds.contains(setId)
        }
        if origin == nil {
            if let unprovenanced = remote.indices.first(where: { index in
                remote[index].originDeviceId == nil
                    && matches(index, sameOrigin: false, sameIndex: true)
            }) {
                return unprovenanced
            }
            return remote.indices.first { matches($0, sameOrigin: false, sameIndex: true) }
        }
        if let exact = remote.indices.first(where: {
            matches($0, sameOrigin: true, sameIndex: true)
        }) {
            return exact
        }
        if let sameExercise = remote.indices.first(where: {
            matches($0, sameOrigin: true, sameIndex: false)
                && !isAlreadyCommitted($0)
        }) {
            return sameExercise
        }
        return remote.indices.first { index in
            remote[index].originDeviceId == nil
                && matches(index, sameOrigin: false, sameIndex: true)
                && !isAlreadyCommitted(index)
        }
    }

    /// Learns the server id for a held placeholder row from an authoritative snapshot.
    ///
    /// The placeholder is linked to its operation by the negative value stored in
    /// eventSetIDs; replacing it with the committed server id lets a correction resolve and stops
    /// the row counting as pending work.
    private func recordServerSetID(
        placeholderSetId: Int,
        serverSetId: Int,
        record: inout WatchSessionRecord
    ) -> Bool {
        guard var mapping = record.eventSetIDs,
              let operationId = mapping.first(where: {
                  $0.value == placeholderSetId
              })?.key else {
            return false
        }
        mapping[operationId] = serverSetId
        record.eventSetIDs = mapping
        record.lastConfirmedLocalSetID = operationId
        return true
    }

    /// The same workout with its set rows replaced, keeping every other field intact.
    private func workoutWithSets(
        _ sets: [WorkoutSet],
        from workout: WorkoutDetail
    ) -> WorkoutDetail {
        WorkoutDetail(
            workoutId: workout.workoutId,
            prescriptionId: workout.prescriptionId,
            forDate: workout.forDate,
            sessionType: workout.sessionType,
            status: workout.status,
            plan: workout.plan,
            sets: sets,
            forms: workout.forms,
            elapsedSeconds: workout.elapsedSeconds,
            sessionRpe: workout.sessionRpe,
            startedAt: workout.startedAt,
            ownerDeviceId: workout.ownerDeviceId,
            planRevision: workout.planRevision,
            lastActivityAt: workout.lastActivityAt
        )
    }

    /// Merges the phone's exercise visits: the earliest start and the earliest end win, so a
    /// start or end this watch already recorded is not repeated from the other side.
    @discardableResult
    private func mergeRemoteVisits(_ remote: [ExerciseVisit]?) -> Bool {
        guard let remote, !remote.isEmpty, let record = sessionRecord else { return false }
        var ledger = visitLedger(record)
        let before = ledger
        ledger.observe(remote)
        guard ledger != before else { return false }
        do {
            try mutate { capture in
                guard var current = capture.session else { return }
                current.exerciseVisits = ledger.all
                capture.session = current
            }
            return true
        } catch {
            lastError = message(for: error)
            return false
        }
    }

    /// Adopts the phone's form ratings: the first rating per exercise wins, so a late arrival
    /// never overwrites the value this watch recorded.
    @discardableResult
    private func mergeRemoteRatings(_ remote: [ExerciseFormRating]?) -> Bool {
        guard let remote, !remote.isEmpty, let record = sessionRecord else { return false }
        var ledger = ratingLedger(record)
        let before = ledger
        ledger.observe(remote)
        guard ledger != before else { return false }
        do {
            try mutate { capture in
                guard var current = capture.session else { return }
                current.formRatings = ledger.all
                capture.session = current
            }
            return true
        } catch {
            lastError = message(for: error)
            return false
        }
    }

    /// Merges an execution view only when it is at least as new as the stored one. The view is a
    /// hint, never the record; a delayed replay cannot move it backwards.
    @discardableResult
    private func applyExecutionIfNeeded(_ view: ExecutionView?) -> Bool {
        guard let view, let record = sessionRecord else { return false }
        guard view.watermark >= (record.execution?.watermark ?? 0) else { return false }
        guard view != record.execution else { return false }
        do {
            try mutate { capture in
                guard var current = capture.session else { return }
                current.execution = view
                capture.session = current
            }
            return true
        } catch {
            lastError = message(for: error)
            return false
        }
    }

    private func applyRevisionIfNeeded(_ envelope: ExecutionAnalyticsResponse) {
        guard let revision = envelope.planRevision,
              let plan = envelope.plan,
              revision > (sessionRecord?.planRevision ?? 0) else { return }
        guard activeSet == nil else {
            deferredPlan = (revision, plan)
            planUpdated = true
            return
        }
        apply(plan: plan, revision: revision)
    }

    /// Applies a deferred revision once the watch is idle again (contract §10.5).
    public func applyDeferredPlanIfIdle() {
        guard let deferred = deferredPlan, activeSet == nil else { return }
        deferredPlan = nil
        apply(plan: deferred.plan, revision: deferred.revision)
    }

    private func apply(plan: PrescriptionPlan, revision: Int) {
        guard let workout, var record = sessionRecord else { return }
        let updated = WorkoutDetail(
            workoutId: workout.workoutId,
            prescriptionId: workout.prescriptionId,
            forDate: workout.forDate,
            sessionType: workout.sessionType,
            status: workout.status,
            plan: plan,
            sets: workout.sets,
            forms: workout.forms,
            elapsedSeconds: workout.elapsedSeconds,
            sessionRpe: workout.sessionRpe,
            startedAt: workout.startedAt,
            ownerDeviceId: workout.ownerDeviceId,
            planRevision: revision,
            lastActivityAt: workout.lastActivityAt
        )
        record.planRevision = revision
        if let selected = record.selectedItemIndex,
           !plan.items.contains(where: { ($0.orderIndex ?? -1) == selected }) {
            record.selectedItemIndex = nil
        }
        do {
            try mutate { capture in
                capture.activeWorkout = updated
                capture.session = record
            }
            planUpdated = false
        } catch {
            planUpdated = true
        }
    }

    /// Relaunches from the durable record without contacting the server (contract §11.5 is 6.4).
    public func restore() throws {
        let capture = try store.load()
        apply(capture)
        guard capture.session != nil, capture.activeWorkout != nil else {
            phase = .ready
            return
        }
        if let finish = capture.session?.finish {
            phase = finish.serverAcked ? .finished : .finishing
        } else if let status = capture.session?.remotelyEndedStatus {
            phase = .ended(WatchEndedReason(status: status))
        } else {
            phase = .active
        }
    }

    /// The phone (which may be offline itself) finished or abandoned this workout. End the
    /// watch's session locally without saving a Health workout: the phone owns that save. The
    /// marker is persisted so a relaunch does not resume a workout the phone already ended.
    @discardableResult
    public func endRemotely(workoutID: String, status: String) -> Bool {
        guard workout?.workoutId == workoutID,
              phase != .finished, phase != .finishing else { return false }
        do {
            try mutate { capture in
                guard var record = capture.session else { return }
                record.remotelyEndedStatus = status
                capture.session = record
            }
        } catch {
            lastError = message(for: error)
            return false
        }
        phase = .ended(WatchEndedReason(status: status))
        lastError = nil
        nextRetryAt = nil
        return true
    }

    // MARK: - Start

    /// The server-adjusted clock used to start HealthKit collection, so the live workout's start
    /// and its server-derived end share one domain (contract §8).
    public func serverClock(session: IOSSession) async throws -> ServerClock {
        let receivedAt = now()
        let bootstrap = try await client.bootstrap(session: session)
        guard let serverTime = ServerClock.parse(bootstrap.serverTime) else {
            throw APIError.decoding
        }
        let clock = ServerClock(serverTime: serverTime, receivedAt: receivedAt)
        guard clock.isPlausible else { throw APIError.decoding }
        return clock
    }

    @discardableResult
    public func start(issuedPlanID: String, session: IOSSession) async -> Bool {
        guard !issuedPlanID.isEmpty else {
            lastError = "This plan cannot be started on the watch."
            return false
        }
        phase = .starting
        lastError = nil
        let receivedAt = now()
        do {
            let detail = try await client.startWorkout(
                issuedPlanId: issuedPlanID,
                session: session,
                idempotencyKey: OperationID.derived("start:" + issuedPlanID)
            )
            // A derived offset larger than a day means the watch clock is wrong, not the server:
            // applying it would push every capture outside the replay window and the workout.
            let clock = detail.startedAt
                .flatMap { ServerClock(serverTimestamp: $0, receivedAt: receivedAt) }
                .flatMap { $0.isPlausible ? $0 : nil }
            let record = WatchSessionRecord(
                sessionUUID: UUID().uuidString.lowercased(),
                deviceId: session.deviceID,
                startedAt: clock?.serverNow(from: receivedAt) ?? receivedAt,
                planRevision: 0,
                clockOffsetSeconds: clock?.offset
            )
            handedOffOperations.removeAll()
            forceHandoffOnNextFlush = false
            try mutate { capture in
                if !capture.operations.isEmpty,
                   capture.activeWorkout?.workoutId != detail.workoutId {
                    throw OfflineCaptureStoreError.invalidOperation(
                        "Resolve queued work before starting a different workout."
                    )
                }
                capture.session = record
                capture.activeWorkout = detail
            }
            phase = .active
            lastError = nil
            nextRetryAt = nil
            ladder.succeeded()
            markOnline(session)
            return true
        } catch {
            // No server, but a plan the phone already delivered: start locally under the plan's
            // execution id and queue the start for the first sync.
            if (error as? APIError)?.isTransport == true,
               let cache = cachedPlan,
               (cache.issuedPlanId == issuedPlanID || cache.executionId == issuedPlanID),
               !cache.executionId.isEmpty {
                return startOffline(cache, session: session, receivedAt: receivedAt)
            }
            phase = .ready
            lastError = message(for: error)
            markOfflineIfTransport(error)
            return false
        }
    }

    /// Start a session from the cached plan when the phone or server is unreachable.
    ///
    /// The execution id and the athlete's recorded start come from the cache, so the offline
    /// start and its later sync name the same workout. Nothing is invented: a cache without an
    /// execution id cannot start offline and returns false.
    private func startOffline(
        _ cache: WatchPlanCache,
        session: IOSSession,
        receivedAt: Date
    ) -> Bool {
        let record = WatchSessionRecord(
            sessionUUID: UUID().uuidString.lowercased(),
            deviceId: session.deviceID,
            startedAt: receivedAt,
            planRevision: 0,
            clockOffsetSeconds: 0
        )
        let detail = WorkoutDetail(
            workoutId: cache.executionId,
            prescriptionId: cache.issuedPlanId,
            forDate: cache.forDate,
            sessionType: cache.sessionType,
            status: "in_progress",
            plan: cache.plan,
            sets: [],
            forms: [],
            elapsedSeconds: 0,
            sessionRpe: nil,
            startedAt: ServerClock.encodedISO(receivedAt),
            ownerDeviceId: session.deviceID,
            planRevision: 0
        )
        let request = StartWorkoutRequest(
            issuedPlanId: cache.issuedPlanId,
            executionId: cache.executionId,
            startedAt: ServerClock.encodedISO(receivedAt)
        )
        let operation = OfflineOperation(
            operationId: OperationID.derived("start:" + cache.issuedPlanId),
            workoutId: cache.executionId,
            body: .start(request),
            createdAt: receivedAt,
            deviceId: session.deviceID,
            clockOffsetSeconds: 0
        )
        handedOffOperations.removeAll()
        forceHandoffOnNextFlush = false
        do {
            try mutate { capture in
                capture.session = record
                capture.activeWorkout = detail
                if !capture.operations.contains(where: {
                    $0.operationId == operation.operationId
                }) {
                    try self.appendOperation(operation, to: &capture)
                }
            }
        } catch {
            lastError = message(for: error)
            return false
        }
        phase = .active
        lastError = nil
        nextRetryAt = nil
        markOfflineIfTransport(APIError.transport("offline start"))
        return true
    }

    // MARK: - Sets

    /// The lifter began a set. This is an explicit observation, never inferred from a screen.
    public func beginSet(loadKg: Double? = nil, reps: Int? = nil) throws {
        guard let item = selectedItem else { return }
        try beginSet(
            exerciseId: item.exerciseId ?? "",
            planItemIndex: item.orderIndex,
            loadKg: loadKg,
            reps: reps
        )
    }

    /// Starts a set for an explicit exercise. An addition has no plan slot, so it passes nil and
    /// is stored with the -1 sentinel only for the local active-set record.
    public func beginSet(
        exerciseId: String,
        planItemIndex: Int?,
        loadKg: Double? = nil,
        reps: Int? = nil
    ) throws {
        guard phase == .active, let workout, !exerciseId.isEmpty else { return }
        let setIndex = nextSetIndex(exerciseId: exerciseId, rir: nil)
        let stamp = stampedNow()
        let token = UUID().uuidString.lowercased()
        try mutate { capture in
            try self.closeRest(in: &capture, at: stamp, workout: workout)
            if let planItemIndex {
                try self.touchExercise(
                    in: &capture, itemIndex: planItemIndex, at: stamp, workout: workout
                )
            }
            guard var record = capture.session else { return }
            record.activeSet = ActiveSet(
                localSetID: token,
                planItemIndex: planItemIndex ?? -1,
                exerciseId: exerciseId,
                setIndex: setIndex,
                startedAt: stamp,
                loadKg: loadKg,
                reps: reps
            )
            capture.session = record
            try self.append([ExecutionEvent(
                eventId: UUID().uuidString.lowercased(),
                eventType: .setStarted,
                occurredAt: ServerClock.encodedISO(stamp),
                planItemIndex: planItemIndex,
                localSetId: token,
                payload: nil
            )], to: &capture, workout: workout)
        }
    }

    /// The lifter says the current exercise is finished. Nothing is sent when no exercise was
    /// started, because there would be no start to pair with.
    public func doneWithExercise() throws {
        guard let workout else { return }
        let stamp = stampedNow()
        try mutate { capture in
            try self.closeRest(in: &capture, at: stamp, workout: workout)
            try self.closeExercise(in: &capture, at: stamp, workout: workout)
            if let active = capture.session?.activeSet {
                self.dropEvents(localSetID: active.localSetID, from: &capture)
            }
            guard var record = capture.session else { return }
            record.selectedItemIndex = nil
            record.activeSet = nil
            capture.session = record
        }
        applyDeferredPlanIfIdle()
    }

    // MARK: - HealthKit finalisation

    /// The HealthKit facts the engine hands to the saver, taken from the persisted session record.
    public struct HealthKitInput: Equatable, Sendable {
        public let sessionUUID: String
        public let startedAt: Date
        public let endedAt: Date
        public let effort: Double?
        public let state: HealthKitSaveState
        public let attempts: Int
        public let dismissed: Bool
        public let effortState: EffortDeliveryState?
        public let effortAttempts: Int?
    }

    public func healthKitInput() -> HealthKitInput? {
        guard let record = sessionRecord else { return nil }
        if let finish = record.finish {
            return HealthKitInput(
                sessionUUID: record.sessionUUID,
                startedAt: record.startedAt,
                endedAt: finish.endedAt,
                effort: finish.sessionRpe,
                state: finish.hkState,
                attempts: finish.hkAttempts ?? 0,
                dismissed: finish.hkNoticeDismissed ?? false,
                effortState: finish.effortState,
                effortAttempts: finish.effortAttempts
            )
        }
        guard let health = record.remoteHealth else { return nil }
        return HealthKitInput(
            sessionUUID: record.sessionUUID,
            startedAt: record.startedAt,
            endedAt: health.endedAt,
            effort: health.sessionRpe,
            state: health.hkState,
            attempts: health.hkAttempts ?? 0,
            dismissed: health.noticeDismissed ?? false,
            effortState: health.effortState,
            effortAttempts: health.effortAttempts
        )
    }

    /// True while the watch still owes a Health write (workout or effort) for a session the
    /// phone finished.
    public var hasPendingHealthKitFinalisation: Bool {
        guard let input = healthKitInput() else { return false }
        return input.state == .pending || input.effortState == .pending
    }

    /// True when the phone ended this session locally, so its queued sets may still be accepted
    /// into the server's late-reconciliation window.
    public var isRemotelyEnded: Bool {
        guard let status = sessionRecord?.remotelyEndedStatus else { return false }
        if case .ended = phase { return !status.isEmpty }
        return false
    }

    /// Creates the Health finalisation the watch owns when the phone finishes the session. The
    /// watch has the live builder with heart rate and energy, so it saves the workout even though
    /// the server finish happened elsewhere.
    @discardableResult
    public func prepareRemoteHealthFinalization(
        endedAt: Date,
        sessionRpe: Double?
    ) -> Bool {
        guard var record = sessionRecord, record.finish == nil else { return false }
        if let current = record.remoteHealth, current.hkState != .pending {
            return false
        }
        let current = record.remoteHealth
        record.remoteHealth = RemoteHealthFinalization(
            endedAt: endedAt,
            sessionRpe: sessionRpe,
            hkState: .pending,
            hkAttempts: current?.hkAttempts ?? 0,
            effortState: current?.effortState,
            effortAttempts: current?.effortAttempts ?? 0,
            noticeDismissed: current?.noticeDismissed ?? false
        )
        do {
            apply(try store.setSession(record))
            return true
        } catch {
            lastError = message(for: error)
            return false
        }
    }

    /// The phone's minimal fallback reached Health. Mark the watch's pending save as satisfied
    /// so a manual retry does not create a second record; the watch's own HR record was not saved.
    @discardableResult
    public func applyRemoteHealthFallbackSaved(workoutID: String) -> Bool {
        guard workout?.workoutId == workoutID, var record = sessionRecord else { return false }
        if var finish = record.finish {
            finish.hkState = .saved
            finish.savedByPhone = true
            record.finish = finish
        } else if var health = record.remoteHealth {
            health.hkState = .saved
            health.savedByPhone = true
            record.remoteHealth = health
        } else {
            return false
        }
        healthKitFailure = nil
        sessionRecord = record
        if let updated = try? store.setSession(record) {
            apply(updated)
        }
        return true
    }

    public func applyHealthKitOutcome(_ outcome: HealthKitFinalizationOutcome) {
        guard var record = sessionRecord else { return }
        if var finish = record.finish {
            finish.hkState = outcome.state
            finish.hkAttempts = outcome.attempts
            if let effortState = outcome.effortState {
                finish.effortState = effortState
            }
            if let effortAttempts = outcome.effortAttempts {
                finish.effortAttempts = effortAttempts
            }
            record.finish = finish
        } else if var health = record.remoteHealth {
            health.hkState = outcome.state
            health.hkAttempts = outcome.attempts
            if let effortState = outcome.effortState {
                health.effortState = effortState
            }
            if let effortAttempts = outcome.effortAttempts {
                health.effortAttempts = effortAttempts
            }
            record.remoteHealth = health
        } else {
            return
        }
        sessionRecord = record
        healthKitFailure = outcome.state == .unsaved ? outcome.failure : nil
        if let updated = try? store.setSession(record) {
            apply(updated)
        }
    }

    /// Stops showing the unsaved notice. The unsaved state itself is kept.
    public func dismissHealthKitNotice() {
        guard var record = sessionRecord else { return }
        if var finish = record.finish {
            finish.hkNoticeDismissed = true
            record.finish = finish
        } else if var health = record.remoteHealth {
            health.noticeDismissed = true
            record.remoteHealth = health
        } else {
            return
        }
        sessionRecord = record
        if let updated = try? store.setSession(record) {
            apply(updated)
        }
    }

    /// Cancels the set in progress without recording one. Its start event is dropped, because a
    /// set that never happened leaves no trace.
    public func cancelActiveSet() throws {
        guard sessionRecord?.activeSet != nil else { return }
        try mutate { capture in
            if let active = capture.session?.activeSet {
                self.dropEvents(localSetID: active.localSetID, from: &capture)
            }
            guard var record = capture.session else { return }
            record.activeSet = nil
            capture.session = record
        }
        applyDeferredPlanIfIdle()
    }

    /// Ends an open rest at this instant, because starting or logging the next set is what
    /// really ends recovery (contract §13; owner decision 2026-11-11).
    public func endRest() throws {
        guard let workout else { return }
        let stamp = stampedNow()
        try mutate { capture in
            try self.closeRest(in: &capture, at: stamp, workout: workout)
        }
        applyDeferredPlanIfIdle()
    }

    /// Ends an open rest early on the lifter's command, recorded the way the phone records a
    /// skip: one deliberate terminal event, `rest_skipped`. The watch has no separate skip
    /// control, so the −15 s control bound for zero is that command (owner decision 2026-11-18).
    public func skipRest() throws {
        guard let workout else { return }
        let stamp = stampedNow()
        try mutate { capture in
            try self.closeRest(in: &capture, at: stamp, workout: workout, outcome: .skipped)
        }
        applyDeferredPlanIfIdle()
    }

    /// Persists the lifter's in-progress adjustments so a termination before logging loses
    /// nothing.
    public func updateActiveSetDraft(loadKg: Double?, reps: Int?) throws {
        try mutate { capture in
            guard var record = capture.session, var active = record.activeSet else { return }
            active.loadKg = loadKg
            active.reps = reps
            record.activeSet = active
            capture.session = record
        }
    }

    /// Persists the set without attempting a network write. The watch UI calls this first, then
    /// starts the rest and flushes in the background, so End set never waits on the phone.
    @discardableResult
    public func recordSet(_ entry: SetEntry) -> CaptureResult {
        guard phase == .active else {
            return CaptureResult(
                persisted: false,
                stop: .conflict(code: "not_active", message: "This session cannot take sets.")
            )
        }
        guard let workout else {
            return CaptureResult(
                persisted: false,
                stop: .conflict(code: "no_workout", message: "There is no active workout.")
            )
        }
        // Completion is End set, not the moment the RIR/velocity entry finished.
        let stamp = entry.completedAt ?? stampedNow()
        // The add-set carries when the set was performed (Start set), not the save time.
        let performed = sessionRecord?.activeSet?.startedAt ?? stamp
        let token = sessionRecord?.activeSet?.localSetID ?? UUID().uuidString.lowercased()
        let localSetID: Int
        do {
            localSetID = try store.nextLocalSetId()
        } catch {
            return CaptureResult(persisted: false, stop: .storage(message(for: error)))
        }
        let request = AddSetRequest(
            exerciseId: entry.exerciseId,
            loadKg: entry.loadKg,
            reps: entry.reps,
            rir: entry.rir,
            velocityMps: entry.velocityMps,
            setIndex: entry.setIndex,
            planItemIndex: entry.planItemIndex,
            substitutesPlanItemIndex: entry.substitutesPlanItemIndex,
            repVelocities: entry.repVelocities,
            performedAt: ServerClock.encodedISO(performed)
        )
        do {
            try mutate { capture in
                try self.closeRest(in: &capture, at: stamp, workout: workout)
                if let planItemIndex = entry.planItemIndex {
                    try self.touchExercise(
                        in: &capture, itemIndex: planItemIndex, at: stamp, workout: workout
                    )
                }
                if var record = capture.session {
                    record.activeSet = nil
                    capture.session = record
                }
                try self.appendOperation(OfflineOperation(
                    operationId: token,
                    workoutId: workout.workoutId,
                    body: .addSet(request),
                    createdAt: stamp,
                    localSetId: localSetID
                ), to: &capture)
                try self.append([ExecutionEvent(
                    eventId: UUID().uuidString.lowercased(),
                    eventType: .setCompleted,
                    occurredAt: ServerClock.encodedISO(stamp),
                    planItemIndex: entry.planItemIndex,
                    localSetId: token,
                    payload: ["set_index": .number(Double(entry.setIndex))]
                )], to: &capture, workout: workout)
            }
        } catch {
            lastError = message(for: error)
            return CaptureResult(persisted: false, stop: .storage(message(for: error)))
        }
        return CaptureResult(persisted: true, stop: .nothingToSend)
    }

    /// Persists the set and then attempts one flush pass. An open rest is closed first, at the
    /// same instant, so every rest has one deliberate terminal event. The watch UI uses
    /// `recordSet` plus a background flush instead, so its buttons never wait on the phone.
    @discardableResult
    public func logSet(_ entry: SetEntry, session: IOSSession) async -> CaptureResult {
        let result = recordSet(entry)
        guard result.persisted else { return result }
        let stop = await flush(session: session)
        applyDeferredPlanIfIdle()
        return CaptureResult(persisted: true, stop: stop)
    }

    /// Removes the newest set that has never been attempted, together with its queued events.
    /// Once a request may have reached the server the set is not cancellable locally (6.4 owns
    /// post-sync correction).
    @discardableResult
    public func undoLastPendingSet() -> Bool {
        guard let operation = pending.last(where: {
            $0.kind == .addSet && $0.attemptedAt == nil
                && handedOffOperations[$0.operationId] == nil
        }) else { return false }
        do {
            try mutate { capture in
                capture.operations.removeAll { $0.operationId == operation.operationId }
                self.dropEvents(localSetID: operation.operationId, from: &capture)
            }
        } catch {
            return false
        }
        applyDeferredPlanIfIdle()
        return true
    }

    // MARK: - Rest

    /// Starts the rest anchored at `startedAt` (the set's End-set stamp), so time spent on the
    /// RIR/velocity sheet is rest, not part of the set.
    public func startRest(
        seconds: Int,
        planItemIndex: Int? = nil,
        startedAt: Date? = nil
    ) throws {
        guard seconds > 0, let workout else { return }
        let stamp = startedAt ?? stampedNow()
        try mutate { capture in
            guard var record = capture.session else { return }
            record.rest = RestInterval(
                startedAt: stamp,
                prescribedSeconds: seconds,
                planItemIndex: planItemIndex
            )
            capture.session = record
            try self.append([ExecutionEvent(
                eventId: UUID().uuidString.lowercased(),
                eventType: .restStarted,
                occurredAt: ServerClock.encodedISO(stamp),
                planItemIndex: planItemIndex,
                payload: ["prescribed_rest_s": .number(Double(seconds))]
            )], to: &capture, workout: workout)
        }
    }

    /// Shortens the open rest by up to `seconds`, for the watch's −15s control.
    public func shortenRest(by seconds: Int) throws {
        guard seconds > 0 else { return }
        try mutate { capture in
            guard var record = capture.session, var rest = record.rest, rest.isOpen else { return }
            rest.shorten(by: seconds, at: stampedNow())
            record.rest = rest
            capture.session = record
        }
    }

    public func extendRest(by seconds: Int) throws {
        guard seconds > 0, let workout else { return }
        let stamp = stampedNow()
        try mutate { capture in
            guard var record = capture.session, var rest = record.rest, rest.isOpen else { return }
            rest.extend(by: seconds)
            record.rest = rest
            capture.session = record
            try self.append([ExecutionEvent(
                eventId: UUID().uuidString.lowercased(),
                eventType: .restExtended,
                occurredAt: ServerClock.encodedISO(stamp),
                planItemIndex: rest.planItemIndex,
                payload: ["added_s": .number(Double(seconds))]
            )], to: &capture, workout: workout)
        }
    }

    // MARK: - Finish

    @discardableResult
    public func finish(
        sessionRpe: Double?,
        productivity: Int? = nil,
        session: IOSSession
    ) async -> WatchFlushStop {
        guard phase == .active || phase == .finishing, sessionRecord != nil else {
            return .conflict(code: "not_active", message: "This session cannot be finished.")
        }
        guard let workoutId = workout?.workoutId, let workout else {
            return .conflict(code: "no_workout", message: "There is no active workout.")
        }
        let endedAt = stampedNow()
        let operation = OfflineOperation(
            // The server requires a UUID idempotency key. The session UUID is stable across
            // retries of this one finish, so a lost response still deduplicates.
            operationId: sessionRecord?.sessionUUID ?? workoutId,
            workoutId: workoutId,
            body: .completeWorkout(CompleteWorkoutRequest(
                sessionRpe: sessionRpe,
                notRecorded: sessionRpe == nil,
                durationMin: nil,
                notes: nil,
                endedAt: ServerClock.encodedISO(endedAt),
                productivity: productivity
            )),
            createdAt: endedAt
        )
        do {
            // Finishing during a rest closes it; finishing during an unlogged set drops the start
            // event for a set that never happened. Everything lands in one write.
            try mutate { capture in
                try self.closeRest(in: &capture, at: endedAt, workout: workout)
                try self.closeExercise(in: &capture, at: endedAt, workout: workout)
                if let active = capture.session?.activeSet {
                    self.dropEvents(localSetID: active.localSetID, from: &capture)
                }
                guard var record = capture.session else { return }
                record.finish = FinishIntent(endedAt: endedAt, sessionRpe: sessionRpe)
                record.activeSet = nil
                record.selectedItemIndex = nil
                capture.session = record
                if !capture.operations.contains(where: { $0.operationId == operation.operationId }) {
                    try self.appendOperation(operation, to: &capture)
                }
            }
        } catch {
            lastError = message(for: error)
            return .storage(message(for: error))
        }
        phase = .finishing
        return await flush(session: session)
    }

    // MARK: - Discard

    /// Abandons server-side when reachable and always clears the local record. Offline, the
    /// server session is left to the idle abandonment window (contract §9).
    public func discard(session: IOSSession) async {
        if let workout, workout.status == "in_progress" {
            _ = try? await client.abandonWorkout(
                workoutId: workout.workoutId,
                session: session,
                idempotencyKey: OperationID.derived("abandon:" + workout.workoutId)
            )
        }
        try? store.clear()
        workout = nil
        sessionRecord = nil
        pending = []
        nextRetryAt = nil
        lastError = nil
        handedOffOperations.removeAll()
        forceHandoffOnNextFlush = false
        phase = .abandoned
    }

    /// Drops the local record once a finished summary has been acknowledged and read.
    public func clearFinished() {
        guard phase == .finished else { return }
        try? store.clear()
        workout = nil
        sessionRecord = nil
        pending = []
        nextRetryAt = nil
        lastError = nil
        handedOffOperations.removeAll()
        forceHandoffOnNextFlush = false
        phase = .ready
    }

    // MARK: - Durable handoff

    /// Hands every replayable watch ledger operation to the phone over WatchConnectivity.
    ///
    /// The ledger is the source of truth: an operation stays in it until the phone's
    /// acknowledgement accepts it, so a lost send or acknowledgement is retried rather than
    /// dropped. Each operation is encoded with the shared handoff wire format and sent as a
    /// queued transferUserInfo; when any pending operation's encoded envelope exceeds
    /// WatchHandoffProtocol.maximumUserInfoBytes the whole ordered batch travels in one
    /// transferFile instead, so an oversize payload is never truncated and the file cannot
    /// overtake an earlier operation.
    ///
    /// Operations already sent in this process are skipped unless force is true, so logging a set
    /// does not re-queue every unacknowledged operation. Lifecycle triggers, a manual retry and a
    /// retry acknowledgement force or clear the in-process sent mark. There is no time-based
    /// expiry.
    ///
    /// Each selected operation is marked attempted in one ledger write before the transport is
    /// called. That mirrors the live relay, disables local cancellation of sent work and keeps
    /// later execution events from being merged into a batch whose idempotency key the phone
    /// already saw with a different body; the events become a fresh operation instead.
    ///
    /// - Parameter force: Re-send every replayable operation, including ones already handed off
    ///   in this process, for example after a lost acknowledgement.
    public func handoffPendingOperations(force: Bool = false) {
        guard let transport = handoffTransport, transport.supportsDurableHandoff else { return }
        let capture: OfflineCapture
        do {
            capture = try store.load()
        } catch {
            return
        }
        let liveIds = Set(capture.operations.map(\.operationId))
        handedOffOperations = handedOffOperations.filter { liveIds.contains($0.key) }
        if force {
            handedOffOperations.removeAll()
            forceHandoffOnNextFlush = false
        }
        let fallbackDeviceId = sessionRecord?.deviceId ?? capture.session?.deviceId
        let mapped = capture.operations
            .filter(\.isReplayable)
            .compactMap { entry -> WatchHandoffOperation? in
                WatchHandoffOperation.make(
                    from: entry,
                    fallbackDeviceId: fallbackDeviceId,
                    enrichingEvents: { [weak self] event in self?.enrich(event) ?? event }
                )
            }
        guard !mapped.isEmpty else { return }
        let watchDeviceId = fallbackDeviceId ?? mapped.compactMap(\.deviceId).first
        // An operation whose body changed in place (execution events merged into one batch, an
        // off-plan rewrite) no longer matches the fingerprint that was sent, so it is unsent
        // again. JSON key order is not part of the fingerprint.
        let unsent = mapped.filter {
            handedOffOperations[$0.operationId] != HandoffFingerprint($0)
        }
        guard !unsent.isEmpty else { return }
        // A single oversize operation turns the send into one file batch. Include every pending
        // operation in that batch so it keeps its place relative to the operations ahead of it.
        let anyOversize = mapped.contains { operation in
            guard let encoded = WatchHandoffCoding.encodeEnvelope(
                WatchHandoffEnvelope(watchDeviceId: watchDeviceId, operations: [operation])
            ) else { return true }
            return encoded.count > WatchHandoffProtocol.maximumUserInfoBytes
        }
        let batch = anyOversize ? mapped : unsent
        let selectedIds = Set(batch.map(\.operationId))
        let attemptedAt = now()
        do {
            let updated = try store.perform { stored in
                for index in stored.operations.indices
                where selectedIds.contains(stored.operations[index].operationId) {
                    if stored.operations[index].attemptedAt == nil {
                        stored.operations[index].attemptedAt = attemptedAt
                    }
                }
            }
            apply(updated)
        } catch {
            // Without the attempted mark a later event append could merge into a batch already
            // hitting the wire under the same idempotency key; leave it queued for the next try.
            return
        }
        for message in WatchHandoffChunker.messages(
            for: batch,
            watchDeviceId: watchDeviceId
        ) {
            switch message {
            case .userInfo(let envelope):
                guard let userInfo = envelope.message else { continue }
                transport.sendHandoffUserInfo(userInfo)
                for operation in envelope.operations {
                    handedOffOperations[operation.operationId] = HandoffFingerprint(operation)
                }
            case .file(let envelope):
                guard let data = WatchHandoffCoding.encodeEnvelope(envelope) else { continue }
                transport.sendHandoffFile(data, metadata: envelope.fileMetadata)
                for operation in envelope.operations {
                    handedOffOperations[operation.operationId] = HandoffFingerprint(operation)
                }
            }
        }
    }

    /// Applies the phone's acknowledgement for one handed-off operation.
    ///
    /// An accepted acknowledgement removes the operation from the ledger (the phone owns it, held
    /// or committed), a retry acknowledgement leaves it pending and clears its in-process sent
    /// mark so a later trigger re-sends it, and a rejected acknowledgement preserves it as a
    /// conflict with the phone's code and message. Acks are idempotent: an unknown or already
    /// removed operation is ignored, because a duplicate ack or one racing the live relay is
    /// normal.
    ///
    /// - Parameter ack: The per-operation result from the phone.
    /// - Returns: The stop the controller should surface or schedule.
    @discardableResult
    public func applyHandoffAck(_ ack: WatchHandoffAck) -> WatchFlushStop {
        let capture: OfflineCapture
        do {
            capture = try store.load()
        } catch {
            let text = message(for: error)
            lastError = text
            return .storage(text)
        }
        guard let operation = capture.operations.first(where: {
            $0.operationId == ack.operationId
        }) else {
            handedOffOperations.removeValue(forKey: ack.operationId)
            return .nothingToSend
        }
        switch ack.status {
        case .accepted:
            return acceptHandoffAck(ack, for: operation, in: capture)
        case .retry:
            handedOffOperations.removeValue(forKey: ack.operationId)
            refresh()
            return .retry(at: now().addingTimeInterval(Self.handoffRetryDelay))
        case .rejected:
            handedOffOperations.removeValue(forKey: ack.operationId)
            let code = ack.errorCode ?? "handoff_rejected"
            let rejectedMessage = ack.errorMessage ?? "The iPhone rejected this operation."
            do {
                _ = try store.updateState(
                    operationId: ack.operationId,
                    state: .conflict,
                    error: rejectedMessage
                )
            } catch {
                let text = message(for: error)
                lastError = text
                return .storage(text)
            }
            lastError = rejectedMessage + " (" + code + ")"
            refresh()
            return .conflict(code: code, message: rejectedMessage)
        }
    }

    /// Applies an accepted acknowledgement: removes the operation, adopts any committed snapshot
    /// and keeps the local view stable when the phone only holds the work.
    private func acceptHandoffAck(
        _ ack: WatchHandoffAck,
        for operation: OfflineOperation,
        in capture: OfflineCapture
    ) -> WatchFlushStop {
        let detail = handoffDetail(from: ack.result, matching: operation)
        var record = capture.session
        let currentWorkout = capture.activeWorkout
        var updatedWorkout: WorkoutDetail?
        if let detail {
            if let currentWorkout, currentWorkout.workoutId == detail.workoutId {
                // A re-sent operation can be answered from the server's stored receipt, whose
                // snapshot may predate work accepted since (set 1 replayed after set 2). Fold the
                // receipt into the current view instead of replacing it.
                updatedWorkout = mergingReceipt(detail, into: currentWorkout, record: &record)
            } else {
                updatedWorkout = detail
            }
            if case .addSet = operation.body, var current = record,
               recordSetIDMapping(for: operation, in: detail, record: &current) {
                record = current
            }
        } else {
            updatedWorkout = currentWorkout
            if case .addSet(let body) = operation.body,
               let current = currentWorkout,
               let materialized = materializeOptimisticSet(
                   for: operation,
                   body: body,
                   current: current,
                   capture: capture,
                   record: record
               ) {
                // The phone holds the set (or committed it without a body): keep it visible as an
                // optimistic negative-id row until an authoritative snapshot carries the real row.
                updatedWorkout = materialized.workout
                record = materialized.record
            }
        }
        let isFinish = operation.kind == .completeWorkout
        if isFinish, var current = record, var finish = current.finish {
            finish.serverAcked = true
            current.finish = finish
            record = current
        }
        do {
            let updated = try store.perform { stored in
                stored.operations.removeAll { $0.operationId == ack.operationId }
                if let updatedWorkout { stored.activeWorkout = updatedWorkout }
                if let record { stored.session = record }
            }
            handedOffOperations.removeValue(forKey: ack.operationId)
            apply(updated)
            lastError = updated.operations.last(where: {
                $0.state == .conflict
            })?.lastError
            if isFinish {
                phase = .finished
            }
            return updated.operations.contains(where: \.isReplayable) ? .allSent : .nothingToSend
        } catch {
            let text = message(for: error)
            lastError = text
            return .storage(text)
        }
    }

    /// Folds a committed receipt into the watch's current view without regressing it.
    ///
    /// A lost acknowledgement can make the phone reply to a re-sent operation from the server's
    /// stored receipt, whose snapshot may predate work accepted since. Receipt rows are unioned
    /// with the current rows (replacing matched held placeholders), and the plan, status and forms
    /// only move forward, so a stale receipt cannot drop newer sets.
    private func mergingReceipt(
        _ detail: WorkoutDetail,
        into current: WorkoutDetail,
        record: inout WatchSessionRecord?
    ) -> WorkoutDetail {
        let rows = mergeSetRows(
            current: current.sets ?? [],
            remote: detail.sets ?? [],
            record: record
        )
        record = rows.record
        var forms = current.forms ?? []
        let knownFormIds = Set(forms.map(\.id))
        for form in detail.forms ?? [] where !knownFormIds.contains(form.id) {
            forms.append(form)
        }
        let keepsCurrentStatus = current.status != "in_progress"
            && detail.status == "in_progress"
        let useReceiptPlan = detail.plan != nil
            && (detail.planRevision ?? 0) > (current.planRevision ?? 0)
        return WorkoutDetail(
            workoutId: current.workoutId,
            prescriptionId: current.prescriptionId ?? detail.prescriptionId,
            forDate: current.forDate ?? detail.forDate,
            sessionType: current.sessionType ?? detail.sessionType,
            status: keepsCurrentStatus ? current.status : detail.status,
            plan: useReceiptPlan ? detail.plan : (current.plan ?? detail.plan),
            sets: rows.sets,
            forms: forms,
            elapsedSeconds: max(current.elapsedSeconds ?? 0, detail.elapsedSeconds ?? 0),
            sessionRpe: current.sessionRpe ?? detail.sessionRpe,
            startedAt: current.startedAt ?? detail.startedAt,
            ownerDeviceId: current.ownerDeviceId ?? detail.ownerDeviceId,
            planRevision: max(current.planRevision ?? 0, detail.planRevision ?? 0),
            lastActivityAt: current.lastActivityAt ?? detail.lastActivityAt
        )
    }

    /// Decodes a committed WorkoutDetail from an acknowledgement, rejecting one that names a
    /// different workout than the operation.
    private func handoffDetail(
        from data: Data?,
        matching operation: OfflineOperation
    ) -> WorkoutDetail? {
        guard let data,
              let detail = WatchHandoffCoding.decodeSnakeCase(
                  WorkoutDetail.self, from: data
              ),
              detail.workoutId == operation.workoutId else {
            return nil
        }
        return detail
    }

    /// The optimistic row and session link left behind by an add-set the phone owns but has not
    /// committed.
    ///
    /// The row's negative id sits below every ledger local-set id so a future capture cannot
    /// collide with it. The placeholder is linked to its operation through a negative entry in
    /// eventSetIDs; a later authoritative snapshot replaces both.
    private func materializeOptimisticSet(
        for operation: OfflineOperation,
        body: AddSetRequest,
        current: WorkoutDetail,
        capture: OfflineCapture,
        record: WatchSessionRecord?
    ) -> (workout: WorkoutDetail, record: WatchSessionRecord?)? {
        let existing = Set((current.sets ?? []).compactMap(\.setId).filter { $0 < 0 })
        let ledgerFloor = capture.operations.compactMap(\.localSetId).min() ?? -1
        var placeholderId = min(-OfflineCaptureStore.maxOperations - 1, ledgerFloor - 1)
        while existing.contains(placeholderId) {
            placeholderId -= 1
        }
        let placeholder = WorkoutSet(
            setId: placeholderId,
            exerciseId: body.exerciseId,
            setIndex: body.setIndex,
            planItemIndex: body.planItemIndex,
            loadKg: body.loadKg,
            reps: body.reps,
            rir: body.rir,
            velocity: body.velocityMps,
            source: "manual",
            repsDetail: nil,
            repSummary: nil,
            substitutesPlanItemIndex: body.substitutesPlanItemIndex,
            originDeviceId: operation.deviceId ?? record?.deviceId
        )
        let updated = workoutWithSets((current.sets ?? []) + [placeholder], from: current)
        var updatedRecord = record
        if var recordValue = updatedRecord {
            var mapping = recordValue.eventSetIDs ?? [:]
            // Positive values are acknowledged server ids; a negative value links an optimistic
            // row to its operation until the committed row arrives.
            mapping[operation.operationId] = placeholderId
            recordValue.eventSetIDs = mapping
            updatedRecord = recordValue
        }
        return (updated, updatedRecord)
    }

    /// The newest set the server created for an add-set, preferring the exercise, index and plan
    /// item the watch sent. The phone may renumber on merge, so the index is only a preference.
    private func createdSetID(for body: AddSetRequest, in detail: WorkoutDetail) -> Int? {
        let byExercise = (detail.sets ?? []).filter { $0.exerciseId == body.exerciseId }
        let byIndex = byExercise.filter { ($0.setIndex ?? -1) == (body.setIndex ?? -1) }
        let sameItem = (byIndex.isEmpty ? byExercise : byIndex).filter {
            ($0.planItemIndex ?? -1) == (body.planItemIndex ?? -2)
        }
        let pool = sameItem.isEmpty ? (byIndex.isEmpty ? byExercise : byIndex) : sameItem
        return pool.max(by: { ($0.setId ?? 0) < ($1.setId ?? 0) })?.setId
    }

    /// Records the server set id a committed add-set maps to, or returns false when the detail
    /// does not name a new set for it.
    @discardableResult
    private func recordSetIDMapping(
        for operation: OfflineOperation,
        in detail: WorkoutDetail,
        record: inout WatchSessionRecord
    ) -> Bool {
        guard case .addSet(let body) = operation.body,
              let setId = createdSetID(for: body, in: detail) else { return false }
        var mapping = record.eventSetIDs ?? [:]
        guard !mapping.values.contains(setId) else { return false }
        mapping[operation.operationId] = setId
        record.eventSetIDs = mapping
        record.lastConfirmedLocalSetID = operation.operationId
        return true
    }

    // MARK: - Flush

    /// Sends replayable operations in order, stopping on the first failure. Acknowledged work is
    /// removed from the queue only after the server accepted it.
    /// Single-flight: concurrent callers await the pass already running, so an operation is never
    /// submitted twice. Work queued during a pass is picked up by one follow-up pass.
    @discardableResult
    public func flush(session: IOSSession) async -> WatchFlushStop {
        if let inFlight = flushTask {
            let result = await inFlight.value
            guard result == .allSent || result == .nothingToSend else { return result }
            guard hasReplayableWork() else { return result }
            return await flush(session: session)
        }
        let task = Task { @MainActor [weak self] () -> WatchFlushStop in
            guard let self else { return .nothingToSend }
            let result = await self.performFlush(session: session)
            self.flushTask = nil
            return result
        }
        flushTask = task
        return await task.value
    }

    private func hasReplayableWork() -> Bool {
        guard let capture = try? store.load() else { return false }
        return capture.operations.contains { $0.isReplayable }
    }

    /// Retry bookkeeping that survives between operations inside one flush pass.
    private struct FlushProgress {
        var sentAny = false
        var offPlanRetried: Set<String> = []
        var collisionRetried: Set<String> = []
    }

    /// The result of reconciling one failed send: keep going with updated progress, or stop the
    /// pass with the reason the caller reports.
    private enum FlushStep {
        case retry(FlushProgress)
        case stop(WatchFlushStop)
    }

    /// The queue read for one flush step, or the stop a storage failure reports.
    private enum FlushQueueLoad {
        case loaded(OfflineCapture)
        case stopped(WatchFlushStop)
    }

    /// Sends replayable operations in order, stopping on the first failure. Acknowledged work is
    /// removed from the queue only after the server accepted it.
    ///
    /// The pass reloads the queue before every step so an off-plan rewrite is what gets sent
    /// next, and so work added while a send is awaiting cannot be skipped or reordered. Each
    /// persistence point stays inside the step that owns it, so the queue and the adopted active
    /// workout never disagree.
    private func performFlush(session: IOSSession) async -> WatchFlushStop {
        if let stop = flushGateStop() { return stop }
        if durableHandoffEnabled {
            return performHandoffFlush()
        }
        var progress = FlushProgress()
        while true {
            let capture: OfflineCapture
            switch loadFlushQueue() {
            case .stopped(let stop):
                return stop
            case .loaded(let loaded):
                capture = loaded
            }
            apply(capture)
            guard let operation = nextReplayableOperation(in: capture) else {
                ladder.succeeded()
                nextRetryAt = nil
                return progress.sentAny ? .allSent : .nothingToSend
            }
            do {
                try await sendAndAcknowledge(operation, session: session)
                progress.sentAny = true
                ladder.succeeded()
                nextRetryAt = nil
                markOnline(session)
            } catch {
                switch await handleFlushFailure(
                    error, operation: operation, session: session, progress: progress
                ) {
                case .retry(let updatedProgress):
                    progress = updatedProgress
                case .stop(let stop):
                    return stop
                }
            }
        }
    }

    /// Drains replayable work through the durable handoff.
    ///
    /// There is no server call and no live relay reply on this path: WatchConnectivity queues
    /// delivery, and the ledger keeps every operation until the phone acknowledges it. The
    /// returned allSent therefore means "handed to the phone", not "committed to the server".
    private func performHandoffFlush() -> WatchFlushStop {
        let capture: OfflineCapture
        do {
            capture = try store.load()
        } catch {
            return .storage(message(for: error))
        }
        let force = forceHandoffOnNextFlush
        forceHandoffOnNextFlush = false
        handoffPendingOperations(force: force)
        ladder.succeeded()
        nextRetryAt = nil
        if !capture.operations.contains(where: { $0.state == .conflict }) {
            lastError = nil
        }
        return capture.operations.contains(where: \.isReplayable) ? .allSent : .nothingToSend
    }

    /// The phases that must not send: read-only has no queue to drain, and a session the server
    /// ended has nothing left to send.
    private func flushGateStop() -> WatchFlushStop? {
        if case .readOnly = phase { return .nothingToSend }
        // A session the phone ended may still owe sets that belong to its late window. A session
        // the server ended has nothing to send.
        if case .ended = phase, !isRemotelyEnded { return .nothingToSend }
        return nil
    }

    /// Reads the queue for one step. Every storage failure in the pass reports the same stop.
    private func loadFlushQueue() -> FlushQueueLoad {
        do {
            return .loaded(try store.load())
        } catch {
            return .stopped(.storage(message(for: error)))
        }
    }

    /// The next operation eligible to send now. The ledger owns attempts, retry windows and
    /// conflicts; the flush only asks for the first replayable row.
    private func nextReplayableOperation(in capture: OfflineCapture) -> OfflineOperation? {
        capture.operations.first(where: { $0.isReplayable })
    }

    /// Sends one queued operation and, only once the server accepted it, prunes the ledger and
    /// adopts the returned workout. The attempt is recorded first so a crash mid-send cannot
    /// retry without a trace; the removal is what makes the server's acceptance durable.
    private func sendAndAcknowledge(
        _ operation: OfflineOperation,
        session: IOSSession
    ) async throws {
        _ = try store.markAttempted(operation.operationId)
        let detail = try await sendWithAckDeadline(operation, session: session)
        do {
            _ = try store.remove(operation.operationId)
        } catch let error as OfflineCaptureStoreError {
            // A durable handoff acknowledgement may have removed the row while this live relay
            // send was in flight; the operation is already accepted, so there is nothing to prune.
            guard case .operationNotFound = error else { throw error }
        }
        handedOffOperations.removeValue(forKey: operation.operationId)
        if let detail {
            _ = try store.setActiveWorkout(detail)
            workout = detail
            if operation.kind == .addSet {
                rememberSetID(for: operation, in: detail)
            }
        }
        if operation.kind == .completeWorkout {
            markFinishAcknowledged()
        }
    }

    /// Classifies a failed send. The two "already done" responses and the two rewrite retries
    /// return updated progress so the pass continues with the same ledger; everything else maps
    /// to the stop the caller reports. The recoveries run before `handle` so a conflict that can
    /// be repaired is never surfaced as a failure.
    ///
    /// The recoveries run in a fixed order. Steps 3 and 4 are attempted at most once per
    /// operation, guarded by the retry sets in ``FlushProgress``; steps 1 and 2 acknowledge the
    /// row and drop it rather than retrying it:
    ///
    /// 1. `plan_consumed` on a start: another device already owns the execution id, so the start
    ///    is acknowledged and dropped.
    /// 2. 409 `workout_not_active` on a finish: the server already holds the session, so the
    ///    finish is acknowledged.
    /// 3. Set-index collision: the queued set is renumbered after the server's current maximum.
    /// 4. Plan-item mismatch: the queued set is rewritten as off-plan work.
    ///
    /// Only when all four decline does the error map to a terminal stop. A failure inside a
    /// recovery is not retried here: a failed renumber read leaves the original conflict to be
    /// reported, and a failed off-plan rewrite reports its storage error.
    private func handleFlushFailure(
        _ error: Error,
        operation: OfflineOperation,
        session: IOSSession,
        progress: FlushProgress
    ) async -> FlushStep {
        var progress = progress
        // A start replayed after another pairing device completed the session must not block
        // the queued sets: the start already owns that execution id, and the
        // late-reconciliation window is what accepts the sets next.
        if operation.kind == .start,
           let api = error as? APIError,
           case let .server(_, code, _, _, details) = api,
           code == "plan_consumed",
           details["workout_id"]?.stringValue == operation.workoutId {
            // Best effort: if the row cannot be dropped, the next pass sees the same error and
            // takes this branch again instead of blocking the queue.
            _ = try? store.remove(operation.operationId)
            handedOffOperations.removeValue(forKey: operation.operationId)
            progress.sentAny = true
            ladder.succeeded()
            nextRetryAt = nil
            return .retry(progress)
        }
        // A finish whose first response was lost comes back as 409 workout_not_active: the
        // server already holds the session. Acknowledge it instead of stranding the watch on the
        // progress screen with nothing left in the queue.
        if operation.kind == .completeWorkout,
           let api = error as? APIError,
           case let .server(status, code, _, _, _) = api,
           status == 409, code == "workout_not_active" {
            // Also best effort; a retained row fails identically next pass and is reacknowledged.
            _ = try? store.remove(operation.operationId)
            handedOffOperations.removeValue(forKey: operation.operationId)
            markFinishAcknowledged()
            progress.sentAny = true
            ladder.succeeded()
            nextRetryAt = nil
            return .retry(progress)
        }
        // Direct-to-server fallback: if another device already owns this index, move the set
        // after the server's current maximum and retry once. This is the same never-reject rule
        // the phone applies on the relay path.
        if !progress.collisionRetried.contains(operation.operationId),
           isSetIndexConflict(error),
           case .addSet(let body) = operation.body,
           let requested = body.setIndex {
            do {
                if let assigned = try await renumberAfterCollision(
                    operation: operation,
                    body: body,
                    session: session
                ), assigned != requested {
                    // Only an actually different index is a repair; an equal one means the
                    // conflict was about something else, so fall through to the normal mapping.
                    _ = try store.replaceAddSetIndex(
                        operationId: operation.operationId,
                        setIndex: assigned
                    )
                    progress.collisionRetried.insert(operation.operationId)
                    return .retry(progress)
                }
            } catch {
                // A read or ledger-write failure leaves the original conflict to be reported;
                // the set stays in the ledger.
            }
        }
        if !progress.offPlanRetried.contains(operation.operationId),
           isPlanItemMismatch(error),
           case .addSet(let body) = operation.body,
           let original = body.planItemIndex {
            do {
                try applyOffPlanRewrite(
                    operationId: operation.operationId,
                    originalIndex: original
                )
            } catch let storageError {
                return .stop(.storage(message(for: storageError)))
            }
            progress.offPlanRetried.insert(operation.operationId)
            return .retry(progress)
        }
        // No recovery applied: this is a terminal stop for the pass.
        let stop = handle(error, operation: operation)
        refresh()
        return .stop(stop)
    }

    /// A foreground, network-path change or explicit retry starts a new retry burst.
    public func retryTriggered() {
        forceHandoffOnNextFlush = true
        if ladder.isExhausted(at: now()) {
            _ = ladder.restartWindow(at: now())
        }
    }

    // MARK: - Private

    /// Ack-before-commit. With the phone reachable, a watch set is provisional until the phone
    /// acknowledges it. No acknowledgement within three seconds means the set proceeds as
    /// offline: it stays in the ledger and is replayed later under the same idempotency key.
    private func sendWithAckDeadline(
        _ operation: OfflineOperation,
        session: IOSSession
    ) async throws -> WorkoutDetail? {
        guard operation.kind == .addSet, phoneReachable?() == true else {
            return try await send(operation, session: session)
        }
        do {
            return try await AsyncDeadline.run(seconds: 3) {
                try await self.send(operation, session: session)
            }
        } catch is AsyncDeadline.Exceeded {
            markOfflineIfTransport(APIError.transport("The phone did not acknowledge the set."))
            throw APIError.transport("The phone did not acknowledge the set within 3 seconds.")
        }
    }

    private func send(
        _ operation: OfflineOperation,
        session: IOSSession
    ) async throws -> WorkoutDetail? {
        switch operation.body {
        case .start(let body):
            return try await client.startWorkout(
                issuedPlanId: body.issuedPlanId,
                executionId: body.executionId,
                startedAt: body.startedAt,
                session: session,
                idempotencyKey: operation.operationId
            )
        case .addSet(let body):
            return try await client.addSetHeld(
                workoutId: operation.workoutId,
                body: body,
                session: session,
                idempotencyKey: operation.operationId
            )
        case .executionChange:
            throw APIError.transport("The watch cannot author a plan change.")
        case .updateSet, .removeSet:
            // The wrist has no correction or removal affordance, so this cannot be queued here.
            // The cases exist because the ledger body is shared with the phone; refusing them is
            // better than a default that would silently swallow a future kind.
            throw APIError.transport("The watch cannot correct or remove a set.")
        case .completeWorkout(let body):
            // A held answer means the phone owns the finish; nil keeps the watch's local state.
            return try await client.completeWorkoutHeld(
                workoutId: operation.workoutId,
                body: body,
                session: session,
                idempotencyKey: operation.operationId
            )
        case .executionEvents(let events):
            _ = try await client.submitExecutionEvents(
                workoutId: operation.workoutId,
                events: events.map(enrich),
                session: session,
                idempotencyKey: operation.operationId
            )
            return nil
        case .rateForm(let body):
            _ = try await client.rateFormHeld(
                workoutId: operation.workoutId,
                body: body,
                session: session,
                idempotencyKey: operation.operationId
            )
            return nil
        }
    }

    /// Attaches the acknowledged server set id to a completion event. A missing mapping sends
    /// no set id rather than a guess.
    private func enrich(_ event: ExecutionEvent) -> ExecutionEvent {
        guard event.eventType == .setCompleted,
              let local = event.localSetId,
              let setId = sessionRecord?.eventSetIDs?[local],
              setId > 0 else {
            return event
        }
        return ExecutionEvent(
            eventId: event.eventId,
            eventType: event.eventType,
            occurredAt: event.occurredAt,
            planItemIndex: event.planItemIndex,
            setId: setId,
            localSetId: local,
            payload: event.payload
        )
    }

    private func rememberSetID(for operation: OfflineOperation, in detail: WorkoutDetail) {
        guard var record = sessionRecord,
              recordSetIDMapping(for: operation, in: detail, record: &record) else { return }
        if let updated = try? store.setSession(record) {
            apply(updated)
        }
    }

    private func markFinishAcknowledged() {
        guard var record = sessionRecord, var finish = record.finish else { return }
        finish.serverAcked = true
        record.finish = finish
        if let updated = try? store.setSession(record) {
            apply(updated)
        }
        phase = .finished
    }

    private func handle(_ error: Error, operation: OfflineOperation) -> WatchFlushStop {
        guard let api = error as? APIError else {
            return transient(error)
        }
        switch api {
        case .unauthorized, .forbidden:
            return .credentialsMissing
        case .server(let status, let code, let text, _, _):
            if status == 401 || status == 403 { return .credentialsMissing }
            if status >= 500 || status == 408 || status == 429 {
                return transient(error)
            }
            if code == "workout_not_active" || code == "workout_not_found" {
                phase = .ended(.unavailable)
            }
            _ = try? store.updateState(
                operationId: operation.operationId, state: .conflict, error: text
            )
            return .conflict(code: code, message: text)
        case .http(let status, let text, _):
            if status == 401 || status == 403 { return .credentialsMissing }
            if status >= 500 { return transient(error) }
            _ = try? store.updateState(
                operationId: operation.operationId, state: .conflict, error: text
            )
            return .conflict(code: "http_\(status)", message: text)
        case .transport, .decoding:
            return transient(error)
        default:
            return transient(error)
        }
    }

    private func transient(_ error: Error) -> WatchFlushStop {
        networkPolicy.failed()
        network = networkPolicy.state
        // A set is already safe in the local outbox before any write is attempted. A transport
        // failure is therefore a sync status, not a red action error; the pending banner names
        // it. Real server conflicts and storage failures still set lastError.
        if let api = error as? APIError, api.isTransport {
            lastError = nil
        } else {
            lastError = message(for: error)
        }
        guard let next = ladder.failed(at: now()) else {
            nextRetryAt = nil
            return .retryWindowSpent
        }
        nextRetryAt = next
        return .retry(at: next)
    }

    private func mutate(_ body: (inout OfflineCapture) throws -> Void) throws {
        let capture = try store.perform(body)
        apply(capture)
        handoffPendingOperations()
    }

    private func refresh() {
        if let capture = try? store.load() {
            apply(capture)
        }
    }

    private func apply(_ capture: OfflineCapture) {
        workout = capture.activeWorkout
        sessionRecord = capture.session
        pending = capture.operations.filter { $0.state == .pending }
    }

    // MARK: - In-capture mutations

    private func append(
        _ events: [ExecutionEvent],
        to capture: inout OfflineCapture,
        workout: WorkoutDetail
    ) throws {
        try OfflineCaptureStore.appendExecutionEvents(
            events,
            workoutId: workout.workoutId,
            activeWorkout: workout,
            to: &capture,
            now: now()
        )
    }

    private func appendOperation(
        _ operation: OfflineOperation,
        to capture: inout OfflineCapture
    ) throws {
        guard !capture.operations.contains(where: {
            $0.operationId == operation.operationId
        }) else {
            throw OfflineCaptureStoreError.invalidOperation(
                "Operation \(operation.operationId) is already queued."
            )
        }
        try OfflineCaptureStore.validateOperation(operation, against: capture)
        guard capture.operations.count < OfflineCaptureStore.maxOperations else {
            throw OfflineCaptureStoreError.full
        }
        var entry = operation
        if entry.deviceSeq == nil {
            entry.deviceSeq = (capture.operations.compactMap(\.deviceSeq).max() ?? -1) + 1
        }
        if entry.createdAtLocal == nil { entry.createdAtLocal = entry.createdAt }
        if entry.ackState == nil { entry.ackState = .pending }
        if entry.deviceId == nil { entry.deviceId = sessionRecord?.deviceId }
        if entry.clockOffsetSeconds == nil {
            entry.clockOffsetSeconds = sessionRecord?.clockOffsetSeconds
        }
        if entry.planWatermark == nil {
            entry.planWatermark = sessionRecord?.execution?.watermark
        }
        capture.operations.append(entry)
    }

    private func dropEvents(localSetID: String, from capture: inout OfflineCapture) {
        capture.operations = capture.operations.compactMap { operation in
            guard operation.state == .pending, operation.attemptedAt == nil,
                  case .executionEvents(let events) = operation.body,
                  events.contains(where: { $0.localSetId == localSetID }) else {
                return operation
            }
            let remaining = events.filter { $0.localSetId != localSetID }
            guard !remaining.isEmpty else { return nil }
            var updated = operation
            updated.body = .executionEvents(remaining)
            return updated
        }
    }

    private func isSetIndexConflict(_ error: Error) -> Bool {
        guard let api = error as? APIError,
              case .server(let status, let code, _, _, _) = api else {
            return false
        }
        return status == 400 && code == "set_index_conflict"
    }

    /// Reads the server's committed sets and returns the next free index in this exercise's
    /// working band (or the next warm-up slot). Nil means the read did not produce enough
    /// information to renumber safely.
    private func renumberAfterCollision(
        operation: OfflineOperation,
        body: AddSetRequest,
        session: IOSSession
    ) async throws -> Int? {
        let today = try await client.today(session: session)
        guard let workout = today.activeWorkout,
              workout.workoutId == operation.workoutId else {
            return nil
        }
        let existing = (workout.sets ?? []).compactMap { set -> (String, Int)? in
            guard let index = set.setIndex else { return nil }
            return (set.exerciseId, index)
        }
        let provisional = ProvisionalSet(
            deviceId: session.deviceID ?? "watch",
            localSetId: operation.operationId,
            exerciseId: body.exerciseId,
            setIndex: body.setIndex ?? 0,
            planItemIndex: body.planItemIndex,
            performedAt: body.performedAt
        )
        let merged = SetMerge.renumber(
            [provisional],
            existing: existing.map { (exerciseId: $0.0, setIndex: $0.1) }
        )
        return merged.first?.setIndex
    }

    private func isPlanItemMismatch(_ error: Error) -> Bool {
        guard case .server(_, let code, _, _, _)? = error as? APIError else { return false }
        return code == "plan_item_mismatch"
    }

    /// Preserves the set off-plan: the accounting link is cleared, the performed data and the
    /// original index survive as provenance, and the user is told (contract §10.4).
    private func applyOffPlanRewrite(operationId: String, originalIndex: Int) throws {
        try mutate { capture in
            guard let index = capture.operations.firstIndex(where: {
                $0.operationId == operationId
            }), case .addSet(let body) = capture.operations[index].body else { return }
            capture.operations[index].body = .addSet(AddSetRequest(
                exerciseId: body.exerciseId,
                loadKg: body.loadKg,
                reps: body.reps,
                rir: body.rir,
                velocityMps: body.velocityMps,
                setIndex: body.setIndex,
                planItemIndex: nil,
                substitutesPlanItemIndex: body.substitutesPlanItemIndex,
                repVelocities: body.repVelocities,
                performedAt: body.performedAt
            ))
            capture.operations = capture.operations.map { operation in
                guard case .executionEvents(let events) = operation.body else { return operation }
                let updated = events.map { event -> ExecutionEvent in
                    guard event.localSetId == operationId,
                          event.eventType == .setCompleted else { return event }
                    var payload = event.payload ?? [:]
                    payload["original_plan_item_index"] = .number(Double(originalIndex))
                    return ExecutionEvent(
                        eventId: event.eventId,
                        eventType: event.eventType,
                        occurredAt: event.occurredAt,
                        planItemIndex: nil,
                        setId: event.setId,
                        localSetId: event.localSetId,
                        payload: payload
                    )
                }
                var copy = operation
                copy.body = .executionEvents(updated)
                return copy
            }
            guard var record = capture.session else { return }
            record.offPlanNoted = true
            capture.session = record
        }
    }

    private func closeRest(
        in capture: inout OfflineCapture,
        at stamp: Date,
        workout: WorkoutDetail,
        outcome: RestOutcome = .completed
    ) throws {
        guard var record = capture.session, var rest = record.rest, rest.isOpen else { return }
        rest.finish(at: stamp, outcome: outcome)
        record.rest = rest
        capture.session = record
        try append([ExecutionEvent(
            eventId: UUID().uuidString.lowercased(),
            eventType: outcome == .skipped ? .restSkipped : .restCompleted,
            occurredAt: ServerClock.encodedISO(stamp),
            planItemIndex: rest.planItemIndex,
            payload: nil
        )], to: &capture, workout: workout)
    }

    private func touchExercise(
        in capture: inout OfflineCapture,
        itemIndex: Int,
        at stamp: Date,
        workout: WorkoutDetail
    ) throws {
        guard var record = capture.session, record.exerciseItemIndex != itemIndex else { return }
        var ledger = visitLedger(record)
        if let previous = record.exerciseItemIndex {
            record.exerciseItemIndex = nil
            capture.session = record
            // The shared ledger decides: the phone may already have closed this visit.
            if ledger.end(
                planItemIndex: previous,
                exerciseId: exerciseId(forPlanItem: previous, in: workout),
                at: stamp,
                startedAt: record.startedAt
            ) {
                try append([ExecutionEvent(
                    eventId: UUID().uuidString.lowercased(),
                    eventType: .exerciseCompleted,
                    occurredAt: ServerClock.encodedISO(stamp),
                    planItemIndex: previous,
                    payload: nil
                )], to: &capture, workout: workout)
            }
            record = capture.session ?? record
        }
        record.exerciseItemIndex = itemIndex
        // Persist the selection before appending: the append rewrites the capture, and a later
        // re-read must not resurrect the pre-append session.
        capture.session = record
        if ledger.start(
            planItemIndex: itemIndex,
            exerciseId: exerciseId(forPlanItem: itemIndex, in: workout),
            at: stamp
        ) {
            try append([ExecutionEvent(
                eventId: UUID().uuidString.lowercased(),
                eventType: .exerciseStarted,
                occurredAt: ServerClock.encodedISO(stamp),
                planItemIndex: itemIndex,
                payload: nil
            )], to: &capture, workout: workout)
        }
        record = capture.session ?? record
        record.exerciseVisits = ledger.all
        capture.session = record
    }

    private func closeExercise(
        in capture: inout OfflineCapture,
        at stamp: Date,
        workout: WorkoutDetail
    ) throws {
        guard var record = capture.session, let itemIndex = record.exerciseItemIndex else { return }
        var ledger = visitLedger(record)
        record.exerciseItemIndex = nil
        capture.session = record
        if ledger.end(
            planItemIndex: itemIndex,
            exerciseId: exerciseId(forPlanItem: itemIndex, in: workout),
            at: stamp,
            startedAt: record.startedAt
        ) {
            try append([ExecutionEvent(
                eventId: UUID().uuidString.lowercased(),
                eventType: .exerciseCompleted,
                occurredAt: ServerClock.encodedISO(stamp),
                planItemIndex: itemIndex,
                payload: nil
            )], to: &capture, workout: workout)
        }
        record = capture.session ?? record
        record.exerciseVisits = ledger.all
        capture.session = record
    }

    /// The plan's exercise for a slot, for the visit key and transport. Empty when the plan has
    /// no such item; the visit key falls back to the plan slot, which still identifies it.
    private func exerciseId(forPlanItem index: Int, in workout: WorkoutDetail) -> String {
        workout.plan?.items.first { ($0.orderIndex ?? -1) == index }?.exerciseId ?? ""
    }

    private func visitLedger(_ record: WatchSessionRecord) -> ExerciseVisitLedger {
        ExerciseVisitLedger(visits: Dictionary(
            (record.exerciseVisits ?? []).map { ($0.key, $0) },
            uniquingKeysWith: { _, latest in latest }
        ))
    }

    private func stampedNow() -> Date {
        let local = now()
        guard let clock = sessionRecord?.clock else { return local }
        return clock.stamp(action: local, localNow: local)
    }

    private func markOnline(_ session: IOSSession) {
        let host = session.baseURL.host() ?? session.baseURL.absoluteString
        networkPolicy.succeeded(host: host)
        network = networkPolicy.state
    }

    private func markOfflineIfTransport(_ error: Error) {
        if case .transport = (error as? APIError) {
            networkPolicy.failed()
            network = networkPolicy.state
        }
    }

    private func message(for error: Error) -> String {
        if let localized = (error as? LocalizedError)?.errorDescription, !localized.isEmpty {
            return localized
        }
        return error.localizedDescription
    }
}
