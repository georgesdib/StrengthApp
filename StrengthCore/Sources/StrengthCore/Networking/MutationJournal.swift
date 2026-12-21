import Foundation

/// One mutation that was sent but whose outcome was not acknowledged.
///
/// The operation identity, target, server origin, and encoded body remain stable
/// across replay. Conflicted entries are not replayable and need explicit resolution.
public struct PendingMutation: Codable, Equatable, Identifiable {
    /// Whether a pending mutation can still be replayed; a conflict needs explicit resolution
    /// first.
    public enum State: String, Codable {
        case pending
        case conflict
    }

    public let operationId: String
    public let deviceId: String?
    public let serverURL: String
    public let kind: MutationKind
    public let targetId: String?
    public let path: String
    public let bodyData: Data
    public let createdAt: Date
    public var state: State
    /// The server identity that owned this entry. Set when the entry is preserved across a
    /// credential wipe so a re-pair can match it without trusting an address.
    public var serverId: String?
    /// True when the entry survived a credential wipe and is replayed under a preserved pairing.
    /// Optional so journals written before this field still decode.
    public var preserved: Bool?
    /// The old phone pairing device id used in the preserved-replay header.
    public var preservedPairingDeviceId: String?
    /// Server-advertised replay/retention bounds. Optional for journals written by older builds.
    public var replayWindowDays: Int?
    public var retentionDays: Int?

    public init(
        operationId: String,
        deviceId: String?,
        serverURL: String,
        kind: MutationKind,
        targetId: String?,
        path: String,
        bodyData: Data,
        createdAt: Date,
        state: State = .pending,
        serverId: String? = nil,
        preserved: Bool? = nil,
        preservedPairingDeviceId: String? = nil,
        replayWindowDays: Int? = nil,
        retentionDays: Int? = nil
    ) {
        self.operationId = operationId
        self.deviceId = deviceId
        self.serverURL = serverURL
        self.kind = kind
        self.targetId = targetId
        self.path = path
        self.bodyData = bodyData
        self.createdAt = createdAt
        self.state = state
        self.serverId = serverId
        self.preserved = preserved
        self.preservedPairingDeviceId = preservedPairingDeviceId
        self.replayWindowDays = replayWindowDays
        self.retentionDays = retentionDays
    }

    public var id: String { operationId }

    /// True when the entry was preserved across a credential wipe.
    public var isPreserved: Bool { preserved == true }

    /// Whether the entry may still be replayed under its original operation id.
    ///
    /// Preserved entries never age out (standing decision D4): work that survived a credential
    /// wipe stays replayable until it is acknowledged, conflicted or explicitly discarded, so
    /// offline work cannot be stranded by the passage of time alone. The server-advertised
    /// receipt/reconciliation windows bound only non-preserved entries, whose replay safety
    /// depends on the server still holding the idempotency receipt. `prune` likewise keeps
    /// preserved entries regardless of age.
    public var isReplayable: Bool {
        guard state == .pending else { return false }
        if isPreserved { return true }
        let days = replayWindowDays ?? 28
        return Date().timeIntervalSince(createdAt) <= TimeInterval(days) * 24 * 60 * 60
    }
}

/// Every mutation the journal can replay, used for labels and diagnostics.
public enum MutationKind: String, Codable, CaseIterable {
    case healthkitBodyweight
    case healthkitActivity
    case prescription
    case startWorkout
    case addSet
    case removeSet
    case updateSet
    case executionEvents
    case rateForm
    case executionChange
    case completeWorkout
    case reconciliation
    case abandonWorkout
    /// The manual-recovery save (issue #6). Journaling is off for it, like start replay:
    /// the outbox operation is its durable record. The kind exists so the route's
    /// preserved-pairing behaviour is named in one place.
    case manualRecovery
    case illness
    case exerciseNote
    case explain

    /// Whether the server route for this mutation honours `X-Preserved-Pairing`.
    ///
    /// The preserved-work mutation routes do: start, workout mutations, prescriptions
    /// (including deload when journaled), HealthKit and illness. Explanations are not
    /// preserved-work mutations, and watch minting is a separate non-journaled request that
    /// stays exempt. See portfolio `IOS-WATCH-CONTRACT.md` §14.2.
    public var honoursPreservedPairing: Bool {
        switch self {
        case .startWorkout, .addSet, .removeSet, .updateSet, .executionEvents,
             .rateForm, .executionChange, .completeWorkout, .reconciliation,
             .abandonWorkout, .manualRecovery, .healthkitBodyweight,
             .healthkitActivity, .prescription, .illness, .exerciseNote:
            return true
        case .explain:
            return false
        }
    }

