import Combine
import Foundation
import StrengthCore

/// AppModel-owned state and actions the offline replay coordinator drives (A1c #31).
///
/// The coordinator applies one queued operation at a time and owns the success, conflict and
/// retry policy for that operation. `AppModel` keeps its published workout, plan, execution and
/// recovery state and supplies these hooks instead of mirroring coordinator state.
@MainActor
protocol OfflineReplayCoordinatorHosting: AnyObject {
    /// The active workout owned by `AppModel`; acknowledgements publish the server snapshot.
    var replayHostActiveWorkout: WorkoutDetail? { get set }
    /// The execution view owned by `AppModel`; an accepted plan change publishes here.
    var replayHostExecutionView: ExecutionView? { get set }
    /// Whether the next authoritative read keeps an in-progress workout.
    var replayHostWorkoutRefreshGrace: Bool { get set }
    /// The live session that scopes the replay request.
    var replayHostSession: IOSSession? { get }
    /// The stored paired device identity, used to tell watch-captured operations apart.
    var replayHostDeviceID: String? { get }
    /// The old phone pairing id sent while replaying preserved work under a new pairing.
    var replayHostPreservedCapturePairingID: String? { get }

    /// Publish an accepted execution change and its local row outcome, then log verification.
    func replayHostAcceptExecutionChange(_ execution: ExecutionView?, operationId: String)
    /// Apply the AppModel-owned authentication handling for a replay refusal.
    func replayHostHandle(_ error: Error)
    /// Clear the AppModel-owned presentation of a workout the server just completed.
    func replayHostFinishCompletedWorkout(workoutId: String)
    /// Clear the AppModel-owned session surfaces after a settled abandon.
    func replayHostEndCurrentSession(workoutId: String) async
    /// Mark one optimistic execution-change row rejected after a definitive refusal.
    func replayHostMarkLocalExecutionChange(operationId: String, state: String)
    /// Ask `AppModel` to schedule the serialized offline retry.
    func replayHostScheduleOfflineRetry()
}

/// Offline operation replay and failure/conflict semantics (A1c #31).
///
/// `AppModel` remains the `ObservableObject` facade and state host; this coordinator owns no
/// published state, so no view observes it. It holds no `OfflineCaptureStore`: every capture
/// read and write goes through `OfflineCaptureCoordinator`'s transaction seam. It is created by
/// `AppModel`, never a `.shared` singleton.
@MainActor
final class OfflineReplayCoordinator: ObservableObject {
    /// The renumbering plan for one never-attempted outgoing add-set.
    struct ReplayAddSetPlan {
        /// The operation carrying the body to send.
        let operation: OfflineOperation
        /// The set index the request will carry, when the body specified one.
        let setIndex: Int?
        /// True when the outbox body and the optimistic row must be updated before sending.
        let bodyChanged: Bool
    }

    private let client: IOSAPIClient
    private let offline: OfflineCaptureCoordinator
    private let mutations: PendingMutationCoordinator
    private let watchPairing: WatchPairingCoordinator
    private let watchHandoff: WatchHandoffCoordinator
    /// AppModel-owned state and action hooks; wired by `AppModel` after initialization.
    weak var host: (any OfflineReplayCoordinatorHosting)?

    /// Creates the coordinator with the shared client, capture, journal and watch collaborators.
    ///
    /// `host` is assigned by `AppModel` after initialization because it supplies itself; tests
    /// can pass a fake directly.
    init(
        client: IOSAPIClient,
        offline: OfflineCaptureCoordinator,
        mutations: PendingMutationCoordinator,
        watchPairing: WatchPairingCoordinator,
        watchHandoff: WatchHandoffCoordinator,
        host: (any OfflineReplayCoordinatorHosting)? = nil
    ) {
        self.client = client
        self.offline = offline
        self.mutations = mutations
        self.watchPairing = watchPairing
        self.watchHandoff = watchHandoff
        self.host = host
    }

