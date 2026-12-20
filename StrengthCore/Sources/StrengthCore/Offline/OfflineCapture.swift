import Foundation

/// Phase 4's durable local capture foundation.
///
/// This file deliberately contains storage and operation state only. It does not call the API,
/// render UI, or replay operations. Chunk 3/4 wire those behaviours on top of this contract.

/// The operations an offline workout can queue for replay.
public enum OfflineOperationKind: String, Codable, CaseIterable, Sendable {
    case start
    case addSet
    case updateSet
    case removeSet
    case executionChange
    case executionEvents
    case rateForm
    case completeWorkout
    case abandon
    /// The confirmed manual save of a group whose start the server definitively refused
    /// (issue #6). Phone-only: the watch never authors it and the handoff never carries it.
    case manualCompletion

    public var label: String {
        switch self {
        case .start: return "Start workout"
        case .addSet: return "Add set"
        case .updateSet: return "Correct set"
        case .removeSet: return "Remove set"
        case .executionChange: return "Plan change"
        case .executionEvents: return "Execution events"
        case .rateForm: return "Form rating"
        case .completeWorkout: return "Finish workout"
        case .abandon: return "Discard workout"
        case .manualCompletion: return "Save as manual workout"
        }
    }
}

/// Local sync state of one queued operation; only `pending` is replayable.
public enum OfflineOperationState: String, Codable, Sendable {
    case pending
    case synced
    case failed
    case conflict
    case expired
}

/// The request body for a queued operation, tagged by the operation kind.
public enum OfflineOperationBody: Codable, Equatable, Sendable {
    case start(StartWorkoutRequest)
    case addSet(AddSetRequest)
    case updateSet(UpdateSetRequest)
    case removeSet(RemoveSetRequest)
    case executionChange(ExecutionChangeRequest)
    case executionEvents([ExecutionEvent])
    case rateForm(FormRatingRequest)
    case completeWorkout(CompleteWorkoutRequest)
    case abandon
    case manualCompletion(ManualRecoveryRequest)

    public var kind: OfflineOperationKind {
        switch self {
        case .start: return .start
        case .addSet: return .addSet
        case .updateSet: return .updateSet
        case .removeSet: return .removeSet
        case .executionChange: return .executionChange
        case .executionEvents: return .executionEvents
        case .rateForm: return .rateForm
        case .completeWorkout: return .completeWorkout
        case .abandon: return .abandon
        case .manualCompletion: return .manualCompletion
        }
    }
}

/// Server acknowledgement recorded for one ledger entry, kept separate from the local sync state.
public enum LedgerAckState: String, Codable, Equatable, Sendable {
    case pending
    case acknowledged
    case failed
    case conflict
}

/// One durable ledger entry. The v1 capture called this an operation; the fields below make the
/// ledger contract explicit while remaining optional so a version-1 file still decodes.
public struct OfflineOperation: Codable, Equatable, Identifiable, Sendable {
    public let operationId: String
    public let workoutId: String
    public var body: OfflineOperationBody
    public let createdAt: Date
    public let localSetId: Int?
    public let localFormId: Int?
    public var state: OfflineOperationState
    public var lastError: String?
    /// HTTP status of the conflict that stopped this operation, when known. Optional so older
    /// captures keep decoding and the conflict can still be shown with its server code.
    public var lastErrorStatus: Int?
    /// Server error code of the conflict that stopped this operation, when known.
    public var lastErrorCode: String?
    public var attemptedAt: Date?
    /// Ledger provenance. Optional on a version-1 decode; the store fills them in place.
    public var deviceId: String?
    public var deviceSeq: Int?
    public var createdAtLocal: Date?
    public var clockOffsetSeconds: Double?
    public var planWatermark: Int?
    public var ackState: LedgerAckState?
    /// Set when the athlete retried a refused start. A later success receipt for that start may
    /// recreate the session the refusal cleared, so queued sets and Health are not stranded.
    /// Optional so older captures keep decoding.
    public var retryAdoptsStartReceipt: Bool?
    /// Set on a conflicted `plan_consumed` start once verification proved the consuming
    /// workout is not this execution, so the manual-save offer may be derived (issue #6).
    /// Optional so older captures keep decoding; cleared whenever the entry leaves the
    /// conflict state, so a retried start is verified afresh.
    public var manualRecoveryVerified: Bool?
    /// The refused plan's session type and date, preserved on the start when its refusal
    /// retired the cached plan and active workout they came from (issue #6), so the
    /// manual-save request and summary still carry them after a relaunch.
    public var manualRecoverySessionType: String?
    public var manualRecoveryForDate: String?

    public var id: String { operationId }
    public var entryId: String { operationId }
    public var kind: OfflineOperationKind { body.kind }
    public var payload: OfflineOperationBody { body }
    public var isCancellable: Bool {
        state == .pending && attemptedAt == nil
    }

    /// A ledger entry is never aged out before acknowledgement. Only the acknowledgement (or a
    /// deliberate discard) removes it, so age alone never stops a replay.
    public var isReplayable: Bool { state == .pending }

    public init(
        operationId: String,
        workoutId: String,
        body: OfflineOperationBody,
        createdAt: Date,
        localSetId: Int? = nil,
        localFormId: Int? = nil,
        state: OfflineOperationState = .pending,
        lastError: String? = nil,
        lastErrorStatus: Int? = nil,
        lastErrorCode: String? = nil,
        attemptedAt: Date? = nil,
        deviceId: String? = nil,
        deviceSeq: Int? = nil,
        createdAtLocal: Date? = nil,
        clockOffsetSeconds: Double? = nil,
        planWatermark: Int? = nil,
        ackState: LedgerAckState? = nil,
        retryAdoptsStartReceipt: Bool? = nil,
        manualRecoveryVerified: Bool? = nil,
        manualRecoverySessionType: String? = nil,
        manualRecoveryForDate: String? = nil
    ) {
        self.operationId = operationId
        self.workoutId = workoutId
        self.body = body
        self.createdAt = createdAt
        self.localSetId = localSetId
        self.localFormId = localFormId
        self.state = state
        self.lastError = lastError
        self.lastErrorStatus = lastErrorStatus
        self.lastErrorCode = lastErrorCode
        self.attemptedAt = attemptedAt
        self.deviceId = deviceId
        self.deviceSeq = deviceSeq
        self.createdAtLocal = createdAtLocal ?? createdAt
        self.clockOffsetSeconds = clockOffsetSeconds
        self.planWatermark = planWatermark
        self.ackState = ackState ?? Self.ackState(for: state)
        self.retryAdoptsStartReceipt = retryAdoptsStartReceipt
        self.manualRecoveryVerified = manualRecoveryVerified
        self.manualRecoverySessionType = manualRecoverySessionType
        self.manualRecoveryForDate = manualRecoveryForDate
    }

