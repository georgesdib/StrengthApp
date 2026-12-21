import Combine
import Foundation
import StrengthCore

/// Form state for an exercise's next set, kept at the workout-screen level so pushing to the
/// exercise screen and returning does not discard an unfinished entry.
///
/// The drafts are also persisted per workout, so an unsubmitted entry survives the app being
/// terminated instead of living only in the workout screen's memory.
@MainActor
final class WorkoutDraftStore: ObservableObject {
    /// The unsubmitted text of one exercise's next set, keyed by exercise and plan index.
    struct Draft: Codable, Equatable {
        var loadText = ""
        var repsText = ""
        var rirText = ""
        var velocityText = ""
        var repVelocityText = ""
        var showingRepVelocity = false
        var planSetIndex: Int?
    }

    /// The payload written under one workout's key, including the workout it belongs to so a
    /// draft can never be restored into a different workout.
    private struct PersistedDrafts: Codable {
        let workoutId: String
        let drafts: [String: Draft]
        /// Optional so drafts written by earlier builds remain readable.
        let updatedAt: Date?
    }

    /// The prefix of the defaults key; the workout id is appended to scope the drafts.
    private static let storagePrefix = "workoutDrafts."
    private static let retention: TimeInterval = 30 * 24 * 60 * 60
    private static let maxStoredWorkouts = 32

    /// Every change to the visible drafts is written through so a termination loses nothing.
    @Published var drafts: [String: Draft] = [:] {
        didSet { persist() }
    }

    /// The workout the drafts belong to; `nil` until the workout screen binds one.
    private var workoutId: String?
    /// The defaults domain used for persistence; injectable for tests.
    private let defaults: UserDefaults

    /// Creates a store optionally scoped to a workout, restoring that workout's drafts.
    ///
    /// - Parameters:
    ///   - workoutId: The workout whose drafts this store holds, or `nil` for memory only.
    ///   - defaults: The defaults domain used to persist the drafts.
    init(workoutId: String? = nil, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.workoutId = workoutId
        Self.prune(defaults: defaults)
        if let workoutId {
            drafts = Self.load(workoutId: workoutId, defaults: defaults)
        }
    }

    /// Scopes the store to a workout and restores its persisted drafts when the scope changes.
    ///
    /// - Parameter workoutId: The workout to hold drafts for, or `nil` to clear the scope.
    func bind(workoutId: String?) {
        guard workoutId != self.workoutId else { return }
        self.workoutId = workoutId
        Self.prune(defaults: defaults)
        if let workoutId {
            drafts = Self.load(workoutId: workoutId, defaults: defaults)
        } else {
            drafts = [:]
        }
    }

    /// Drops the drafts and removes the persisted copy for the bound workout.
    func clear() {
        drafts = [:]
    }

    func key(exerciseId: String, planIndex: Int?) -> String {
        "\(exerciseId)|\(planIndex.map(String.init) ?? "other")"
    }

    func draft(for key: String) -> Draft? { drafts[key] }

    func set(_ draft: Draft, for key: String) { drafts[key] = draft }

    /// Writes the current drafts under the bound workout, removing the key when empty.
    private func persist() {
        guard let workoutId else { return }
        let storageKey = Self.storagePrefix + workoutId
        guard !drafts.isEmpty else {
            defaults.removeObject(forKey: storageKey)
            return
        }
        let persisted = PersistedDrafts(
            workoutId: workoutId, drafts: drafts, updatedAt: Date()
        )
        if let data = try? JSONEncoder().encode(persisted) {
            defaults.set(data, forKey: storageKey)
        }
    }

    /// Removes expired/corrupt entries and caps abandoned workout keys. Legacy entries
    /// without timestamps receive one grace period from this migration rather than being deleted.
    private static func prune(defaults: UserDefaults, now: Date = Date()) {
        let keys = defaults.dictionaryRepresentation().keys.filter {
            $0.hasPrefix(storagePrefix)
        }
        var retained: [(key: String, updatedAt: Date)] = []
        for key in keys {
            guard let data = defaults.data(forKey: key),
                  let value = try? JSONDecoder().decode(PersistedDrafts.self, from: data) else {
                defaults.removeObject(forKey: key)
                continue
            }
            let updatedAt = value.updatedAt ?? now
            guard now.timeIntervalSince(updatedAt) <= retention else {
                defaults.removeObject(forKey: key)
                continue
            }
            if value.updatedAt == nil {
                // Persist the one-time migration grace date; otherwise a legacy draft would
                // look freshly written every time prune runs and never expire.
                let migrated = PersistedDrafts(
                    workoutId: value.workoutId,
                    drafts: value.drafts,
                    updatedAt: updatedAt
                )
                if let migratedData = try? JSONEncoder().encode(migrated) {
                    defaults.set(migratedData, forKey: key)
                }
            }
            retained.append((key, updatedAt))
        }
        if retained.count > maxStoredWorkouts {
            for entry in retained.sorted(by: { $0.updatedAt < $1.updatedAt })
                .prefix(retained.count - maxStoredWorkouts) {
                defaults.removeObject(forKey: entry.key)
            }
        }
    }

    /// Reads the persisted drafts for one workout, ignoring a payload for another workout.
    private static func load(workoutId: String, defaults: UserDefaults) -> [String: Draft] {
        guard let data = defaults.data(forKey: storagePrefix + workoutId),
              let persisted = try? JSONDecoder().decode(PersistedDrafts.self, from: data),
              persisted.workoutId == workoutId else {
            return [:]
        }
        return persisted.drafts
    }
}