    /// Whether an error means the write stays queued for replay rather than becoming a
    /// preserved conflict.
    ///
    /// Transport and decoding failures, a server-side 5xx, and the retryable 408/429
    /// answers are transient: none of them says the captured work is invalid, so the
    /// operation stays pending (issue #6 — a 408/429 start refusal must never become a
    /// manual-save offer or a conflict). A definitive 4xx answer is applied through the
    /// replay failure policy.
    static func shouldQueueOffline(_ error: Error) -> Bool {
        guard let api = error as? APIError else { return true }
        switch api {
        case .transport, .decoding:
            return true
        case .server(let status, _, _, _, _), .http(let status, _, _):
            return status >= 500 || status == 408 || status == 429
        default:
            return false
        }
    }

    /// Applies one outbox operation. Returns true when it completed the workout, so the caller
    /// must refresh and stop replaying.
    func applyOfflineOperation(
        _ operation: OfflineOperation, session: IOSSession
    ) async throws -> Bool {
        guard let host else {
            assertionFailure("OfflineReplayCoordinator must be wired to its host.")
            return false
        }
        let preservedPairing = host.replayHostPreservedCapturePairingID
        switch operation.body {
        case .start:
            // A start is handled before the server-active check above; reaching here means it
            // was already acknowledged and removed.
            _ = try offline.remove(operation.operationId)
            return false
        case .addSet(let body):
            let updated = try await client.addSet(
                workoutId: operation.workoutId,
                body: body,
                session: session,
                idempotencyKey: operation.operationId,
                journaling: false,
                preservedPairingDeviceId: preservedPairing
            )
            let mapping = resolveLocalSetMapping(
                operation: operation, body: body, updated: updated
            )
            try acknowledgeOperation(
                operation.operationId,
                with: updated,
                notingLocalSetMapping: mapping
            )
            if updated.attributionDropped != nil {
                mutations.setMutationError(
                    "The set was saved as extra work: the plan slot it named no longer matches."
                )
            }
            if let mapping, isWatchCapturedOperation(operation) {
                watchPairing.recordSetID(
                    deviceId: operation.deviceId,
                    localSetId: operation.operationId,
                    setId: mapping.serverSetId
                )
            }
            watchHandoff.pushExecutionToWatch()
            return false
        case .executionChange(let body):
            let response = try await client.recordExecutionChange(
                workoutId: operation.workoutId,
                body: body,
                session: session,
                idempotencyKey: operation.operationId,
                journaling: false,
                preservedPairingDeviceId: preservedPairing
            )
            host.replayHostAcceptExecutionChange(
                response.execution, operationId: operation.operationId
            )
            _ = try offline.acknowledge(
                operation.operationId, activeWorkout: nil
            )
            mutations.clearExecutionChangeRejection(forWorkoutID: operation.workoutId)
            mutations.setMutationError(nil)
            watchHandoff.pushExecutionToWatch()
            return false
        case .updateSet(let body):
            let updated = try await client.updateSet(
                workoutId: operation.workoutId,
                body: body,
                session: session,
                idempotencyKey: operation.operationId,
                journaling: false,
                preservedPairingDeviceId: preservedPairing
            )
            offline.removePendingSetCorrection(body.setId)
            try acknowledgeOperation(operation.operationId, with: updated)
            watchHandoff.pushExecutionToWatch()
            return false
        case .removeSet(let body):
            let updated = try await client.removeSet(
                workoutId: operation.workoutId,
                body: body,
                session: session,
                idempotencyKey: operation.operationId,
                journaling: false,
                preservedPairingDeviceId: preservedPairing
            )
            offline.removePendingSetCorrection(body.setId)
            try acknowledgeOperation(
                operation.operationId, with: updated, notingRemovedSetId: body.setId
            )
            // A union cannot express the deletion: the wrist drops the row only when told.
            _ = watchHandoff.pushExecutionToWatch(addingRemovedSetIds: [body.setId])
            return false
        case .executionEvents(let events):
            _ = try await client.submitExecutionEvents(
                workoutId: operation.workoutId,
                events: events,
                session: session,
                idempotencyKey: operation.operationId,
                preservedPairingDeviceId: preservedPairing
            )
            _ = try offline.remove(operation.operationId)
            return false
        case .rateForm(let body):
            let updated = try await client.rateForm(
                workoutId: operation.workoutId,
                body: body,
                session: session,
                idempotencyKey: operation.operationId,
                journaling: false,
                preservedPairingDeviceId: preservedPairing
            )
            try acknowledgeOperation(operation.operationId, with: updated)
            watchHandoff.pushExecutionToWatch()
            return false
        case .completeWorkout(let body):
            _ = try await client.completeWorkout(
                workoutId: operation.workoutId,
                body: body,
                session: session,
                idempotencyKey: operation.operationId,
                journaling: false,
                preservedPairingDeviceId: preservedPairing
            )
            _ = try offline.acknowledgeCompletion(operation.operationId)
            host.replayHostFinishCompletedWorkout(workoutId: operation.workoutId)
            WorkoutLiveActivityController.shared.endWorkout(operation.workoutId)
            let remaining = offline.pendingOperations
            // A stale held finish draining beside a newer active workout must not clear the
            // newer capture snapshot either (#42 item 6); acknowledgeCompletion already
            // id-guards its own clear, and the whole-capture clear needs the same guard.
            let captureActiveWorkoutId = offline.capture?.activeWorkout?.workoutId
            if remaining.isEmpty,
               captureActiveWorkoutId == nil || captureActiveWorkoutId == operation.workoutId {
                offline.clearOfflineCaptureAfterServerCompletion()
                // The clear removes the capture's last-completed identity; keep it so the watch
                // can still hand over late work for the session it just finished.
                mutations.rememberCompletedWorkout(operation.workoutId)
            }
            // A completion the finish owed is telemetry for a session the server has just
            // finished, and it is accepted late: that is not work needing attention, so the
            // replay carries on and sends it in this pass (review P2 follow-up).
            let onlyOwedTelemetry = !remaining.isEmpty && remaining.allSatisfy {
                $0.kind == .executionEvents && $0.workoutId == operation.workoutId
            }
            if !remaining.isEmpty, !onlyOwedTelemetry {
                offline.setSyncError("The workout finished on the server, but some local operations still need attention.")
            }
            return !onlyOwedTelemetry
        case .manualCompletion(let body):
            // The confirmed manual save (issue #6). The acknowledgement removes the one
            // operation and nothing else: a newer active workout is never cleared by a
            // receipt for the recovered session, and no second HealthKit write is owed —
            // the original finish, when there was one, already owned that decision.
            _ = try await client.manualRecovery(
                body: body,
                session: session,
                idempotencyKey: operation.operationId,
                preservedPairingDeviceId: preservedPairing
            )
            _ = try offline.remove(operation.operationId)
            if host.replayHostActiveWorkout?.workoutId == operation.workoutId {
                host.replayHostActiveWorkout = nil
            }
            mutations.setMutationError(nil)
            // Returning true makes the drain refresh and reload history, so the saved
            // manual workout appears where the athlete expects it.
            return true
        case .abandon:
            do {
                _ = try await client.abandonWorkout(
                    workoutId: operation.workoutId,
                    session: session,
                    idempotencyKey: operation.operationId,
                    journaling: false,
                    preservedPairingDeviceId: preservedPairing
                )
            } catch {
                // A discard of a session the server has already ended or no longer knows is
                // already satisfied; settling it avoids stranding a conflict the athlete can
                // never resolve.
                let alreadySatisfied: Bool
                if let api = error as? APIError {
                    alreadySatisfied = ["workout_not_active", "workout_not_found"]
                        .contains(api.code ?? "")
                } else {
                    alreadySatisfied = false
                }
                guard alreadySatisfied else { throw error }
            }
            try await settleAbandonedOperation(operation)
            return true
        }
    }

