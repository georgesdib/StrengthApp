import Foundation
import StrengthCore
import WatchConnectivity

/// Rejection codes the phone sends with a `rejected` acknowledgement when the refusal is not the
/// server's own error. The watch keeps a rejected operation as unsent and surfaces the code.
enum WatchHandoffRejectionCode {
    /// The operation body could not be decoded or does not belong to the durable handoff.
    static let invalidOperation = "invalid_handoff_operation"
    /// The operation kind has no replayable watch-authored handoff representation.
    static let unsupportedOperation = "unsupported_handoff_operation"
}

/// Builds and size-caps the phone's per-operation durable-handoff acknowledgements.
///
/// The acknowledgement is the only thing the watch removes an operation on, so its outcome must
/// always fit one user-info transfer: there is no file fallback for an ack (OFFLINE-EXECUTION-
/// RELIABILITY §5.2, D-R4).
enum WatchHandoffAckFactory {
    /// Maps one live-relay result onto the durable-handoff acknowledgement.
    ///
    /// A held result is accepted ownership with no body; an immediate commit carries the
    /// server's `WorkoutDetail` when it is small enough; a retryable failure becomes `.retry`;
    /// every other refusal becomes `.rejected` with the server's code and message.
    static func ack(
        for response: WatchRelayResponse,
        operation: WatchHandoffOperation
    ) -> WatchHandoffAck {
        if response.ok {
            if response.held == true {
                return acceptedHeld(operation.operationId)
            }
            return acceptedCommitted(
                operation.operationId,
                result: committedResult(response.payload, for: operation)
            )
        }
        if response.retryable == true {
            return retry(operation.operationId, message: response.errorMessage)
        }
        return rejected(
            operation.operationId,
            code: response.errorCode,
            status: response.errorStatus,
            fields: response.errorFields,
            details: response.errorDetails,
            message: response.errorMessage
        )
    }

    /// An acceptance where the phone owns the operation in its outbox instead of committing it now.
    static func acceptedHeld(_ operationId: String) -> WatchHandoffAck {
        WatchHandoffAck(operationId: operationId, status: .accepted, held: true)
    }

    /// An acceptance where the server has already committed the operation.
    static func acceptedCommitted(
        _ operationId: String,
        result: Data? = nil
    ) -> WatchHandoffAck {
        WatchHandoffAck(
            operationId: operationId,
            status: .accepted,
            held: false,
            result: result
        )
    }

    /// A transient refusal: the watch keeps the operation and sends it again.
    static func retry(_ operationId: String, message: String?) -> WatchHandoffAck {
        WatchHandoffAck(
            operationId: operationId,
            status: .retry,
            errorMessage: message
        )
    }

    /// A definitive refusal: the watch preserves the operation as unsent with its code and message.
    static func rejected(
        _ operationId: String,
        code: String?,
        status: Int? = nil,
        fields: [String: String]? = nil,
        details: [String: JSONValue]? = nil,
        message: String?
    ) -> WatchHandoffAck {
        WatchHandoffAck(
            operationId: operationId,
            status: .rejected,
            errorCode: code,
            errorStatus: status,
            errorFields: fields,
            errorDetails: details,
            errorMessage: message
        )
    }

    /// The user-info dictionary for an acknowledgement, capped so a large committed body can never
    /// produce an oversized transfer. An accepted ack drops its result first; the watch keeps its
    /// optimistic view and learns the committed rows on its next reconcile.
    static func message(for ack: WatchHandoffAck) -> [String: Any]? {
        var candidate = ack
        if candidate.result != nil,
           let data = try? JSONEncoder().encode(candidate),
           data.count > WatchHandoffProtocol.maximumAckResultBytes {
            candidate = candidate.withoutResult()
        }
        if let data = try? JSONEncoder().encode(candidate),
           data.count > WatchHandoffProtocol.maximumUserInfoBytes / 2 {
            if let errorMessage = candidate.errorMessage, errorMessage.count > 512 {
                candidate = candidate.withErrorMessage(String(errorMessage.prefix(512)))
            }
            // Details and fields are useful fidelity but must never make the ack too large to
            // deliver. Status, code and message travel first. Drop field messages before details:
            // a finish conflict's small details carry the server status that decides commitment.
            if candidate.errorFields != nil,
               let data = try? JSONEncoder().encode(candidate),
               data.count > WatchHandoffProtocol.maximumUserInfoBytes / 2 {
                candidate = candidate.withoutErrorFields()
            }
            if candidate.errorDetails != nil,
               let data = try? JSONEncoder().encode(candidate),
               data.count > WatchHandoffProtocol.maximumUserInfoBytes / 2 {
                candidate = candidate.withoutErrorDetails()
            }
        }
        return candidate.message
    }

