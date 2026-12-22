import Combine
import Foundation
import StrengthCore

/// AppModel-owned state and actions the watch handoff coordinator drives (A1c #30).
///
/// The coordinator moves the durable watch-handoff receiver, the watch outbox helpers and the
/// watch push/reconciliation glue out of `AppModel`. `AppModel` keeps its published workout,
/// plan, health and session state and supplies these hooks instead of mirroring coordinator state.
@MainActor
protocol WatchHandoffCoordinatorHosting: AnyObject {
    /// The active workout owned by `AppModel`; held watch operations update it optimistically.
    var handoffHostActiveWorkout: WorkoutDetail? { get set }
    /// The global save lock owned by `AppModel`; a handoff is declined while a phone write runs.
    var handoffHostIsSaving: Bool { get }
    /// The issued plan preview currently displayed by `AppModel`, when one exists.
    var handoffHostIssuedPlan: IssuedPlanResponse? { get }
    /// The live session that scopes the watch status reconciliation request.
    var handoffHostSession: IOSSession? { get }

    /// Clear the issued preview once a held watch start has consumed its plan.
    func handoffHostConsumeIssuedPreview()
    /// Show or retry the workout Live Activity card after a held start creates the workout.
    func handoffHostEnsureWorkoutCard()
    /// Record a watch form rating in the AppModel-owned rating ledger and persist it.
    func handoffHostRecordWatchFormRating(exerciseId: String, rating: Int)
    /// Apply the AppModel-owned side effects of a held watch finish.
    func handoffHostFinishHeldWatchWorkout(
        _ workout: WorkoutDetail,
        body: CompleteWorkoutRequest
    ) async
    /// Apply the AppModel-owned session teardown of a held watch abandon.
    func handoffHostEndCurrentSession(workoutId: String) async
    /// Adopt the watch's exercise-visit and form-rating ledgers from a status heartbeat.
    func handoffHostObserveWatchStatus(
        visits: [ExerciseVisit]?,
        ratings: [ExerciseFormRating]?,
        pause: WorkoutPauseState?
    )
    /// Journal entries that still gate settlement for the current session, including preserved
    /// entries owned by the current server.
    var pendingMutations: [PendingMutation] { get }
    /// Push the current execution view and watch ledgers through `watchPairing`.
    func handoffHostPushExecution(workout: WorkoutDetail, removedSetIds: [Int]?) -> Bool
}

/// Durable watch handoff receiver, watch outbox helpers and watch push/reconciliation glue (A1c #30).
///
/// The phone outbox keeps the watch's original operation ids (idempotency keys), timestamps and
/// device provenance, and the watch receives its acknowledgement before any server round trip.
/// `AppModel` remains the `ObservableObject` facade and state host; this coordinator owns no
/// published state, so no view observes it. It holds no `OfflineCaptureStore`: every capture read
/// and write goes through `OfflineCaptureCoordinator`, whose `currentOutboxOperations` and
/// `reloadOfflineCaptureFromStore` remain the reload-before-decide seam shared with the
/// boundary-safe `WatchHandoffInbox` background writer. It is created by `AppModel`, never a
/// `.shared` singleton.
@MainActor
final class WatchHandoffCoordinator: ObservableObject {
    /// The plan a held watch start can show optimistically while the server is unreachable.
    private struct HandoffStartPlan {
        let issuedPlanId: String
        let forDate: String
        let sessionType: String
        let plan: PrescriptionPlan
    }

    private let client: IOSAPIClient
    private let offline: OfflineCaptureCoordinator
    private let watchPairing: WatchPairingCoordinator
    /// AppModel-owned state and action hooks; wired by `AppModel` after initialization.
    weak var host: (any WatchHandoffCoordinatorHosting)?