    public var label: String {
        switch self {
        case .healthkitBodyweight: return "HealthKit bodyweight"
        case .healthkitActivity: return "HealthKit activity"
        case .prescription: return "Prescription"
        case .startWorkout: return "Start workout"
        case .addSet: return "Add set"
        case .removeSet: return "Remove set"
        case .updateSet: return "Correct set"
        case .executionEvents: return "Execution events"
        case .rateForm: return "Form rating"
        case .executionChange: return "Execution change"
        case .completeWorkout: return "Complete workout"
        case .reconciliation: return "Reconciliation"
        case .abandonWorkout: return "Abandon workout"
        case .manualRecovery: return "Manual workout recovery"
        case .illness: return "Illness"
        case .exerciseNote: return "Exercise note"
        case .explain: return "Explanation"
        }
    }
}

/// Journal failures: a full journal, a reused operation id, a locked device, or a storage error.
public enum MutationJournalError: LocalizedError, Equatable {
    case full
    case operationConflict
    /// The journal exists but the phone is locked, so its protection key is unavailable. The
    /// caller can retry after the next unlock; no journal entry is discarded.
    case deviceLocked
    case io(String)

    public var errorDescription: String? {
        switch self {
        case .full:
            return "Too many unconfirmed operations are already waiting. Resolve them before trying again."
        case .operationConflict:
            return "That operation ID was already used with a different request."
        case .deviceLocked:
            return "This phone is locked, so the pending operation could not be recorded yet. Unlock it and try again."
        case .io(let message):
            return "Could not save the pending operation: \(message)"
        }
    }
}

/// Durable journal for mutations that were actually attempted.
///
/// This is deliberately not an offline queue: entries are written immediately before the HTTP
/// request, capped, aged out, and only replayed with the original UUID and exact encoded body.
/// Files use iOS data protection and are excluded from backup.
public final class MutationJournal {
    public static let maxEntries = 16
    public static let retention: TimeInterval = 30 * 24 * 60 * 60
    public static let replayWindow: TimeInterval = 28 * 24 * 60 * 60

    private let fileURL: URL
    private let lock = NSLock()
    private var receiptRetentionDays: Int?
    private var reconciliationWindowDays: Int?