    /// Plans the set index for one replay add-set before its first send.
    ///
    /// The background handoff inbox appends watch add-sets without merging them against the
    /// phone's view, so a watch whose view was stale can hand over an index the phone already
    /// uses. The server refuses that collision with `set_index_conflict` (400
    /// `validation_failed`), which the outbox would otherwise preserve as a conflicting entry
    /// instead of applying the client's merge rule. The known indexes come from the fresh server
    /// snapshot, the optimistic rows in the phone view and the earlier queued add-sets that are
    /// committed first, all excluding this operation's own local row.
    ///
    /// Only never-attempted entries are renumbered: a previous attempt may already have a server
    /// receipt for its body, and changing that body under the same idempotency key would turn a
    /// lost response into an idempotency conflict. The assigned index is remembered by the
    /// caller for watch-captured sets so a duplicate handoff resend uses the identical body.
    ///
    /// Residual gap: a late set for a completed session has no server-active workout and no
    /// phone `activeWorkout` to read indexes from; if the server already holds a set at that
    /// exercise/index, its `set_index_conflict` is still preserved as a conflict as before.
    func planReplayAddSet(
        _ operation: OfflineOperation,
        serverWorkout: WorkoutDetail?,
        earlierAddSetIds: Set<String>
    ) -> ReplayAddSetPlan {
        guard case .addSet(let body) = operation.body, let originalIndex = body.setIndex else {
            return ReplayAddSetPlan(operation: operation, setIndex: nil, bodyChanged: false)
        }
        var existing: [(exerciseId: String, setIndex: Int)] = []
        if let serverWorkout, serverWorkout.workoutId == operation.workoutId {
            for set in serverWorkout.sets ?? [] {
                guard let setIndex = set.setIndex else { continue }
                existing.append((set.exerciseId, setIndex))
            }
        }
        if let active = host?.replayHostActiveWorkout, active.workoutId == operation.workoutId {
            for set in active.sets ?? [] {
                if let localSetId = operation.localSetId, set.setId == localSetId { continue }
                guard let setIndex = set.setIndex else { continue }
                existing.append((set.exerciseId, setIndex))
            }
        }
        for queued in offline.currentOutboxOperations()
        where earlierAddSetIds.contains(queued.operationId) {
            guard queued.workoutId == operation.workoutId,
                  case .addSet(let queuedBody) = queued.body,
                  let queuedIndex = queuedBody.setIndex else { continue }
            existing.append((queuedBody.exerciseId, queuedIndex))
        }
        let provisional = ProvisionalSet(
            deviceId: operation.deviceId ?? "watch",
            localSetId: operation.operationId,
            exerciseId: body.exerciseId,
            setIndex: originalIndex,
            planItemIndex: body.planItemIndex,
            performedAt: body.performedAt
        )
        let merged = SetMerge.renumber([provisional], existing: existing)
        guard let assigned = merged.first?.setIndex, assigned != originalIndex else {
            return ReplayAddSetPlan(
                operation: operation, setIndex: originalIndex, bodyChanged: false
            )
        }
        var updated = operation
        updated.body = .addSet(body.withSetIndex(assigned))
        return ReplayAddSetPlan(operation: updated, setIndex: assigned, bodyChanged: true)
    }