    /// Creates the coordinator with the shared client, capture owner and watch pairing.
    ///
    /// `host` is assigned by `AppModel` after initialization because it supplies itself; tests
    /// can pass a fake directly.
    init(
        client: IOSAPIClient,
        offline: OfflineCaptureCoordinator,
        watchPairing: WatchPairingCoordinator,
        host: (any WatchHandoffCoordinatorHosting)? = nil
    ) {
        self.client = client
        self.offline = offline
        self.watchPairing = watchPairing
        self.host = host
        watchPairing.onAttributionDropped = { [weak self] in
            self?.offline.setSyncError(
                "The set was saved as extra work: the plan slot it named no longer matches."
            )
        }
    }

    // MARK: Durable watch handoff

    /// Takes durable ownership of one verified watch handoff operation.
    ///
    /// The original operation id (idempotency key), timestamps and captured-device provenance are
    /// written to the phone's outbox unchanged; only the phone-local negative ids its own view
    /// needs are minted here. The append is local and returns before any server round trip, so the
    /// coordinator acknowledges the watch immediately and drains the outbox asynchronously.
    func holdHandoffOperation(
        _ operation: WatchHandoffOperation,
        watchDeviceID: String,
        refusal: ManualRecoveryRefusal? = nil
    ) async -> WatchPairingCoordinator.HeldReply {
        guard let host else {
            assertionFailure("WatchHandoffCoordinator must be wired to its host.")
            return .declined
        }
        guard watchPairing.link?.revoked != true,
              watchPairing.link?.deviceID == watchDeviceID else { return .declined }
        guard offline.recoveryError == nil, offline.recoveryConflict == nil else { return .declined }
        // A phone mutation is in flight. Declining makes the watch keep the operation and re-send;
        // holding now could let a finish or abandon clear the capture, or let this operation
        // overtake a write already on its way to the server.
        guard !host.handoffHostIsSaving else { return .declined }
        let deviceID = operation.deviceId ?? watchDeviceID
        guard let body = operation.decodedBody(stampingOriginDeviceId: deviceID) else {
            return .declined
        }
        do {
            if let refusal {
                // Only a start can arrive with a refusal; anything else is malformed.
                guard case .start(let start) = body else { return .declined }
                return try holdRefusedHandoffStart(
                    operation, body: start, deviceID: deviceID, refusal: refusal
                )
            }
            switch body {
            case .start(let start):
                return try holdHandoffStart(operation, body: start, deviceID: deviceID)
            case .addSet(let addSet):
                return try holdHandoffAddSet(
                    operation,
                    body: addSet.withOriginDeviceId(addSet.originDeviceId ?? deviceID),
                    deviceID: deviceID
                )
            case .executionEvents(let events):
                return try holdHandoffExecutionEvents(
                    operation, events: events, deviceID: deviceID
                )
            case .rateForm(let form):
                return try holdHandoffForm(operation, body: form, deviceID: deviceID)
            case .completeWorkout(let finish):
                return try await holdHandoffFinish(
                    operation, body: finish, deviceID: deviceID
                )
            case .updateSet(let update):
                return try holdHandoffUpdateSet(
                    operation, body: update, deviceID: deviceID
                )
            case .removeSet(let removal):
                return try holdHandoffRemoveSet(
                    operation, body: removal, deviceID: deviceID
                )
            case .abandon:
                return try await holdHandoffAbandon(operation, deviceID: deviceID)
            case .executionChange, .manualCompletion:
                // The watch ledger never hands over phone-authored work: a plan change is
                // the phone's, and a manual save is confirmed and sent by the phone alone.
                // An unexpected one is malformed and must not be appended.
                return .declined
            }
        } catch {
            offline.setSyncError(message(for: error))
            return .declined
        }
    }

