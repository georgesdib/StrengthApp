import Foundation

/// The last Today state the watch app published for its WidgetKit complication (#56).
///
/// The complication is read-only: it renders this snapshot and never calls the server, holds a
/// credential or makes a training decision. The snapshot is deliberately small and free of
/// sensitive detail — no heart rate, health, credential or coaching data is ever written to the
/// shared App Group store, only the display state, the session label/count and when it was
/// written. `updatedAt` is shown on the complication so stale data is honest rather than
/// pretending to be live, and a ready/trained snapshot for an earlier server date is not
/// presented as today's (see `isStale(onDeviceDate:)`).
public struct WatchTodayWidgetSnapshot: Codable, Equatable, Sendable {
    /// The schema this build writes and the only one it reads back. A snapshot stamped with any
    /// other version is treated as absent, so a future schema can never be misread by this build
    /// (and this schema is never misread after a downgrade).
    public static let currentSchemaVersion = 1

    /// The WidgetKit kind, shared by the complication configuration and the watch app's
    /// timeline reloads.
    public static let widgetKind = "com.georgesdibpersonalteam.StrengthApp.watchkitapp.today"

    /// What watch Today last said, reduced to the six states the complication can show.
    public enum State: String, Codable, Equatable, Sendable {
        /// The watch holds no usable credential and no saved plan to start from.
        case unpaired
        /// Today was fetched and no session is issued, running or trained yet.
        case noPlan
        /// A plan is issued for the server date and ready to start.
        case ready
        /// A workout is running (including one the phone owns read-only on the watch).
        case inProgress
        /// A session was already trained on the server date.
        case trained
        /// The server could not be reached or did not answer usefully. A saved plan's label
        /// and count may still be carried, but the state never claims it is current.
        case offline
    }

    public let schemaVersion: Int
    /// When the watch app last wrote this snapshot. Rendered on the complication.
    public let updatedAt: Date
    /// The server's date (`yyyy-MM-dd`) the state belongs to, when Today was fetched.
    public let serverDate: String?
    public let state: State
    /// The session's label: the issued/saved plan's, the running workout's, or the trained
    /// session's, when one is known.
    public let sessionLabel: String?
    /// The issued/saved plan's exercise count, while `state` is `ready` or `offline`.
    public let exerciseCount: Int?
    /// True while a running workout is paused (#57). Nil/absent on snapshots written before
    /// pause existed; the complication treats that as not paused.
    public let isPaused: Bool?

    public init(
        schemaVersion: Int = WatchTodayWidgetSnapshot.currentSchemaVersion,
        updatedAt: Date,
        serverDate: String?,
        state: State,
        sessionLabel: String?,
        exerciseCount: Int?,
        isPaused: Bool? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.updatedAt = updatedAt
        self.serverDate = serverDate
        self.state = state
        self.sessionLabel = sessionLabel
        self.exerciseCount = exerciseCount
        self.isPaused = isPaused
    }

    /// The same snapshot stamped at a different write time. The coordinator compares content
    /// with the previous stamp so an unchanged republish can be skipped without hiding a
    /// real change.
    public func withUpdatedAt(_ date: Date) -> WatchTodayWidgetSnapshot {
        WatchTodayWidgetSnapshot(
            schemaVersion: schemaVersion,
            updatedAt: date,
            serverDate: serverDate,
            state: state,
            sessionLabel: sessionLabel,
            exerciseCount: exerciseCount,
            isPaused: isPaused
        )
    }

    /// Whether this snapshot belongs to an earlier day than the watch now shows. Only
    /// `ready` and `trained` go stale this way: yesterday's plan is not ready today and
    /// yesterday's session was not trained today. A running workout may legitimately cross
    /// midnight, and unpaired/no-plan/offline make no claim about a specific day. A snapshot
    /// with no server date cannot be proven stale here; its updated-at line still shows.
    public func isStale(onDeviceDate deviceDate: String) -> Bool {
        guard state == .ready || state == .trained,
              let serverDate, !serverDate.isEmpty else { return false }
        return serverDate != deviceDate
    }
}

/// The plain facts the watch app hands the snapshot builder. Everything sensitive has already
/// been left out by the caller: there is no heart-rate, health or credential field to pass,
/// and the offline detail (which names the server host) is deliberately not carried.
public struct WatchTodayWidgetSnapshotInputs: Equatable, Sendable {
    /// The watch Today state, exactly as the watch app last rendered it.
    public var todayState: WatchTodayState
    /// The execution phase, so a running/finished workout wins over the Today read.
    public var phase: WatchExecutionPhase
    /// The server date from the last Today fetch; nil when Today was never fetched.
    public var serverDate: String?
    /// The running or just-finished workout's label, when one is known.
    public var workoutLabel: String?
    /// The label of a trained snapshot already published for `previousTrainedServerDate`,
    /// so a refresh that lands before Today catches up with a finish does not flip the
    /// complication back to no plan for the same server date.
    public var previousTrainedLabel: String?
    /// The server date that previous trained snapshot belongs to.
    public var previousTrainedServerDate: String?
    /// Whether the running workout is paused (#57). Only meaningful for an in-progress phase.
    public var isPaused: Bool

    public init(
        todayState: WatchTodayState = .loading,
        phase: WatchExecutionPhase = .ready,
        serverDate: String? = nil,
        workoutLabel: String? = nil,
        previousTrainedLabel: String? = nil,
        previousTrainedServerDate: String? = nil,
        isPaused: Bool = false
    ) {
        self.todayState = todayState
        self.phase = phase
        self.serverDate = serverDate
        self.workoutLabel = workoutLabel
        self.previousTrainedLabel = previousTrainedLabel
        self.previousTrainedServerDate = previousTrainedServerDate
        self.isPaused = isPaused
    }
}

