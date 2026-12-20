import Combine
import Foundation
import StrengthCore

/// AppModel-owned workout and surface transitions the offline capture coordinator drives.
///
/// #28 moves capture behavior and capture-backed published state to the coordinator, while
/// `AppModel` keeps the workout/plan/UI state it owns. The coordinator writes these hooks instead
/// of mirroring that state.
@MainActor
protocol OfflineCaptureCoordinatorHosting: AnyObject {
    /// The active workout owned by `AppModel`; the coordinator persists and restores it but does
    /// not publish it.
    var captureHostActiveWorkout: WorkoutDetail? { get set }

    /// Apply the AppModel-owned surfaces that follow the capture: active workout, cached plan
    /// preview and preserved pending mutations.
    func restoreCaptureBackedSurfaces(_ capture: OfflineCapture, quarantined: Bool)

    /// Refresh after an explicit recovery-conflict resolution, preserving the original flow.
    func refreshAfterOfflineRecovery() async
}

/// Sole AppModel-side owner of the offline capture store and capture-backed published state
/// (A1c #28).
///
/// The coordinator loads the capture synchronously in its initializer, performs every store read
/// and mutation for the phone capture graph, and publishes the capture mirror and its
/// error/status state. `AppModel` remains the `ObservableObject` facade for workout/plan state and
/// forwards to this coordinator for callers that do not observe it. `WatchHandoffInbox` remains
/// the deliberate second file writer at the WatchConnectivity boundary; phone code re-reads the
/// store before deciding from the outbox.
@MainActor
final class OfflineCaptureCoordinator: ObservableObject, CredentialCaptureBridging {
    /// The capture mirror as last loaded or written through this coordinator.
    @Published private(set) var capture: OfflineCapture?
    /// Why the last recovery read failed; nil while the capture is readable.
    @Published private(set) var recoveryError: OfflineCaptureStoreError?
    /// The capture is intact but the phone is locked, so its data-protection key is unavailable.
    /// This clears on the next activation, when the store can be read and migrated.
    @Published private(set) var storageLocked = false
    /// A capture persistence failure that was not recoverable locally.
    @Published private(set) var persistenceError: String?
    /// Why the last execution telemetry write could not be queued.
    @Published private(set) var telemetryError: String?
    /// The loaded capture and in-memory workout disagree and need the athlete's decision.
    @Published private(set) var recoveryConflict: OfflineRecoveryConflict?
    /// Whether the last authoritative read failed or unresolved offline work is waiting.
    @Published private(set) var isOffline = false
    /// Whether a drain pass is currently running.
    @Published private(set) var isSyncing = false
    /// The latest outbox replay or recovery message shown beside the pending work.
    @Published private(set) var syncError: String?
    /// Server set ids with a queued correction, so the row can say it is waiting to sync.
    @Published private(set) var pendingSetCorrections: Set<Int> = []

    /// A locked write left the active-workout snapshot in memory newer than the file. The next
    /// successful read must write this state instead of adopting the stale snapshot back.
    private var workoutWriteDeferred = false
    private let offlineStore: OfflineCaptureStore
    private let pairedStore: PairedStore
    /// The AppModel-owned workout and surface hooks; wired by `AppModel` after initialization.
    weak var host: (any OfflineCaptureCoordinatorHosting)?