    /// The durable outbox entry for one watch handoff, keeping the watch's operation id, timestamps
    /// and provenance. The verified envelope device id fills a nil operation device id.
    private func handoffEntry(
        _ operation: WatchHandoffOperation,
        deviceID: String,
        localSetId: Int? = nil,
        localFormId: Int? = nil
    ) -> OfflineOperation? {
        guard var entry = operation.outboxOperation(
            localSetId: localSetId,
            localFormId: localFormId,
            stampingOriginDeviceId: deviceID
        ) else { return nil }
        if entry.deviceId == nil { entry.deviceId = deviceID }
        return entry
    }

    /// Records that a held watch operation was already sent in a failed relay attempt.
    ///
    /// The server may have committed that request before its response was lost. Keeping the
    /// outbox entry attempted prevents replay from renumbering a colliding add-set, which would
    /// change the body under the same idempotency key and turn an idempotent replay into a
    /// conflict instead of the stored receipt.
    @discardableResult
    func markHandedOffOperationAttempted(_ operationId: String) -> Bool {
        // A start held as a manual-recovery conflict is already attempted; marking it
        // would return it to pending and clear the persisted refusal (issue #6).
        guard let operation = offline.currentOutboxOperations().first(where: {
            $0.operationId == operationId
        }) else { return true }
        // A definitive conflict (for example a refused start) is already terminal and must not
        // be moved back to pending. An already-attempted row is safe to replay unchanged.
        guard operation.state == .pending else { return true }
        if operation.attemptedAt != nil { return true }
        do {
            _ = try offline.markAttempted(operationId)
            return true
        } catch let error as OfflineCaptureStoreError {
            // The operation may already have been acknowledged or removed; that is not an error.
            if case .operationNotFound = error { return true }
            // A live storage failure must not be swallowed: an unattempted held row could later
            // be renumbered/re-stamped under the same key and turn an idempotent retry into a
            // conflict. Surface the failure beside the pending work and refuse to acknowledge
            // ownership to the watch; it must retain the exact operation for another delivery.
            offline.setSyncError(message(for: error))
            return false
        } catch {
            offline.setSyncError(message(for: error))
            return false
        }
    }

    /// Quarantines saved work that a watch handed over before its credential was revoked.
    ///
    /// The entries stay visible as conflicts so the athlete can inspect or discard them, but they
    /// are no longer replayable and will not be committed with this phone's credential. Removing
    /// them instead would drop the local set rows and active-workout overlays that earlier
    /// acknowledgements already promised the watch, leaving the phone view inconsistent.
    func quarantineWatchOperations(from deviceID: String) {
        guard !deviceID.isEmpty else { return }
        guard offline.currentOutboxOperations().contains(where: {
            $0.deviceId == deviceID && $0.state == .pending
        }) else { return }
        do {
            var quarantined = 0
            _ = try offline.perform { capture in
                for index in capture.operations.indices
                where capture.operations[index].deviceId == deviceID
                    && capture.operations[index].state == .pending {
                    capture.operations[index].state = .conflict
                    capture.operations[index].ackState = .conflict
                    capture.operations[index].lastError =
                        "The Apple Watch credential was revoked before this operation was sent."
                    capture.operations[index].lastErrorStatus = 403
                    capture.operations[index].lastErrorCode = "watch_revoked"
                    quarantined += 1
                }
            }
            if quarantined > 0 {
                offline.setSyncError("The Apple Watch credential was revoked; its unsent operations were stopped.")
            }
        } catch {
            offline.setSyncError(message(for: error))
        }
    }