    public static func ackState(for state: OfflineOperationState) -> LedgerAckState {
        switch state {
        case .pending: return .pending
        case .synced: return .acknowledged
        case .failed, .expired: return .failed
        case .conflict: return .conflict
        }
    }
}

/// One operation whose current body has been claimed for a send attempt.
///
/// The drain sends exactly this body and never an earlier snapshot copy. Claiming sets
/// `attemptedAt` in the same store write that reads the body, so an event merge that lands
/// before the claim is included in the request and one that lands after it becomes a new
/// operation instead of changing the body under an idempotency key the server may have seen.
public struct ClaimedOfflineOperation {
    /// The operation as stored at the moment of the claim.
    public let operation: OfflineOperation
    /// The capture returned by the claim write.
    public let capture: OfflineCapture

    public init(operation: OfflineOperation, capture: OfflineCapture) {
        self.operation = operation
        self.capture = capture
    }
}

/// The whole capture file: the active workout, its queued operations and the caches that keep
/// the app usable offline.
public struct OfflineCapture: Codable {
    /// Version 2 adds the ledger fields and the pre-start plan cache. Version 1 is decoded and
    /// migrated in place; a mid-workout app update must never make the capture unreadable.
    public static let currentVersion = 3

    public var version: Int
    public var activeWorkout: WorkoutDetail?
    public var operations: [OfflineOperation]
    public var updatedAt: Date
    /// The watch's execution record for the active session (Phase 6.3). Nil on the phone and in
    /// files written before 6.3; optional so an older capture file still decodes at version 1.
    public var session: WatchSessionRecord?
    /// The issued plan downloaded before start, with its execution identity and catalogue. Nil
    /// when no plan is cached, or in files written before offline execution.
    public var cachedPlan: CachedIssuedPlan?
    /// The catalogue the active workout was started with. It stays available after the start
    /// consumes the plan cache, so a later substitution can still be prefilled offline.
    public var activeCatalogue: LoadCatalogue?
    /// Optimistic execution changes authored on this phone. They are applied to the local view
    /// before the server answers; a rejected change stays here marked unresolved rather than
    /// silently reverting.
    public var localExecutionChanges: [ExecutionChange]?
    /// The session this phone finished most recently.
    ///
    /// The watch can still hold work for it and relay it after the finish; without this the phone
    /// had no identity to queue that work against once `activeWorkout` was cleared, and the
    /// relay had to be declined (review Finding 1). Cleared by a new start.
    public var lastCompletedWorkoutId: String?
    /// Server set ids this phone removed from the active workout. The watch merges sets by
    /// union, which cannot express a deletion, so the ids travel with every push until the
    /// workout ends (review P2: a removal must reach the wrist). Optional so a capture file
    /// written before the field still decodes.
    public var removedServerSetIds: [Int]?
    /// The server and pairing that own this capture. Optional so earlier captures still decode;
    /// stamped at pairing and before credential invalidation so preserved work is never replayed
    /// into a different server or account.
    public var serverId: String?
    public var pairingDeviceId: String?
    /// The server set id learned for each phone-local negative set id, keyed by
    /// `String(localSetId)`, and for a watch event's local set identity. The mapping survives
    /// acknowledgement so an edit of a row that still carries the local id can address the set
    /// the server actually committed instead of guessing by exercise, index or the highest set id,
    /// and so a queued watch completion can carry the committed server id.
    public var localSetMappings: [String: Int]?

    public init(
        version: Int = OfflineCapture.currentVersion,
        activeWorkout: WorkoutDetail? = nil,
        operations: [OfflineOperation] = [],
        updatedAt: Date = Date(),
        session: WatchSessionRecord? = nil,
        cachedPlan: CachedIssuedPlan? = nil,
        activeCatalogue: LoadCatalogue? = nil,
        localExecutionChanges: [ExecutionChange]? = nil,
        removedServerSetIds: [Int]? = nil,
        serverId: String? = nil,
        pairingDeviceId: String? = nil,
        localSetMappings: [String: Int]? = nil
    ) {
        self.version = version
        self.activeWorkout = activeWorkout
        self.operations = operations
        self.updatedAt = updatedAt
        self.session = session
        self.cachedPlan = cachedPlan
        self.activeCatalogue = activeCatalogue
        self.localExecutionChanges = localExecutionChanges
        self.removedServerSetIds = removedServerSetIds
        self.serverId = serverId
        self.pairingDeviceId = pairingDeviceId
        self.localSetMappings = localSetMappings
    }
}

/// Store failures: an unsupported file version, a full queue, a rejected operation, or a
/// locked device.
public enum OfflineCaptureStoreError: LocalizedError, Equatable {
    case unsupportedVersion(Int)
    case full
    case invalidOperation(String)
    case operationNotFound(String)
    /// The store exists but the phone is locked and its protection key is unavailable. This is
    /// temporary and never a reason to discard data: the store resumes after the next unlock.
    case deviceLocked
    case io(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedVersion(let version):
            return "The offline capture file uses unsupported version \(version)."
        case .full:
            return "The offline queue is full. Sync now before adding more work."
        case .invalidOperation(let message):
            return message
        case .operationNotFound(let id):
            return "Offline operation \(id) was not found."
        case .deviceLocked:
            return "Offline capture is paused while this device is locked. It resumes after the next unlock."
        case .io(let message):
            return "Offline capture storage failed: \(message)"
        }
    }
}

/// Persists and loads offline workout capture with iOS file protection.
///
/// The protected, backup-excluded file holds the active-workout snapshot,
/// ledger, plan cache, and optimistic execution changes together so app
/// termination cannot discard captured work.
public final class OfflineCaptureStore {
    /// Capacity bound for one active workout's queue. The ledger never holds a second workout's
    /// entries — a switch is refused while work is queued — so this bounds a session, not history.
    /// Nothing ages out: an entry stays replayable until it is acknowledged or discarded.
    public static let maxOperations = 256
    /// Event ids the server accepts inside one execution-events batch.
    private static let maxEventsPerBatch = 100

    private let fileURL: URL
    private let now: () -> Date
    private let lock = NSLock()

    public init(fileURL: URL? = nil, now: @escaping () -> Date = Date.init) {
        self.fileURL = fileURL ?? Self.defaultFileURL
        self.now = now
    }