    /// Creates the coordinator and loads the capture synchronously.
    ///
    /// The synchronous load preserves `AppModel.init`'s immediate `activeWorkout` and cached-plan
    /// preview state. `host` is assigned by `AppModel` after initialization because it supplies
    /// itself; tests can pass a fake directly.
    init(
        offlineStore: OfflineCaptureStore,
        pairedStore: PairedStore,
        host: (any OfflineCaptureCoordinatorHosting)? = nil
    ) {
        self.offlineStore = offlineStore
        self.pairedStore = pairedStore
        self.host = host
        do {
            capture = try offlineStore.load()
            recoveryError = nil
            storageLocked = false
        } catch OfflineCaptureStoreError.deviceLocked {
            // A background wake can create the model while the phone is locked. An older build
            // protected the file with the complete class, which cannot be opened in that state.
            // Nothing is wrong with the data, so this must not look like a corrupt file: the next
            // activation retries and migrates it.
            capture = nil
            recoveryError = nil
            storageLocked = true
        } catch let error as OfflineCaptureStoreError {
            capture = nil
            recoveryError = error
            storageLocked = false
        } catch {
            capture = nil
            recoveryError = .io(error.localizedDescription)
            storageLocked = false
        }
    }

    // MARK: Capture-backed reads

    /// The phone's queued operations in capture order.
    var pendingOperations: [OfflineOperation] { capture?.operations ?? [] }

    /// How many operations are waiting in the outbox.
    var pendingCount: Int { pendingOperations.count }

    /// Whether any queued operation needs replay or acknowledgement.
    var hasPendingCapture: Bool { !pendingOperations.isEmpty }

    /// Saved work the server has definitively refused or that can no longer replay.
    var hasUnresolvedWork: Bool {
        pendingOperations.contains {
            $0.state == .conflict || $0.state == .failed || $0.state == .expired
        }
    }

    /// Whether the durable capture contains work that must not be silently replaced.
    var hasCaptureWork: Bool { capture.map(captureContainsWork) ?? false }

    /// True when the capture belongs to a different server than the current pairing. Such work is
    /// kept, never replayed or uploaded automatically.
    var isQuarantined: Bool {
        guard let capture, captureContainsWork(capture),
              let owner = capture.serverId, let current = pairedStore.serverId,
              owner != current else { return false }
        return true
    }

    /// Whether the capture holds an unexpired server-issued plan that can start offline.
    var hasValidCachedPlan: Bool {
        guard let cached = capture?.cachedPlan else { return false }
        return !cached.isExpired
    }

    /// A cached plan whose start window has closed cannot sync; it is kept only to show and discard.
    var hasExpiredCachedPlan: Bool {
        guard let cached = capture?.cachedPlan else { return false }
        return cached.isExpired
    }

    /// Whether reading the capture failed and recovery needs the athlete's attention.
    var recoveryUnavailable: Bool { recoveryError != nil }

    /// The recovery failure message shown to the athlete.
    var recoveryMessage: String? { recoveryError?.errorDescription }

    /// Whether a finish is queued and still pending replay.
    var finishPending: Bool {
        pendingOperations.contains {
            $0.kind == .completeWorkout && $0.state == .pending
        }
    }

    /// Whether the offline banner should be shown: offline or with pending captured work.
    var captureActive: Bool { isOffline || hasPendingCapture }

    // MARK: Store ownership

    /// Re-reads the capture after another writer may have appended to the shared file. A read
    /// failure leaves the mirror alone for the ordinary recovery path to report.
    func reloadOfflineCaptureFromStore() {
        guard recoveryError == nil, recoveryConflict == nil else { return }
        if let snapshot = try? offlineStore.load() {
            capture = snapshot
        }
    }

    /// Loads the capture from disk, publishes it and returns it, or throws for the caller's
    /// recovery handling.
    func loadFromStore() throws -> OfflineCapture {
        let snapshot = try offlineStore.load()
        capture = snapshot
        return snapshot
    }

    /// The phone's outbox as the shared capture currently stores it. The background handoff inbox
    /// writes the same file without an `AppModel`, so a handoff callback must not trust a possibly
    /// stale in-memory mirror.
    func currentOutboxOperations() -> [OfflineOperation] {
        (try? offlineStore.load())?.operations ?? pendingOperations
    }

    /// Best-effort mirror refresh used after ignored writes; a failed read clears the mirror as the
    /// legacy assignments did.
    func refreshCaptureFromStore() {
        capture = try? offlineStore.load()
    }