    /// Holds a watch start the server definitively refused because its plan can no longer
    /// bind (issue #6), as a conflict carrying the refusal's code and status.
    ///
    /// The phone acknowledges held, so the watch removes its start and its later
    /// operations join this group on the phone; the drain gates them and Today derives
    /// the manual-save offer. The plan's session type and date are preserved on the entry
    /// before the optimistic session is cleared, exactly as a phone start refusal does.
    private func holdRefusedHandoffStart(
        _ operation: WatchHandoffOperation,
        body: StartWorkoutRequest,
        deviceID: String,
        refusal: ManualRecoveryRefusal
    ) throws -> WatchPairingCoordinator.HeldReply {
        guard let host else { return .declined }
        guard var entry = handoffEntry(operation, deviceID: deviceID) else {
            return .declined
        }
        if offline.currentOutboxOperations().contains(where: {
            $0.operationId == operation.operationId
        }) {
            return .held(nil)
        }
        if let current = host.handoffHostActiveWorkout,
           current.workoutId != operation.workoutId {
            // Another session is active on the phone; the group cannot join this outbox
            // beside it, so the refusal stays watch-side as it does today.
            return .declined
        }
        let cachedPlan = offline.capture?.cachedPlan.flatMap {
            $0.issuedPlanId == body.issuedPlanId ? $0 : nil
        }
        let activeWorkout = offline.capture?.activeWorkout.flatMap {
            $0.workoutId == operation.workoutId ? $0 : nil
        }
        let issuedPlan = host.handoffHostIssuedPlan.flatMap {
            $0.issuedPlanId == body.issuedPlanId
                && ($0.executionID == nil
                    || $0.executionID == (body.executionId ?? operation.workoutId))
                ? $0 : nil
        }
        entry.state = .conflict
        entry.ackState = .conflict
        entry.lastError = refusal.message
        entry.lastErrorStatus = refusal.status
        entry.lastErrorCode = refusal.code
        entry.manualRecoveryVerified = refusal.verified ? true : nil
        entry.manualRecoverySessionType = cachedPlan?.sessionType
            ?? activeWorkout?.sessionType ?? issuedPlan?.sessionType
        entry.manualRecoveryForDate = cachedPlan?.forDate
            ?? activeWorkout?.forDate ?? issuedPlan?.forDate
        entry.attemptedAt = Date()
        let held = entry
        _ = try offline.perform { capture in
            guard !capture.operations.contains(where: {
                $0.operationId == held.operationId
            }) else { return }
            if let current = capture.activeWorkout,
               current.workoutId != held.workoutId {
                throw OfflineCaptureStoreError.invalidOperation(
                    "Resolve queued work before switching to a different active workout."
                )
            }
            capture.operations.append(held)
            if capture.activeWorkout?.workoutId == held.workoutId {
                // Keep local set mappings until confirm/decline: the manual-save fold
                // uses them to apply corrections addressed by server set id.
                capture.activeWorkout = nil
            }
            if capture.cachedPlan?.issuedPlanId == body.issuedPlanId {
                capture.cachedPlan = nil
            }
        }
        if host.handoffHostActiveWorkout?.workoutId == operation.workoutId {
            host.handoffHostActiveWorkout = nil
        }
        if issuedPlan != nil {
            host.handoffHostConsumeIssuedPreview()
        }
        offline.setOffline(true)
        offline.setSyncError(refusal.message)
        return .held(nil)
    }

    /// Holds a watch start, showing the cached or issued plan when this phone has the same one.
    private func holdHandoffStart(
        _ operation: WatchHandoffOperation,
        body: StartWorkoutRequest,
        deviceID: String
    ) throws -> WatchPairingCoordinator.HeldReply {
        guard let host else { return .declined }
        guard let entry = handoffEntry(operation, deviceID: deviceID) else { return .declined }
        if let current = host.handoffHostActiveWorkout {
            guard current.workoutId == operation.workoutId else {
                // Another session is active on the phone. The watch keeps its start and retries
                // rather than having the phone's in-progress workout replaced.
                return .declined
            }
            _ = try offline.record(entry, activeWorkout: current)
            offline.setOffline(true)
            return .held(current)
        }
        guard let plan = handoffStartPlan(for: operation, body: body) else {
            // The watch started from a plan this phone does not have cached. The operation is still
            // owned durably; the replay binds the server's workout before later sets and finish.
            _ = try offline.record(entry)
            offline.setOffline(true)
            return .held(nil)
        }
        let workout = WorkoutDetail(
            workoutId: operation.workoutId,
            prescriptionId: plan.issuedPlanId,
            forDate: plan.forDate,
            sessionType: plan.sessionType,
            status: "in_progress",
            plan: plan.plan,
            sets: [],
            forms: [],
            elapsedSeconds: 0,
            sessionRpe: nil,
            startedAt: body.startedAt ?? operation.createdAt,
            ownerDeviceId: deviceID,
            planRevision: 0
        )
        _ = try offline.record(entry, activeWorkout: workout)
        host.handoffHostActiveWorkout = workout
        host.handoffHostConsumeIssuedPreview()
        offline.setOffline(true)
        host.handoffHostEnsureWorkoutCard()
        return .held(workout)
    }