    /// The committed body that may travel inside an accepted ack, or nil when the operation has no
    /// `WorkoutDetail` result or the body is larger than the acknowledgement cap.
    private static func committedResult(
        _ payload: Data?,
        for operation: WatchHandoffOperation
    ) -> Data? {
        guard carriesWorkoutDetail(operation.operation), let payload else { return nil }
        return payload.count <= WatchHandoffProtocol.maximumAckResultBytes ? payload : nil
    }

    /// True for the relay operations whose server response is a `WorkoutDetail`. Execution events
    /// return an event acknowledgement, so it is never stuffed into the ack's result field.
    private static func carriesWorkoutDetail(_ operation: WatchRelayOperation) -> Bool {
        switch operation {
        case .start, .addSet, .updateSet, .removeSet, .finish, .abandon, .rateForm:
            return true
        case .bootstrap, .today, .executionEvents:
            return false
        }
    }
}

private extension WatchHandoffAck {
    /// A copy without the committed result body, keeping the outcome and metadata.
    func withoutResult() -> WatchHandoffAck {
        WatchHandoffAck(
            operationId: operationId,
            status: status,
            held: held,
            errorCode: errorCode,
            errorStatus: errorStatus,
            errorFields: errorFields,
            errorDetails: errorDetails,
            errorMessage: errorMessage,
            result: nil,
            acknowledgedAt: acknowledgedAt,
            version: version
        )
    }

    /// A copy with a shorter error message, keeping every other field.
    func withErrorMessage(_ message: String) -> WatchHandoffAck {
        WatchHandoffAck(
            operationId: operationId,
            status: status,
            held: held,
            errorCode: errorCode,
            errorStatus: errorStatus,
            errorFields: errorFields,
            errorDetails: errorDetails,
            errorMessage: message,
            result: result,
            acknowledgedAt: acknowledgedAt,
            version: version
        )
    }

    /// A copy without structured details, keeping status, code and fields.
    func withoutErrorDetails() -> WatchHandoffAck {
        WatchHandoffAck(
            operationId: operationId,
            status: status,
            held: held,
            errorCode: errorCode,
            errorStatus: errorStatus,
            errorFields: errorFields,
            errorDetails: nil,
            errorMessage: errorMessage,
            result: result,
            acknowledgedAt: acknowledgedAt,
            version: version
        )
    }

    /// A copy without field-level validation messages, keeping status, code and details.
    func withoutErrorFields() -> WatchHandoffAck {
        WatchHandoffAck(
            operationId: operationId,
            status: status,
            held: held,
            errorCode: errorCode,
            errorStatus: errorStatus,
            errorFields: nil,
            errorDetails: errorDetails,
            errorMessage: errorMessage,
            result: result,
            acknowledgedAt: acknowledgedAt,
            version: version
        )
    }
}

// MARK: - Shared handoff ledger helpers

/// A copy of an optimistic handoff workout with replaced sets or forms that keeps the watch
/// provenance (`ownerDeviceId`, `planRevision`, `lastActivityAt`) that `WorkoutDetail.replacing`
/// drops. Corrections and removals applied before the server confirms them must retain the
/// provenance of the session the watch started.
func handoffWorkoutPreservingProvenance(
    _ workout: WorkoutDetail,
    sets: [WorkoutSet]? = nil,
    forms: [WorkoutForm]? = nil
) -> WorkoutDetail {
    WorkoutDetail(
        workoutId: workout.workoutId,
        prescriptionId: workout.prescriptionId,
        forDate: workout.forDate,
        sessionType: workout.sessionType,
        status: workout.status,
        plan: workout.plan,
        sets: sets ?? workout.sets,
        forms: forms ?? workout.forms,
        elapsedSeconds: workout.elapsedSeconds,
        sessionRpe: workout.sessionRpe,
        startedAt: workout.startedAt,
        ownerDeviceId: workout.ownerDeviceId,
        planRevision: workout.planRevision,
        lastActivityAt: workout.lastActivityAt
    )
}

/// Boundary-safe durable receiver for watch handoff deliveries (OFFLINE-EXECUTION-RELIABILITY
/// §5.2, D-R2/D-R4).
///
/// WatchConnectivity can wake the phone in the background for a queued `transferUserInfo` or
/// `transferFile` before SwiftUI creates an `AppModel`. This inbox is wired at the session
/// boundary (`WatchBackgroundBridge.start`), validates the current watch link from `PairedStore`,
/// appends each operation to the phone's `OfflineCaptureStore` with the watch's original key and
/// provenance, and acknowledges durable ownership. It does not touch a UI or call the server: the
/// next `AppModel` launch drains the same outbox through the ordinary relay and replay path.
@MainActor
final class WatchHandoffInbox {
    /// The process-wide inbox bound to the shared capture, pairing store and live WatchConnectivity
    /// session. `WatchBackgroundBridge` touches it at launch so a background wake has a receiver.
    static let shared = WatchHandoffInbox(
        store: PairedStore(),
        captureStore: OfflineCaptureStore(),
        connectivity: LiveWatchConnectivitySession.shared
    )