    /// Clears the published mirror after a best-effort store write failed, preserving the legacy
    /// `offlineCapture = try? ...` assignment semantics. The durable file is untouched.
    func clearCaptureMirrorAfterFailedWrite() {
        capture = nil
    }

    /// Atomically applies several related changes to the capture and publishes the result.
    ///
    /// This is the store-private transaction seam used by the extracted coordinators; no other
    /// type holds the `OfflineCaptureStore`.
    func perform(_ body: (inout OfflineCapture) throws -> Void) throws -> OfflineCapture {
        try publish(offlineStore.perform(body))
    }

    /// Persists the active-workout snapshot for `AppModel`.
    func setActiveWorkout(_ workout: WorkoutDetail?) throws -> OfflineCapture { try publish(offlineStore.setActiveWorkout(workout)) }

    /// Persists the cached issued plan.
    func setCachedPlan(_ plan: CachedIssuedPlan?) throws -> OfflineCapture { try publish(offlineStore.setCachedPlan(plan)) }

    /// Keeps the catalogue beside the active workout after the start consumed the plan cache.
    func setActiveCatalogue(_ catalogue: LoadCatalogue?) throws -> OfflineCapture { try publish(offlineStore.setActiveCatalogue(catalogue)) }

    /// Persists optimistic execution changes independently of the operation queue.
    func setLocalExecutionChanges(_ changes: [ExecutionChange]) throws -> OfflineCapture { try publish(offlineStore.setLocalExecutionChanges(changes)) }

    /// Appends one operation, optionally with the optimistic workout it belongs to.
    func record(
        _ operation: OfflineOperation,
        activeWorkout: WorkoutDetail? = nil
    ) throws -> OfflineCapture {
        try publish(offlineStore.record(operation, activeWorkout: activeWorkout))
    }

    /// Appends a watch handoff operation and clears the active workout when the abandon matched.
    func appendHandoffOperation(
        _ operation: OfflineOperation,
        clearingActiveWorkoutFor workoutId: String
    ) throws -> OfflineCapture {
        try publish(offlineStore.appendHandoffOperation(
            operation, clearingActiveWorkoutFor: workoutId
        ))
    }

    /// The phone's one durable execution-mutation entry point.
    func recordMutation(_ mutation: OfflineMutation) throws -> OfflineCapture { try publish(offlineStore.recordMutation(mutation)) }

    /// Acknowledges one operation, optionally noting a removed set id or local-to-server mapping.
    func acknowledge(
        _ operationId: String,
        activeWorkout: WorkoutDetail?,
        notingRemovedSetId: Int? = nil,
        notingLocalSetMapping: (localSetId: Int, serverSetId: Int)? = nil
    ) throws -> OfflineCapture {
        try publish(offlineStore.acknowledge(
            operationId,
            activeWorkout: activeWorkout,
            notingRemovedSetId: notingRemovedSetId,
            notingLocalSetMapping: notingLocalSetMapping
        ))
    }

    /// Drops an acknowledged finish and clears the active workout in one write.
    func acknowledgeCompletion(_ operationId: String) throws -> OfflineCapture { try publish(offlineStore.acknowledgeCompletion(operationId)) }

    /// Records the server id for a watch event's local set identity and enriches queued
    /// unattempted completion events in the same write.
    func recordWatchSetMapping(localSetId: String, serverSetId: Int) {
        do {
            _ = try publish(offlineStore.recordWatchSetMapping(
                localSetId: localSetId, serverSetId: serverSetId
            ))
        } catch {
            persistenceError = message(for: error)
        }
    }

    /// Updates one operation's replay state and error details.
    func updateState(
        operationId: String,
        state: OfflineOperationState,
        error: String? = nil,
        status: Int? = nil,
        code: String? = nil,
        attemptedAt: Date? = nil,
        manualRecoveryVerified: Bool? = nil
    ) throws -> OfflineCapture {
        try publish(offlineStore.updateState(
            operationId: operationId,
            state: state,
            error: error,
            status: status,
            code: code,
            attemptedAt: attemptedAt,
            manualRecoveryVerified: manualRecoveryVerified
        ))
    }