    /// The plan that matches a watch start, from the phone's issued preview or its cached plan.
    private func handoffStartPlan(
        for operation: WatchHandoffOperation,
        body: StartWorkoutRequest
    ) -> HandoffStartPlan? {
        let executionID = body.executionId ?? operation.workoutId
        if let issued = host?.handoffHostIssuedPlan,
           issued.issuedPlanId == body.issuedPlanId,
           issued.executionID == nil || issued.executionID == executionID {
            return HandoffStartPlan(
                issuedPlanId: issued.issuedPlanId,
                forDate: issued.forDate,
                sessionType: issued.sessionType,
                plan: issued.plan
            )
        }
        if let cached = offline.capture?.cachedPlan,
           cached.issuedPlanId == body.issuedPlanId,
           cached.executionId == executionID {
            return HandoffStartPlan(
                issuedPlanId: cached.issuedPlanId,
                forDate: cached.forDate,
                sessionType: cached.sessionType,
                plan: cached.plan
            )
        }
        return nil
    }

    /// Holds a watch set, adding the phone-local negative row the UI renders before replay.
    private func holdHandoffAddSet(
        _ operation: WatchHandoffOperation,
        body: AddSetRequest,
        deviceID: String
    ) throws -> WatchPairingCoordinator.HeldReply {
        guard let host else { return .declined }
        let localSetId = try offline.nextLocalSetId()
        guard var entry = handoffEntry(
            operation, deviceID: deviceID, localSetId: localSetId
        ), case .addSet = entry.body else { return .declined }
        // Match the live relay: fill in the capturing watch device as origin only when
        // absent (#42 item 5).
        entry.body = .addSet(body.withOriginDeviceId(body.originDeviceId ?? deviceID))
        guard let workout = host.handoffHostActiveWorkout,
              workout.workoutId == operation.workoutId else {
            _ = try offline.record(entry)
            offline.setOffline(true)
            return .held(nil)
        }
        let localSet = WorkoutSet(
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
        let updated = handoffWorkout(workout, sets: (workout.sets ?? []) + [localSet])
        _ = try offline.record(entry, activeWorkout: updated)
        host.handoffHostActiveWorkout = updated
        offline.setOffline(true)
        return .held(updated)
    }

    /// Holds watch telemetry with the watch's original event ids and timestamps.
    private func holdHandoffExecutionEvents(
        _ operation: WatchHandoffOperation,
        events: [ExecutionEvent],
        deviceID: String
    ) throws -> WatchPairingCoordinator.HeldReply {
        guard !events.isEmpty else { return .held(nil) }
        guard let entry = handoffEntry(operation, deviceID: deviceID) else { return .declined }
        let enriched = events.map { event in
            guard let localSetId = event.localSetId else { return event }
            return event.attaching(
                setId: watchPairing.serverSetID(deviceId: deviceID, localSetId: localSetId)
            )
        }
        var queued = entry
        if case .executionEvents = queued.body {
            queued.body = .executionEvents(enriched)
        }
        _ = try offline.record(queued)
        offline.setTelemetryError(nil)
        offline.setOffline(true)
        return .held(nil)
    }

    /// Holds a watch form rating, updating the phone view's forms and rating ledger.
    private func holdHandoffForm(
        _ operation: WatchHandoffOperation,
        body: FormRatingRequest,
        deviceID: String
    ) throws -> WatchPairingCoordinator.HeldReply {
        guard let host else { return .declined }
        let localFormId = nextLocalFormId(in: host.handoffHostActiveWorkout)
        guard let entry = handoffEntry(
            operation, deviceID: deviceID, localFormId: localFormId
        ) else { return .declined }
        guard let workout = host.handoffHostActiveWorkout,
              workout.workoutId == operation.workoutId else {
            _ = try offline.record(entry)
            offline.setOffline(true)
            return .held(nil)
        }
        let localForm = WorkoutForm(
            formId: localFormId,
            workoutId: workout.workoutId,
            exerciseId: body.exerciseId,
            rating: body.rating,
            note: body.note
        )
        var forms = (workout.forms ?? []).filter { $0.exerciseId != body.exerciseId }
        forms.append(localForm)
        let updated = handoffWorkout(workout, forms: forms)
        _ = try offline.record(entry, activeWorkout: updated)
        host.handoffHostActiveWorkout = updated
        // The wrist captured the rating, so the phone keeps it as the watch's value and does not
        // later append a competing phone rating for the same exercise.
        host.handoffHostRecordWatchFormRating(
            exerciseId: body.exerciseId, rating: body.rating
        )
        offline.setOffline(true)
        return .held(updated)
    }

    /// Holds a watch finish, preserving the watch-owned Health and late-session behaviour of the
    /// live `holdFinish` path and remembering the completed workout id for late work.
    private func holdHandoffFinish(
        _ operation: WatchHandoffOperation,
        body: CompleteWorkoutRequest,
        deviceID: String
    ) async throws -> WatchPairingCoordinator.HeldReply {
        guard let host else { return .declined }
        guard let entry = handoffEntry(operation, deviceID: deviceID) else { return .declined }
        guard !offline.pendingOperations.contains(where: {
            $0.kind == .completeWorkout
                && $0.workoutId == operation.workoutId
                && $0.state == .pending
        }) else { return .declined }
        if let workout = host.handoffHostActiveWorkout,
           workout.workoutId == operation.workoutId {
            _ = try offline.record(entry, activeWorkout: workout)
            offline.setOffline(true)
            // The wrist finished the session, so it owns the Health record (D11); the phone must
            // not write a second one for the same completion when the end reached the watch.
            await host.handoffHostFinishHeldWatchWorkout(workout, body: body)
            return .held(workout)
        }
        // A start held without a plan has no optimistic active workout yet; the finish still
        // follows that queued start in FIFO order and the replay binds both. A start the
        // server definitively refused is held as a conflict (issue #6): the finish joins
        // its gated group so the manual-save summary includes the recorded end.
        let hasQueuedStart = offline.pendingOperations.contains {
            $0.kind == .start && $0.workoutId == operation.workoutId
                && ($0.state == .pending || $0.state == .conflict)
        }
        guard hasQueuedStart else { return .declined }
        _ = try offline.record(entry)
        offline.setOffline(true)
        return .held(nil)
    }

    /// Holds a watch correction, applying the corrected values to the matching phone row so the
    /// wrist's view stays visible while the phone owns the replay. A correction for a row this
    /// phone does not show is still owned durably and appended in FIFO order.
    private func holdHandoffUpdateSet(
        _ operation: WatchHandoffOperation,
        body: UpdateSetRequest,
        deviceID: String
    ) throws -> WatchPairingCoordinator.HeldReply {
        guard let host else { return .declined }
        guard let entry = handoffEntry(operation, deviceID: deviceID) else { return .declined }
        guard let workout = host.handoffHostActiveWorkout,
              workout.workoutId == operation.workoutId else {
            _ = try offline.record(entry)
            offline.setOffline(true)
            return .held(nil)
        }
        guard let sets = workout.sets,
              let index = sets.firstIndex(where: { $0.setId == body.setId }) else {
            _ = try offline.record(entry)
            offline.setOffline(true)
            return .held(workout)
        }
        var corrected = sets
        corrected[index] = sets[index].corrected(
            loadKg: body.loadKg,
            reps: body.reps,
            rir: body.rir,
            velocity: body.velocityMps
        )
        let updated = handoffWorkout(workout, sets: corrected)
        _ = try offline.record(entry, activeWorkout: updated)
        host.handoffHostActiveWorkout = updated
        // Match the phone's own queued correction so the row shows it as pending.
        offline.addPendingSetCorrection(body.setId)
        offline.setOffline(true)
        return .held(updated)
    }

    /// Holds a watch removal, dropping the row from the phone view at once.
    ///
    /// The removed server id is deliberately not recorded until the replay is acknowledged, so an
    /// uncommitted removal never tells the watch to drop a row the server still holds.
    private func holdHandoffRemoveSet(
        _ operation: WatchHandoffOperation,
        body: RemoveSetRequest,
        deviceID: String
    ) throws -> WatchPairingCoordinator.HeldReply {
        guard let host else { return .declined }
        guard let entry = handoffEntry(operation, deviceID: deviceID) else { return .declined }
        guard let workout = host.handoffHostActiveWorkout,
              workout.workoutId == operation.workoutId else {
            _ = try offline.record(entry)
            offline.setOffline(true)
            return .held(nil)
        }
        let sets = (workout.sets ?? []).filter { $0.setId != body.setId }
        let updated = handoffWorkout(workout, sets: sets)
        _ = try offline.record(entry, activeWorkout: updated)
        host.handoffHostActiveWorkout = updated
        offline.removePendingSetCorrection(body.setId)
        offline.setOffline(true)
        return .held(updated)
    }

    /// Holds a watch abandon, clearing the ended session from the phone view while keeping every
    /// earlier queued operation in FIFO order. The wrist owns the Health record for a session it
    /// ended, so the phone writes none (D11), and the abandon settles only when the replay reaches
    /// the server or finds the session already gone.
    private func holdHandoffAbandon(
        _ operation: WatchHandoffOperation,
        deviceID: String
    ) async throws -> WatchPairingCoordinator.HeldReply {
        guard let host else { return .declined }
        guard let entry = handoffEntry(operation, deviceID: deviceID) else { return .declined }
        let activeBefore = host.handoffHostActiveWorkout
        let endsCurrentSession = activeBefore == nil
            || activeBefore?.workoutId == operation.workoutId
        _ = try offline.appendHandoffOperation(
            entry, clearingActiveWorkoutFor: operation.workoutId
        )
        WorkoutLiveActivityController.shared.endWorkout(operation.workoutId)
        if endsCurrentSession {
            await host.handoffHostEndCurrentSession(workoutId: operation.workoutId)
        }
        offline.setOffline(true)
        return .held(nil)
    }

    /// A copy of an optimistic workout with replaced sets or forms, keeping the watch provenance
    /// (`ownerDeviceId`, `planRevision`, `lastActivityAt`) that `WorkoutDetail.replacing` drops.
    private func handoffWorkout(
        _ workout: WorkoutDetail,
        sets: [WorkoutSet]? = nil,
        forms: [WorkoutForm]? = nil
    ) -> WorkoutDetail {
        handoffWorkoutPreservingProvenance(workout, sets: sets, forms: forms)
    }

    /// The next phone-local negative form id, avoiding the active view and any queued form.
    private func nextLocalFormId(in workout: WorkoutDetail?) -> Int {
        var used = Set((workout?.forms ?? []).compactMap(\.formId).filter { $0 < 0 })
        used.formUnion(offline.pendingOperations.compactMap(\.localFormId).filter { $0 < 0 })
        var candidate = -1
        while used.contains(candidate) { candidate -= 1 }
        return candidate
    }

    // MARK: Watch status, reconciliation and push

    /// A synced watch has nothing left to send, so settle the window explicitly instead of
    /// leaving the finished session "pending" for the rest of the seven days.
    func settleWatchReconciliation(_ status: WatchWorkoutStatus) async {
        // The wrist's exercise visits gate this phone's start/end telemetry, so an exercise it
        // already closed is not recorded twice. Its rating is the value for that exercise; this
        // phone will not send another.
        host?.handoffHostObserveWatchStatus(
            visits: status.visits, ratings: status.ratings, pause: status.pause
        )
        guard let host,
              let session = host.handoffHostSession,
              let deviceID = watchPairing.watchDeviceID,
              status.pendingCount == 0,
              !status.hasUnresolvedConflicts else {
            return
        }
        // Settlement is proof of a server-committed finish for this exact workout. A missing
        // workout id (for example after dismissing the summary while a held finish is still on
        // the phone) is not proof and must not close the window.
        guard let workoutId = status.workoutId,
              status.finishAcknowledged else {
            return
        }
        let activeWorkout = host.handoffHostActiveWorkout
        // A still-running local workout for this id is not a committed finish yet. A dismissed
        // summary (activeWorkout is nil) or a newer workout must still be able to settle the
        // completed session's reconciliation window from the watch heartbeat.
        if let activeWorkout, activeWorkout.workoutId == workoutId,
           activeWorkout.status != "completed" {
            return
        }
        // The phone may still own the finish or related work in its outbox, and the mutation
        // journal may still be replaying or holding a conflict. Neither may be bypassed by a
        // watch that has already finished.
        let phoneOutbox = offline.currentOutboxOperations()
        guard !phoneOutbox.contains(where: { $0.workoutId == workoutId }) else { return }
        // Read the journal fresh; the coordinator's published mirror can lag an in-flight
        // journaled write that is already durable.
        let phoneJournal = client.pendingMutations(
            for: session, preservedServerId: watchPairing.serverId
        )
        let workoutPlanID = activeWorkout?.workoutId == workoutId
            ? activeWorkout?.prescriptionId : nil
        guard !phoneJournal.contains(where: { entry in
            entry.targetId == workoutId
                || (entry.kind == .startWorkout
                    && workoutPlanID != nil
                    && entry.targetId == workoutPlanID)
        }) else { return }
        _ = try? await client.reconcileDevice(
            workoutId: workoutId,
            deviceId: deviceID,
            session: session,
            idempotencyKey: UUID().uuidString.lowercased()
        )
    }

    /// The watch device whose events have not arrived, or nil when the phone can account for it.
    func pendingWatchDevices(for workoutId: String) -> [String]? {
        guard let deviceID = watchPairing.watchDeviceID,
              watchPairing.watchMayHavePendingWork(for: workoutId) else {
            return nil
        }
        return [deviceID]
    }

    /// Nudges the watch with the phone's plan and recorded sets after an edit or a logged set.
    /// Best effort and redundant by design: the watch also refreshes on foreground and on demand
    /// (contract §10.2), so a dropped payload costs one stale view, never a lost edit or set.
    @discardableResult
    func pushExecutionToWatch(addingRemovedSetIds: [Int] = []) -> Bool {
        guard let host, let workout = host.handoffHostActiveWorkout else { return false }
        var removed = Set(offline.capture?.removedServerSetIds ?? [])
        removed.formUnion(addingRemovedSetIds)
        return host.handoffHostPushExecution(
            workout: workout,
            removedSetIds: removed.isEmpty ? nil : removed.sorted()
        )
    }

    // MARK: Helpers

    /// The localized message for a store or API failure.
    private func message(for error: Error) -> String {
        if let localized = error as? LocalizedError,
           let description = localized.errorDescription {
            return description
        }
        return error.localizedDescription
    }
}
