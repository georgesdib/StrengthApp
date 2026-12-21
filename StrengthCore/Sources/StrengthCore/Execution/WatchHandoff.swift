import Foundation

/// Versioned wire protocol for the durable watch-to-phone execution handoff
/// (OFFLINE-EXECUTION-RELIABILITY §5.2, D-R2/D-R4/D-R5/D-R6).
///
/// The protocol is deliberately small and additive: it carries only the watch ledger operations the
/// watch may author, the phone's per-operation acknowledgement, and a capability advertisement that
/// keeps the live relay available for a mixed pair. The server API, schemas, authentication and
/// idempotent-receipt rules are unchanged; the phone remains the only server committer.
public enum WatchHandoffProtocol {
    /// The protocol version carried by every envelope, acknowledgement and capability message.
    public static let version = 1

    /// The largest encoded envelope sent through a single `transferUserInfo`. A larger operation
    /// (for example one with a long per-rep velocity array) is batched into a `transferFile` so a
    /// payload is never truncated. The value leaves headroom under WatchConnectivity's transfer
    /// limit for the surrounding dictionary keys and plist framing.
    public static let maximumUserInfoBytes = 50_000

    /// The largest committed `WorkoutDetail` body carried inside an acknowledgement. An accepted
    /// ack for a large workout is sent without the body; the watch already holds the optimistic
    /// view and learns the committed rows on its next reconcile. Acknowledgements have no file
    /// fallback, so the cap keeps the user-info message well inside the transfer limit.
    public static let maximumAckResultBytes = 16_000

    /// Keys used in WatchConnectivity user-info dictionaries and file metadata.
    public enum Kind {
        /// One (or a small ordered batch of) watch ledger operation(s) in a user-info transfer.
        public static let operation = "watch_handoff_operation"
        /// A file batch of watch ledger operations when a per-operation payload is oversized.
        public static let file = "watch_handoff_file"
        /// The phone's per-operation result for one handoff operation.
        public static let acknowledgement = "watch_handoff_ack"
        /// Durable-handoff capability advertisement, in either direction.
        public static let capability = "watch_handoff_capability"
    }
}

/// One replayable watch ledger operation in the durable handoff wire format.
///
/// `operationId` is both the operation identity and the server `Idempotency-Key`. The body is the
/// same snake_case JSON the live relay sends, so the phone can reuse its existing commit path
/// without a second request shape.
public struct WatchHandoffOperation: Codable, Equatable, Sendable, Identifiable {
    public let operationId: String
    public let workoutId: String
    /// The relay/server operation this ledger entry performs.
    public let operation: WatchRelayOperation
    /// The issued plan id, carried by a start so the phone can bind the same execution.
    public let issuedPlanId: String?
    /// The snake_case JSON request body, matching the live relay payload.
    public let payload: Data?
    /// The captured action instant in the server clock domain (ISO-8601).
    public let createdAt: String
    /// The local capture instant before the server offset was last applied (ISO-8601), when known.
    public let createdAtLocal: String?
    /// The pairing device that captured the operation (the watch device id).
    public let deviceId: String?
    /// The capturing device's own sequence number.
    public let deviceSeq: Int?
    /// The clock offset in force when the operation was captured.
    public let clockOffsetSeconds: Double?
    /// The execution-view watermark in force when the operation was captured.
    public let planWatermark: Int?
    /// The capturing device's local ledger set id, when the operation is an add-set.
    public let localSetId: Int?
    /// The capturing device's local form id, when the operation is a form rating.
    public let localFormId: Int?

    public var id: String { operationId }

    public init(
        operationId: String,
        workoutId: String,
        operation: WatchRelayOperation,
        issuedPlanId: String? = nil,
        payload: Data? = nil,
        createdAt: String,
        createdAtLocal: String? = nil,
        deviceId: String? = nil,
        deviceSeq: Int? = nil,
        clockOffsetSeconds: Double? = nil,
        planWatermark: Int? = nil,
        localSetId: Int? = nil,
        localFormId: Int? = nil
    ) {
        self.operationId = operationId
        self.workoutId = workoutId
        self.operation = operation
        self.issuedPlanId = issuedPlanId
        self.payload = payload
        self.createdAt = createdAt
        self.createdAtLocal = createdAtLocal
        self.deviceId = deviceId
        self.deviceSeq = deviceSeq
        self.clockOffsetSeconds = clockOffsetSeconds
        self.planWatermark = planWatermark
        self.localSetId = localSetId
        self.localFormId = localFormId
    }
}

