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
    /// A 403 permission refusal. The credential stays valid and queued work is preserved; the
    /// caller surfaces the server's message without pairing or clearing the ledger.
    case permission(code: String, message: String)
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
        case .permission(let code, let message): return "permission(\(code): \(message))"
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
    /// Unresolved refusals kept for the athlete, excluding telemetry batches. These are derived
    /// from the durable ledger on every apply/restore so they survive relaunch and stay visible.
    public private(set) var conflicts: [OfflineOperation] = []
    /// The workout identity of the most recently queued finish, so a conflict that outlives its
    /// session still counts against the settlement of that workout.
    private(set) var lastCompletedWorkoutId: String?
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
    private let credentialStore: WatchCredentialStore?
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
        credentialStore: WatchCredentialStore? = nil,
        now: @escaping () -> Date = Date.init
    ) {
        self.client = client
        self.store = store
        self.credentialStore = credentialStore
        self.now = now
        client.relay = relay
        client.requiresPhoneRelay = requiresPhoneRelay
    }

    // MARK: - Derived state

    /// Re-checks the durable ledger immediately after a credential context is applied,
    /// so cross-server work is visibly quarantined before the next flush trigger.
    @discardableResult
    public func refreshCredentialOwnership() -> WatchFlushStop? {
        guard let credential = credentialStore?.stored else { return nil }
        if let capture = try? store.load(),
           capture.serverId == nil, capture.pairingDeviceId == nil,
           capture.activeWorkout == nil, capture.operations.isEmpty {
            do {
                let stamped = try store.perform { capture in
                    capture.serverId = credential.serverId
                    capture.pairingDeviceId = credential.pairingDeviceId
                }
                apply(stamped)
            } catch {
                return .storage(message(for: error))
            }
        }
        if let capture = try? store.load(),
           let owner = capture.serverId,
           owner == credential.serverId,
           capture.operations.contains(where: {
               $0.state == .conflict && $0.lastErrorCode == "capture_server_mismatch"
           }) {
            // Returning to the owning server restores only conflicts created by our quarantine;
            // unrelated user/server conflicts remain untouched.
            do {
                let restored = try store.perform { capture in
                    for index in capture.operations.indices
                    where capture.operations[index].lastErrorCode == "capture_server_mismatch" {
                        capture.operations[index].state = .pending
                        capture.operations[index].ackState = .pending
                        capture.operations[index].lastError = nil
                        capture.operations[index].lastErrorCode = nil
                    }
                }
                apply(restored)
                lastError = nil
            } catch {
                return .storage(message(for: error))
            }
        }
        return quarantineCaptureForDifferentServer()
    }

    /// True when the phone advertised durable handoff support, so `flush` hands work to the
    /// phone instead of calling the server or the live relay.
    public var durableHandoffEnabled: Bool {
        handoffTransport?.supportsDurableHandoff == true
    }

    /// User-facing work only: telemetry batches are durable but are not "pending sets". A set the
    /// phone accepted-held is counted through its optimistic row until an authoritative snapshot
    /// replaces it, so phone-owned work never reads as synced. Unresolved conflicts that belong to
    /// the displayed (or just-finished) workout count too, so the phone cannot settle its window
    /// while the wrist still holds work the server refused.
    public var pendingCount: Int {
        pending.filter { $0.kind != .executionEvents }.count
            + pendingLocalSetCount
            + blockingConflictCount
    }

    /// Every unresolved conflict the athlete can review, excluding telemetry batches.
    public var conflictCount: Int { conflicts.count }

    /// Unresolved conflicts that belong to the workout this status reports: the active one, or
    /// the last finished one once its summary was dismissed. Conflicts for an older workout stay
    /// visible and resolvable but must not block a newer session's settlement.
    public var blockingConflicts: [OfflineOperation] {
        guard let workoutId = workout?.workoutId ?? lastCompletedWorkoutId else { return [] }
        return conflicts.filter { $0.workoutId == workoutId }
    }

    /// Count of ``blockingConflicts``; also folded into ``pendingCount``.
    public var blockingConflictCount: Int { blockingConflicts.count }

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

    // MARK: - Pause (#57)

    /// The workout's pause state. A session recorded before pause existed carries none; its
    /// owner is derived from provenance (the start device owns the authoritative pause record)
    /// so the first pause or mirror materialises a real state instead of guessing later.
    public var pauseState: WorkoutPauseState? {
        guard let workout else { return nil }
        if let pause = sessionRecord?.pause, pause.workoutId == workout.workoutId {
            return pause
        }
        let owner: PauseOwner
        if let ownerId = workout.ownerDeviceId, let deviceId = sessionRecord?.deviceId {
            owner = ownerId == deviceId ? .watch : .phone
        } else {
            // No provenance to read: this watch holds the session record, so it controls pause
            // rather than leaving the workout unpausable. The phone derives the same way from
            // its side only when it also has no owner to read.
            owner = .watch
        }
        return WorkoutPauseState(
            workoutId: workout.workoutId,
            owner: owner,
            updatedAt: sessionRecord?.startedAt ?? now()
        )
    }

    public var isPaused: Bool { pauseState?.isPaused ?? false }

    /// The engine itself applies a transition directly only for a watch-owned session (#57); a
    /// phone-owned session mirrors the phone's pause, and the watch controller routes a local
    /// pause/resume request to the phone instead.
    public var canControlPause: Bool {
        phase == .active && pauseState?.owner == .watch
    }

    /// Pauses the workout: freezes the elapsed clock and any open rest, and appends the
    /// `workout_paused` event in the same durable write, so the state and its event can never
    /// disagree across a relaunch. Works fully offline; the event replays through the existing
    /// outbox/handoff/relay with its original id. A duplicate tap, a phone-owned session and a
    /// non-active phase are all no-ops returning false.
    @discardableResult
    public func pauseWorkout() throws -> Bool {
        guard canControlPause, let workout, var pause = pauseState, !pause.isPaused else {
            return false
        }
        let stamp = stampedNow()
        guard pause.pause(at: stamp) else { return false }
        try mutate { capture in
            guard var record = capture.session else { return }
            record.pause = pause
            if var rest = record.rest, rest.isOpen {
                rest.pause(at: stamp)
                record.rest = rest
            }
            capture.session = record
            try self.append(
                [pause.event(paused: true, at: stamp)], to: &capture, workout: workout
            )
        }
        return true
    }

    /// Resumes a paused workout: the elapsed clock and the frozen rest continue with the time
    /// they had left, and `workout_resumed` is appended in the same durable write. A duplicate
    /// tap, a phone-owned session and a non-active phase are all no-ops returning false.
    @discardableResult
    public func resumeWorkout() throws -> Bool {
        guard canControlPause, let workout, var pause = pauseState, pause.isPaused else {
            return false
        }
        let stamp = stampedNow()
        guard pause.resume(at: stamp) else { return false }
        try mutate { capture in
            guard var record = capture.session else { return }
            record.pause = pause
            if var rest = record.rest, rest.isOpen {
                rest.resume(at: stamp)
                record.rest = rest
            }
            capture.session = record
            try self.append(
                [pause.event(paused: false, at: stamp)], to: &capture, workout: workout
            )
        }
        return true
    }

    /// Applies the phone's mirrored pause state to a phone-owned session (#57). The transition
    /// freezes or resumes this watch's open rest at the pause's own timestamps, and no event is
    /// emitted here: the owning device already recorded it. Stale, duplicate and own-state
    /// deliveries change nothing.
    @discardableResult
    private func applyMirroredPause(_ mirrored: WorkoutPauseState?) -> Bool {
        guard phase == .active, let mirrored, let current = pauseState,
              current.shouldMirror(mirrored, as: .watch) else { return false }
        do {
            try mutate { capture in
                guard var record = capture.session else { return }
                record.pause = mirrored
                if var rest = record.rest, rest.isOpen {
                    if mirrored.isPaused, let pausedAt = mirrored.pausedAt {
                        rest.pause(at: pausedAt)
                    } else if let resumedAt = mirrored.intervals.last?.endedAt {
                        rest.resume(at: resumedAt)
                    }
                    record.rest = rest
                }
                capture.session = record
            }
        } catch {
            lastError = message(for: error)
            return false
        }
        return true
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
        !isPaused && pending.contains {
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

    /// Records one correction for the newest server-confirmed set in the watch ledger and applies
    /// the corrected values optimistically in the same write. The set keeps its server identity.
    ///
    /// The watch UI scope is last-confirmed-set-only (D-R8): a still-pending set is undo-only and
    /// is never rewritten, and a missing confirmed target is refused rather than falling back to
    /// an older set. The operation id is unique per edit and then persisted with the ledger entry,
    /// so a retry or relaunch reuses the same idempotency key. Drain then attempts a flush: the
    /// durable handoff when the phone advertises it, or the live relay for a mixed pair.
    ///
    /// - Returns: The stop of the flush attempt started by the append.
    @discardableResult
    public func correctLastSet(
        loadKg: Double?,
        reps: Int?,
        rir: Int?,
        velocityMps: Double?,
        session: IOSSession?
    ) async -> WatchFlushStop {
        guard !isPaused else {
            return .conflict(
                code: "paused",
                message: "This workout is paused. Resume it before correcting a set."
            )
        }
        guard phase == .active || phase == .finishing else {
            return .conflict(code: "not_active", message: "This session cannot take corrections.")
        }
        guard let setId = lastConfirmedSetID, let workoutId = workout?.workoutId else {
            return .conflict(code: "no_confirmed_set", message: "There is no confirmed set to correct.")
        }
        let stamp = now()
        let operation = OfflineOperation(
            operationId: OperationID.derived(
                "watch-update:\(setId):\(UUID().uuidString.lowercased())"
            ),
            workoutId: workoutId,
            body: .updateSet(UpdateSetRequest(
                setId: setId,
                loadKg: loadKg,
                reps: reps,
                rir: rir,
                velocityMps: velocityMps
            )),
            createdAt: stamp
        )
        do {
            try mutate { capture in
                if var current = capture.activeWorkout {
                    let sets = (current.sets ?? []).map { set -> WorkoutSet in
                        guard set.setId == setId else { return set }
                        return set.corrected(
                            loadKg: loadKg,
                            reps: reps,
                            rir: rir,
                            velocity: velocityMps
                        )
                    }
                    current = self.workoutWithSets(sets, from: current)
                    capture.activeWorkout = current
                }
                try self.appendOperation(operation, to: &capture)
            }
        } catch {
            let text = message(for: error)
            lastError = text
            return .storage(text)
        }
        guard let session else { return .credentialsMissing }
        return await flush(session: session)
    }

    /// Records one removal for the newest server-confirmed set in the watch ledger and applies it
    /// optimistically in the same write. The target is addressed through the stored server set-id
    /// mapping; removal clears the mapping and confirmed marker immediately, leaving nothing to
    /// correct. A pending set is not a target and no older confirmed set is substituted (D-R8).
    ///
    /// - Returns: The stop of the flush attempt started by the append.
    @discardableResult
    public func removeLastSet(session: IOSSession?) async -> WatchFlushStop {
        guard !isPaused else {
            return .conflict(
                code: "paused",
                message: "This workout is paused. Resume it before removing a set."
            )
        }
        guard phase == .active || phase == .finishing else {
            return .conflict(code: "not_active", message: "This session cannot take removals.")
        }
        guard let setId = lastConfirmedSetID, let workoutId = workout?.workoutId else {
            return .conflict(code: "no_confirmed_set", message: "There is no confirmed set to remove.")
        }
        let stamp = now()
        let operation = OfflineOperation(
            operationId: OperationID.derived(
                "watch-remove:\(setId):\(UUID().uuidString.lowercased())"
            ),
            workoutId: workoutId,
            body: .removeSet(RemoveSetRequest(setId: setId)),
            createdAt: stamp
        )
        do {
            try mutate { capture in
                if var current = capture.activeWorkout,
                   let sets = current.sets,
                   sets.contains(where: { $0.setId == setId }) {
                    current = self.workoutWithSets(
                        sets.filter { $0.setId != setId }, from: current
                    )
                    capture.activeWorkout = current
                }
                if var record = capture.session {
                    let keys = Set(
                        (record.eventSetIDs ?? [:]).filter { $0.value == setId }.map(\.key)
                    )
                    if !keys.isEmpty {
                        for key in keys { record.eventSetIDs?.removeValue(forKey: key) }
                        if let last = record.lastConfirmedLocalSetID, keys.contains(last) {
                            record.lastConfirmedLocalSetID = nil
                        }
                        capture.session = record
                    }
                }
                try self.appendOperation(operation, to: &capture)
            }
        } catch {
            let text = message(for: error)
            lastError = text
            return .storage(text)
        }
        guard let session else { return .credentialsMissing }
        return await flush(session: session)
    }

    public var canDiscard: Bool {
        workout != nil && (phase == .active || phase == .finishing)
    }

    /// True when the watch finished locally but the phone owns the finish and the server has not
    /// confirmed it. Such a session still reconciles so it can become server-committed; a
    /// committed finish has nothing left to learn from the server.
    public var isFinishAwaitingServerCommit: Bool {
        phase == .finished && sessionRecord?.finish?.deliveryState == .phoneHeld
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
        case .finished:
            // A phone-held finish is locally finished but not server-committed, so it must still
            // learn the server's authoritative completion. The phone owns the finish and the
            // watch's ledger row is already gone, so nothing is resent or duplicated here.
            guard sessionRecord?.finish?.deliveryState == .phoneHeld else { return .nothingToSend }
        default:
            return .nothingToSend
        }
        do {
            let envelope = try await client.executionAnalytics(
                workoutId: workoutId, session: session
            )
            return apply(envelope, session: session)
        } catch let api as APIError {
            // A revoked credential is credential death, not a permission refusal. Keep the
            // session and queued work for re-pairing, but stop using the dead token.
            if api.isPermissionFailure { return permissionFailure(api) }
            if api.isAuthenticationFailure { return .credentialsMissing }
            switch api {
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
        let pauseApplied = applyMirroredPause(payload.pause)
        // A phone-pushed completed payload is an authoritative completion: a finish the phone
        // owned becomes server-committed and no longer reports as waiting to sync.
        if payload.status.lowercased() == "completed",
           settleFinishFromAuthoritativeCompletion() {
            return true
        }
        guard payload.planRevision > (sessionRecord?.planRevision ?? 0) else {
            return setsApplied || visitsApplied || ratingsApplied || executionApplied
                || pauseApplied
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
        session: IOSSession?
    ) async -> WatchFlushStop {
        guard phase == .active, !isPaused, let workout, (1...5).contains(rating) else {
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
        guard let session else { return .credentialsMissing }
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

    /// Drops the local session record and active snapshot without touching the server. Used when
    /// the session belongs to the phone, has already ended, or was discarded locally.
    ///
    /// Queued ledger operations are kept: an acknowledgeable operation outlives the session view,
    /// so a pending abandon or a correction held for a newer iPhone still drains after the screen is
    /// cleared. The ledger owns those operations until the phone or server accepts them.
    public func clearLocal() {
        do {
            let updated = try store.perform { capture in
                capture.activeWorkout = nil
                capture.session = nil
            }
            apply(updated)
        } catch {
            // The in-memory session still ends if the file cannot be rewritten; queued work is
            // never dropped from memory either, and the next drain reports the storage failure.
            workout = nil
            sessionRecord = nil
        }
        nextRetryAt = nil
        lastError = nil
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
            formRatings: payload.ratings,
            pause: payload.pause ?? WorkoutPauseState(
                workoutId: payload.workoutId, owner: .phone, updatedAt: receivedAt
            )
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
        // An authoritative completion settles a locally finished session as server-committed and
        // drops any pending finish row the server already holds. A session with no finish intent
        // keeps the existing "ended elsewhere" handling below.
        if envelope.status.lowercased() == "completed",
           settleFinishFromAuthoritativeCompletion() {
            markOnline(session)
            return .allSent
        }
        guard envelope.status == "in_progress" else {
            phase = .ended(WatchEndedReason(status: envelope.status))
            return .nothingToSend
        }
        markOnline(session)
        // A phone-held finish stays locally finished while the phone has not committed; the
        // server's in-progress status is expected and must not rewrite the finished session.
        if phase == .finished {
            return .allSent
        }
        _ = applyExecutionIfNeeded(envelope.execution)
        // owner_device_id is provenance only; any pairing device may write.
        if case .readOnly = phase {
            phase = .active
            lastError = nil
        }
        isStale = envelope.stale ?? false
        applyRevisionIfNeeded(envelope)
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
    ///
    /// Pending ledger operations are restored even when no session or active snapshot remains, so a
    /// discarded session's queued abandon or a correction preserved for an older phone still
    /// drains on the next launch. With no session the phase is `ready` and the controller schedules
    /// the drain from there.
    public func restore() throws {
        let capture = try store.load()
        apply(capture)
        if let conflict = capture.operations.last(where: {
            $0.state == .conflict && $0.kind != .executionEvents
        }) {
            lastError = conflictDisplayError(conflict)
        }
        guard capture.session != nil, capture.activeWorkout != nil else {
            phase = .ready
            return
        }
        if let finish = capture.session?.finish {
            phase = finish.isLocallyFinished ? .finished : .finishing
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

    /// True when a persisted plan snapshot matches the issued plan and is still usable as the
    /// local-first start input: matching issued or execution id, a non-empty execution id, and not
    /// expired by the engine clock. The controller uses this to know a start can go local before
    /// the server, and to bound its best-effort server clock read rather than gate the start on it.
    public func canStartLocally(issuedPlanID: String) -> Bool {
        guard let cache = cachedPlan else { return false }
        return canStartLocal(cache, issuedPlanID: issuedPlanID, at: now())
    }

    private func canStartLocal(
        _ cache: WatchPlanCache,
        issuedPlanID: String,
        at date: Date
    ) -> Bool {
        guard !cache.executionId.isEmpty else { return false }
        guard cache.issuedPlanId == issuedPlanID || cache.executionId == issuedPlanID else {
            return false
        }
        guard let expiresAt = ServerClock.parse(cache.expiresAt) else { return true }
        return expiresAt >= date
    }

    /// Starts the issued plan. A matching, unexpired plan snapshot is always the first write path
    /// (WP4b local-first): the session, optimistic workout and `.start` operation are written to the
    /// ledger before any network attempt, then drained through the durable handoff or the live
    /// relay. The network-first call remains only as the narrow fallback when no usable snapshot
    /// exists (an older server, a plan read before ids existed, or an expired snapshot).
    ///
    /// Returning `true` means the start is locally durable and the session is active; it does not
    /// mean the server committed the start. A definitive refusal clears the optimistic session and
    /// returns `false`.
    ///
    /// - Parameters:
    ///   - session: The live watch credential. Nil captures a start from the saved plan while the
    ///     watch has no credential; the queued start syncs when a session returns.
    ///   - deviceID: The local watch identity used when no session is available (a token wipe
    ///     keeps the stored identity) or when the session has none.
    ///   - clock: Best-effort server clock from the controller's HealthKit start; when nil the
    ///     local clock is used and a later reconcile/receipt can correct the view.
    @discardableResult
    public func start(
        issuedPlanID: String,
        session: IOSSession?,
        deviceID: String? = nil,
        clock: ServerClock? = nil
    ) async -> Bool {
        guard !issuedPlanID.isEmpty else {
            lastError = "This plan cannot be started on the watch."
            return false
        }
        let identity = session?.deviceID ?? deviceID
        phase = .starting
        lastError = nil
        let receivedAt = now()
        if let cache = cachedPlan,
           canStartLocal(cache, issuedPlanID: issuedPlanID, at: receivedAt) {
            return await startOffline(
                cache,
                session: session,
                deviceID: identity,
                receivedAt: receivedAt,
                clock: clock
            )
        }
        guard let session else {
            phase = .ready
            lastError = "This workout cannot start on the watch without a saved plan."
            return false
        }
        do {
            let detail = try await client.startWorkout(
                issuedPlanId: issuedPlanID,
                session: session,
                // The network-first request carries no execution id or recorded start, so it
                // must not share the offline start's key for a different body. The server's
                // consumed-plan path still answers the offline start with the existing execution
                // when this request committed before it failed.
                idempotencyKey: OperationID.derived("start-network:" + issuedPlanID)
            )
            // A derived offset larger than a day means the watch clock is wrong, not the server:
            // applying it would push every capture outside the replay window and the workout.
            let derived = detail.startedAt
                .flatMap { ServerClock(serverTimestamp: $0, receivedAt: receivedAt) }
                .flatMap { $0.isPlausible ? $0 : nil }
            let record = WatchSessionRecord(
                sessionUUID: UUID().uuidString.lowercased(),
                deviceId: session.deviceID,
                startedAt: derived?.serverNow(from: receivedAt) ?? receivedAt,
                planRevision: 0,
                clockOffsetSeconds: derived?.offset,
                pause: WorkoutPauseState(
                    workoutId: detail.workoutId, owner: .watch, updatedAt: receivedAt
                )
            )
            handedOffOperations.removeAll()
            forceHandoffOnNextFlush = false
            try mutate { capture in
                if let current = capture.activeWorkout, current.workoutId != detail.workoutId {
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
            // A snapshot may have arrived while the network start was in flight; use it rather
            // than failing a start the watch can now make locally durable.
            if let cache = cachedPlan,
               canStartLocal(cache, issuedPlanID: issuedPlanID, at: now()) {
                return await startOffline(
                    cache,
                    session: session,
                    deviceID: session.deviceID ?? identity,
                    receivedAt: receivedAt,
                    clock: clock
                )
            }
            phase = .ready
            lastError = message(for: error)
            markOfflineIfTransport(error)
            return false
        }
    }

    /// Starts a session from a matching plan snapshot, writing the session, optimistic workout and
    /// `.start` operation in one ledger write before draining. No server or relay write happens
    /// before that write is durable.
    ///
    /// The execution id and the athlete's recorded start come from the snapshot, so the local
    /// start and its later sync name the same workout. Nothing is invented: the snapshot must carry
    /// an execution id and must not be expired. The clock offset is best-effort; zero is the local
    /// offset when no server clock was available.
    private func startOffline(
        _ cache: WatchPlanCache,
        session: IOSSession?,
        deviceID: String?,
        receivedAt: Date,
        clock: ServerClock? = nil
    ) async -> Bool {
        let startedAt = clock?.serverNow(from: receivedAt) ?? receivedAt
        let startedAtText = ServerClock.encodedISO(startedAt)
        let record = WatchSessionRecord(
            sessionUUID: UUID().uuidString.lowercased(),
            deviceId: deviceID,
            startedAt: startedAt,
            planRevision: 0,
            clockOffsetSeconds: clock?.offset ?? 0,
            pause: WorkoutPauseState(
                workoutId: cache.executionId, owner: .watch, updatedAt: receivedAt
            )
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
            startedAt: startedAtText,
            ownerDeviceId: deviceID,
            planRevision: 0
        )
        let request = StartWorkoutRequest(
            issuedPlanId: cache.issuedPlanId,
            executionId: cache.executionId,
            startedAt: startedAtText
        )
        let operation = OfflineOperation(
            // The key is derived from the exact body the operation sends, including the
            // athlete's recorded start instant. A later start of the same plan at a different
            // instant therefore gets a new key instead of colliding with an old receipt hash.
            operationId: OperationID.derived(
                "start:" + cache.issuedPlanId + ":" + startedAtText
            ),
            workoutId: cache.executionId,
            body: .start(request),
            createdAt: receivedAt,
            deviceId: deviceID,
            clockOffsetSeconds: clock?.offset ?? 0
        )
        handedOffOperations.removeAll()
        forceHandoffOnNextFlush = false
        do {
            try mutate { capture in
                if let current = capture.activeWorkout, current.workoutId != cache.executionId {
                    throw OfflineCaptureStoreError.invalidOperation(
                        "Resolve queued work before starting a different workout."
                    )
                }
                capture.session = record
                capture.activeWorkout = detail
                if !capture.operations.contains(where: {
                    $0.operationId == operation.operationId
                }) {
                    try self.appendOperation(operation, to: &capture)
                }
            }
        } catch {
            phase = .ready
            lastError = message(for: error)
            return false
        }
        phase = .active
        lastError = nil
        nextRetryAt = nil
        // Drain promptly: handoff queues the start for the phone, and a mixed pair uses the live
        // relay in the same pass. A transport failure leaves the operation queued and active.
        if let session { _ = await flush(session: session) }
        // A definitive refusal during the drain settles the rejected start and clears the
        // optimistic session; report that honestly rather than a started session that is gone.
        if phase == .ready, sessionRecord == nil { return false }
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
        guard phase == .active, !isPaused, let workout, !exerciseId.isEmpty else { return }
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
        guard !isPaused, let workout else { return }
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
        /// The session's pause intervals, so a minimal save or phone fallback can carry the
        /// pause/resume segments when the live builder is gone (#57).
        public let pauseIntervals: [PauseInterval]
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
                effortAttempts: finish.effortAttempts,
                pauseIntervals: record.pause?.intervals ?? []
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
            effortAttempts: health.effortAttempts,
            pauseIntervals: record.pause?.intervals ?? []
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
        guard !isPaused, let workout else { return }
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
        guard !isPaused, let workout else { return }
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
        // Capture-time bounds, the same validation the correction path applies (#42 item 7):
        // text parsing accepts "inf", and a non-finite or out-of-range set stored here would
        // strand at sync as a conflict. Refuse it now, with the reason, and store nothing.
        let repVelocityViolation: SetEntryValidation.Violation? =
            (entry.repVelocities ?? []).contains {
                !$0.velocityMps.isFinite || $0.velocityMps <= 0
            } ? .invalidVelocity : nil
        if let violation = SetEntryValidation.validate(
            reps: entry.reps,
            rir: entry.rir,
            loadKg: entry.loadKg,
            velocityMps: entry.velocityMps
        ) ?? repVelocityViolation {
            lastError = violation.message
            return CaptureResult(
                persisted: false,
                stop: .conflict(code: "invalid_set", message: violation.message)
            )
        }
        guard phase == .active else {
            return CaptureResult(
                persisted: false,
                stop: .conflict(code: "not_active", message: "This session cannot take sets.")
            )
        }
        guard !isPaused else {
            return CaptureResult(
                persisted: false,
                stop: .conflict(
                    code: "paused",
                    message: "This workout is paused. Resume it before logging a set."
                )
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
        guard !isPaused, let operation = pending.last(where: {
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
        guard seconds > 0, !isPaused, let workout else { return }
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
        guard seconds > 0, !isPaused else { return }
        try mutate { capture in
            guard var record = capture.session, var rest = record.rest, rest.isOpen else { return }
            rest.shorten(by: seconds, at: stampedNow())
            record.rest = rest
            capture.session = record
        }
    }

    public func extendRest(by seconds: Int) throws {
        guard seconds > 0, !isPaused, let workout else { return }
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
        session: IOSSession?
    ) async -> WatchFlushStop {
        guard !isPaused else {
            return .conflict(
                code: "paused",
                message: "This workout is paused. Resume it before finishing."
            )
        }
        guard phase == .active || phase == .finishing, sessionRecord != nil else {
            return .conflict(code: "not_active", message: "This session cannot be finished.")
        }
        guard let workoutId = workout?.workoutId, let workout else {
            return .conflict(code: "no_workout", message: "There is no active workout.")
        }
        guard blockingConflictCount == 0 else {
            return .conflict(
                code: "unresolved_conflicts",
                message: "Resolve the unsaved items before finishing."
            )
        }
        let requestedEndedAt = stampedNow()
        let finishKey = sessionRecord?.sessionUUID ?? workoutId
        do {
            // Finishing during a rest closes it; finishing during an unlogged set drops the start
            // event for a set that never happened. Everything lands in one write.
            try mutate { capture in
                // A queued or attempted finish keeps the exact body its idempotency key was
                // minted for. Retrying with a new endedAt under the same key would change the
                // request hash and turn an idempotent replay into an idempotency conflict.
                let existing = capture.operations.first {
                    $0.operationId == finishKey && $0.kind == .completeWorkout
                }
                let body: CompleteWorkoutRequest
                let endedAt: Date
                if let existing,
                   case .completeWorkout(let recordedBody) = existing.body {
                    body = recordedBody
                    endedAt = recordedBody.endedAt.flatMap(ServerClock.parse)
                        ?? requestedEndedAt
                } else {
                    body = CompleteWorkoutRequest(
                        sessionRpe: sessionRpe,
                        notRecorded: sessionRpe == nil,
                        durationMin: nil,
                        notes: nil,
                        endedAt: ServerClock.encodedISO(requestedEndedAt),
                        productivity: productivity
                    )
                    endedAt = requestedEndedAt
                }
                try self.closeRest(in: &capture, at: endedAt, workout: workout)
                try self.closeExercise(in: &capture, at: endedAt, workout: workout)
                if let active = capture.session?.activeSet {
                    self.dropEvents(localSetID: active.localSetID, from: &capture)
                }
                guard var record = capture.session else { return }
                record.finish = FinishIntent(endedAt: endedAt, sessionRpe: body.sessionRpe)
                record.activeSet = nil
                record.selectedItemIndex = nil
                capture.session = record
                if existing == nil {
                    let operation = OfflineOperation(
                        // The server requires a UUID idempotency key. The session UUID is stable
                        // across retries of this one finish, so a lost response still deduplicates.
                        operationId: finishKey,
                        workoutId: workoutId,
                        body: .completeWorkout(body),
                        createdAt: endedAt
                    )
                    try self.appendOperation(operation, to: &capture)
                }
            }
        } catch {
            lastError = message(for: error)
            return .storage(message(for: error))
        }
        phase = .finishing
        guard let session else { return .credentialsMissing }
        return await flush(session: session)
    }

    // MARK: - Discard

    /// Records a durable abandon and clears the local session optimistically in the same write.
    ///
    /// The abandon follows every operation already in the ledger, so pending sets and events are
    /// preserved and reach the server ahead of it. No direct server call is made here: the flush
    /// hands the abandon to the phone (durable handoff when advertised, otherwise the live relay,
    /// which an older phone can still commit) and a failure leaves the operation queued. The phase
    /// becomes `abandoned` even when the abandon is still pending, so the UI and HealthKit behave
    /// exactly as a completed discard; relaunch restores the ledger operations with no session.
    ///
    /// - Parameter session: The execution session used to drain the queue. Nil only clears the
    ///   local record and leaves the queued abandon for a later drain.
    /// - Returns: The stop of the flush attempt; a pending abandon returns a retry stop.
    @discardableResult
    public func discard(session: IOSSession?) async -> WatchFlushStop {
        guard let workout else {
            // No active workout remains to abandon; clear the local session and keep queued work.
            clearLocal()
            phase = .abandoned
            return .nothingToSend
        }
        let stamp = now()
        let workoutId = workout.workoutId
        let operation = OfflineOperation(
            operationId: OperationID.derived("abandon:" + workoutId),
            workoutId: workoutId,
            body: .abandon,
            createdAt: stamp
        )
        do {
            try mutate { capture in
                // Append while the session and active workout still provide provenance, then clear
                // the optimistic view in the same ledger write. Earlier pending operations stay.
                if !capture.operations.contains(where: { $0.operationId == operation.operationId }) {
                    try self.appendOperation(operation, to: &capture)
                }
                capture.session = nil
                capture.activeWorkout = nil
            }
        } catch {
            let text = message(for: error)
            lastError = text
            return .storage(text)
        }
        phase = .abandoned
        lastError = nil
        nextRetryAt = nil
        guard let session else { return .credentialsMissing }
        return await flush(session: session)
    }

    /// Drops the local session record once a finished summary has been acknowledged and read.
    ///
    /// Queued ledger operations are kept: a conflict preserved for the athlete or an operation the
    /// phone has not accepted yet must outlive the summary screen rather than being silently
    /// discarded.
    public func clearFinished() {
        guard phase == .finished else { return }
        do {
            let updated = try store.perform { capture in
                capture.activeWorkout = nil
                capture.session = nil
            }
            apply(updated)
        } catch {
            workout = nil
            sessionRecord = nil
        }
        nextRetryAt = nil
        lastError = conflicts.last.map(conflictDisplayError)
        forceHandoffOnNextFlush = false
        phase = .ready
    }

    /// Puts one preserved conflict back into the replayable queue after the athlete chooses Retry.
    ///
    /// The operation keeps its original identity and idempotency key, so a server that had already
    /// committed the first attempt replays its receipt instead of duplicating it. A stale handoff
    /// fingerprint is dropped so the next pass sends the operation again. Returns false when the
    /// operation is no longer a conflict.
    @discardableResult
    public func retryConflict(_ operationId: String) -> Bool {
        do {
            let capture = try store.load()
            guard let operation = capture.operations.first(where: {
                $0.operationId == operationId && $0.state == .conflict
            }) else { return false }
            let updated = try store.updateState(
                operationId: operationId,
                state: .pending,
                error: nil,
                retryAdoptsStartReceipt: operation.kind == .start ? true : nil
            )
            handedOffOperations.removeValue(forKey: operationId)
            apply(updated)
            lastError = conflicts.last.map(conflictDisplayError)
            return true
        } catch {
            lastError = message(for: error)
            return false
        }
    }

    /// Removes one preserved conflict and undoes the local effect that can be undone without a
    /// server snapshot.
    ///
    /// An add-set loses its optimistic row and queued telemetry; a watch-added form rating is
    /// removed; a refused finish returns the wrist to the active session so it can be finished
    /// again. A correction or removal keeps its optimistic rows until the next authoritative
    /// reconcile replaces them with the server's rows (the controller reconciles after discarding).
    /// Returns false when the operation is not a conflict.
    @discardableResult
    public func discardConflict(_ operationId: String) -> Bool {
        let capture: OfflineCapture
        do {
            capture = try store.load()
        } catch {
            lastError = message(for: error)
            return false
        }
        guard let operation = capture.operations.first(where: {
            $0.operationId == operationId && $0.state == .conflict
        }) else { return false }
        do {
            let updated = try store.perform { stored in
                stored.operations.removeAll { $0.operationId == operationId }
                switch operation.body {
                case .addSet:
                    self.discardOptimisticAddSet(operationId: operationId, from: &stored)
                case .updateSet, .removeSet:
                    // The next authoritative snapshot restores the server's row; there is no
                    // local copy of the prior values to replay.
                    break
                case .completeWorkout:
                    if var record = stored.session {
                        record.finish = nil
                        stored.session = record
                    }
                    stored.lastCompletedWorkoutId = nil
                case .rateForm(let body):
                    if var record = stored.session {
                        record.formRatings = (record.formRatings ?? []).filter {
                            !($0.exerciseId == body.exerciseId && $0.source == .watch)
                        }
                        stored.session = record
                    }
                case .start, .abandon, .executionChange, .executionEvents, .manualCompletion:
                    break
                }
            }
            handedOffOperations.removeValue(forKey: operationId)
            apply(updated)
            if operation.kind == .completeWorkout, phase == .finishing {
                phase = .active
            }
            lastError = conflicts.last.map(conflictDisplayError)
            return true
        } catch {
            lastError = message(for: error)
            return false
        }
    }

    /// Removes the optimistic row and telemetry an add-set conflict may have left behind.
    private func discardOptimisticAddSet(
        operationId: String,
        from capture: inout OfflineCapture
    ) {
        if let placeholder = capture.session?.eventSetIDs?[operationId], placeholder < 0 {
            if let workout = capture.activeWorkout {
                capture.activeWorkout = workoutWithSets(
                    (workout.sets ?? []).filter { $0.setId != placeholder }, from: workout
                )
            }
            if var record = capture.session {
                record.eventSetIDs?.removeValue(forKey: operationId)
                if record.lastConfirmedLocalSetID == operationId {
                    record.lastConfirmedLocalSetID = nil
                }
                capture.session = record
            }
        }
        dropEvents(localSetID: operationId, from: &capture)
    }

    /// The text shown for one preserved conflict, including its server code when one was stored.
    private func conflictDisplayError(_ operation: OfflineOperation) -> String {
        let text = operation.lastError ?? "This item could not be saved."
        if let code = operation.lastErrorCode { return "\(text) (\(code))" }
        return text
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
    /// Only operations the phone advertises in `supportedHandoffOperations` are sent. An operation
    /// the phone's build cannot receive (a correction, removal or abandon against an older
    /// baseline phone) is left pending and untouched, so it is neither marked attempted nor
    /// reported sent; a later capability that gains it re-sends it on the forced handoff.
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
        let supported = transport.supportedHandoffOperations
        let mapped = capture.operations
            .filter(\.isReplayable)
            .compactMap { entry -> WatchHandoffOperation? in
                guard let wire = WatchHandoffOperation.make(
                    from: entry,
                    fallbackDeviceId: fallbackDeviceId
                ) else { return nil }
                return supported.contains(wire.operation) ? wire : nil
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
            let rejectedError = WatchRemoteError.make(
                status: ack.errorStatus,
                code: ack.errorCode,
                message: rejectedMessage,
                fields: ack.errorFields,
                details: ack.errorDetails,
                fallbackCode: "handoff_rejected"
            )
            // A permission refusal keeps the credential and the queued operation; only the
            // server's message is surfaced. An older phone's 401 is likewise the phone's
            // credential failure, never a reason to invalidate the watch's own credential.
            if rejectedError.isPermissionFailure { return permissionFailure(rejectedError) }
            if rejectedError.isDeviceRevoked {
                // The server says this device's credential is dead; the phone relays that
                // refusal, so stop the watch instead of retrying against a dead link.
                return .credentialsMissing
            }
            if ack.errorStatus == 401 {
                refresh()
                return .retry(at: now().addingTimeInterval(Self.handoffRetryDelay))
            }
            if isSameWorkoutConsumedStart(rejectedError, operation: operation),
               capture.session != nil,
               capture.activeWorkout?.workoutId == operation.workoutId {
                do {
                    _ = try store.remove(operation.operationId)
                } catch {
                    return .storage(message(for: error))
                }
                refresh()
                lastError = conflicts.last.map(conflictDisplayError)
                return .allSent
            }
            // A finish refused because the workout is already completed is a committed finish; an
            // abandoned workout stays a conflict for the athlete to resolve.
            if isCompletedFinishConflict(rejectedError, operation: operation) {
                do {
                    _ = try store.remove(operation.operationId)
                } catch {
                    return .storage(message(for: error))
                }
                markFinishServerCommitted()
                refresh()
                lastError = conflicts.last.map(conflictDisplayError)
                return .allSent
            }
            if isUnverifiableConsumedStart(rejectedError, operation: operation) {
                return settleRejectedStart(
                    operation,
                    code: "plan_consumed_details_required",
                    message: "The server says this plan was already used but did not identify the workout. Update the Home Server before retrying; the start remains saved for review.",
                    status: ack.errorStatus
                )
            }
            if operation.kind == .start {
                // A refused start must not leave a zombie workout active: preserve the start as a
                // conflict and clear the optimistic session in the same write.
                return settleRejectedStart(
                    operation,
                    code: code,
                    message: rejectedMessage,
                    status: ack.errorStatus
                )
            }
            do {
                _ = try store.updateState(
                    operationId: ack.operationId,
                    state: .conflict,
                    error: rejectedMessage,
                    status: ack.errorStatus,
                    code: ack.errorCode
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

    /// Applies a phone acknowledgement, using the session for the one refusal that needs a read.
    ///
    /// A set-index collision is repaired by reading the server's current sets, so it cannot run
    /// inside the synchronous acknowledgement path. Every other outcome (accepted, retry, a
    /// permission refusal, a committed finish, or a terminal conflict) is classified by
    /// ``applyHandoffAck(_:)`` so the live relay and durable handoff share one error pipeline.
    ///
    /// - Parameters:
    ///   - ack: The phone's acknowledgement.
    ///   - session: The watch's server session, when one is available for the recovery read.
    /// - Returns: The stop the controller should surface or schedule.
    @discardableResult
    public func applyHandoffAck(
        _ ack: WatchHandoffAck,
        session: IOSSession?
    ) async -> WatchFlushStop {
        guard ack.status == .rejected, let session else {
            return applyHandoffAck(ack)
        }
        let capture: OfflineCapture
        do {
            capture = try store.load()
        } catch {
            return applyHandoffAck(ack)
        }
        guard let operation = capture.operations.first(where: {
            $0.operationId == ack.operationId
        }), operation.kind == .addSet else {
            return applyHandoffAck(ack)
        }
        let error = WatchRemoteError.make(
            status: ack.errorStatus,
            code: ack.errorCode,
            message: ack.errorMessage ?? "The iPhone rejected this operation.",
            fields: ack.errorFields,
            details: ack.errorDetails,
            fallbackCode: "handoff_rejected"
        )
        guard isSetIndexConflict(error) || isPlanItemMismatch(error) else {
            return applyHandoffAck(ack)
        }
        let step = await handleFlushFailure(
            error, operation: operation, session: session, progress: FlushProgress()
        )
        switch step {
        case .retry:
            // The queued set was renumbered under a fresh id; the next pass sends it again.
            return .retry(at: now().addingTimeInterval(Self.handoffRetryDelay))
        case .stop(let stop):
            return stop
        }
    }

    /// Applies an accepted acknowledgement: removes the operation, adopts any committed snapshot
    /// and keeps the local view stable when the phone only holds the work.
    ///
    /// A finish acknowledgement records `phoneHeld` when the phone took ownership and
    /// `serverCommitted` only when the ack proves a server commit; the phase becomes `.finished`
    /// either way, but only `serverCommitted` may be reported as saved. Two other cases need
    /// explicit care. An accepted abandon never adopts its result as an active workout: the
    /// receipt (a `WorkoutDetail` from the relay) would otherwise recreate the session the athlete
    /// just discarded. A correction or removal receipt merges through the stale-safe receipt path,
    /// then re-applies pending local set mutations and, for a removal, forces the target row and
    /// its mapping gone even if the receipt predates the removal.
    private func acceptHandoffAck(
        _ ack: WatchHandoffAck,
        for operation: OfflineOperation,
        in capture: OfflineCapture
    ) -> WatchFlushStop {
        // The abandon receipt is the server's snapshot of a workout that no longer belongs on the
        // wrist; ignore it so an accepted abandon cannot recreate the local session.
        let detail = operation.kind == .abandon
            ? nil
            : handoffDetail(from: ack.result, matching: operation)
        var record = capture.session
        let currentWorkout = capture.activeWorkout
        if operation.kind == .start,
           operation.retryAdoptsStartReceipt == true,
           currentWorkout == nil, record == nil, phase == .ready {
            do {
                _ = try adoptRetriedStart(operation, detail: detail)
                return .allSent
            } catch {
                let text = message(for: error)
                lastError = text
                return .storage(text)
            }
        }
        let knownServerSetIDs = Set(
            (currentWorkout?.sets ?? []).compactMap(\.setId).filter { $0 > 0 }
        )
        var updatedWorkout: WorkoutDetail?
        if let detail {
            if let currentWorkout, currentWorkout.workoutId == detail.workoutId {
                // A re-sent operation can be answered from the server's stored receipt, whose
                // snapshot may predate work accepted since (set 1 replayed after set 2). Fold the
                // receipt into the current view instead of replacing it.
                updatedWorkout = mergingReceipt(detail, into: currentWorkout, record: &record)
                if let merged = updatedWorkout {
                    updatedWorkout = reapplyingPendingSetMutations(
                        merged, operations: capture.operations
                    )
                }
                if case .addSet = operation.body, var current = record,
                   recordSetIDMapping(
                       for: operation,
                       in: detail,
                       record: &current,
                       knownServerSetIDs: knownServerSetIDs
                   ) {
                    record = current
                }
            } else {
                // A receipt for another workout never replaces a live local session, and never
                // creates one when the wrist has no active workout (for example after a discard).
                updatedWorkout = currentWorkout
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
        if case .removeSet(let body) = operation.body {
            if let workout = updatedWorkout {
                updatedWorkout = removingSet(body.setId, from: workout)
            }
            clearConfirmedSetMapping(body.setId, from: &record)
        }
        if detail?.attributionDropped != nil {
            lastError = "The set was saved as extra work: the plan slot it named no longer matches."
        }
        let isFinish = operation.kind == .completeWorkout
        if isFinish, var current = record, var finish = current.finish {
            let next = finishDeliveryState(for: ack)
            // A duplicate or out-of-order acknowledgement never regresses a server commit.
            if next == .serverCommitted || finish.deliveryState != .serverCommitted {
                finish.deliveryState = next
                current.finish = finish
                record = current
            }
        }
        do {
            let updated = try store.perform { stored in
                stored.operations.removeAll { $0.operationId == ack.operationId }
                if let updatedWorkout { stored.activeWorkout = updatedWorkout }
                if let record { stored.session = record }
                self.enrichUnattemptedEvents(in: &stored)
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

    /// The finish delivery state an accepted handoff acknowledgement proves.
    ///
    /// A held acknowledgement is phone ownership only; a committed acknowledgement carries
    /// `held == false` or a committed `WorkoutDetail` body. An accepted ack that carries neither
    /// cannot prove the server committed the finish, so it is treated as phone-held.
    private func finishDeliveryState(for ack: WatchHandoffAck) -> FinishDeliveryState {
        if ack.held == true { return .phoneHeld }
        if ack.held == false || ack.result != nil { return .serverCommitted }
        return .phoneHeld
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

    /// Settles a start operation the phone or server definitively refused.
    ///
    /// The start is kept as a conflict (never silently dropped), while the optimistic session and
    /// workout are cleared so no zombie workout stays active or triggers a Health save. The phase
    /// returns to `ready`; the caller ends liveness and any Health state without saving.
    private func settleRejectedStart(
        _ operation: OfflineOperation,
        code: String,
        message: String,
        status: Int? = nil
    ) -> WatchFlushStop {
        // Only clear the optimistic session when it is this start's session. A rejection that
        // arrives after the athlete discarded the workout or started another one must not wipe
        // the newer session or change its phase.
        let clearsCurrentSession = workout?.workoutId == operation.workoutId
        do {
            let updated = try store.perform { stored in
                if let index = stored.operations.firstIndex(where: {
                    $0.operationId == operation.operationId
                }) {
                    stored.operations[index].state = .conflict
                    stored.operations[index].ackState = .conflict
                    stored.operations[index].lastError = message
                    stored.operations[index].lastErrorStatus = status
                    stored.operations[index].lastErrorCode = code
                }
                if clearsCurrentSession {
                    stored.activeWorkout = nil
                    stored.session = nil
                }
            }
            apply(updated)
        } catch {
            // Even if the file cannot be rewritten, the in-memory session must not look active.
            if clearsCurrentSession {
                workout = nil
                sessionRecord = nil
            }
        }
        handedOffOperations.removeValue(forKey: operation.operationId)
        if clearsCurrentSession {
            phase = .ready
            nextRetryAt = nil
        }
        lastError = message + " (" + code + ")"
        return .conflict(code: code, message: message)
    }

    /// Re-applies pending local set corrections and removals on top of an accepted receipt.
    ///
    /// A receipt is the server's state at the moment the phone committed one operation; it can
    /// predate a later local edit or removal still queued in the ledger. Replaying the pending
    /// mutations in ledger order keeps the optimistic view from regressing while the newer work
    /// waits for its own acknowledgement.
    private func reapplyingPendingSetMutations(
        _ workout: WorkoutDetail,
        operations: [OfflineOperation]
    ) -> WorkoutDetail {
        var sets = workout.sets ?? []
        for operation in operations where operation.isReplayable
            && operation.workoutId == workout.workoutId {
            switch operation.body {
            case .updateSet(let body):
                guard let index = sets.firstIndex(where: { $0.setId == body.setId }) else {
                    continue
                }
                sets[index] = sets[index].corrected(
                    loadKg: body.loadKg,
                    reps: body.reps,
                    rir: body.rir,
                    velocity: body.velocityMps
                )
            case .removeSet(let body):
                sets.removeAll { $0.setId == body.setId }
            default:
                continue
            }
        }
        return workoutWithSets(sets, from: workout)
    }

    /// The workout with one server set row removed, used when a removal is accepted even if a
    /// stale receipt still carries the row.
    private func removingSet(_ setId: Int, from workout: WorkoutDetail) -> WorkoutDetail {
        guard let sets = workout.sets, sets.contains(where: { $0.setId == setId }) else {
            return workout
        }
        return workoutWithSets(sets.filter { $0.setId != setId }, from: workout)
    }

    /// Drops the per-device mapping entry for a removed server set id and clears the confirmed
    /// marker when it pointed at that set.
    private func clearConfirmedSetMapping(
        _ setId: Int,
        from record: inout WatchSessionRecord?
    ) {
        guard var current = record else { return }
        let keys = (current.eventSetIDs ?? [:]).filter { $0.value == setId }.map(\.key)
        guard !keys.isEmpty else { return }
        for key in keys { current.eventSetIDs?.removeValue(forKey: key) }
        if let last = current.lastConfirmedLocalSetID, keys.contains(last) {
            current.lastConfirmedLocalSetID = nil
        }
        record = current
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

    /// Records the server set id a committed add-set maps to, or returns false when the detail
    /// does not name exactly one new set for it.
    ///
    /// The target comes from the new set id that was not known before this commit and matches
    /// the performed values and origin; a highest-id or exercise-and-index guess is never used.
    @discardableResult
    private func recordSetIDMapping(
        for operation: OfflineOperation,
        in detail: WorkoutDetail,
        record: inout WatchSessionRecord,
        knownServerSetIDs: Set<Int>
    ) -> Bool {
        guard case .addSet(let body) = operation.body else { return false }
        var mapping = record.eventSetIDs ?? [:]
        if let existing = mapping[operation.operationId], existing > 0 { return false }
        guard let setId = AddSetTargetResolver.serverSetID(
            for: body,
            originDeviceId: operation.deviceId ?? body.originDeviceId,
            in: detail,
            knownServerSetIDs: knownServerSetIDs,
            mappedSetIDs: Set(mapping.values.filter { $0 > 0 })
        ) else { return false }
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

    /// Aligns never-attempted local work with the current watch identity after a re-pair.
    ///
    /// A re-pair mints a new watch device id and revokes the old one, while the wrist keeps its
    /// ledger. Work that never left the watch has no server receipt and no phone owner, so it
    /// follows the watch to the new identity and sends under the new origin. Attempted entries
    /// keep their original body and idempotency key; mutating those would risk a same-key /
    /// different-body conflict, so they stay for reconciliation or explicit resolution.
    ///
    /// - Parameter deviceID: The current watch credential's device id. Nil or empty is ignored.
    /// - Returns: True when the stored identity or a queued entry changed.
    @discardableResult
    public func adoptLocalDeviceIdentity(_ deviceID: String?) -> Bool {
        guard let deviceID, !deviceID.isEmpty else { return false }
        let current: OfflineCapture
        do {
            current = try store.load()
        } catch {
            return false
        }
        let needsUpdate = current.session?.deviceId != deviceID
            || current.operations.contains { operation in
                operation.state == .pending && operation.attemptedAt == nil
                    && operation.deviceId != deviceID
            }
        guard needsUpdate else { return false }
        do {
            let updated = try store.perform { capture in
                if var record = capture.session {
                    record.deviceId = deviceID
                    capture.session = record
                }
                for index in capture.operations.indices {
                    let operation = capture.operations[index]
                    guard operation.state == .pending,
                          operation.attemptedAt == nil else { continue }
                    capture.operations[index].deviceId = deviceID
                    if case .addSet(let body) = operation.body,
                       body.originDeviceId != nil {
                        capture.operations[index].body =
                            .addSet(body.withOriginDeviceId(deviceID))
                    }
                }
            }
            apply(updated)
            return true
        } catch {
            return false
        }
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
        if let stop = quarantineCaptureForDifferentServer() { return stop }
        adoptLocalDeviceIdentity(session.deviceID)
        if let stop = flushGateStop() { return stop }
        if durableHandoffEnabled {
            return await performHandoffFlush(session: session)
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

    /// The operation kinds the current phone can accept over the durable handoff. The transport
    /// owns the capability; a nil list from an older phone resolves to the baseline set.
    private var supportedHandoffOperations: Set<WatchRelayOperation> {
        handoffTransport?.supportedHandoffOperations ?? []
    }

    /// Operations an older phone can still commit through the live relay although it does not
    /// advertise them for durable handoff. A pre-WP4 phone already relays abandon; corrections and
    /// removals are handoff-only and must wait for a phone that advertises them.
    private static let liveRelayableOffHandoffOperations: Set<WatchRelayOperation> = [.abandon]

    /// The relay operation for one ledger body, or nil when the watch never authors it.
    private func relayOperation(for operation: OfflineOperation) -> WatchRelayOperation? {
        switch operation.body {
        case .start: return .start
        case .addSet: return .addSet
        case .updateSet: return .updateSet
        case .removeSet: return .removeSet
        case .executionEvents: return .executionEvents
        case .rateForm: return .rateForm
        case .completeWorkout: return .finish
        case .abandon: return .abandon
        case .executionChange, .manualCompletion: return nil
        }
    }

    /// True when a replayable operation the handoff cannot carry may be drained through the live
    /// relay. Only the phone relay is eligible (never a direct server call from the wrist): an
    /// older phone can still commit an abandon, while a correction or removal it does not
    /// advertise for handoff stays pending until the phone advertises it.
    private func canRelayOffHandoff(_ operation: OfflineOperation) -> Bool {
        guard client.requiresPhoneRelay, client.relay != nil,
              let wire = relayOperation(for: operation),
              Self.liveRelayableOffHandoffOperations.contains(wire) else {
            return false
        }
        return true
    }

    /// Drains replayable work: handoff-supported operations go to the durable handoff, and
    /// operations the handoff cannot carry are drained through the live relay where the phone can
    /// still commit them (an abandon on an older phone).
    ///
    /// Handoff delivery is queued by WatchConnectivity, so supported operations make no server
    /// call and stay in the ledger until acknowledged; `.allSent` therefore means "handed to the
    /// phone", not "committed to the server". Corrections and removals the phone does not
    /// advertise stay pending and untouched (never sent to an older phone, never a direct server
    /// call), and the pass returns a retry stop so the controller's ladder keeps them visible and
    /// re-sends them when the capability changes. A relayable abandon is sent and acknowledged
    /// through the live relay; its returned snapshot is ignored so a discarded workout is never
    /// recreated on the wrist.
    private func performHandoffFlush(session: IOSSession) async -> WatchFlushStop {
        do {
            _ = try store.load()
        } catch {
            return .storage(message(for: error))
        }
        let force = forceHandoffOnNextFlush
        forceHandoffOnNextFlush = false
        handoffPendingOperations(force: force)
        let handoffSupported = supportedHandoffOperations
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
            guard let operation = capture.operations.first(where: { candidate in
                guard candidate.isReplayable,
                      let wire = relayOperation(for: candidate) else { return false }
                return !handoffSupported.contains(wire) && canRelayOffHandoff(candidate)
            }) else { break }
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
                case .retry(let updated):
                    progress = updated
                case .stop(let stop):
                    return stop
                }
            }
        }
        let finalCapture: OfflineCapture
        switch loadFlushQueue() {
        case .stopped(let stop):
            return stop
        case .loaded(let loaded):
            finalCapture = loaded
        }
        let hasConflict = finalCapture.operations.contains { $0.state == .conflict }
        let remaining = finalCapture.operations.filter(\.isReplayable)
        if remaining.isEmpty {
            ladder.succeeded()
            nextRetryAt = nil
            if !hasConflict { lastError = nil }
            return progress.sentAny ? .allSent : .nothingToSend
        }
        let hasUnsupportedLeftover = remaining.contains { operation in
            guard let wire = relayOperation(for: operation) else { return true }
            return !handoffSupported.contains(wire)
        }
        if hasUnsupportedLeftover {
            guard let next = ladder.failed(at: now()) else {
                nextRetryAt = nil
                return .retryWindowSpent
            }
            nextRetryAt = next
            return .retry(at: next)
        }
        ladder.succeeded()
        nextRetryAt = nil
        if !hasConflict { lastError = nil }
        return .allSent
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
        // Claim the current body atomically with the attempt. The request uses exactly this
        // body, so telemetry merged before the claim is sent and telemetry appended after it
        // becomes a new operation instead of mutating the idempotency key already on the wire.
        let claimed = try store.claimForSend(operation.operationId)
        let claimedOperation = claimed.operation
        let knownServerSetIDs = Set(
            (workout?.sets ?? []).compactMap(\.setId).filter { $0 > 0 }
        )
        let detail = try await sendWithAckDeadline(claimedOperation, session: session)
        if let detail,
           claimedOperation.kind == .start,
           claimedOperation.retryAdoptsStartReceipt == true,
           workout == nil, sessionRecord == nil, phase == .ready,
           detail.workoutId == claimedOperation.workoutId {
            try adoptRetriedStart(claimedOperation, detail: detail)
            return
        }
        do {
            _ = try store.remove(claimedOperation.operationId)
        } catch let error as OfflineCaptureStoreError {
            // A durable handoff acknowledgement may have removed the row while this live relay
            // send was in flight; the operation is already accepted, so there is nothing to prune.
            guard case .operationNotFound = error else { throw error }
        }
        handedOffOperations.removeValue(forKey: claimedOperation.operationId)
        if let detail {
            if detail.attributionDropped != nil {
                lastError = "The set was saved as extra work: the plan slot it named no longer matches."
            }
            switch claimedOperation.body {
            case .updateSet, .removeSet:
                // A correction or removal reply is folded into the live view like a durable
                // acknowledgement: a stale receipt cannot regress pending local edits, and a
                // removal cannot be resurrected by a receipt that still carries the row.
                try adoptSetMutationReceipt(detail, for: claimedOperation)
            default:
                // A session the athlete discarded or cleared must not be recreated by a late
                // commit receipt for earlier queued work (for example an add-set drained ahead of
                // the abandon in a mixed-pair flush).
                guard workout != nil || sessionRecord != nil else { break }
                // A retried start that finally succeeded must not replace a newer live workout
                // the athlete already started; the receipt is stale relative to that view.
                if claimedOperation.kind == .start,
                   let current = workout,
                   current.workoutId != detail.workoutId {
                    break
                }
                _ = try store.setActiveWorkout(detail)
                workout = detail
                if claimedOperation.kind == .addSet {
                    rememberSetID(
                        for: claimedOperation,
                        in: detail,
                        knownServerSetIDs: knownServerSetIDs
                    )
                }
            }
        }
        if claimedOperation.kind == .completeWorkout {
            if detail == nil {
                // A nil result from completeWorkoutHeld means the phone took ownership of the
                // finish: it is on the iPhone and waiting to sync, not server-committed.
                markFinishPhoneHeld()
            } else {
                markFinishServerCommitted()
            }
        }
    }

    /// Recreates the local session after a refused start succeeds on Retry.
    ///
    /// A refusal clears the optimistic session, so a normal success receipt would be discarded by
    /// the no-session guard and the queued sets would have no session to return to. This rebuilds
    /// the record and an optimistic view from the receipt (or, for a phone-held acknowledgement
    /// with no body, from the start's cached plan) and the ledger, keeping queued unattempted
    /// add-sets visible. The caller then continues draining that work.
    ///
    /// - Parameters:
    ///   - operation: The retried start operation whose success acknowledgement arrived.
    ///   - detail: The server's current workout detail, or nil when the acknowledgement carried no
    ///     body (for example the phone holds the start or the result exceeded the ack cap).
    /// - Returns: The capture after the start is removed and the session and workout are written.
    /// - Throws: A storage error when the rebuilt session and active workout cannot be written.
    @discardableResult
    private func adoptRetriedStart(
        _ operation: OfflineOperation,
        detail: WorkoutDetail?
    ) throws -> OfflineCapture {
        let startBody: StartWorkoutRequest?
        if case .start(let body) = operation.body {
            startBody = body
        } else {
            startBody = nil
        }
        let recordedStart = startBody?.startedAt.flatMap { ServerClock.parse($0) }
        let startedAt = recordedStart ?? operation.createdAtLocal ?? operation.createdAt
        let status = detail?.status.lowercased() ?? "in_progress"
        let activeDetail: WorkoutDetail
        if let detail {
            activeDetail = detail
        } else {
            let cache = cachedPlan?.executionId == operation.workoutId ? cachedPlan : nil
            activeDetail = WorkoutDetail(
                workoutId: operation.workoutId,
                prescriptionId: startBody?.issuedPlanId,
                forDate: cache?.forDate,
                sessionType: cache?.sessionType,
                status: "in_progress",
                plan: cache?.plan,
                sets: [],
                forms: [],
                elapsedSeconds: 0,
                sessionRpe: nil,
                startedAt: startBody?.startedAt ?? ServerClock.encodedISO(startedAt),
                ownerDeviceId: operation.deviceId,
                planRevision: 0
            )
        }
        var record = WatchSessionRecord(
            sessionUUID: UUID().uuidString.lowercased(),
            deviceId: operation.deviceId ?? activeDetail.ownerDeviceId,
            startedAt: startedAt,
            planRevision: activeDetail.planRevision ?? 0,
            clockOffsetSeconds: operation.clockOffsetSeconds ?? 0
        )
        if status != "in_progress" {
            record.remotelyEndedStatus = activeDetail.status
        }
        // Without a server snapshot, keep every unacknowledged set visible, including one already
        // handed off. With a snapshot, unattempted sets are the only ones known not to be in it.
        let materializeAttemptedSets = detail == nil
        let updated = try store.perform { stored in
            stored.operations.removeAll { $0.operationId == operation.operationId }
            var optimistic = activeDetail
            for queued in stored.operations
                where queued.state == .pending
                    && queued.workoutId == activeDetail.workoutId
                    && (materializeAttemptedSets || queued.attemptedAt == nil)
                    && queued.kind == .addSet {
                guard case .addSet(let body) = queued.body,
                      let materialized = self.materializeOptimisticSet(
                          for: queued,
                          body: body,
                          current: optimistic,
                          capture: stored,
                          record: record
                      ) else { continue }
                optimistic = materialized.workout
                record = materialized.record ?? record
            }
            optimistic = self.reapplyingPendingSetMutations(
                optimistic, operations: stored.operations
            )
            stored.session = record
            stored.activeWorkout = optimistic
            self.enrichUnattemptedEvents(in: &stored)
        }
        handedOffOperations.removeValue(forKey: operation.operationId)
        apply(updated)
        switch status {
        case "in_progress":
            phase = .active
        default:
            phase = .ended(WatchEndedReason(status: activeDetail.status))
        }
        nextRetryAt = nil
        ladder.succeeded()
        lastError = updated.operations.last(where: { $0.state == .conflict })?.lastError
        return updated
    }

    /// Folds a live-relay correction or removal receipt into the current view.
    ///
    /// With no live local workout the receipt is ignored: a session the athlete discarded or
    /// cleared must not be recreated by a late commit answer. Otherwise the receipt is merged like
    /// a durable acknowledgement, the acknowledged mutation is re-applied in ledger order before
    /// any still-pending ones, and an accepted removal always drops its target row and mapping.
    private func adoptSetMutationReceipt(
        _ detail: WorkoutDetail,
        for operation: OfflineOperation
    ) throws {
        guard let current = workout, current.workoutId == detail.workoutId else { return }
        var record = sessionRecord
        var merged = mergingReceipt(detail, into: current, record: &record)
        var replay = (try? store.load().operations.filter(\.isReplayable)) ?? []
        replay.insert(operation, at: 0)
        merged = reapplyingPendingSetMutations(merged, operations: replay)
        if case .removeSet(let body) = operation.body {
            merged = removingSet(body.setId, from: merged)
            clearConfirmedSetMapping(body.setId, from: &record)
        }
        let updated = try store.perform { stored in
            stored.activeWorkout = merged
            if let record { stored.session = record }
            self.enrichUnattemptedEvents(in: &stored)
        }
        apply(updated)
    }

    /// Classifies a failed send. An already-completed finish and the set rewrite retries return
    /// updated progress so the pass continues with the same ledger; everything else maps to the
    /// stop the caller reports. The recoveries run before `handle` so a conflict that can be
    /// repaired is never surfaced as a failure.
    ///
    /// A 409 `workout_not_active` on a finish is recovered only when the server's details say the
    /// workout is `completed`; an abandoned workout is not a committed finish. A set-index
    /// collision and the legacy off-plan rewrite are attempted at most once per operation, guarded
    /// by ``FlushProgress``. A failed renumber read leaves the original conflict to be reported.
    /// A 409 `plan_item_mismatch` remains recoverable for a replayed older plan (contract §10.4);
    /// a start already bound to this workout by a 410 `plan_consumed` is acknowledged and dropped.
    /// Other retired-code refusals stay terminal conflicts.
    private func handleFlushFailure(
        _ error: Error,
        operation: OfflineOperation,
        session: IOSSession,
        progress: FlushProgress
    ) async -> FlushStep {
        var progress = progress
        // A start replayed after another pairing device completed the session must not block the
        // queued sets: the start already owns that execution id, and the late-reconciliation window
        // is what accepts the sets next. Only drop it while the optimistic session is still present;
        // a retried start whose refusal already cleared the session keeps its conflict until a
        // success receipt can recreate the session.
        if isSameWorkoutConsumedStart(error, operation: operation),
           workout?.workoutId == operation.workoutId,
           sessionRecord != nil {
            do {
                _ = try store.remove(operation.operationId)
            } catch {
                // Leaving the acknowledged row in the queue would re-enter this recovery branch
                // forever in the same pass. Surface the storage failure instead.
                return .stop(.storage(message(for: error)))
            }
            handedOffOperations.removeValue(forKey: operation.operationId)
            progress.sentAny = true
            ladder.succeeded()
            nextRetryAt = nil
            return .retry(progress)
        }
        // A finish whose first response was lost comes back as 409 workout_not_active. The server
        // may also use that status for an abandoned session, so settle as committed only when its
        // details confirm the workout is completed.
        if isCompletedFinishConflict(error, operation: operation) {
            do {
                _ = try store.remove(operation.operationId)
            } catch {
                return .stop(.storage(message(for: error)))
            }
            handedOffOperations.removeValue(forKey: operation.operationId)
            markFinishServerCommitted()
            progress.sentAny = true
            ladder.succeeded()
            nextRetryAt = nil
            return .retry(progress)
        }
        // Direct-to-server fallback: if another device already owns this index, move the set
        // after the server's current maximum and retry once. This is the same never-reject rule
        // the phone applies on the relay path.
        // The rewritten set keeps its local identity but gets a new operation id/idempotency key;
        // the retry guard is keyed by the stable local id so the new entry is not retried forever.
        let retryKey = operation.localSetId.map { "local:\($0)" }
            ?? "op:\(operation.operationId)"
        if !progress.collisionRetried.contains(retryKey),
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
                    _ = try replaceAttemptedAddSet(operation, body: body.withSetIndex(assigned))
                    progress.collisionRetried.insert(retryKey)
                    return .retry(progress)
                }
            } catch let api as APIError {
                if api.isAuthenticationFailure { return .stop(.credentialsMissing) }
                switch api {
                case .transport, .decoding:
                    // The renumber read could not run; keep the set pending and retry when the
                    // credential or connectivity returns instead of freezing a false conflict.
                    return .stop(transient(api))
                case .server(let status, _, _, _, _), .http(let status, _, _):
                    if status >= 500 || status == 408 || status == 429 {
                        return .stop(transient(api))
                    }
                    // A definitive refusal leaves the original set conflict to be reported.
                default:
                    break
                }
            } catch {
                // A ledger write failure is not the server's set conflict; surface it.
                return .stop(.storage(message(for: error)))
            }
        }
        // The server no longer emits `plan_item_mismatch` for new plans, but a replayed older plan
        // can still be refused after the phone swapped its item. Preserve the performed set off-plan
        // once, as contract §10.4 promises.
        if !progress.offPlanRetried.contains(retryKey),
           isPlanItemMismatch(error),
           case .addSet(let body) = operation.body,
           let original = body.planItemIndex {
            do {
                _ = try applyOffPlanRewrite(operation: operation, originalIndex: original)
            } catch let storageError {
                return .stop(.storage(message(for: storageError)))
            }
            progress.offPlanRetried.insert(retryKey)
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
        case .manualCompletion:
            throw APIError.transport("A manual workout save is sent from the iPhone.")
        case .updateSet(let body):
            return try await client.updateSet(
                workoutId: operation.workoutId,
                body: body,
                session: session,
                idempotencyKey: operation.operationId
            )
        case .removeSet(let body):
            return try await client.removeSet(
                workoutId: operation.workoutId,
                body: body,
                session: session,
                idempotencyKey: operation.operationId
            )
        case .abandon:
            _ = try await client.abandonWorkout(
                workoutId: operation.workoutId,
                session: session,
                idempotencyKey: operation.operationId
            )
            return nil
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
                events: events,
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
    private static func enriched(
        _ event: ExecutionEvent,
        mapping: [String: Int]
    ) -> ExecutionEvent {
        guard event.eventType == .setCompleted,
              let local = event.localSetId,
              let setId = mapping[local],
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

    /// Folds known server set ids into every never-attempted telemetry batch.
    ///
    /// The body is enriched before its first send, never between attempts. A batch already
    /// attempted keeps the exact events it sent; its events' ids are the idempotency identity.
    private func enrichUnattemptedEvents(in capture: inout OfflineCapture) {
        guard let mapping = capture.session?.eventSetIDs, !mapping.isEmpty else { return }
        for index in capture.operations.indices {
            guard capture.operations[index].attemptedAt == nil,
                  case .executionEvents(let events) = capture.operations[index].body else {
                continue
            }
            let enriched = events.map { Self.enriched($0, mapping: mapping) }
            if enriched != events {
                capture.operations[index].body = .executionEvents(enriched)
            }
        }
    }

    private func rememberSetID(
        for operation: OfflineOperation,
        in detail: WorkoutDetail,
        knownServerSetIDs: Set<Int>
    ) {
        guard var record = sessionRecord,
              recordSetIDMapping(
                  for: operation,
                  in: detail,
                  record: &record,
                  knownServerSetIDs: knownServerSetIDs
              ) else { return }
        if let updated = try? store.perform({ stored in
            stored.session = record
            self.enrichUnattemptedEvents(in: &stored)
        }) {
            apply(updated)
        }
    }

    /// Marks the finish as server-committed and the session finished. A committed acknowledgement,
    /// an authoritative completion or a 409 "already held" response may call this; the phase stays
    /// `.finished` so the watch can honestly report the finish was saved.
    private func markFinishServerCommitted() {
        guard var record = sessionRecord, var finish = record.finish else { return }
        finish.deliveryState = .serverCommitted
        record.finish = finish
        if let updated = try? store.setSession(record) {
            apply(updated)
        } else {
            sessionRecord = record
        }
        phase = .finished
    }

    /// Marks the finish as phone-held: the watch is locally finished and the phone owns the
    /// finish in its outbox, but the server has not confirmed it. A committed finish never
    /// regresses to held.
    private func markFinishPhoneHeld() {
        guard var record = sessionRecord, var finish = record.finish else { return }
        if finish.deliveryState != .serverCommitted {
            finish.deliveryState = .phoneHeld
            record.finish = finish
            if let updated = try? store.setSession(record) {
                apply(updated)
            } else {
                sessionRecord = record
            }
        }
        phase = .finished
    }

    /// Settles a locally finished session as server-committed from an authoritative completed
    /// status, dropping any pending finish row the server already holds so it is never resent.
    /// Returns false when the session has no finish intent, so an active session keeps its
    /// existing "ended elsewhere" handling.
    private func settleFinishFromAuthoritativeCompletion() -> Bool {
        guard let current = sessionRecord, let finish = current.finish else { return false }
        let workoutId = workout?.workoutId
        let queuedFinishIds = Set(
            ((try? store.load())?.operations ?? [])
                .filter { operation in
                    guard operation.kind == .completeWorkout, operation.state == .pending else {
                        return false
                    }
                    return workoutId == nil || operation.workoutId == workoutId
                }
                .map(\.operationId)
        )
        let needsWrite = finish.deliveryState != .serverCommitted || !queuedFinishIds.isEmpty
        if needsWrite {
            do {
                let updated = try store.perform { capture in
                    capture.operations.removeAll { queuedFinishIds.contains($0.operationId) }
                    if var record = capture.session, var currentFinish = record.finish {
                        currentFinish.deliveryState = .serverCommitted
                        record.finish = currentFinish
                        capture.session = record
                    }
                }
                for id in queuedFinishIds { handedOffOperations.removeValue(forKey: id) }
                apply(updated)
            } catch {
                // The server is authoritative for what the UI reports; the next reconcile retries
                // the local write, and a retained pending finish row stays duplicate-safe under
                // the server's idempotency receipt.
                var record = current
                var currentFinish = finish
                currentFinish.deliveryState = .serverCommitted
                record.finish = currentFinish
                sessionRecord = record
            }
        }
        phase = .finished
        return true
    }

    private func handle(_ error: Error, operation: OfflineOperation) -> WatchFlushStop {
        guard let api = error as? APIError else {
            return transient(error)
        }
        // A revoked credential (`device_revoked`) is credential death: stop using the dead token.
        // A 403 permission refusal keeps the credential, the session and the queued operation,
        // and surfaces the server's own code and message.
        if api.isAuthenticationFailure { return .credentialsMissing }
        if api.isPermissionFailure { return permissionFailure(api) }
        switch api {
        case .server(let status, let code, let text, _, _):
            if status == 401 { return .credentialsMissing }
            if status >= 500 || status == 408 || status == 429 {
                return transient(error)
            }
            if isUnverifiableConsumedStart(error, operation: operation) {
                return settleRejectedStart(
                    operation,
                    code: "plan_consumed_details_required",
                    message: "The server says this plan was already used but did not identify the workout. Update the Home Server before retrying; the start remains saved for review.",
                    status: status
                )
            }
            // A start the server definitively refused must not leave the optimistic session
            // active; settleRejectedStart preserves the operation as a conflict and clears it.
            if operation.kind == .start {
                return settleRejectedStart(
                    operation, code: code, message: text, status: status
                )
            }
            if code == "workout_not_active" || code == "workout_not_found" {
                phase = .ended(.unavailable)
            }
            _ = try? store.updateState(
                operationId: operation.operationId,
                state: .conflict,
                error: text,
                status: status,
                code: code
            )
            lastError = text + " (" + code + ")"
            return .conflict(code: code, message: text)
        case .http(let status, let text, _):
            if status == 401 { return .credentialsMissing }
            if status >= 500 { return transient(error) }
            if operation.kind == .start {
                return settleRejectedStart(
                    operation, code: "http_\(status)", message: text, status: status
                )
            }
            let code = "http_\(status)"
            _ = try? store.updateState(
                operationId: operation.operationId,
                state: .conflict,
                error: text,
                status: status,
                code: code
            )
            lastError = text + " (" + code + ")"
            return .conflict(code: code, message: text)
        case .transport, .decoding:
            return transient(error)
        default:
            return transient(error)
        }
    }

    /// Maps a 403 permission refusal to a stop that surfaces the server's message while keeping
    /// the credential and the queued operation intact. Nothing is marked failed or conflict, so
    /// the work can still be replayed once permission is restored.
    private func permissionFailure(_ api: APIError) -> WatchFlushStop {
        let code: String
        let text: String
        if case let .server(_, serverCode, message, _, _) = api {
            code = serverCode
            text = message
        } else {
            code = api.code ?? "forbidden"
            text = api.errorDescription
                ?? "The server refused this request because this device does not have permission."
        }
        lastError = text + " (" + code + ")"
        return .permission(code: code, message: text)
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
        let capture = try store.perform { capture in
            // New watch ledgers are stamped from the credential that authorised their creation.
            // Never overwrite an existing owner: it is the evidence needed to quarantine work
            // after the watch is paired to a different server.
            if capture.serverId == nil, capture.pairingDeviceId == nil,
               capture.activeWorkout == nil, capture.operations.isEmpty,
               let credential = self.credentialStore?.stored {
                capture.serverId = credential.serverId
                capture.pairingDeviceId = credential.pairingDeviceId
            }
            try body(&capture)
            self.enrichUnattemptedEvents(in: &capture)
        }
        apply(capture)
        handoffPendingOperations()
    }

    /// Refuses replay when a ledger belongs to a different server. The entries remain on
    /// the watch as visible conflicts; pairing to the original server again makes them eligible.
    private func quarantineCaptureForDifferentServer() -> WatchFlushStop? {
        guard let credential = credentialStore?.stored else { return nil }
        guard let capture = try? store.load(), let owner = capture.serverId else { return nil }
        guard owner != credential.serverId else { return nil }
        let conflictMessage = "This workout was captured on a different server. Re-pair with its original server to sync it; the work remains saved on this watch."
        do {
            let updated = try store.perform { capture in
                for index in capture.operations.indices where capture.operations[index].state == .pending {
                    capture.operations[index].state = .conflict
                    capture.operations[index].ackState = .conflict
                    capture.operations[index].lastError = conflictMessage
                    capture.operations[index].lastErrorCode = "capture_server_mismatch"
                }
            }
            apply(updated)
            lastError = conflictMessage
            return .conflict(code: "capture_server_mismatch", message: conflictMessage)
        } catch {
            return .storage(message(for: error))
        }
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
        conflicts = capture.operations.filter {
            $0.state == .conflict && $0.kind != .executionEvents
        }
        lastCompletedWorkoutId = capture.lastCompletedWorkoutId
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
              case .server(let status, let code, let message, _, _) = api else {
            return false
        }
        guard status == 400 else { return false }
        if code == "set_index_conflict" { return true }
        // Servers before the structured code reported the collision as a validation failure
        // whose text starts with the conflict reason. Accept both while either side upgrades.
        return code == "validation_failed" && message.hasPrefix("set_index_conflict")
    }

    /// True when the server refused a replayed set because its plan item changed.
    private func isPlanItemMismatch(_ error: Error) -> Bool {
        guard let api = error as? APIError,
              case .server(let status, let code, _, _, _) = api else {
            return false
        }
        return status == 409 && code == "plan_item_mismatch"
    }

    /// True when a server reports a consumed plan but omits (or misidentifies) the
    /// execution id required to prove this exact start was already committed.
    private func isUnverifiableConsumedStart(
        _ error: Error,
        operation: OfflineOperation
    ) -> Bool {
        guard operation.kind == .start,
              let api = error as? APIError,
              case let .server(status, code, _, _, details) = api,
              status == 410, code == "plan_consumed" else { return false }
        return details["workout_id"]?.stringValue != operation.workoutId
    }

    private func isSameWorkoutConsumedStart(
        _ error: Error,
        operation: OfflineOperation
    ) -> Bool {
        guard operation.kind == .start,
              let api = error as? APIError,
              case let .server(status, code, _, _, details) = api,
              status == 410, code == "plan_consumed" else { return false }
        return details["workout_id"]?.stringValue == operation.workoutId
    }

    /// Preserves the set off-plan: the accounting link is cleared, the performed data and the
    /// original index survive as provenance, and the user is told (contract §10.4). The rewritten
    /// request is a new operation because the attempted one must keep the body it sent.
    @discardableResult
    private func applyOffPlanRewrite(
        operation: OfflineOperation,
        originalIndex: Int
    ) throws -> OfflineOperation {
        guard case .addSet(let body) = operation.body else { return operation }
        let rewritten = AddSetRequest(
            exerciseId: body.exerciseId,
            loadKg: body.loadKg,
            reps: body.reps,
            rir: body.rir,
            velocityMps: body.velocityMps,
            setIndex: body.setIndex,
            planItemIndex: nil,
            substitutesPlanItemIndex: body.substitutesPlanItemIndex,
            repVelocities: body.repVelocities,
            performedAt: body.performedAt,
            originDeviceId: body.originDeviceId
        )
        return try replaceAttemptedAddSet(
            operation,
            body: rewritten,
            originalPlanItemIndex: originalIndex,
            offPlanNoted: true
        )
    }

    /// True when a finish was refused because the server already holds a completed workout.
    ///
    /// The same 409 also covers an abandoned or otherwise ended session, which is not a committed
    /// finish; only the server's `details.status` distinguishes them.
    private func isCompletedFinishConflict(
        _ error: Error,
        operation: OfflineOperation
    ) -> Bool {
        guard operation.kind == .completeWorkout,
              let api = error as? APIError,
              case let .server(status, code, _, _, details) = api,
              status == 409, code == "workout_not_active" else { return false }
        return details["status"]?.stringValue == "completed"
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

    /// Replaces an add-set with a rewritten body under a new operation id and idempotency key.
    ///
    /// A set rewrite happens after the original request was attempted. Reusing its key for the
    /// corrected body would turn a retry into an idempotency conflict, so the new operation keeps
    /// the local set identity and telemetry references but gets a fresh id. The replacement stays
    /// at the original queue position so it cannot overtake work queued after it.
    @discardableResult
    private func replaceAttemptedAddSet(
        _ operation: OfflineOperation,
        body: AddSetRequest,
        originalPlanItemIndex: Int? = nil,
        offPlanNoted: Bool = false
    ) throws -> OfflineOperation {
        let oldId = operation.operationId
        let newId = UUID().uuidString.lowercased()
        var replacement: OfflineOperation?
        _ = try mutate { capture in
            guard let index = capture.operations.firstIndex(where: {
                $0.operationId == oldId
            }) else {
                throw OfflineCaptureStoreError.operationNotFound(oldId)
            }
            let old = capture.operations[index]
            let next = OfflineOperation(
                operationId: newId,
                workoutId: old.workoutId,
                body: .addSet(body),
                createdAt: old.createdAt,
                localSetId: old.localSetId,
                localFormId: old.localFormId,
                state: .pending,
                lastError: nil,
                attemptedAt: nil,
                deviceId: old.deviceId,
                deviceSeq: old.deviceSeq,
                createdAtLocal: old.createdAtLocal,
                clockOffsetSeconds: old.clockOffsetSeconds,
                planWatermark: old.planWatermark,
                ackState: .pending
            )
            capture.operations.remove(at: index)
            capture.operations.insert(next, at: index)
            self.rekeyLocalSet(
                from: oldId,
                to: newId,
                originalPlanItemIndex: originalPlanItemIndex,
                in: &capture
            )
            if offPlanNoted, var record = capture.session {
                record.offPlanNoted = true
                capture.session = record
            }
            replacement = next
        }
        guard let replacement else {
            throw OfflineCaptureStoreError.invalidOperation(
                "The set to rewrite is no longer queued."
            )
        }
        handedOffOperations.removeValue(forKey: oldId)
        return replacement
    }

    /// Moves telemetry and the session's local-set identity from the old operation id to its
    /// replacement. Only never-attempted telemetry bodies may change; an attempted batch keeps
    /// the payload it sent.
    private func rekeyLocalSet(
        from oldId: String,
        to newId: String,
        originalPlanItemIndex: Int?,
        in capture: inout OfflineCapture
    ) {
        for index in capture.operations.indices {
            guard capture.operations[index].attemptedAt == nil,
                  case .executionEvents(let events) = capture.operations[index].body else {
                continue
            }
            var changed = false
            let updated = events.map { event -> ExecutionEvent in
                guard event.localSetId == oldId else { return event }
                changed = true
                var payload = event.payload
                var planItemIndex = event.planItemIndex
                if event.eventType == .setCompleted, let originalPlanItemIndex {
                    var nextPayload = payload ?? [:]
                    nextPayload["original_plan_item_index"] = .number(
                        Double(originalPlanItemIndex)
                    )
                    payload = nextPayload
                    planItemIndex = nil
                }
                return ExecutionEvent(
                    eventId: event.eventId,
                    eventType: event.eventType,
                    occurredAt: event.occurredAt,
                    planItemIndex: planItemIndex,
                    setId: event.setId,
                    localSetId: newId,
                    payload: payload
                )
            }
            if changed {
                capture.operations[index].body = .executionEvents(updated)
            }
        }
        if var record = capture.session {
            if let mapped = record.eventSetIDs?.removeValue(forKey: oldId) {
                record.eventSetIDs?[newId] = mapped
            }
            if record.lastConfirmedLocalSetID == oldId {
                record.lastConfirmedLocalSetID = newId
            }
            if record.activeSet?.localSetID == oldId {
                record.activeSet?.localSetID = newId
            }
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