    /// Marks one operation attempted before its first network send.
    func markAttempted(_ operationId: String) throws -> OfflineCapture { try publish(offlineStore.markAttempted(operationId)) }

    /// Claims the operation's current body and marks it attempted in one write.
    func claimForSend(_ operationId: String) throws -> ClaimedOfflineOperation {
        let claimed = try offlineStore.claimForSend(operationId)
        capture = claimed.capture
        return claimed
    }

    /// Cancels one unsent operation and removes it from the queue.
    func cancel(_ operationId: String) throws -> OfflineCapture { try publish(offlineStore.cancel(operationId)) }

    /// Removes one operation from the ledger.
    func remove(_ operationId: String) throws -> OfflineCapture { try publish(offlineStore.remove(operationId)) }

    /// Clears the capture, optionally keeping undelivered execution events for one workout.
    func clear(keepingExecutionEventsFor workoutId: String? = nil) throws -> OfflineCapture { try publish(offlineStore.clear(keepingExecutionEventsFor: workoutId)) }

    /// Mints the next phone-local negative set id.
    func nextLocalSetId() throws -> Int { try offlineStore.nextLocalSetId() }

    // MARK: Published state updates for AppModel callers

    /// Sets the offline banner state.
    func setOffline(_ value: Bool) { isOffline = value }

    /// Sets whether a drain pass is running.
    func setSyncing(_ value: Bool) { isSyncing = value }

    /// Sets the outbox/recovery message shown beside pending work.
    func setSyncError(_ message: String?) { syncError = message }

    /// Sets the capture persistence error message.
    func setPersistenceError(_ message: String?) { persistenceError = message }

    /// Sets why execution telemetry was not queued.
    func setTelemetryError(_ message: String?) { telemetryError = message }

    /// Sets the recovery read error.
    func setRecoveryError(_ error: OfflineCaptureStoreError?) { recoveryError = error }

    /// Marks a server set id as having a queued correction.
    func addPendingSetCorrection(_ setId: Int) { pendingSetCorrections.insert(setId) }

    /// Clears a server set id's queued-correction marker.
    func removePendingSetCorrection(_ setId: Int) { pendingSetCorrections.remove(setId) }

    /// Clears every queued-correction marker.
    func clearPendingSetCorrections() { pendingSetCorrections = [] }

    /// Clears capture-backed status after the whole capture was explicitly discarded.
    func resetStatusAfterExplicitDiscard() {
        recoveryError = nil
        persistenceError = nil
        recoveryConflict = nil
        telemetryError = nil
        syncError = nil
        isOffline = false
        pendingSetCorrections = []
    }

    /// Clears the offline banner and sync error once the queue is empty.
    func clearSyncStatusIfQueueEmpty() {
        guard !hasPendingCapture else { return }
        isOffline = false
        syncError = nil
    }

    // MARK: Recovery, persistence and ownership

    /// Persists the active workout owned by `AppModel` into the capture.
    func persistActiveWorkout() {
        guard let host else {
            assertionFailure("OfflineCaptureCoordinator must be wired to its host.")
            return
        }
        guard recoveryError == nil, recoveryConflict == nil else { return }
        guard host.captureHostActiveWorkout != nil
                || capture?.activeWorkout != nil
                || !(capture?.operations.isEmpty ?? true) else {
            return
        }
        do {
            capture = try offlineStore.setActiveWorkout(host.captureHostActiveWorkout)
            persistenceError = nil
            storageLocked = false
            workoutWriteDeferred = false
        } catch OfflineCaptureStoreError.deviceLocked {
            // Keep the in-memory workout: the next activation persists it once unlocked. A
            // transient lock is not a write failure the owner must resolve.
            storageLocked = true
            workoutWriteDeferred = true
        } catch let error as OfflineCaptureStoreError {
            persistenceError = error.errorDescription
        } catch {
            persistenceError = OfflineCaptureStoreError.io(
                error.localizedDescription
            ).errorDescription
        }
    }