    /// Persists a renumbered replay add-set body and its optimistic local row in one write, so a
    /// kill cannot leave the outbox and the phone view disagreeing about the index.
    func persistReplayAddSet(
        _ plan: ReplayAddSetPlan,
        operation: OfflineOperation
    ) throws {
        guard case .addSet(let body) = plan.operation.body else { return }
        _ = try offline.perform { capture in
            guard let index = capture.operations.firstIndex(where: {
                $0.operationId == operation.operationId
            }) else {
                throw OfflineCaptureStoreError.operationNotFound(operation.operationId)
            }
            capture.operations[index].body = .addSet(body)
            if let localSetId = operation.localSetId,
               let current = capture.activeWorkout,
               current.workoutId == operation.workoutId,
               var sets = current.sets,
               let setIndex = sets.firstIndex(where: { $0.setId == localSetId }) {
                sets[setIndex] = sets[setIndex].renumbered(to: body.setIndex)
                capture.activeWorkout = handoffWorkoutPreservingProvenance(current, sets: sets)
            }
        }
        guard let host else {
            assertionFailure("OfflineReplayCoordinator must be wired to its host.")
            return
        }
        if let localSetId = operation.localSetId,
           let current = host.replayHostActiveWorkout,
           current.workoutId == operation.workoutId,
           var sets = current.sets,
           let setIndex = sets.firstIndex(where: { $0.setId == localSetId }) {
            sets[setIndex] = sets[setIndex].renumbered(to: body.setIndex)
            host.replayHostActiveWorkout = handoffWorkoutPreservingProvenance(current, sets: sets)
        }
    }