    private let store: PairedStore
    private let captureStore: OfflineCaptureStore
    private let connectivity: WatchConnectivitySession
    private let now: () -> Date
    private let defaults: UserDefaults

    /// Creates an inbox over the given stores and acknowledgement transport. Tests inject their
    /// own capture file, pairing defaults and fake connectivity.
    init(
        store: PairedStore,
        captureStore: OfflineCaptureStore,
        connectivity: WatchConnectivitySession,
        defaults: UserDefaults = .standard,
        now: @escaping () -> Date = Date.init
    ) {
        self.store = store
        self.captureStore = captureStore
        self.connectivity = connectivity
        self.defaults = defaults
        self.now = now
    }

    /// Handles one queued user-info delivery. Non-handoff messages are ignored; the rest mirror and
    /// the coordinator own those channels.
    func handleUserInfo(_ userInfo: [String: Any]) {
        guard (userInfo["kind"] as? String) == WatchHandoffProtocol.Kind.operation,
              let envelope = WatchHandoffEnvelope.decodeMessage(userInfo) else {
            return
        }
        receive(envelope)
    }

    /// Handles one queued file delivery holding an ordered handoff batch.
    func handleFile(_ fileURL: URL, metadata: [String: Any]) {
        if let kind = metadata["kind"] as? String,
           kind != WatchHandoffProtocol.Kind.file {
            return
        }
        guard let data = try? Data(contentsOf: fileURL),
              let envelope = WatchHandoffEnvelope.decodeFile(data) else {
            return
        }
        if let metadataDevice = metadata["watch_device_id"] as? String,
           let envelopeDevice = envelope.watchDeviceId,
           metadataDevice != envelopeDevice {
            return
        }
        receive(envelope)
    }

    /// Validates the sender against the current pairing and appends each operation, acknowledging
    /// only after the capture store wrote it. A storage or ordering failure returns retry acks and
    /// stops the batch so a later operation cannot leapfrog the one that was not stored.
    private func receive(_ envelope: WatchHandoffEnvelope) {
        guard let link = store.watchLink, !link.revoked,
              let senderId = envelope.watchDeviceId, senderId == link.deviceID else {
            return
        }
        var capture: OfflineCapture
        do {
            capture = try captureStore.load()
        } catch {
            sendRetryAcks(
                for: envelope.operations,
                message: "The iPhone could not read its offline queue.",
                link: link
            )
            return
        }
        var processed = Set<String>()
        var stopMessage: String?
        for operation in envelope.operations {
            guard processed.insert(operation.operationId).inserted else {
                // A duplicate inside one envelope is one operation; the watch gets one ack.
                continue
            }
            if let stopMessage {
                sendAck(
                    WatchHandoffAckFactory.retry(
                        operation.operationId, message: stopMessage
                    ),
                    link: link
                )
                continue
            }
            if capture.operations.contains(where: {
                $0.operationId == operation.operationId
            }) {
                sendAck(
                    WatchHandoffAckFactory.acceptedHeld(operation.operationId), link: link
                )
                continue
            }
            guard let entry = outboxEntry(for: operation, senderId: senderId, capture: capture) else {
                let unsupported = operation.operation == .bootstrap || operation.operation == .today
                sendAck(
                    WatchHandoffAckFactory.rejected(
                        operation.operationId,
                        code: unsupported
                            ? WatchHandoffRejectionCode.unsupportedOperation
                            : WatchHandoffRejectionCode.invalidOperation,
                        message: unsupported
                            ? "This watch operation is not part of the durable handoff."
                            : "The watch operation could not be decoded."
                    ),
                    link: link
                )
                continue
            }
            do {
                switch entry.body {
                case .abandon:
                    capture = try captureStore.appendHandoffOperation(
                        entry, clearingActiveWorkoutFor: entry.workoutId
                    )
                case .updateSet, .removeSet:
                    if let updated = optimisticWorkout(for: entry, in: capture) {
                        capture = try captureStore.record(entry, activeWorkout: updated)
                    } else {
                        capture = try captureStore.record(entry)
                    }
                default:
                    capture = try captureStore.record(entry)
                }
                sendAck(
                    WatchHandoffAckFactory.acceptedHeld(operation.operationId), link: link
                )
            } catch {
                let message = (error as? OfflineCaptureStoreError)?.errorDescription
                    ?? "The iPhone could not store the watch operation."
                sendAck(
                    WatchHandoffAckFactory.retry(
                        operation.operationId, message: message
                    ),
                    link: link
                )
                stopMessage = message
            }
        }
    }