    /// Retry a failed initial recovery read without replacing an authoritative in-memory workout.
    func retryOfflineRecovery() -> Bool {
        guard let host else {
            assertionFailure("OfflineCaptureCoordinator must be wired to its host.")
            return false
        }
        do {
            let recovered = try offlineStore.load()
            capture = recovered
            recoveryError = nil
            storageLocked = false
            if workoutWriteDeferred {
                // The lock stopped a start or finish from reaching the file. The in-memory
                // workout is newer than the recovered snapshot, so write it instead of adopting
                // the stale one (which would resurrect a workout finished while locked).
                workoutWriteDeferred = false
                recoveryConflict = nil
                persistActiveWorkout()
                return true
            }
            if host.captureHostActiveWorkout == nil {
                recoveryConflict = nil
                host.captureHostActiveWorkout = recovered.activeWorkout
                return true
            }
            if let currentID = host.captureHostActiveWorkout?.workoutId,
               let recoveredID = recovered.activeWorkout?.workoutId
                    ?? recovered.operations.first?.workoutId,
               currentID != recoveredID,
               !recovered.operations.isEmpty {
                recoveryConflict = OfflineRecoveryConflict(
                    currentWorkoutID: currentID,
                    recoveredWorkoutID: recoveredID,
                    pendingOperationCount: recovered.operations.count
                )
                return true
            }
            recoveryConflict = nil
            return true
        } catch OfflineCaptureStoreError.deviceLocked {
            storageLocked = true
            return false
        } catch let error as OfflineCaptureStoreError {
            recoveryError = error
            return false
        } catch {
            recoveryError = .io(error.localizedDescription)
            return false
        }
    }

    /// Resolve a loaded-capture/current-workout mismatch by discarding only the recovered capture.
    func keepCurrentWorkoutAndDiscardRecoveredWork() async -> Bool {
        guard let host, let current = host.captureHostActiveWorkout,
              recoveryConflict != nil else {
            return false
        }
        do {
            try offlineStore.clear()
        } catch let error as OfflineCaptureStoreError {
            persistenceError = error.errorDescription
            return false
        } catch {
            persistenceError = OfflineCaptureStoreError.io(
                error.localizedDescription
            ).errorDescription
            return false
        }
        do {
            capture = try offlineStore.load()
            recoveryConflict = nil
            recoveryError = nil
            telemetryError = nil
            host.captureHostActiveWorkout = current
            persistActiveWorkout()
            await host.refreshAfterOfflineRecovery()
            return persistenceError == nil
        } catch let error as OfflineCaptureStoreError {
            recoveryError = error
            return false
        } catch {
            recoveryError = .io(error.localizedDescription)
            return false
        }
    }

    /// Keep the recovered capture and make its workout the in-memory active workout.
    func useRecoveredWorkoutAfterConflict() -> Bool {
        guard let host, recoveryConflict != nil,
              let recovered = capture?.activeWorkout else {
            return false
        }
        host.captureHostActiveWorkout = recovered
        recoveryConflict = nil
        telemetryError = nil
        return true
    }