    /// Attaches known server set ids to a queued telemetry batch before it is claimed and sent.
    ///
    /// The batch's operation id stays the idempotency key; only an unattempted body is changed, so
    /// a retry can never reuse a key with a different body. Returns the operation whose body the
    /// caller should send.
    func enrichQueuedExecutionEvents(_ operation: OfflineOperation) throws -> OfflineOperation {
        guard operation.attemptedAt == nil,
              case .executionEvents(let events) = operation.body else { return operation }
        let deviceId = operation.deviceId ?? host?.replayHostDeviceID ?? ""
        let enriched = events.map { event in
            guard let localSetId = event.localSetId else { return event }
            return event.attaching(
                setId: watchPairing.serverSetID(deviceId: deviceId, localSetId: localSetId)
            )
        }
        guard enriched != events else { return operation }
        var updated = operation
        updated.body = .executionEvents(enriched)
        _ = try offline.perform { capture in
            guard let index = capture.operations.firstIndex(where: {
                $0.operationId == operation.operationId
            }), capture.operations[index].attemptedAt == nil else { return }
            capture.operations[index].body = .executionEvents(enriched)
        }
        return updated
    }

    /// True when the outbox entry was captured by the paired watch rather than this phone. Only
    /// watch-captured sets need their replayed index remembered for a duplicate handoff resend;
    /// phone-authored sets use the phone's own keys.
    func isWatchCapturedOperation(_ operation: OfflineOperation) -> Bool {
        var phoneIDs: Set<String> = []
        if let sessionDeviceID = host?.replayHostSession?.deviceID { phoneIDs.insert(sessionDeviceID) }
        if let storedDeviceID = host?.replayHostDeviceID { phoneIDs.insert(storedDeviceID) }
        if let preservedPairing = offline.capture?.pairingDeviceId {
            phoneIDs.insert(preservedPairing)
        }
        guard !phoneIDs.isEmpty, let operationDeviceID = operation.deviceId else {
            return true
        }
        return !phoneIDs.contains(operationDeviceID)
    }