extension WatchTodayWidgetSnapshot {
    /// Build the snapshot for one publish, or nil when there is nothing honest to publish.
    ///
    /// Precedence: a running workout wins, then a finished one (trained), then the Today
    /// state. `loading` with nothing running or finished publishes nothing, so a refresh in
    /// flight never overwrites the last honest snapshot with a guess. An abandoned or
    /// remotely-ended workout falls through to Today, which the watch refreshes right after.
    /// Labels are trimmed, and blank copy is dropped rather than rendered.
    public static func make(
        inputs: WatchTodayWidgetSnapshotInputs,
        updatedAt: Date
    ) -> WatchTodayWidgetSnapshot? {
        let serverDate = cleaned(inputs.serverDate)
        switch inputs.phase {
        case .starting, .active, .finishing, .readOnly:
            return WatchTodayWidgetSnapshot(
                updatedAt: updatedAt,
                serverDate: serverDate,
                state: .inProgress,
                sessionLabel: cleaned(inputs.workoutLabel),
                exerciseCount: nil,
                isPaused: inputs.isPaused ? true : nil
            )
        case .finished, .ended(.completed):
            return WatchTodayWidgetSnapshot(
                updatedAt: updatedAt,
                serverDate: serverDate,
                state: .trained,
                sessionLabel: cleaned(inputs.workoutLabel),
                exerciseCount: nil
            )
        case .ready, .abandoned, .ended(.abandoned), .ended(.unavailable):
            break
        }
        switch inputs.todayState {
        case .loading:
            return nil
        case .missingCredentials:
            return snapshot(.unpaired, serverDate: serverDate, updatedAt: updatedAt)
        case .noPlan, .generating:
            // Keep trained for the same server date until Today itself says otherwise with
            // a plan; the next server date starts clean.
            if let serverDate, inputs.previousTrainedServerDate == serverDate {
                return WatchTodayWidgetSnapshot(
                    updatedAt: updatedAt,
                    serverDate: serverDate,
                    state: .trained,
                    sessionLabel: cleaned(inputs.previousTrainedLabel),
                    exerciseCount: nil
                )
            }
            return snapshot(.noPlan, serverDate: serverDate, updatedAt: updatedAt)
        case .ready(let plan):
            return planSnapshot(.ready, plan: plan, serverDate: serverDate, updatedAt: updatedAt)
        case .offline(let plan, _):
            // The detail names the host that was tried; it stays in the app, never here.
            guard let plan else {
                return snapshot(.offline, serverDate: serverDate, updatedAt: updatedAt)
            }
            return planSnapshot(.offline, plan: plan, serverDate: serverDate, updatedAt: updatedAt)
        case .unavailable:
            // A server error or an unknown answer is not a plan answer; offline is the
            // honest complication state and the reason stays in the app.
            return snapshot(.offline, serverDate: serverDate, updatedAt: updatedAt)
        }
    }

    private static func snapshot(
        _ state: State,
        serverDate: String?,
        updatedAt: Date
    ) -> WatchTodayWidgetSnapshot {
        WatchTodayWidgetSnapshot(
            updatedAt: updatedAt,
            serverDate: serverDate,
            state: state,
            sessionLabel: nil,
            exerciseCount: nil
        )
    }

    private static func planSnapshot(
        _ state: State,
        plan: WatchPlanSummary,
        serverDate: String?,
        updatedAt: Date
    ) -> WatchTodayWidgetSnapshot {
        WatchTodayWidgetSnapshot(
            updatedAt: updatedAt,
            // The plan's own date wins: a saved plan read offline belongs to its date,
            // which is what lets the complication call it stale the next day.
            serverDate: cleaned(plan.forDate) ?? serverDate,
            state: state,
            sessionLabel: cleaned(plan.sessionType),
            exerciseCount: plan.items.isEmpty ? nil : plan.items.count
        )
    }

    private static func cleaned(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// Reads and writes the watch complication snapshot in the shared App Group defaults.
///
/// The watch app is the only writer; the complication only reads. A missing App Group
/// entitlement makes `appGroupDefaults` nil, in which case publishing is a no-op and the
/// complication shows its fallback instead of crashing or inventing data. The group id is
/// the same one the iPhone app and its widget use; iOS and watchOS App Group containers are
/// separate per platform, so this shares state between the watch app and its complication
/// only — nothing crosses between phone and watch through it.
public enum WatchTodayWidgetSnapshotStore {
    /// The App Group defaults shared by the watch app and the complication extension, when
    /// the entitlement is provisioned for both bundle ids.
    public static var appGroupDefaults: UserDefaults? {
        UserDefaults(suiteName: SharedDefaultsKeys.appGroup)
    }

    /// The last published snapshot, or nil when none was written, it cannot be decoded, or
    /// it carries a schema version this build does not read.
    public static func load(from defaults: UserDefaults) -> WatchTodayWidgetSnapshot? {
        guard let data = defaults.data(forKey: SharedDefaultsKeys.watchTodayWidgetSnapshot)
        else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let snapshot = try? decoder.decode(WatchTodayWidgetSnapshot.self, from: data),
              snapshot.schemaVersion == WatchTodayWidgetSnapshot.currentSchemaVersion
        else { return nil }
        return snapshot
    }

    public static func save(_ snapshot: WatchTodayWidgetSnapshot, to defaults: UserDefaults) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(snapshot) else { return }
        defaults.set(data, forKey: SharedDefaultsKeys.watchTodayWidgetSnapshot)
    }

    public static func clear(from defaults: UserDefaults) {
        defaults.removeObject(forKey: SharedDefaultsKeys.watchTodayWidgetSnapshot)
    }
}