    public init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? Self.defaultFileURL
    }

    /// Applies the paired server's advertised retention policy. Missing capability fields
    /// preserve the legacy conservative defaults; nonsensical values are ignored.
    public func configure(capabilities: Capabilities) {
        lock.lock()
        defer { lock.unlock() }
        receiptRetentionDays = Self.validDays(capabilities.receiptRetentionDays)
        reconciliationWindowDays = Self.validDays(capabilities.reconciliationWindowDays)
    }

    private static func validDays(_ value: Int?) -> Int? {
        guard let value, (1...365).contains(value) else { return nil }
        return value
    }

    public static var defaultFileURL: URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("StrengthApp", isDirectory: true)
            .appendingPathComponent("pending-mutations.json")
    }

    public func all(
        for deviceId: String?,
        serverURL: String,
        preservedServerId: String? = nil
    ) -> [PendingMutation] {
        lock.lock()
        defer { lock.unlock() }
        guard let entries = try? load() else { return [] }
        let receiptDays = receiptRetentionDays ?? 28
        let reconciliationDays = reconciliationWindowDays ?? receiptDays
        return entries
            .filter { entry in
                if entry.isPreserved {
                    guard let preservedServerId, let serverId = entry.serverId else {
                        return false
                    }
                    return serverId == preservedServerId
                }
                return entry.deviceId == deviceId && entry.serverURL == serverURL
            }
            .map { entry in
                var configured = entry
                configured.retentionDays = receiptRetentionDays ?? 30
                configured.replayWindowDays = entry.kind == .executionEvents
                    ? min(receiptDays, reconciliationDays) : receiptDays
                return configured
            }
            .sorted { $0.createdAt < $1.createdAt }
    }

    /// Marks the entries of one session as preserved across credential invalidation. The
    /// original device/server identity stays on the entry, while the server identity makes a
    /// later re-pair safe to match without relying on the address.
    public func markPreserved(
        for deviceId: String?,
        serverURL: String,
        serverId: String?,
        pairingDeviceId: String?
    ) throws {
        lock.lock()
        defer { lock.unlock() }
        var entries = try load()
        var changed = false
        for index in entries.indices {
            guard entries[index].deviceId == deviceId,
                  entries[index].serverURL == serverURL,
                  entries[index].preserved != true else { continue }
            entries[index].preserved = true
            entries[index].serverId = serverId ?? entries[index].serverId
            entries[index].preservedPairingDeviceId =
                pairingDeviceId ?? entries[index].deviceId
            changed = true
        }
        if changed { try save(entries) }
    }

    public func record(_ entry: PendingMutation) throws {
        lock.lock()
        defer { lock.unlock() }
        var entries = try load()
        entries = prune(entries)
        if let existing = entries.first(where: { $0.operationId == entry.operationId }) {
            if existing.deviceId == entry.deviceId,
               existing.serverURL == entry.serverURL,
               existing.kind == entry.kind,
               existing.path == entry.path,
               existing.bodyData == entry.bodyData {
                return
            }
            throw MutationJournalError.operationConflict
        }
        guard entries.count < Self.maxEntries else {
            throw MutationJournalError.full
        }
        var configured = entry
        let receiptDays = receiptRetentionDays ?? 28
        configured.retentionDays = receiptRetentionDays ?? 30
        configured.replayWindowDays = entry.kind == .executionEvents
            ? min(receiptDays, reconciliationWindowDays ?? receiptDays)
            : receiptDays
        entries.append(configured)
        try save(entries)
    }

    public func acknowledge(_ entry: PendingMutation) throws {
        try remove(entry)
    }

    public func markConflict(_ entry: PendingMutation) throws {
        lock.lock()
        defer { lock.unlock() }
        var entries = try load()
        if let index = entries.firstIndex(where: { $0.operationId == entry.operationId }) {
            entries[index].state = .conflict
            try save(entries)
        }
    }

    public func remove(operationId: String) throws {
        lock.lock()
        defer { lock.unlock() }
        var entries = try load()
        let before = entries.count
        entries.removeAll { $0.operationId == operationId }
        if entries.count != before {
            try save(entries)
        }
    }

    public func remove(_ entry: PendingMutation) throws {
        lock.lock()
        defer { lock.unlock() }
        var entries = try load()
        let before = entries.count
        entries.removeAll {
            $0.operationId == entry.operationId
                && $0.deviceId == entry.deviceId
                && $0.serverURL == entry.serverURL
        }
        if entries.count != before {
            try save(entries)
        }
    }

    public func removeAll(for deviceId: String?, serverURL: String) throws {
        lock.lock()
        defer { lock.unlock() }
        var entries = try load()
        let before = entries.count
        entries.removeAll {
            $0.deviceId == deviceId && $0.serverURL == serverURL
        }
        if entries.count != before {
            try save(entries)
        }
    }

    /// Removes every preserved entry for one server identity, or all preserved entries when
    /// the identity is unknown. Only an explicit discard calls this.
    public func removeAllPreserved(serverId: String?) throws {
        lock.lock()
        defer { lock.unlock() }
        var entries = try load()
        let before = entries.count
        entries.removeAll { entry in
            guard entry.isPreserved else { return false }
            guard let serverId else { return true }
            return entry.serverId == serverId || entry.serverId == nil
        }
        if entries.count != before {
            try save(entries)
        }
    }

    /// Number of preserved journal entries for one server identity (or all preserved entries
    /// when the identity is nil). Read-only diagnostic used by the unpaired screen.
    public func preservedCount(serverId: String?) -> Int {
        lock.lock()
        defer { lock.unlock() }
        guard let entries = try? load() else { return 0 }
        return entries.filter { entry in
            guard entry.isPreserved else { return false }
            guard let serverId else { return true }
            return entry.serverId == serverId || entry.serverId == nil
        }.count
    }

    private func load() throws -> [PendingMutation] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return []
        }
        do {
            let data = try readData()
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            // Decode entry by entry so an operation queued by a removed feature (for example the
            // old readiness writes) is dropped instead of making the whole journal unreadable and
            // blocking every later mutation. No migration is written.
            let entries = try decoder.decode([LossyEntry].self, from: data)
                .compactMap(\.value)
            // Heal a journal written with the old complete protection class before a background
            // replay needs it.
            DurableFileProtection.adopt(at: fileURL)
            return entries
        } catch let error as MutationJournalError {
            throw error
        } catch {
            throw MutationJournalError.io(error.localizedDescription)
        }
    }

    private func readData() throws -> Data {
        do {
            return try Data(contentsOf: fileURL)
        } catch {
            guard DurableFileProtection.isAccessDenied(error) else { throw error }
            DurableFileProtection.adopt(at: fileURL)
            do {
                return try Data(contentsOf: fileURL)
            } catch {
                guard DurableFileProtection.isAccessDenied(error) else { throw error }
                throw MutationJournalError.deviceLocked
            }
        }
    }

    private func save(_ entries: [PendingMutation]) throws {
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(entries)
            try data.write(to: fileURL, options: DurableFileProtection.writingOptions)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var url = fileURL
            try? url.setResourceValues(values)
        } catch let error as MutationJournalError {
            throw error
        } catch {
            if DurableFileProtection.isAccessDenied(error) {
                throw MutationJournalError.deviceLocked
            }
            throw MutationJournalError.io(error.localizedDescription)
        }
    }

    /// Decodes one journal entry to nil instead of failing, so a single unreadable entry cannot
    /// discard the rest.
    private struct LossyEntry: Decodable {
        let value: PendingMutation?

        init(from decoder: Decoder) throws {
            value = try? PendingMutation(from: decoder)
        }
    }

    private func prune(_ entries: [PendingMutation]) -> [PendingMutation] {
        return entries.filter { entry in
            guard !entry.isPreserved else { return true }
            let days = receiptRetentionDays
                ?? entry.retentionDays
                ?? Int(Self.retention / (24 * 60 * 60))
            let cutoff = Date().addingTimeInterval(-TimeInterval(days) * 24 * 60 * 60)
            return entry.createdAt >= cutoff
        }
    }
}