    /// Applies the replay policy for one failed operation. Returns true when replay must stop.
    func handleReplayFailure(
        _ error: Error, operation: OfflineOperation
    ) -> Bool {
        if let api = error as? APIError, api.isAuthenticationFailure {
            // Credential death is not a conflict in the captured work. Keep the operation
            // pending so the preserved-replay pass after re-pairing retries it exactly once,
            // report the credential failure, and stop this pass before sending more.
            let reason = api.errorDescription ?? message(for: error)
            _ = try? offline.updateState(
                operationId: operation.operationId,
                state: .pending,
                error: reason,
                status: api.statusCode,
                code: api.code
            )
            offline.refreshCaptureFromStore()
            offline.setSyncError(reason)
            host?.replayHostHandle(error)
            return true
        }
        if let api = error as? APIError, api.isPermissionFailure {
            // A 403 permission refusal says nothing about the captured work's validity:
            // keep the operation pending for the replay after permission is restored,
            // exactly like credential death but without invalidating the credential.
            let reason = api.errorDescription ?? message(for: error)
            _ = try? offline.updateState(
                operationId: operation.operationId,
                state: .pending,
                error: reason,
                status: api.statusCode,
                code: api.code
            )
            offline.refreshCaptureFromStore()
            offline.setSyncError(reason)
            return true
        }
        if error is APIError, !Self.shouldQueueOffline(error) {
            let api = error as? APIError
            let reason = replayFailureMessage(for: operation, error: error)
            let state: OfflineOperationState = operation.kind == .rateForm
                ? .failed : .conflict
            do {
                // Persist the refusal's status and code beside its message: the
                // manual-save offer and the conflict surfaces read them after a relaunch
                // (issue #6).
                _ = try offline.updateState(
                    operationId: operation.operationId,
                    state: state,
                    error: reason,
                    status: api?.statusCode,
                    code: api?.code
                )
            } catch {
                offline.clearCaptureMirrorAfterFailedWrite()
            }
            if operation.kind == .executionChange {
                host?.replayHostMarkLocalExecutionChange(
                    operationId: operation.operationId, state: "rejected"
                )
                mutations.rejectExecutionChange(
                    workoutID: operation.workoutId,
                    message: api?.errorDescription ?? reason
                )
            }
            offline.setSyncError(reason)
            mutations.setMutationError(reason)
            // Keep going: a definitive refusal for one entry says nothing about the next one, and
            // an idempotency conflict in particular is local to its own key.
            return false
        }
        let api = error as? APIError
        _ = try? offline.updateState(
            operationId: operation.operationId,
            state: .pending,
            error: message(for: error),
            status: api?.statusCode,
            code: api?.code
        )
        offline.refreshCaptureFromStore()
        offline.setOffline(true)
        offline.setSyncError(message(for: error))
        host?.replayHostScheduleOfflineRetry()
        return true
    }

    /// Publishes an acknowledged snapshot, keeping the session active only while it is live.
    ///
    /// A late write can arrive after the phone finished. Assigning that completed workout back to
    /// `activeWorkout` would reopen a finished session on screen, so only an in-progress answer
    /// becomes the active workout (plan §22.5, review Finding 1).
    private func acknowledgeOperation(
        _ operationId: String,
        with updated: WorkoutDetail,
        notingRemovedSetId: Int? = nil,
        notingLocalSetMapping: (localSetId: Int, serverSetId: Int)? = nil
    ) throws {
        guard let host else {
            assertionFailure("OfflineReplayCoordinator must be wired to its host.")
            return
        }
        let pendingAbandon = offline.currentOutboxOperations().contains {
            $0.kind == .abandon && $0.workoutId == updated.workoutId
        }
        let keepActive = updated.status == "in_progress" && !pendingAbandon
        let capture = try offline.acknowledge(
            operationId,
            activeWorkout: keepActive ? updated : nil,
            notingRemovedSetId: notingRemovedSetId,
            notingLocalSetMapping: notingLocalSetMapping
        )
        let abandoned = capture.operations.contains {
            $0.kind == .abandon && $0.workoutId == updated.workoutId
        }
        let live = updated.status == "in_progress" && !abandoned && !pendingAbandon
        if live {
            // The server confirms only the operation it just answered. Work still queued for the
            // same session stays visible optimistically until its own acknowledgement, retry or
            // discard removes it.
            let projected = OfflineWorkoutProjection.applyingPending(
                capture.operations, to: updated
            )
            _ = try offline.setActiveWorkout(projected)
            host.replayHostActiveWorkout = projected
            host.replayHostWorkoutRefreshGrace = true
        } else {
            if host.replayHostActiveWorkout?.workoutId == updated.workoutId {
                host.replayHostActiveWorkout = nil
            }
        }
    }

