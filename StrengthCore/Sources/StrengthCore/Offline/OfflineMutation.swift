import Foundation

/// One phone-authored execution mutation submitted to the durable capture store.
///
/// The phone has one local-first write path (OFFLINE-EXECUTION-RELIABILITY D-R1, WP3): every
/// start, set, correction, removal, form rating, execution change, telemetry batch, finish and
/// abandon is described by this value and persisted by
/// `OfflineCaptureStore.recordMutation(_:)` before any network attempt. The store owns the
/// operation envelope, provenance, local ids, coalescing and the optimistic view written in the
/// same atomic save. The network drain is the only code that talks to the server.
public struct OfflineMutation {
    /// The idempotency key and ledger operation id. Telemetry batches merge into an existing
    /// batch and generate their own id, so they leave this nil.
    public var operationId: String?
    /// The session the mutation targets.
    public var workoutId: String
    /// The request body, tagged by operation kind.
    public var body: OfflineOperationBody
    /// When the athlete captured the mutation.
    public var createdAt: Date
    /// The capturing device, when it is not the session record's device.
    public var deviceId: String?
    /// The execution watermark the athlete acted against.
    public var planWatermark: Int?
    /// The optimistic session a local start creates. Only a start supplies one; every other
    /// kind derives its optimistic change from the active workout it already has.
    public var optimisticWorkout: WorkoutDetail?
    /// The optimistic execution-change row stored with an execution change so the plan view
    /// updates in the same write as the queued operation.
    public var optimisticChange: ExecutionChange?

    /// Creates one local mutation request.
    public init(
        operationId: String?,
        workoutId: String,
        body: OfflineOperationBody,
        createdAt: Date = Date(),
        deviceId: String? = nil,
        planWatermark: Int? = nil,
        optimisticWorkout: WorkoutDetail? = nil,
        optimisticChange: ExecutionChange? = nil
    ) {
        self.operationId = operationId
        self.workoutId = workoutId
        self.body = body
        self.createdAt = createdAt
        self.deviceId = deviceId
        self.planWatermark = planWatermark
        self.optimisticWorkout = optimisticWorkout
        self.optimisticChange = optimisticChange
    }
}

/// The optimistic session view for queued work.
///
/// Both the capture store (when it appends a mutation) and the model (when it merges an
/// authoritative snapshot with work that is still unacknowledged) build the view through these
/// pure helpers, so the local-first write path and the replay path cannot disagree.
public enum OfflineWorkoutProjection {
    /// A local row for an add-set the server has not assigned an id to yet.
    public static func localSet(for body: AddSetRequest, localSetId: Int) -> WorkoutSet {
        WorkoutSet(
            setId: localSetId,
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
            originDeviceId: body.originDeviceId
        )
    }

    /// A local row for a form rating the server has not acknowledged yet.
    public static func localForm(
        for body: FormRatingRequest,
        workoutId: String,
        localFormId: Int
    ) -> WorkoutForm {
        WorkoutForm(
            formId: localFormId,
            workoutId: workoutId,
            exerciseId: body.exerciseId,
            rating: body.rating,
            note: body.note
        )
    }

    /// Applies one queued operation's optimistic effect to a session snapshot.
    ///
    /// Operations for another workout, telemetry, finish, abandon and a start leave the snapshot
    /// alone: those are represented by the session itself rather than a set or form row.
    public static func applying(
        _ operation: OfflineOperation,
        to workout: WorkoutDetail
    ) -> WorkoutDetail {
        guard operation.workoutId == workout.workoutId else { return workout }
        switch operation.body {
        case .addSet(let body):
            guard let localSetId = operation.localSetId else { return workout }
            let set = localSet(for: body, localSetId: localSetId)
            var sets = (workout.sets ?? []).filter { $0.setId != localSetId }
            sets.append(set)
            return workout.replacingPreservingProvenance(sets: sets)
        case .updateSet(let body):
            guard var sets = workout.sets,
                  let index = sets.firstIndex(where: { $0.setId == body.setId }) else {
                return workout
            }
            sets[index] = sets[index].corrected(
                loadKg: body.loadKg,
                reps: body.reps,
                rir: body.rir,
                velocity: body.velocityMps
            )
            return workout.replacingPreservingProvenance(sets: sets)
        case .removeSet(let body):
            guard let sets = workout.sets,
                  sets.contains(where: { $0.setId == body.setId }) else { return workout }
            return workout.replacingPreservingProvenance(
                sets: sets.filter { $0.setId != body.setId }
            )
        case .rateForm(let body):
            let form = localForm(
                for: body,
                workoutId: workout.workoutId,
                localFormId: operation.localFormId ?? -1
            )
            var forms = (workout.forms ?? []).filter { $0.exerciseId != body.exerciseId }
            forms.append(form)
            return workout.replacingPreservingProvenance(forms: forms)
        case .start, .executionChange, .executionEvents, .completeWorkout, .abandon,
             .manualCompletion:
            return workout
        }
    }

    /// Applies every still-queued operation for the workout in capture order.
    ///
    /// The server's answer replaces only what the server has actually confirmed. Work that is
    /// still in the outbox (pending, failed or conflicted) stays visible optimistically until its
    /// own acknowledgement, retry or discard removes it.
    public static func applyingPending(
        _ operations: [OfflineOperation],
        to workout: WorkoutDetail
    ) -> WorkoutDetail {
        operations.reduce(workout) { current, operation in
            applying(operation, to: current)
        }
    }
}

public extension WorkoutDetail {
    /// Replaces sets or forms without dropping the session's watch provenance.
    ///
    /// `WorkoutDetail.replacing` rebuilds the value from the persisted fields only, which clears
    /// `ownerDeviceId`, `planRevision` and `lastActivityAt`. A correction or removal applied
    /// before the server confirms it must keep those fields, so this helper preserves them.
    func replacingPreservingProvenance(
        sets: [WorkoutSet]? = nil,
        forms: [WorkoutForm]? = nil
    ) -> WorkoutDetail {
        WorkoutDetail(
            workoutId: workoutId,
            prescriptionId: prescriptionId,
            forDate: forDate,
            sessionType: sessionType,
            status: status,
            plan: plan,
            sets: sets ?? self.sets,
            forms: forms ?? self.forms,
            elapsedSeconds: elapsedSeconds,
            sessionRpe: sessionRpe,
            startedAt: startedAt,
            ownerDeviceId: ownerDeviceId,
            planRevision: planRevision,
            lastActivityAt: lastActivityAt
        )
    }
}