public extension WatchHandoffOperation {
    /// Builds the wire operation for a replayable watch ledger entry.
    ///
    /// Returns nil when the entry has no watch-authored handoff representation (an execution
    /// change or bootstrap). The body travels exactly as stored: set-id enrichment is frozen
    /// into the queued entry before its first attempt, never added by the handoff or the live
    /// flush.
    static func make(
        from entry: OfflineOperation,
        fallbackDeviceId: String?
    ) -> WatchHandoffOperation? {
        let relayOperation: WatchRelayOperation
        let payload: Data?
        var issuedPlanId: String?
        switch entry.body {
        case .start(let body):
            relayOperation = .start
            issuedPlanId = body.issuedPlanId
            payload = WatchHandoffCoding.encodeSnakeCase(body)
        case .addSet(let body):
            relayOperation = .addSet
            payload = WatchHandoffCoding.encodeSnakeCase(body)
        case .updateSet(let body):
            relayOperation = .updateSet
            payload = WatchHandoffCoding.encodeSnakeCase(body)
        case .removeSet(let body):
            relayOperation = .removeSet
            payload = WatchHandoffCoding.encodeSnakeCase(body)
        case .executionEvents(let events):
            relayOperation = .executionEvents
            payload = WatchHandoffCoding.encodeSnakeCase(
                ExecutionEventsRequest(events: events)
            )
        case .rateForm(let body):
            relayOperation = .rateForm
            payload = WatchHandoffCoding.encodeSnakeCase(body)
        case .completeWorkout(let body):
            relayOperation = .finish
            payload = WatchHandoffCoding.encodeSnakeCase(body)
        case .abandon:
            relayOperation = .abandon
            payload = nil
        case .executionChange, .manualCompletion:
            // Phone-authored work has no handoff representation: a plan change is the
            // phone's, and a manual save is confirmed and sent by the phone alone.
            return nil
        }
        return WatchHandoffOperation(
            operationId: entry.operationId,
            workoutId: entry.workoutId,
            operation: relayOperation,
            issuedPlanId: issuedPlanId,
            payload: payload,
            createdAt: ServerClock.encodedISO(entry.createdAt),
            createdAtLocal: entry.createdAtLocal.map(ServerClock.encodedISO),
            deviceId: entry.deviceId ?? fallbackDeviceId,
            deviceSeq: entry.deviceSeq,
            clockOffsetSeconds: entry.clockOffsetSeconds,
            planWatermark: entry.planWatermark,
            localSetId: entry.localSetId,
            localFormId: entry.localFormId
        )
    }

    /// Decodes the request body into the phone's ledger body.
    ///
    /// `stampingOriginDeviceId` fills an add-set's origin when the watch ledger entry predates the
    /// origin stamp; the phone is the authenticated committer and validates provenance.
    func decodedBody(stampingOriginDeviceId: String? = nil) -> OfflineOperationBody? {
        switch operation {
        case .abandon:
            return .abandon
        case .bootstrap, .today:
            return nil
        default:
            break
        }
        guard let payload else { return nil }
        switch operation {
        case .start:
            return WatchHandoffCoding.decodeSnakeCase(StartWorkoutRequest.self, from: payload)
                .map(OfflineOperationBody.start)
        case .addSet:
            guard var body = WatchHandoffCoding.decodeSnakeCase(
                AddSetRequest.self, from: payload
            ) else { return nil }
            if body.originDeviceId == nil, let stampingOriginDeviceId {
                body = body.withOriginDeviceId(stampingOriginDeviceId)
            }
            return .addSet(body)
        case .updateSet:
            return WatchHandoffCoding.decodeSnakeCase(UpdateSetRequest.self, from: payload)
                .map(OfflineOperationBody.updateSet)
        case .removeSet:
            return WatchHandoffCoding.decodeSnakeCase(RemoveSetRequest.self, from: payload)
                .map(OfflineOperationBody.removeSet)
        case .executionEvents:
            guard let request = WatchHandoffCoding.decodeSnakeCase(
                ExecutionEventsRequest.self, from: payload
            ) else { return nil }
            return .executionEvents(request.events)
        case .rateForm:
            return WatchHandoffCoding.decodeSnakeCase(FormRatingRequest.self, from: payload)
                .map(OfflineOperationBody.rateForm)
        case .finish:
            return WatchHandoffCoding.decodeSnakeCase(CompleteWorkoutRequest.self, from: payload)
                .map(OfflineOperationBody.completeWorkout)
        case .bootstrap, .today, .abandon:
            return nil
        }
    }