    /// Resolves the server set one acknowledged add-set created and pairs it with the
    /// phone-local id, so a later correction targets that exact set.
    private func resolveLocalSetMapping(
        operation: OfflineOperation,
        body: AddSetRequest,
        updated: WorkoutDetail
    ) -> (localSetId: Int, serverSetId: Int)? {
        guard let localSetId = operation.localSetId else { return nil }
        let known = Set((host?.replayHostActiveWorkout?.sets ?? []).compactMap(\.setId).filter { $0 > 0 })
        let mapped = Set((offline.capture?.localSetMappings ?? [:]).values)
        guard let serverSetId = AddSetTargetResolver.serverSetID(
            for: body,
            originDeviceId: operation.deviceId ?? body.originDeviceId,
            in: updated,
            knownServerSetIDs: known,
            mappedSetIDs: mapped
        ) else { return nil }
        return (localSetId, serverSetId)
    }

    /// Applies the local aftermath of an abandon the server accepted or no longer needs.
    ///
    /// The abandon entry and the ended session snapshot leave the capture while every earlier
    /// pending operation stays queued; only the ended workout clears. The Live Activity, consumed
    /// plan state, pending correction marks and rest timer follow the session out, and the watch
    /// owns the Health record for a session it ended (D11).
    func settleAbandonedOperation(_ operation: OfflineOperation) async throws {
        guard let host else {
            assertionFailure("OfflineReplayCoordinator must be wired to its host.")
            return
        }
        let activeBefore = host.replayHostActiveWorkout
        let endsCurrentSession = activeBefore == nil
            || activeBefore?.workoutId == operation.workoutId
        _ = try offline.perform { capture in
            capture.operations.removeAll { $0.operationId == operation.operationId }
            if capture.activeWorkout?.workoutId == operation.workoutId {
                capture.activeWorkout = nil
                capture.removedServerSetIds = nil
                capture.localSetMappings = nil
            }
        }
        WorkoutLiveActivityController.shared.endWorkout(operation.workoutId)
        guard endsCurrentSession else { return }
        await host.replayHostEndCurrentSession(workoutId: operation.workoutId)
    }

    /// The user-facing message for a definitive replay refusal of one operation kind.
    private func replayFailureMessage(for operation: OfflineOperation, error: Error) -> String {
        if let api = error as? APIError {
            let code = api.code ?? ""
            switch operation.kind {
            case .updateSet:
                if code == "late_event_rejected" {
                    return "This correction was not sent: the server preserved it for audit and refused to change a removed set. It will not be retried."
                }
                if code == "reconciliation_window_closed" {
                    return "This correction was not sent: the reconciliation window has closed. The server preserved it for audit; it will not be retried."
                }
            case .removeSet:
                if code == "reconciliation_window_closed" {
                    return "This removal was not sent: the reconciliation window has closed. The server preserved it for audit; it will not be retried."
                }
                if code == "late_event_rejected" {
                    return "This removal was not sent: the server preserved the event for audit and refused the change."
                }
            default:
                break
            }
        }
        return message(for: error)
    }

    /// The localized message for a replay failure.
    private func message(for error: Error) -> String {
        if let localized = error as? LocalizedError,
           let description = localized.errorDescription {
            return description
        }
        return error.localizedDescription
    }
}

private extension WorkoutSet {
    /// A copy with a different set index, keeping identity, load, velocity and provenance.
    func renumbered(to setIndex: Int?) -> WorkoutSet {
        WorkoutSet(
            setId: setId,
            exerciseId: exerciseId,
            setIndex: setIndex,
            planItemIndex: planItemIndex,
            loadKg: loadKg,
            reps: reps,
            rir: rir,
            velocity: velocity,
            source: source,
            repsDetail: repsDetail,
            repSummary: repSummary,
            substitutesPlanItemIndex: substitutesPlanItemIndex,
            originDeviceId: originDeviceId
        )
    }
}