    /// Clears the capture after server-confirmed start/complete/abandon when recovery is healthy.
    ///
    /// - Parameter workoutId: when set, undelivered execution events for that workout survive the
    ///   clear so the server can still accept the late completion.
    func clearOfflineCaptureAfterServerCompletion(keepingExecutionEventsFor workoutId: String? = nil) {
        guard recoveryError == nil, recoveryConflict == nil else { return }
        do {
            try offlineStore.clear(keepingExecutionEventsFor: workoutId)
        } catch let error as OfflineCaptureStoreError {
            persistenceError = error.errorDescription
            return
        } catch {
            persistenceError = OfflineCaptureStoreError.io(
                error.localizedDescription
            ).errorDescription
            return
        }
        do {
            capture = try offlineStore.load()
            persistenceError = nil
        } catch let error as OfflineCaptureStoreError {
            recoveryError = error
        } catch {
            recoveryError = .io(error.localizedDescription)
        }
    }

    // MARK: Ownership and capture-backed surfaces

    /// Stamp the capture with its server/pairing identity while it is empty or unowned. Never
    /// overwrites work that belongs to another server or pairing.
    func stampCaptureOwner(serverId: String?, pairingDeviceId: String?) {
        guard let serverId, !serverId.isEmpty,
              let pairingDeviceId, !pairingDeviceId.isEmpty else { return }
        do {
            let snapshot = try offlineStore.load()
            let hasWork = captureContainsWork(snapshot)
            let shouldStamp: Bool
            if snapshot.serverId == nil {
                shouldStamp = true
            } else if snapshot.serverId == serverId {
                shouldStamp = snapshot.pairingDeviceId == nil
                    || (!hasWork && snapshot.pairingDeviceId != pairingDeviceId)
            } else {
                // Another server's work is quarantined; only an empty capture may switch owner.
                shouldStamp = !hasWork
            }
            guard shouldStamp,
                  snapshot.serverId != serverId
                    || snapshot.pairingDeviceId != pairingDeviceId else {
                return
            }
            capture = try offlineStore.perform { capture in
                capture.serverId = serverId
                capture.pairingDeviceId = pairingDeviceId
            }
        } catch {
            persistenceError = message(for: error)
        }
    }

    /// Rebuild the AppModel-owned surfaces from the preserved capture without touching disk.
    func restoreOfflineStateFromCapture() {
        do {
            let snapshot = try offlineStore.load()
            capture = snapshot
            host?.restoreCaptureBackedSurfaces(snapshot, quarantined: isQuarantined)
        } catch let error as OfflineCaptureStoreError {
            recoveryError = error
        } catch {
            recoveryError = .io(error.localizedDescription)
        }
    }

    /// Once preserved work has completely settled, let the current pairing own the now-empty
    /// capture so subsequent work uses the new pairing without a preserved-replay header.
    func adoptCurrentCaptureOwnerIfSettled(session: IOSSession?) {
        guard let session, let serverId = pairedStore.serverId,
              let snapshot = capture,
              snapshot.serverId == serverId,
              snapshot.pairingDeviceId != session.deviceID,
              snapshot.activeWorkout == nil,
              snapshot.operations.isEmpty,
              snapshot.cachedPlan == nil,
              (snapshot.localExecutionChanges ?? []).isEmpty else { return }
        do {
            capture = try offlineStore.perform { capture in
                capture.pairingDeviceId = session.deviceID
            }
        } catch {
            persistenceError = message(for: error)
        }
    }

    // MARK: Helpers

    /// Publishes the store's returned capture mirror and returns it to the caller.
    private func publish(_ updated: OfflineCapture) -> OfflineCapture {
        capture = updated
        return updated
    }

    /// Whether the capture contains work that must not be silently replaced.
    private func captureContainsWork(_ capture: OfflineCapture) -> Bool {
        capture.activeWorkout != nil
            || !capture.operations.isEmpty
            || capture.cachedPlan != nil
            || !(capture.localExecutionChanges ?? []).isEmpty
            || !(capture.removedServerSetIds ?? []).isEmpty
            || capture.lastCompletedWorkoutId != nil
    }

    /// The localized message for a store failure.
    private func message(for error: Error) -> String {
        if let localized = error as? LocalizedError,
           let description = localized.errorDescription {
            return description
        }
        return error.localizedDescription
    }
}