    /// Rebuilds the durable ledger entry the phone keeps in its own outbox for this handoff.
    ///
    /// The original operation id (idempotency key), timestamps and device provenance travel with
    /// it. The phone allocates its own negative local set id when it holds an add-set, because the
    /// local id only exists inside one device's storage; `deviceSeq` stays the watch's sequence.
    func outboxOperation(
        localSetId: Int? = nil,
        localFormId: Int? = nil,
        fallbackCreatedAt: Date = Date(),
        stampingOriginDeviceId: String? = nil
    ) -> OfflineOperation? {
        guard let body = decodedBody(stampingOriginDeviceId: stampingOriginDeviceId) else {
            return nil
        }
        return OfflineOperation(
            operationId: operationId,
            workoutId: workoutId,
            body: body,
            createdAt: ServerClock.parse(createdAt) ?? fallbackCreatedAt,
            localSetId: localSetId,
            localFormId: localFormId,
            deviceId: deviceId,
            deviceSeq: deviceSeq,
            createdAtLocal: createdAtLocal.flatMap(ServerClock.parse),
            clockOffsetSeconds: clockOffsetSeconds,
            planWatermark: planWatermark
        )
    }

    /// The equivalent live-relay request, so the phone reuses the existing relay commit path.
    /// The phone's own session commits; the token is only meaningful for a relayed bootstrap, which
    /// is never part of the ledger handoff.
    func relayRequest(
        baseURL: String,
        token: String = ""
    ) -> WatchRelayRequest {
        WatchRelayRequest(
            operation: operation,
            baseURL: baseURL,
            token: token,
            deviceID: deviceId,
            workoutId: workoutId,
            issuedPlanId: issuedPlanId,
            idempotencyKey: operationId,
            payload: payload
        )
    }
}

/// A versioned batch of watch ledger operations. A per-operation user-info transfer carries one
/// operation; a file fallback carries the ordered batch.
public struct WatchHandoffEnvelope: Codable, Equatable, Sendable {
    public static let currentVersion = WatchHandoffProtocol.version

    public let version: Int
    public let watchDeviceId: String?
    public let operations: [WatchHandoffOperation]

    public init(
        watchDeviceId: String?,
        operations: [WatchHandoffOperation],
        version: Int = WatchHandoffEnvelope.currentVersion
    ) {
        self.version = version
        self.watchDeviceId = watchDeviceId
        self.operations = operations
    }

    /// The user-info dictionary for a per-operation transfer.
    public var message: [String: Any]? {
        guard let data = WatchHandoffCoding.encodeEnvelope(self) else { return nil }
        return [
            "kind": WatchHandoffProtocol.Kind.operation,
            WatchHandoffProtocol.Kind.operation: String(decoding: data, as: UTF8.self),
        ]
    }

    /// The metadata carried by a file batch. The file itself holds the JSON-encoded envelope.
    public var fileMetadata: [String: Any] {
        var metadata: [String: Any] = [
            "kind": WatchHandoffProtocol.Kind.file,
            "version": version,
        ]
        if let watchDeviceId { metadata["watch_device_id"] = watchDeviceId }
        return metadata
    }

    /// Decodes a user-info handoff message; nil for any other user-info kind.
    public static func decodeMessage(_ userInfo: [String: Any]) -> WatchHandoffEnvelope? {
        guard (userInfo["kind"] as? String) == WatchHandoffProtocol.Kind.operation,
              let value = userInfo[WatchHandoffProtocol.Kind.operation] as? String,
              let data = value.data(using: .utf8) else {
            return nil
        }
        return WatchHandoffCoding.decodeEnvelope(data)
    }

    /// Decodes a file batch envelope from the received file's bytes.
    public static func decodeFile(_ data: Data) -> WatchHandoffEnvelope? {
        WatchHandoffCoding.decodeEnvelope(data)
    }
}

/// The phone's per-operation answer to the watch.
public enum WatchHandoffAckStatus: String, Codable, Sendable {
    /// The phone durably owns the operation (held or already committed). The watch may remove it.
    case accepted
    /// A transient failure: keep the operation and send it again.
    case retry
    /// A definitive refusal: preserve the operation as unsent and surface its code and message.
    case rejected
}

/// One per-operation result the phone sends back over WatchConnectivity.
public struct WatchHandoffAck: Codable, Equatable, Sendable {
    public static let currentVersion = WatchHandoffProtocol.version

