import Foundation

/// HealthKit finalisation state for a finished watch session (contract §12.2). 6.3 records the
/// field but never saves a workout; the save itself belongs to 6.5.
public enum HealthKitSaveState: String, Codable, Sendable {
    case pending
    case saved
    case unsaved
}

/// How far a watch finish has travelled towards the home server (CREDENTIAL-WIPE-OFFLINE-WORK §4.2).
///
/// A phone-held finish is owned by the phone, not committed: the watch has removed its ledger row
/// and finished locally, but must never report the finish as saved or synced until the server
/// confirms it.
public enum FinishDeliveryState: String, Codable, Equatable, Sendable {
    /// The finish is still the watch's ledger operation and may be sent again.
    case pending
    /// The phone durably owns the finish in its outbox; the server has not confirmed it.
    case phoneHeld
    /// The server confirmed the finish with a committed acknowledgement or authoritative completion.
    case serverCommitted
}

/// Persisted before the server finish is attempted, so an offline or suspended finish can be
/// replayed without losing the real end time or the effort rating.
///
/// The delivery state replaces the old `serverAcked` boolean. Records written before the split
/// decode from that boolean (legacy `true` is committed, `false` is pending); new records still
/// write it for older builds, derived so only a server-committed finish encodes `true`.
public struct FinishIntent: Codable, Equatable, Sendable {
    public let endedAt: Date
    /// Session RPE as recorded on the watch. Nil means the lifter marked it not recorded.
    public let sessionRpe: Double?
    public var hkState: HealthKitSaveState
    /// Delivery state of the finish to the home server. See `FinishDeliveryState`.
    public var deliveryState: FinishDeliveryState
    /// Automatic save attempts so far; optional so earlier records still decode.
    public var hkAttempts: Int?
    /// The lifter dismissed the unsaved notice; keeps the truth but stops nagging.
    public var hkNoticeDismissed: Bool?
    /// Delivery of the optional effort sample, tracked separately from the workout.
    public var effortState: EffortDeliveryState?
    public var effortAttempts: Int?
    /// The phone wrote its minimal fallback because this watch's save failed. The session is in
    /// Health, but without the watch's heart-rate and energy samples.
    public var savedByPhone: Bool?

    public init(
        endedAt: Date,
        sessionRpe: Double?,
        hkState: HealthKitSaveState = .pending,
        deliveryState: FinishDeliveryState = .pending,
        hkAttempts: Int? = 0,
        hkNoticeDismissed: Bool? = false,
        effortState: EffortDeliveryState? = nil,
        effortAttempts: Int? = 0,
        savedByPhone: Bool? = nil
    ) {
        self.endedAt = endedAt
        self.sessionRpe = sessionRpe
        self.hkState = hkState
        self.deliveryState = deliveryState
        self.hkAttempts = hkAttempts
        self.hkNoticeDismissed = hkNoticeDismissed
        self.effortState = effortState
        self.effortAttempts = effortAttempts
        self.savedByPhone = savedByPhone
    }

    /// True once the watch has finished locally, whether the phone holds the finish or the server
    /// has committed it. A pending finish is still `.finishing`.
    public var isLocallyFinished: Bool {
        deliveryState == .phoneHeld || deliveryState == .serverCommitted
    }

    /// True only when the server confirmed the finish. Never true for a phone-held finish.
    public var isServerCommitted: Bool {
        deliveryState == .serverCommitted
    }

    private enum CodingKeys: String, CodingKey {
        case endedAt
        case sessionRpe
        case hkState
        case deliveryState
        case legacyServerAcked = "serverAcked"
        case hkAttempts
        case hkNoticeDismissed
        case effortState
        case effortAttempts
        case savedByPhone
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        endedAt = try container.decode(Date.self, forKey: .endedAt)
        sessionRpe = try container.decodeIfPresent(Double.self, forKey: .sessionRpe)
        hkState = try container.decodeIfPresent(HealthKitSaveState.self, forKey: .hkState) ?? .pending
        if let state = try container.decodeIfPresent(FinishDeliveryState.self, forKey: .deliveryState) {
            deliveryState = state
        } else if let legacy = try container.decodeIfPresent(Bool.self, forKey: .legacyServerAcked) {
            // Legacy records could not distinguish a held finish from a commit; they decode as
            // committed for compatibility (plan §7).
            deliveryState = legacy ? .serverCommitted : .pending
        } else {
            deliveryState = .pending
        }
        hkAttempts = try container.decodeIfPresent(Int.self, forKey: .hkAttempts)
        hkNoticeDismissed = try container.decodeIfPresent(Bool.self, forKey: .hkNoticeDismissed)
        effortState = try container.decodeIfPresent(EffortDeliveryState.self, forKey: .effortState)
        effortAttempts = try container.decodeIfPresent(Int.self, forKey: .effortAttempts)
        savedByPhone = try container.decodeIfPresent(Bool.self, forKey: .savedByPhone)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(endedAt, forKey: .endedAt)
        try container.encodeIfPresent(sessionRpe, forKey: .sessionRpe)
        try container.encode(hkState, forKey: .hkState)
        try container.encode(deliveryState, forKey: .deliveryState)
        // Keep emitting the legacy boolean so an older build can still open a new capture, and
        // keep it true only for a server commit.
        try container.encode(isServerCommitted, forKey: .legacyServerAcked)
        try container.encodeIfPresent(hkAttempts, forKey: .hkAttempts)
        try container.encodeIfPresent(hkNoticeDismissed, forKey: .hkNoticeDismissed)
        try container.encodeIfPresent(effortState, forKey: .effortState)
        try container.encodeIfPresent(effortAttempts, forKey: .effortAttempts)
        try container.encodeIfPresent(savedByPhone, forKey: .savedByPhone)
    }
}