    /// The durable phone outbox entry for one watch operation, keeping the watch's operation id,
    /// timestamps and provenance and minting only the phone-local negative ids its own view needs.
    private func outboxEntry(
        for operation: WatchHandoffOperation,
        senderId: String,
        capture: OfflineCapture
    ) -> OfflineOperation? {
        let deviceID = operation.deviceId ?? senderId
        guard let body = operation.decodedBody(stampingOriginDeviceId: deviceID) else {
            return nil
        }
        var localSetId: Int?
        var localFormId: Int?
        switch body {
        case .addSet:
            localSetId = nextLocalSetId(in: capture)
        case .rateForm:
            localFormId = nextLocalFormId(in: capture)
        case .start, .updateSet, .removeSet, .executionEvents, .completeWorkout, .abandon,
             .executionChange, .manualCompletion:
            break
        }
        guard var entry = operation.outboxOperation(
            localSetId: localSetId,
            localFormId: localFormId,
            fallbackCreatedAt: now(),
            stampingOriginDeviceId: deviceID
        ) else { return nil }
        if entry.deviceId == nil { entry.deviceId = deviceID }
        if case .addSet(let addSet) = entry.body {
            // A duplicate of an operation the live path already renumbered must reproduce the
            // exact body its idempotency key was sent with, not the watch's pre-renumber index.
            let remembered = HandoffAddSetIndexMemory.remembered(
                operationId: entry.operationId,
                workoutId: entry.workoutId,
                in: defaults
            )
            let adjusted = remembered.map { addSet.withSetIndex($0) } ?? addSet
            entry.body = .addSet(adjusted.withOriginDeviceId(adjusted.originDeviceId ?? deviceID))
        }
        return entry
    }

    /// The capture's active workout with one correction or removal applied, keeping its watch
    /// provenance. Nil leaves the snapshot alone (append-only) when no matching workout or set is
    /// present, which is the same state the phone can honestly show before a replay.
    private func optimisticWorkout(
        for entry: OfflineOperation,
        in capture: OfflineCapture
    ) -> WorkoutDetail? {
        guard let workout = capture.activeWorkout,
              workout.workoutId == entry.workoutId else { return nil }
        switch entry.body {
        case .updateSet(let body):
            guard var sets = workout.sets,
                  let index = sets.firstIndex(where: { $0.setId == body.setId }) else {
                return nil
            }
            sets[index] = sets[index].corrected(
                loadKg: body.loadKg,
                reps: body.reps,
                rir: body.rir,
                velocity: body.velocityMps
            )
            return handoffWorkoutPreservingProvenance(workout, sets: sets)
        case .removeSet(let body):
            guard let sets = workout.sets,
                  sets.contains(where: { $0.setId == body.setId }) else { return nil }
            return handoffWorkoutPreservingProvenance(
                workout, sets: sets.filter { $0.setId != body.setId }
            )
        default:
            return nil
        }
    }

    /// The phone-local negative set id that does not collide with any queued operation.
    private func nextLocalSetId(in capture: OfflineCapture) -> Int {
        let used = Set(capture.operations.compactMap(\.localSetId))
        var candidate = -1
        while used.contains(candidate) { candidate -= 1 }
        return candidate
    }

    /// The phone-local negative form id that does not collide with the active view or the outbox.
    private func nextLocalFormId(in capture: OfflineCapture) -> Int {
        var used = Set((capture.activeWorkout?.forms ?? []).compactMap(\.formId).filter { $0 < 0 })
        used.formUnion(capture.operations.compactMap(\.localFormId).filter { $0 < 0 })
        var candidate = -1
        while used.contains(candidate) { candidate -= 1 }
        return candidate
    }

    /// Sends a retry for every unique operation in a batch that could not be read or stored.
    private func sendRetryAcks(
        for operations: [WatchHandoffOperation],
        message: String,
        link: PairedWatch
    ) {
        var processed = Set<String>()
        for operation in operations {
            guard processed.insert(operation.operationId).inserted else { continue }
            sendAck(
                WatchHandoffAckFactory.retry(operation.operationId, message: message),
                link: link
            )
        }
    }

    /// Sends one acknowledgement when the boundary can still deliver it: a current, non-revoked link
    /// and an activated WatchConnectivity session. A personal-team direct install reports
    /// `isWatchAppInstalled == false`, so that is deliberately not required.
    private func sendAck(_ ack: WatchHandoffAck, link: PairedWatch) {
        guard !link.revoked,
              connectivity.activationState == WCSessionActivationState.activated,
              let message = WatchHandoffAckFactory.message(for: ack) else {
            return
        }
        connectivity.transferUserInfo(message)
    }
}