    public let version: Int
    public let operationId: String
    public let status: WatchHandoffAckStatus
    /// True when the phone accepted ownership into its outbox instead of committing immediately.
    /// A finish with `held == true` is phone-owned and not server-committed: the watch removes its
    /// ledger row and records `phoneHeld`; only `held == false` (or a committed body) is a commit.
    public let held: Bool?
    /// The server's error code for a rejection, when the server provided one.
    public let errorCode: String?
    /// The HTTP status the server answered with, when known. Optional so mixed-version peers
    /// still decode and an older phone's code-only rejection keeps the legacy handling.
    public let errorStatus: Int?
    /// The server's field-level validation messages, when it sent any.
    public let errorFields: [String: String]?
    /// The server's structured error details, when it sent any, bounded by the ack size cap.
    public let errorDetails: [String: JSONValue]?
    public let errorMessage: String?
    /// The snake_case `WorkoutDetail` from an immediate server commit, when there is one.
    public let result: Data?
    public let acknowledgedAt: String

    public init(
        operationId: String,
        status: WatchHandoffAckStatus,
        held: Bool? = nil,
        errorCode: String? = nil,
        errorStatus: Int? = nil,
        errorFields: [String: String]? = nil,
        errorDetails: [String: JSONValue]? = nil,
        errorMessage: String? = nil,
        result: Data? = nil,
        acknowledgedAt: String = ServerClock.encodedISO(Date()),
        version: Int = WatchHandoffAck.currentVersion
    ) {
        self.version = version
        self.operationId = operationId
        self.status = status
        self.held = held
        self.errorCode = errorCode
        self.errorStatus = errorStatus
        self.errorFields = errorFields
        self.errorDetails = errorDetails
        self.errorMessage = errorMessage
        self.result = result
        self.acknowledgedAt = acknowledgedAt
    }

    public var message: [String: Any]? {
        guard let data = try? JSONEncoder().encode(self) else { return nil }
        return [
            "kind": WatchHandoffProtocol.Kind.acknowledgement,
            WatchHandoffProtocol.Kind.acknowledgement: String(decoding: data, as: UTF8.self),
        ]
    }

    public static func decode(_ userInfo: [String: Any]) -> WatchHandoffAck? {
        guard (userInfo["kind"] as? String) == WatchHandoffProtocol.Kind.acknowledgement,
              let value = userInfo[WatchHandoffProtocol.Kind.acknowledgement] as? String,
              let data = value.data(using: .utf8),
              let ack = try? JSONDecoder().decode(WatchHandoffAck.self, from: data),
              ack.version == WatchHandoffAck.currentVersion else {
            return nil
        }
        return ack
    }
}

/// Durable-handoff capability advertisement. The phone sends one to the watch so a newly updated
/// watch uses the durable handoff, while a mixed pair keeps the live relay as the fallback. An
/// older build ignores the unknown user-info kind, never losing an operation.
public struct WatchHandoffCapability: Codable, Equatable, Sendable {
    public static let currentVersion = WatchHandoffProtocol.version

    public let version: Int
    public let supported: Bool
    public let deviceId: String?
    /// The handoff operation kinds this phone can receive. Optional so a capability advertised by
    /// a build before WP4 still decodes and falls back to the baseline v1 operation set.
    public let operations: [String]?

    public init(
        supported: Bool = true,
        deviceId: String? = nil,
        operations: [String]? = nil,
        version: Int = WatchHandoffCapability.currentVersion
    ) {
        self.version = version
        self.supported = supported
        self.deviceId = deviceId
        self.operations = operations
    }

    public var message: [String: Any]? {
        guard let data = try? JSONEncoder().encode(self) else { return nil }
        return [
            "kind": WatchHandoffProtocol.Kind.capability,
            WatchHandoffProtocol.Kind.capability: String(decoding: data, as: UTF8.self),
        ]
    }

    public static func decode(_ userInfo: [String: Any]) -> WatchHandoffCapability? {
        guard (userInfo["kind"] as? String) == WatchHandoffProtocol.Kind.capability,
              let value = userInfo[WatchHandoffProtocol.Kind.capability] as? String,
              let data = value.data(using: .utf8),
              let capability = try? JSONDecoder().decode(WatchHandoffCapability.self, from: data),
              capability.version == WatchHandoffCapability.currentVersion else {
            return nil
        }
        return capability
    }
}

/// The handoff operation set the phone advertises. A phone build before WP4 supported the
/// baseline set only; WP4 adds corrections, removals and abandon. A nil `operations` list in a
/// capability is treated as the baseline, so a mixed pair keeps the v1 durable handoff and never
/// sends an operation the older phone would reject.
public enum WatchHandoffOperationSupport {
    /// Operations the WP1/WP2 phone receiver understands.
    public static let baseline: Set<WatchRelayOperation> = [
        .start, .addSet, .executionEvents, .finish, .rateForm,
    ]