    public static var defaultFileURL: URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("StrengthApp", isDirectory: true)
            .appendingPathComponent("offline-capture.json")
    }

    public func load() throws -> OfflineCapture {
        lock.lock()
        defer { lock.unlock() }
        let capture = try loadUnlocked()
        var normalized = expireUnsafeOperations(capture)
        // An overlay entry without a queued operation can no longer be sent and would keep
        // overriding the server, including on a capture written before that was fixed.
        Self.dropOrphanedLocalExecutionChanges(&normalized)
        if normalized.operations.count == capture.operations.count,
           zip(normalized.operations, capture.operations).allSatisfy({ $0.state == $1.state }),
           normalized.localExecutionChanges == capture.localExecutionChanges {
            return normalized
        }
        try saveUnlocked(normalized)
        return normalized
    }

    public func save(_ capture: OfflineCapture) throws {
        lock.lock()
        defer { lock.unlock() }
        try saveUnlocked(capture)
    }

    public func setActiveWorkout(_ workout: WorkoutDetail?) throws -> OfflineCapture {
        lock.lock()
        defer { lock.unlock() }
        var capture = try loadUnlocked()
        if let current = capture.activeWorkout?.workoutId,
           let next = workout?.workoutId,
           current != next,
           !capture.operations.isEmpty {
            throw OfflineCaptureStoreError.invalidOperation(
                "Resolve queued work before switching to a different active workout."
            )
        }
        Self.clearRemovedSetIdsIfWorkoutChanged(
            from: capture.activeWorkout?.workoutId, to: workout?.workoutId, in: &capture
        )
        capture.activeWorkout = workout
        try saveUnlocked(capture)
        return try loadUnlocked()
    }

    /// One atomic write: apply several related changes to the capture and persist it once, so a
    /// termination cannot leave a half-updated session or outbox.
    public func perform(
        _ body: (inout OfflineCapture) throws -> Void
    ) throws -> OfflineCapture {
        lock.lock()
        defer { lock.unlock() }
        let original = try loadUnlocked()
        var capture = original
        try body(&capture)
        try Self.validateAttemptedBodiesUnchanged(from: original, to: capture)
        try saveUnlocked(capture)
        return try loadUnlocked()
    }

    /// Refuses any body change to an operation that has already been attempted.
    ///
    /// Removing an attempted entry after its acknowledgement is allowed, as is replacing the
    /// whole entry with a new operation id whose body is new. Changing the body while keeping
    /// the id would reuse an idempotency key for a different request, which the server answers
    /// with `409 idempotency_conflict`.
    private static func validateAttemptedBodiesUnchanged(
        from original: OfflineCapture,
        to updated: OfflineCapture
    ) throws {
        let attempted = original.operations.filter { $0.attemptedAt != nil }
        guard !attempted.isEmpty else { return }
        var nextById: [String: OfflineOperation] = [:]
        for operation in updated.operations {
            nextById[operation.operationId] = operation
        }
        for operation in attempted {
            guard let next = nextById[operation.operationId] else { continue }
            guard next.body == operation.body else {
                throw OfflineCaptureStoreError.invalidOperation(
                    "An operation that has already been sent cannot change its body; queue a new operation instead."
                )
            }
        }
    }

    /// Appends events inside a caller's capture mutation, merging only into the newest operation
    /// so a completion can never overtake the set it describes.
    public static func appendExecutionEvents(
        _ events: [ExecutionEvent],
        workoutId: String,
        activeWorkout: WorkoutDetail?,
        to capture: inout OfflineCapture,
        now: Date
    ) throws {
        guard !events.isEmpty else { return }
        if let activeWorkout {
            if let current = capture.activeWorkout?.workoutId,
               current != activeWorkout.workoutId,
               !capture.operations.isEmpty {
                throw OfflineCaptureStoreError.invalidOperation(
                    "Resolve queued work before switching to a different active workout."
                )
            }
            capture.activeWorkout = activeWorkout
        }
        try mergeExecutionEvents(events, workoutId: workoutId, into: &capture, now: now)
    }

    /// Merges execution events into the newest unsent batch for this workout, skipping ids that
    /// are already queued.
    ///
    /// A retried event keeps its derived id so the server recognises it, but the batch must never
    /// carry that id twice: the server deduplicates a repeated id across requests and refuses it
    /// *inside* one batch, which would reject the whole batch (review P2 follow-up). Merging only
    /// into the newest operation keeps the order: batching into an older batch would move these
    /// events ahead of a set queued after them.
    private static func mergeExecutionEvents(
        _ events: [ExecutionEvent],
        workoutId: String,
        into capture: inout OfflineCapture,
        now: Date
    ) throws {
        let queuedIds = Set(
            capture.operations
                .filter { $0.workoutId == workoutId && $0.state == .pending }
                .flatMap { operation -> [String] in
                    guard case .executionEvents(let queued) = operation.body else { return [] }
                    return queued.map(\.eventId)
                }
        )
        var seen = queuedIds
        let fresh = events.filter { seen.insert($0.eventId).inserted }
        // Everything asked for is already unsent in the outbox: the write is satisfied without
        // queueing a second copy.
        guard !fresh.isEmpty else { return }
        if let index = capture.operations.indices.last,
           capture.operations[index].workoutId == workoutId,
           capture.operations[index].state == .pending,
           capture.operations[index].attemptedAt == nil,
           case .executionEvents(let queued) = capture.operations[index].body,
           queued.count + fresh.count <= maxEventsPerBatch {
            capture.operations[index].body = .executionEvents(queued + fresh)
            return
        }
        guard capture.operations.count < maxOperations else {
            throw OfflineCaptureStoreError.full
        }
        let sequence = (capture.operations.compactMap(\.deviceSeq).max() ?? -1) + 1
        capture.operations.append(OfflineOperation(
            operationId: UUID().uuidString.lowercased(),
            workoutId: workoutId,
            body: .executionEvents(fresh),
            createdAt: now,
            deviceId: capture.session?.deviceId,
            deviceSeq: sequence,
            clockOffsetSeconds: capture.session?.clockOffsetSeconds,
            planWatermark: capture.session?.execution?.watermark
        ))
    }

    /// Drops queued telemetry that belongs to a set whose capture was undone before it was ever
    /// sent. Attempted batches are left alone so the server and the queue never disagree.
    public func removeExecutionEvents(localSetID: String) throws -> OfflineCapture {
        lock.lock()
        defer { lock.unlock() }
        var capture = try loadUnlocked()
        var kept: [OfflineOperation] = []
        var changed = false
        for operation in capture.operations {
            guard operation.state == .pending, operation.attemptedAt == nil,
                  case .executionEvents(let events) = operation.body,
                  events.contains(where: { $0.localSetId == localSetID }) else {
                kept.append(operation)
                continue
            }
            let remaining = events.filter { $0.localSetId != localSetID }
            changed = true
            guard !remaining.isEmpty else { continue }
            var updated = operation
            updated.body = .executionEvents(remaining)
            kept.append(updated)
        }
        guard changed else { return capture }
        capture.operations = kept
        try saveUnlocked(capture)
        return try loadUnlocked()
    }

    /// Persists the watch session record without touching the operation queue or the active
    /// workout snapshot. Passing nil clears it, for example after a finished summary is
    /// acknowledged.
    public func setSession(_ session: WatchSessionRecord?) throws -> OfflineCapture {
        lock.lock()
        defer { lock.unlock() }
        var capture = try loadUnlocked()
        capture.session = session
        try saveUnlocked(capture)
        return try loadUnlocked()
    }

    /// Stores the issued plan before it is started, so a relaunch (or an offline watch) still has
    /// the plan, its execution id and the catalogue it shipped.
    public func setCachedPlan(_ plan: CachedIssuedPlan?) throws -> OfflineCapture {
        lock.lock()
        defer { lock.unlock() }
        var capture = try loadUnlocked()
        capture.cachedPlan = plan
        try saveUnlocked(capture)
        return try loadUnlocked()
    }

    /// Keeps the catalogue beside the active workout after the start consumed the plan cache.
    public func setActiveCatalogue(_ catalogue: LoadCatalogue?) throws -> OfflineCapture {
        lock.lock()
        defer { lock.unlock() }
        var capture = try loadUnlocked()
        capture.activeCatalogue = catalogue
        try saveUnlocked(capture)
        return try loadUnlocked()
    }

    /// Persists optimistic execution changes independently of the operation queue.
    public func setLocalExecutionChanges(
        _ changes: [ExecutionChange]
    ) throws -> OfflineCapture {
        lock.lock()
        defer { lock.unlock() }
        var capture = try loadUnlocked()
        capture.localExecutionChanges = changes.isEmpty ? nil : changes
        try saveUnlocked(capture)
        return try loadUnlocked()
    }

    public func record(_ operation: OfflineOperation) throws -> OfflineCapture {
        try record(operation, activeWorkout: nil)
    }

    /// Atomically append an operation and the optimistic workout it belongs to.
    public func record(_ operation: OfflineOperation, activeWorkout: WorkoutDetail?) throws -> OfflineCapture {
        lock.lock()
        defer { lock.unlock() }
        var capture = try loadUnlocked()
        try applyActiveWorkout(activeWorkout, to: &capture)
        try Self.append(operation, to: &capture)
        try saveUnlocked(capture)
        return try loadUnlocked()
    }

    /// Replace unattempted work with a newer operation in one write.
    ///
    /// Removing the earlier operation and appending its replacement as two writes leaves a window
    /// where the old one is gone and the new one is not stored yet. One save removes the window,
    /// and a validation failure leaves the capture exactly as it was.
    ///
    /// The optimistic execution overlay belongs to the operations that authored it. An entry
    /// owned by a removed operation is dropped in this same save: left behind, it outlived the
    /// replacement it was superseded by and, once that replacement was acknowledged, kept
    /// overriding the server's substitution for the plan slot (review P1).
    public func replace(
        _ operation: OfflineOperation,
        removing shouldRemove: (OfflineOperation) -> Bool,
        activeWorkout: WorkoutDetail?
    ) throws -> OfflineCapture {
        lock.lock()
        defer { lock.unlock() }
        var capture = try loadUnlocked()
        try applyActiveWorkout(activeWorkout, to: &capture)
        capture.operations.removeAll(where: shouldRemove)
        try Self.append(operation, to: &capture)
        // The overlay follows the queue: a change whose operation is not there any more can never
        // be sent, and would keep overriding the server's answer for its plan slot.
        Self.dropOrphanedLocalExecutionChanges(&capture)
        try saveUnlocked(capture)
        return try loadUnlocked()
    }

    /// Appends a watch handoff operation verbatim, keeping its identity and provenance.
    ///
    /// Handoff operations are not coalesced with the phone's own work: they replay in the order
    /// the watch captured them. The caller may also end the phone's optimistic session in the
    /// same write (a watch abandon), which `record` cannot express.
    public func appendHandoffOperation(
        _ operation: OfflineOperation,
        clearingActiveWorkoutFor workoutId: String
    ) throws -> OfflineCapture {
        lock.lock()
        defer { lock.unlock() }
        var capture = try loadUnlocked()
        try Self.append(operation, to: &capture)
        if capture.activeWorkout?.workoutId == workoutId {
            capture.activeWorkout = nil
            capture.removedServerSetIds = nil
            capture.localSetMappings = nil
        }
        try saveUnlocked(capture)
        return try loadUnlocked()
    }

    /// The phone's one durable execution-mutation entry point (OFFLINE-EXECUTION-RELIABILITY
    /// D-R1, WP3).
    ///
    /// One atomic save validates the request, fills the operation envelope and provenance,
    /// mints phone-local ids, applies the kind's coalescing rule, and writes the optimistic
    /// workout or execution-change overlay beside the operation. Callers apply the same result
    /// to their published state and only then schedule a network drain, so no mutation depends
    /// on a network attempt to become durable.
    public func recordMutation(_ mutation: OfflineMutation) throws -> OfflineCapture {
        if case .executionEvents(let events) = mutation.body, events.isEmpty {
            return try load()
        }
        lock.lock()
        defer { lock.unlock() }
        var capture = try loadUnlocked()
        switch mutation.body {
        case .start:
            guard let workout = mutation.optimisticWorkout else {
                throw OfflineCaptureStoreError.invalidOperation(
                    "A local start requires the optimistic workout it creates."
                )
            }
            let operation = try Self.makeOperation(mutation, body: mutation.body)
            try applyActiveWorkout(workout, to: &capture)
            try Self.append(operation, to: &capture)
        case .addSet(let body):
            guard let current = capture.activeWorkout,
                  current.workoutId == mutation.workoutId else {
                throw OfflineCaptureStoreError.invalidOperation(
                    "An add-set needs its workout to be active on this phone."
                )
            }
            let request: AddSetRequest
            if body.performedAt == nil {
                request = AddSetRequest(
                    exerciseId: body.exerciseId,
                    loadKg: body.loadKg,
                    reps: body.reps,
                    rir: body.rir,
                    velocityMps: body.velocityMps,
                    setIndex: body.setIndex,
                    planItemIndex: body.planItemIndex,
                    substitutesPlanItemIndex: body.substitutesPlanItemIndex,
                    repVelocities: body.repVelocities,
                    performedAt: ServerClock.encodedISO(now()),
                    originDeviceId: body.originDeviceId
                )
            } else {
                request = body
            }
            let localSetId = Self.nextLocalSetId(in: capture)
            let operation = try Self.makeOperation(
                mutation, body: .addSet(request), localSetId: localSetId
            )
            let updated = OfflineWorkoutProjection.applying(operation, to: current)
            try applyActiveWorkout(updated, to: &capture)
            try Self.append(operation, to: &capture)
        case .updateSet(let body):
            guard let current = capture.activeWorkout,
                  current.workoutId == mutation.workoutId else {
                throw OfflineCaptureStoreError.invalidOperation(
                    "A correction needs its workout to be active on this phone."
                )
            }
            if body.setId < 0 {
                guard let index = capture.operations.firstIndex(where: {
                    $0.localSetId == body.setId && $0.state == .pending
                        && $0.kind == .addSet
                }), case .addSet(let add) = capture.operations[index].body else {
                    throw OfflineCaptureStoreError.invalidOperation(
                        "The pending set is not queued on this phone."
                    )
                }
                guard capture.operations[index].attemptedAt == nil else {
                    throw OfflineCaptureStoreError.invalidOperation(
                        "This set has already been sent. Wait for the sync to finish before correcting it."
                    )
                }
                let replacement = AddSetRequest(
                    exerciseId: add.exerciseId,
                    loadKg: body.loadKg ?? add.loadKg,
                    reps: body.reps ?? add.reps,
                    rir: body.rir ?? add.rir,
                    velocityMps: body.velocityMps ?? add.velocityMps,
                    setIndex: add.setIndex,
                    planItemIndex: add.planItemIndex,
                    substitutesPlanItemIndex: add.substitutesPlanItemIndex,
                    repVelocities: add.repVelocities,
                    performedAt: add.performedAt,
                    originDeviceId: add.originDeviceId
                )
                capture.operations[index].body = .addSet(replacement)
                let updated: WorkoutDetail
                if var sets = current.sets,
                   let setIndex = sets.firstIndex(where: { $0.setId == body.setId }) {
                    sets[setIndex] = sets[setIndex].corrected(
                        loadKg: replacement.loadKg,
                        reps: replacement.reps,
                        rir: replacement.rir,
                        velocity: replacement.velocityMps
                    )
                    updated = current.replacingPreservingProvenance(sets: sets)
                } else {
                    updated = current
                }
                try applyActiveWorkout(updated, to: &capture)
            } else {
                capture.operations.removeAll {
                    Self.isPendingCorrection($0, for: body.setId)
                }
                let operation = try Self.makeOperation(mutation, body: mutation.body)
                let updated = OfflineWorkoutProjection.applying(operation, to: current)
                try applyActiveWorkout(updated, to: &capture)
                try Self.append(operation, to: &capture)
            }
        case .removeSet(let body):
            guard let current = capture.activeWorkout,
                  current.workoutId == mutation.workoutId else {
                throw OfflineCaptureStoreError.invalidOperation(
                    "A removal needs its workout to be active on this phone."
                )
            }
            capture.operations.removeAll {
                Self.isPendingCorrection($0, for: body.setId)
            }
            let operation = try Self.makeOperation(mutation, body: mutation.body)
            let updated = OfflineWorkoutProjection.applying(operation, to: current)
            try applyActiveWorkout(updated, to: &capture)
            try Self.append(operation, to: &capture)
        case .rateForm(let body):
            guard let current = capture.activeWorkout,
                  current.workoutId == mutation.workoutId else {
                throw OfflineCaptureStoreError.invalidOperation(
                    "A form rating needs its workout to be active on this phone."
                )
            }
            let localFormId = Self.nextLocalFormId(in: capture)
            let operation = try Self.makeOperation(
                mutation, body: .rateForm(body), localFormId: localFormId
            )
            let updated = OfflineWorkoutProjection.applying(operation, to: current)
            try applyActiveWorkout(updated, to: &capture)
            try Self.append(operation, to: &capture)
        case .executionChange(let body):
            if body.change == "substitution" {
                capture.operations.removeAll {
                    Self.isPendingSubstitution($0, planItemIndex: body.planItemIndex)
                }
            }
            let operation = try Self.makeOperation(mutation, body: mutation.body)
            try Self.append(operation, to: &capture)
            Self.dropOrphanedLocalExecutionChanges(&capture)
            if let change = mutation.optimisticChange {
                var changes = capture.localExecutionChanges ?? []
                changes.removeAll { $0.localOperationId == change.localOperationId }
                changes.append(change)
                capture.localExecutionChanges = changes
            }
        case .executionEvents(let events):
            if let optimisticWorkout = mutation.optimisticWorkout {
                try applyActiveWorkout(optimisticWorkout, to: &capture)
            }
            try Self.mergeExecutionEvents(
                events, workoutId: mutation.workoutId, into: &capture, now: now()
            )
        case .completeWorkout:
            let operation = try Self.makeOperation(mutation, body: mutation.body)
            try Self.append(operation, to: &capture)
        case .manualCompletion:
            // The confirmed manual save replaces its refused group atomically in the
            // drain coordinator; it is never recorded as a standalone mutation, because
            // appending it beside the group would save the same work twice.
            throw OfflineCaptureStoreError.invalidOperation(
                "A manual save is queued by confirming the manual-save offer, not recorded directly."
            )
        case .abandon:
            let operation = try Self.makeOperation(mutation, body: mutation.body)
            try Self.append(operation, to: &capture)
            if capture.activeWorkout?.workoutId == mutation.workoutId {
                capture.activeWorkout = nil
                capture.removedServerSetIds = nil
                capture.localSetMappings = nil
            }
        }
        try saveUnlocked(capture)
        return try loadUnlocked()
    }

    /// Builds the ledger entry for one mutation, refusing one without an operation id.
    private static func makeOperation(
        _ mutation: OfflineMutation,
        body: OfflineOperationBody,
        localSetId: Int? = nil,
        localFormId: Int? = nil
    ) throws -> OfflineOperation {
        guard let operationId = mutation.operationId, !operationId.isEmpty else {
            throw OfflineCaptureStoreError.invalidOperation(
                "This mutation requires an operation id."
            )
        }
        return OfflineOperation(
            operationId: operationId,
            workoutId: mutation.workoutId,
            body: body,
            createdAt: mutation.createdAt,
            localSetId: localSetId,
            localFormId: localFormId,
            deviceId: mutation.deviceId,
            planWatermark: mutation.planWatermark
        )
    }

    /// The next phone-local negative set id, unique in the queued ledger.
    private static func nextLocalSetId(in capture: OfflineCapture) -> Int {
        let used = Set(capture.operations.compactMap(\.localSetId))
            .union((capture.localSetMappings ?? [:]).keys.compactMap(Int.init))
        var candidate = -1
        while used.contains(candidate) { candidate -= 1 }
        return candidate
    }

    /// The next phone-local negative form id, unique in the view and the queued ledger.
    private static func nextLocalFormId(in capture: OfflineCapture) -> Int {
        var used = Set((capture.activeWorkout?.forms ?? []).compactMap(\.formId).filter { $0 < 0 })
        used.formUnion(capture.operations.compactMap(\.localFormId).filter { $0 < 0 })
        var candidate = -1
        while used.contains(candidate) { candidate -= 1 }
        return candidate
    }

    /// Whether an entry is an unattempted correction for this set, so a newer one replaces it.
    private static func isPendingCorrection(
        _ operation: OfflineOperation,
        for setId: Int
    ) -> Bool {
        guard operation.state == .pending, operation.attemptedAt == nil,
              case .updateSet(let queued) = operation.body else { return false }
        return queued.setId == setId
    }

    /// Whether an entry is an unattempted substitution for this plan slot.
    private static func isPendingSubstitution(
        _ operation: OfflineOperation,
        planItemIndex: Int?
    ) -> Bool {
        guard operation.state == .pending, operation.attemptedAt == nil,
              case .executionChange(let queued) = operation.body,
              queued.change == "substitution" else { return false }
        return queued.planItemIndex == planItemIndex
    }

    /// Records server set ids this phone removed from the active workout, so every later push can
    /// tell the watch to drop them (review P2: a union cannot express a removal).
    public func noteRemovedServerSetIds(
        _ ids: [Int],
        activeWorkout: WorkoutDetail?
    ) throws -> OfflineCapture {
        lock.lock()
        defer { lock.unlock() }
        var capture = try loadUnlocked()
        try applyActiveWorkout(activeWorkout, to: &capture)
        Self.recordRemovedSetIds(ids, in: &capture)
        try saveUnlocked(capture)
        return try loadUnlocked()
    }

    /// Merges ids into the removal list, sorted and de-duplicated for a stable payload.
    private static func recordRemovedSetIds(_ ids: [Int], in capture: inout OfflineCapture) {
        guard !ids.isEmpty else { return }
        var removed = Set(capture.removedServerSetIds ?? [])
        removed.formUnion(ids)
        capture.removedServerSetIds = removed.sorted()
    }

    /// A removal list belongs to one workout: a switch or a finish starts with none.
    private static func clearRemovedSetIdsIfWorkoutChanged(
        from previous: String?,
        to next: String?,
        in capture: inout OfflineCapture
    ) {
        if previous != next {
            capture.removedServerSetIds = nil
        }
    }

    /// Drops pending execution changes whose operation is no longer in the capture.
    ///
    /// The load-time half of the invariant `replace` enforces: a capture written by a build that
    /// did not drop them still carries an entry whose operation was replaced or acknowledged, and
    /// that entry would otherwise override the server on this launch too.
    private static func dropOrphanedLocalExecutionChanges(_ capture: inout OfflineCapture) {
        guard let changes = capture.localExecutionChanges, !changes.isEmpty else { return }
        let queued = Set(capture.operations.map(\.operationId))
        let kept = changes.filter { change in
            guard let id = change.localOperationId else { return true }
            return queued.contains(id) || change.localState == "rejected"
        }
        guard kept.count != changes.count else { return }
        capture.localExecutionChanges = kept.isEmpty ? nil : kept
    }

    /// Drop an acknowledged operation and publish the server's snapshot in one write.
    ///
    /// A confirmed removal names its server set id so the removal list grows in the same save: the
    /// watch must learn about it, and a relaunch must keep telling it.
    public func acknowledge(
        _ operationId: String,
        activeWorkout: WorkoutDetail?,
        notingRemovedSetId: Int? = nil,
        notingLocalSetMapping: (localSetId: Int, serverSetId: Int)? = nil
    ) throws -> OfflineCapture {
        lock.lock()
        defer { lock.unlock() }
        var capture = try loadUnlocked()
        capture.operations.removeAll { $0.operationId == operationId }
        try applyActiveWorkout(activeWorkout, to: &capture)
        if let notingRemovedSetId {
            Self.recordRemovedSetIds([notingRemovedSetId], in: &capture)
        }
        if let mapping = notingLocalSetMapping {
            var mappings = capture.localSetMappings ?? [:]
            mappings[String(mapping.localSetId)] = mapping.serverSetId
            capture.localSetMappings = mappings
        }
        try saveUnlocked(capture)
        return try loadUnlocked()
    }

    /// Drop an acknowledged finish and, when it is the active workout's finish, clear the
    /// active workout in one write.
    ///
    /// A held finish can drain after a newer workout has become active. That stale receipt
    /// must only remove its own operation: clearing the snapshot (and the removal/mapping
    /// state that belongs to the newer workout) would make the newer workout disappear from
    /// the durable capture. Mirrors the id guard on the start-replay path (#42 item 6).
    public func acknowledgeCompletion(_ operationId: String) throws -> OfflineCapture {
        lock.lock()
        defer { lock.unlock() }
        var capture = try loadUnlocked()
        let finishingWorkoutId = capture.operations
            .first { $0.operationId == operationId }?.workoutId
        capture.operations.removeAll { $0.operationId == operationId }
        if capture.activeWorkout == nil
            || capture.activeWorkout?.workoutId == finishingWorkoutId {
            capture.activeWorkout = nil
            capture.removedServerSetIds = nil
            capture.localSetMappings = nil
        }
        try saveUnlocked(capture)
        return try loadUnlocked()
    }

    /// Learns the server set id for one watch telemetry local-set identity and folds it into any
    /// queued, never-attempted completion events, so their first send already carries it.
    ///
    /// The mapping is stored with the phone-local ones in `localSetMappings`, keyed by the watch's
    /// local set id. Attempted batches are never rewritten: their event ids already identify the
    /// body that was sent.
    public func recordWatchSetMapping(
        localSetId: String,
        serverSetId: Int
    ) throws -> OfflineCapture {
        lock.lock()
        defer { lock.unlock() }
        var capture = try loadUnlocked()
        var mappings = capture.localSetMappings ?? [:]
        mappings[localSetId] = serverSetId
        capture.localSetMappings = mappings
        Self.attachSetID(serverSetId, to: localSetId, in: &capture)
        try saveUnlocked(capture)
        return try loadUnlocked()
    }

    /// Adds a known server set id to the set-completion events of every unattempted telemetry batch.
    private static func attachSetID(
        _ setId: Int,
        to localSetId: String,
        in capture: inout OfflineCapture
    ) {
        for index in capture.operations.indices {
            let operation = capture.operations[index]
            guard operation.state == .pending,
                  operation.attemptedAt == nil,
                  case .executionEvents(let events) = operation.body else { continue }
            let updated = events.map { event in
                event.localSetId == localSetId ? event.attaching(setId: setId) : event
            }
            if updated != events {
                capture.operations[index].body = .executionEvents(updated)
            }
        }
    }

    /// Apply the active-workout half of a write, refusing a switch while work is queued.
    private func applyActiveWorkout(
        _ workout: WorkoutDetail?,
        to capture: inout OfflineCapture
    ) throws {
        guard let workout else {
            capture.localSetMappings = nil
            return
        }
        if let current = capture.activeWorkout?.workoutId,
           current != workout.workoutId,
           !capture.operations.isEmpty {
            throw OfflineCaptureStoreError.invalidOperation(
                "Resolve queued work before switching to a different active workout."
            )
        }
        Self.clearRemovedSetIdsIfWorkoutChanged(
            from: capture.activeWorkout?.workoutId, to: workout.workoutId, in: &capture
        )
        if capture.activeWorkout?.workoutId != workout.workoutId {
            capture.localSetMappings = nil
        }
        capture.activeWorkout = workout
    }

    /// Validate and append one entry, filling the ledger provenance it inherits from the capture.
    private static func append(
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
        try validateOperation(operation, against: capture)
        guard capture.operations.count < maxOperations else {
            throw OfflineCaptureStoreError.full
        }
        var entry = operation
        if entry.deviceSeq == nil {
            entry.deviceSeq = (capture.operations.compactMap(\.deviceSeq).max() ?? -1) + 1
        }
        if entry.createdAtLocal == nil {
            entry.createdAtLocal = entry.createdAt
        }
        if entry.ackState == nil {
            entry.ackState = .pending
        }
        if entry.deviceId == nil { entry.deviceId = capture.session?.deviceId }
        if entry.clockOffsetSeconds == nil {
            entry.clockOffsetSeconds = capture.session?.clockOffsetSeconds
        }
        if entry.planWatermark == nil {
            entry.planWatermark = capture.session?.execution?.watermark
        }
        // A finish leaves an identity the watch can still hand work to; a new start or an abandon
        // clears it.
        if entry.kind == .completeWorkout {
            capture.lastCompletedWorkoutId = entry.workoutId
        } else if entry.kind == .start || entry.kind == .abandon {
            capture.lastCompletedWorkoutId = nil
        }
        capture.operations.append(entry)
    }

    /// Appends execution events to the newest unsent batch for this workout, or creates a
    /// new durable batch. Individual events keep their original occurrence timestamps and IDs.
    public func appendExecutionEvents(
        workoutId: String,
        events: [ExecutionEvent],
        activeWorkout: WorkoutDetail?
    ) throws -> OfflineCapture {
        guard !events.isEmpty else { return try load() }
        lock.lock()
        defer { lock.unlock() }
        var capture = try loadUnlocked()
        if let activeWorkout {
            if let current = capture.activeWorkout?.workoutId,
               current != activeWorkout.workoutId,
               !capture.operations.isEmpty {
                throw OfflineCaptureStoreError.invalidOperation(
                    "Resolve queued work before switching to a different active workout."
                )
            }
            Self.clearRemovedSetIdsIfWorkoutChanged(
                from: capture.activeWorkout?.workoutId, to: activeWorkout.workoutId, in: &capture
            )
            capture.activeWorkout = activeWorkout
        }
        try Self.mergeExecutionEvents(
            events, workoutId: workoutId, into: &capture, now: now()
        )
        try saveUnlocked(capture)
        return try loadUnlocked()
    }

    /// Rewrites one queued set's index after the server reports a collision. The rest of the
    /// request is untouched, so its idempotency identity keeps the same payload apart from the
    /// index that must change.
    public func replaceAddSetIndex(
        operationId: String,
        setIndex: Int
    ) throws -> OfflineCapture {
        lock.lock()
        defer { lock.unlock() }
        var capture = try loadUnlocked()
        guard let index = capture.operations.firstIndex(where: {
            $0.operationId == operationId
        }) else {
            throw OfflineCaptureStoreError.operationNotFound(operationId)
        }
        guard case .addSet(var body) = capture.operations[index].body else {
            throw OfflineCaptureStoreError.invalidOperation(
                "Only an add-set operation has a set index."
            )
        }
        guard capture.operations[index].attemptedAt == nil else {
            throw OfflineCaptureStoreError.invalidOperation(
                "An add-set that has already been attempted cannot change its index; queue a new operation instead."
            )
        }
        body = body.withSetIndex(setIndex)
        capture.operations[index].body = .addSet(body)
        try saveUnlocked(capture)
        return try loadUnlocked()
    }

    public func updateState(
        operationId: String,
        state: OfflineOperationState,
        error: String? = nil,
        status: Int? = nil,
        code: String? = nil,
        attemptedAt: Date? = nil,
        retryAdoptsStartReceipt: Bool? = nil,
        manualRecoveryVerified: Bool? = nil
    ) throws -> OfflineCapture {
        lock.lock()
        defer { lock.unlock() }
        var capture = try loadUnlocked()
        guard let index = capture.operations.firstIndex(where: {
            $0.operationId == operationId
        }) else {
            throw OfflineCaptureStoreError.operationNotFound(operationId)
        }
        capture.operations[index].state = state
        capture.operations[index].ackState = OfflineOperation.ackState(for: state)
        capture.operations[index].lastError = error
        capture.operations[index].lastErrorStatus = status
        capture.operations[index].lastErrorCode = code
        if let attemptedAt {
            capture.operations[index].attemptedAt = attemptedAt
        }
        if let retryAdoptsStartReceipt {
            capture.operations[index].retryAdoptsStartReceipt = retryAdoptsStartReceipt
        }
        if let manualRecoveryVerified {
            capture.operations[index].manualRecoveryVerified = manualRecoveryVerified
        } else if state != .conflict {
            // Leaving the conflict state (a retry, a settle) voids the verification: a
            // later refusal must be verified again before any offer is derived.
            capture.operations[index].manualRecoveryVerified = nil
        }
        try saveUnlocked(capture)
        return try loadUnlocked()
    }

    public func markAttempted(_ operationId: String) throws -> OfflineCapture {
        try updateState(
            operationId: operationId,
            state: .pending,
            attemptedAt: now()
        )
    }

    /// Atomically reads the current body of one operation and marks it attempted.
    ///
    /// This is the drain's send claim. It is deliberately a single store write: the returned
    /// body includes execution events merged up to the claim, and the persisted `attemptedAt`
    /// makes every later rewrite of that body an error. A snapshot taken before the claim is
    /// used only for ordering, never for the request payload.
    public func claimForSend(_ operationId: String) throws -> ClaimedOfflineOperation {
        lock.lock()
        defer { lock.unlock() }
        var capture = try loadUnlocked()
        guard let index = capture.operations.firstIndex(where: {
            $0.operationId == operationId
        }) else {
            throw OfflineCaptureStoreError.operationNotFound(operationId)
        }
        guard capture.operations[index].state == .pending else {
            throw OfflineCaptureStoreError.invalidOperation(
                "Only a pending operation can be claimed for sending."
            )
        }
        if capture.operations[index].attemptedAt == nil {
            capture.operations[index].attemptedAt = now()
        }
        try saveUnlocked(capture)
        let saved = try loadUnlocked()
        guard let operation = saved.operations.first(where: {
            $0.operationId == operationId
        }) else {
            throw OfflineCaptureStoreError.operationNotFound(operationId)
        }
        return ClaimedOfflineOperation(operation: operation, capture: saved)
    }

    /// Removes an operation only while it has never been sent. Once attempted, server
    /// acknowledgement/conflict resolution owns it.
    public func cancel(_ operationId: String) throws -> OfflineCapture {
        lock.lock()
        defer { lock.unlock() }
        var capture = try loadUnlocked()
        guard let index = capture.operations.firstIndex(where: {
            $0.operationId == operationId
        }) else {
            throw OfflineCaptureStoreError.operationNotFound(operationId)
        }
        guard capture.operations[index].isCancellable else {
            throw OfflineCaptureStoreError.invalidOperation(
                "An operation that has already been sent cannot be cancelled locally."
            )
        }
        capture.operations.remove(at: index)
        try saveUnlocked(capture)
        return try loadUnlocked()
    }

    public func remove(_ operationId: String) throws -> OfflineCapture {
        lock.lock()
        defer { lock.unlock() }
        var capture = try loadUnlocked()
        guard capture.operations.contains(where: {
            $0.operationId == operationId
        }) else {
            throw OfflineCaptureStoreError.operationNotFound(operationId)
        }
        capture.operations.removeAll { $0.operationId == operationId }
        try saveUnlocked(capture)
        return try loadUnlocked()
    }

    public func replayable() throws -> [OfflineOperation] {
        try load().operations.filter(\.isReplayable)
    }

    public func nextLocalSetId() throws -> Int {
        let capture = try load()
        let used = Set(capture.operations.compactMap(\.localSetId))
            .union((capture.localSetMappings ?? [:]).keys.compactMap(Int.init))
        var candidate = -1
        while used.contains(candidate) {
            candidate -= 1
        }
        return candidate
    }

    /// Clears the capture after a server-confirmed finish, keeping undelivered execution events
    /// for that workout.
    ///
    /// The server accepts a late event for a finished session, and the outbox replays by an
    /// operation's workout id, so a completion that reached the capture but not the server has to
    /// outlive the clear that follows the finish; dropping it there lost the completion exactly
    /// when the finish succeeded (review P2 follow-up). Everything else is discarded, because the
    /// session is over. Passing nil keeps nothing, which is what the discard paths want.
    ///
    /// An unreadable capture donates nothing rather than blocking the clear: refusing here would
    /// strand the recovery path that overwrites a corrupt file.
    @discardableResult
    public func clear(keepingExecutionEventsFor workoutId: String?) throws -> OfflineCapture {
        lock.lock()
        defer { lock.unlock() }
        var cleared = OfflineCapture(updatedAt: now())
        if let existing = try? loadUnlocked() {
            cleared.serverId = existing.serverId
            cleared.pairingDeviceId = existing.pairingDeviceId
        }
        if let workoutId, let existing = try? loadUnlocked() {
            cleared.operations = existing.operations.filter { operation in
                // Only unsent telemetry: a refused batch has no retry left and no screen to
                // discard it from once the workout is over, and the next finish would drop it
                // anyway.
                guard operation.workoutId == workoutId,
                      operation.state == .pending,
                      case .executionEvents = operation.body else { return false }
                return true
            }
        }
        try saveUnlocked(cleared)
        return try loadUnlocked()
    }

    public func clear() throws {
        _ = try clear(keepingExecutionEventsFor: nil)
    }

    /// Ledger entries are not aged out before acknowledgement. Kept as a no-op so callers that
    /// still read a v1 file cannot turn unsent work into an expired entry on upgrade.
    private func expireUnsafeOperations(_ capture: OfflineCapture) -> OfflineCapture {
        capture
    }

    /// Fills the ledger-only fields a version-1 file did not persist. No set is dropped and the
    /// operation order is preserved.
    private func migrateLedgerFields(_ capture: inout OfflineCapture) {
        var nextSequence = (capture.operations.compactMap(\.deviceSeq).max() ?? -1) + 1
        for index in capture.operations.indices {
            if capture.operations[index].createdAtLocal == nil {
                capture.operations[index].createdAtLocal = capture.operations[index].createdAt
            }
            if capture.operations[index].deviceSeq == nil {
                capture.operations[index].deviceSeq = nextSequence
                nextSequence += 1
            }
            if capture.operations[index].ackState == nil {
                capture.operations[index].ackState = OfflineOperation.ackState(
                    for: capture.operations[index].state
                )
            }
        }
        capture.version = OfflineCapture.currentVersion
    }

    public static func validateOperation(
        _ operation: OfflineOperation,
        against capture: OfflineCapture
    ) throws {
        if let localSetId = operation.localSetId {
            guard operation.kind == .addSet, localSetId < 0 else {
                throw OfflineCaptureStoreError.invalidOperation(
                    "Only an unsynced add-set operation may carry a negative local set id."
                )
            }
            guard !capture.operations.contains(where: {
                $0.localSetId == localSetId
            }) else {
                throw OfflineCaptureStoreError.invalidOperation(
                    "Local set id \(localSetId) is already in use."
                )
            }
        } else if operation.kind == .addSet {
            throw OfflineCaptureStoreError.invalidOperation(
                "An add-set operation requires a local set id."
            )
        }
        guard operation.workoutId == capture.activeWorkout?.workoutId
                || capture.activeWorkout == nil else {
            throw OfflineCaptureStoreError.invalidOperation(
                "The operation targets a different active workout."
            )
        }
    }

    private func loadUnlocked() throws -> OfflineCapture {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return OfflineCapture(updatedAt: now())
        }
        do {
            let data = try readUnlockedData()
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            var capture = try decoder.decode(OfflineCapture.self, from: data)
            guard capture.version >= 1,
                  capture.version <= OfflineCapture.currentVersion else {
                throw OfflineCaptureStoreError.unsupportedVersion(capture.version)
            }
            if capture.version < OfflineCapture.currentVersion {
                // Decode and migrate in place. The write is atomic, so a termination during the
                // upgrade leaves either the original file or the migrated current-version file.
                migrateLedgerFields(&capture)
                try saveUnlocked(capture)
            }
            // A file written before the protection class changed is readable now, so move it off
            // the complete class before the next background wake needs it.
            DurableFileProtection.adopt(at: fileURL)
            return capture
        } catch let error as OfflineCaptureStoreError {
            throw error
        } catch {
            throw OfflineCaptureStoreError.io(error.localizedDescription)
        }
    }

    /// Reads the capture, tolerating only one specific failure: a file left with complete file
    /// protection by an older build is refused while the device is locked. Relaxing the class and
    /// retrying costs nothing when it is unlocked, and reports a resumable lock otherwise.
    /// The file is never replaced on a read failure, so queued work cannot be lost.
    private func readUnlockedData() throws -> Data {
        do {
            return try Data(contentsOf: fileURL)
        } catch {
            guard DurableFileProtection.isAccessDenied(error) else { throw error }
            DurableFileProtection.adopt(at: fileURL)
            do {
                return try Data(contentsOf: fileURL)
            } catch {
                guard DurableFileProtection.isAccessDenied(error) else { throw error }
                throw OfflineCaptureStoreError.deviceLocked
            }
        }
    }

    private func saveUnlocked(_ capture: OfflineCapture) throws {
        var clean = capture
        clean.version = OfflineCapture.currentVersion
        clean.updatedAt = now()
        guard clean.operations.count <= Self.maxOperations else {
            throw OfflineCaptureStoreError.full
        }
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(clean)
            try data.write(to: fileURL, options: DurableFileProtection.writingOptions)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var url = fileURL
            try? url.setResourceValues(values)
        } catch let error as OfflineCaptureStoreError {
            throw error
        } catch {
            if DurableFileProtection.isAccessDenied(error) {
                throw OfflineCaptureStoreError.deviceLocked
            }
            throw OfflineCaptureStoreError.io(error.localizedDescription)
        }
    }
}