    /// Operations the WP4 phone receiver understands.
    public static let full: Set<WatchRelayOperation> = baseline.union([
        .abandon, .updateSet, .removeSet,
    ])

    /// The operation set a capability advertises; a missing list means the baseline set.
    public static func operations(
        in capability: WatchHandoffCapability?
    ) -> Set<WatchRelayOperation> {
        guard let names = capability?.operations else { return baseline }
        return Set(names.compactMap(WatchRelayOperation.init(rawValue:)))
    }

    /// The stable wire names for an operation set.
    public static func names(_ operations: Set<WatchRelayOperation>) -> [String] {
        operations.map(\.rawValue).sorted()
    }
}

/// JSON coding for handoff bodies. Bodies use the same snake_case shape as the live relay wire
/// format; envelopes and acknowledgements use plain camelCase Codable coding.
public enum WatchHandoffCoding {
    public static func encodeSnakeCase<T: Encodable>(_ value: T) -> Data? {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        // Stable key order makes a retried operation byte-identical across launches, so an
        // idempotent replay never looks like a changed body even to a client-side comparison.
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(value)
    }

    public static func decodeSnakeCase<T: Decodable>(_ type: T.Type, from data: Data) -> T? {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try? decoder.decode(type, from: data)
    }

    public static func encodeEnvelope(_ envelope: WatchHandoffEnvelope) -> Data? {
        try? JSONEncoder().encode(envelope)
    }

    public static func decodeEnvelope(_ data: Data) -> WatchHandoffEnvelope? {
        guard let envelope = try? JSONDecoder().decode(WatchHandoffEnvelope.self, from: data),
              envelope.version == WatchHandoffEnvelope.currentVersion else {
            return nil
        }
        return envelope
    }
}

/// One outbound wire transfer: a per-operation user-info message, or an ordered file batch.
public enum WatchHandoffWireMessage: Equatable, Sendable {
    case userInfo(WatchHandoffEnvelope)
    case file(WatchHandoffEnvelope)
}

/// Chooses between per-operation `transferUserInfo` and a `transferFile` batch.
///
/// While every operation's encoded envelope fits, each is sent as its own FIFO user-info transfer.
/// If any operation exceeds `maxUserInfoBytes`, the whole ordered batch travels in one file
/// transfer instead: an oversize payload is never truncated, and keeping the batch in one channel
/// avoids a file overtaking an earlier user-info operation and inverting the order.
public enum WatchHandoffChunker {
    public static func messages(
        for operations: [WatchHandoffOperation],
        watchDeviceId: String?,
        maxUserInfoBytes: Int = WatchHandoffProtocol.maximumUserInfoBytes
    ) -> [WatchHandoffWireMessage] {
        guard !operations.isEmpty else { return [] }
        let singles = operations.map {
            WatchHandoffEnvelope(watchDeviceId: watchDeviceId, operations: [$0])
        }
        let fitsInUserInfo = singles.allSatisfy { envelope in
            guard let encoded = WatchHandoffCoding.encodeEnvelope(envelope) else { return false }
            return encoded.count <= maxUserInfoBytes
        }
        if fitsInUserInfo {
            return singles.map { .userInfo($0) }
        }
        return [.file(WatchHandoffEnvelope(
            watchDeviceId: watchDeviceId,
            operations: operations
        ))]
    }
}

/// The watch's outbound transport seam for the durable handoff. `WatchSessionController` wraps
/// WatchConnectivity; tests inject a fake.
@MainActor
public protocol WatchHandoffTransport: AnyObject {
    /// True once the phone advertised support for the durable handoff protocol. While false the
    /// watch keeps the live relay as its only phone path.
    var supportsDurableHandoff: Bool { get }

    /// The handoff operation kinds the phone advertised. A phone build with a capability but no
    /// operation list supports the baseline set only.
    var supportedHandoffOperations: Set<WatchRelayOperation> { get }

    /// Queues one user-info transfer. The system owns delivery while the phone is unreachable.
    func sendHandoffUserInfo(_ userInfo: [String: Any])

    /// Queues one file transfer holding an ordered envelope batch.
    func sendHandoffFile(_ data: Data, metadata: [String: Any])
}

public extension WatchHandoffTransport {
    /// The baseline operation set, for transports and tests that do not model capability details.
    var supportedHandoffOperations: Set<WatchRelayOperation> {
        WatchHandoffOperationSupport.baseline
    }
}
