import Foundation
import os
import StrengthCore
import SwiftUI

/// Runs the HomeKit scenes the phone chose, when a session is started, finished or discarded here.
///
/// The mapping arrives in the watch credential context and on its own user-info channel; the phone
/// is the only place it is chosen. Execution is best-effort and once per session and event.
///
/// Everything it decides is published in `status`, so the wrist can show why a scene did not run
/// instead of failing silently.
@MainActor
final class WatchSceneAutomation: ObservableObject {
    static let shared = WatchSceneAutomation()

    /// What the watch can say about itself without a Mac and a console.
    struct Status: Equatable {
        var startLabel: String?
        var endLabel: String?
        var lastEvent: String?
        var lastResult: String?
        var lastRunAt: Date?
        var homes: Int?
        var isRunning = false

        var hasMapping: Bool { startLabel != nil || endLabel != nil }

        /// The mapping, for the first line of the watch row.
        var summary: String {
            guard hasMapping else { return "No scenes from iPhone" }
            var parts: [String] = []
            if let startLabel { parts.append("Start: \(startLabel)") }
            if let endLabel { parts.append("End: \(endLabel)") }
            return parts.joined(separator: " · ")
        }
    }

    static let startKey = "ios.watch.automation.startScene"
    static let endKey = "ios.watch.automation.endScene"
    /// The phone's scene-confirmation choice, stored with the mapping. Defaults on.
    static let confirmKey = "ios.watch.automation.confirmScenes"
    private static let firedKey = "ios.watch.automation.fired"
    private static let firedLimit = 20

    /// A scene waiting for the owner's answer before it runs for a workout event.
    struct PendingScene: Identifiable, Equatable {
        let event: String
        let sessionID: String
        let scene: SceneSelection

        var id: String { sessionID + ":" + event }
        var prompt: String {
            "Run \"\(scene.label)\" when this workout \(event == "started" ? "starts" : "ends")?"
        }
    }

    @Published private(set) var status = Status()
    /// Scenes waiting for the owner's decision, oldest first.
    @Published private(set) var pending: [PendingScene] = []

    private let defaults: UserDefaults
    private let runner: SceneRunning
    private let logger = Logger(
        subsystem: "com.georgesdibpersonalteam.StrengthApp",
        category: "watch.automation"
    )

    init(defaults: UserDefaults = .standard, runner: SceneRunning? = nil) {
        self.defaults = defaults
        // A default argument is evaluated outside the actor, so the main-actor-isolated runner
        // cannot be named there; resolve it here, where `self` is already on the main actor.
        self.runner = runner ?? HomeKitSceneRunner.shared
        refresh()
    }

    func store(start: String?, end: String?, confirm: Bool?) {
        defaults.set(start, forKey: Self.startKey)
        defaults.set(end, forKey: Self.endKey)
        if let confirm {
            defaults.set(confirm, forKey: Self.confirmKey)
        }
        logger.log("scene mapping stored: start=\(start != nil, privacy: .public) end=\(end != nil, privacy: .public) confirm=\(self.confirmScenes, privacy: .public)")
        refresh()
    }

    /// True while a scene waits for the owner. Defaults to on when the phone has not sent a
    /// choice yet.
    var confirmScenes: Bool {
        get {
            guard defaults.object(forKey: Self.confirmKey) != nil else { return true }
            return defaults.bool(forKey: Self.confirmKey)
        }
        set {
            defaults.set(newValue, forKey: Self.confirmKey)
        }
    }

    /// Reads the scene labels out of storage; call after the mapping or the home list may have
    /// changed.
    func refresh() {
        status.startLabel = SceneSelection.decode(defaults.string(forKey: Self.startKey))?.label
        status.endLabel = SceneSelection.decode(defaults.string(forKey: Self.endKey))?.label
        status.homes = runner.homeCount
    }

    /// Asks HomeKit for the home list at app launch, so the system's Home access prompt appears
    /// while the owner is looking at the app rather than in the middle of a set.
    func preload() async {
        guard status.hasMapping || Self.mappingExists(in: defaults) else { return }
        if let live = runner as? HomeKitSceneRunner {
            await live.preload()
        }
        refresh()
    }

    /// Runs the scene for one session transition. nil means there was nothing to do — no scene
    /// chosen, or this session and event already ran — so there is nothing to tell the athlete.
    @discardableResult
    func run(event: String, sessionID: String) async -> SceneRunOutcome? {
        let key = event == "started" ? Self.startKey : Self.endKey
        guard let json = defaults.string(forKey: key),
              let scene = SceneSelection.decode(json) else {
            logger.log("scene \(event, privacy: .public): no scene chosen on the iPhone")
            status.lastEvent = event
            status.lastResult = "No scene for \(event)"
            status.lastRunAt = Date()
            return nil
        }
        let fired = sessionID + ":" + event
        guard !firedKeys().contains(fired) else { return nil }

        let request = PendingScene(event: event, sessionID: sessionID, scene: scene)
        if confirmScenes {
            if !pending.contains(where: { $0.id == request.id }) {
                pending.append(request)
            }
            return nil
        }
        return await perform(request)
    }

    /// Runs a scene the owner confirmed. The scene is marked fired only when it runs, so a
    /// failed scene remains eligible for a later transition.
    func confirm(_ request: PendingScene) async {
        guard pending.contains(where: { $0.id == request.id }) else { return }
        pending.removeAll { $0.id == request.id }
        _ = await perform(request)
    }

    /// A deliberate skip counts as handled for this session and event; it does not ask again.
    func skip(_ request: PendingScene) {
        guard pending.contains(where: { $0.id == request.id }) else { return }
        pending.removeAll { $0.id == request.id }
        markFired(request)
        status.lastEvent = request.event
        status.lastResult = "Scene skipped"
        status.lastRunAt = Date()
    }

    private func perform(_ request: PendingScene) async -> SceneRunOutcome? {
        markFired(request)
        status.isRunning = true
        let outcome = await runner.runDetailed(request.scene)
        status.isRunning = false
        status.lastEvent = request.event
        status.lastRunAt = Date()
        refresh()
        status.lastResult = outcome.detail
        if outcome.succeeded {
            logger.log("scene \(request.event, privacy: .public) ran")
        } else {
            // A refused or missing scene is retried on a later transition only.
            clearFired(request)
            logger.error(
                "scene \(request.event, privacy: .public) failed: \(outcome.detail, privacy: .public)"
            )
        }
        return outcome
    }

    private func firedKeys() -> [String] {
        defaults.stringArray(forKey: Self.firedKey) ?? []
    }

    private func markFired(_ request: PendingScene) {
        let fired = request.sessionID + ":" + request.event
        var keys = firedKeys()
        guard !keys.contains(fired) else { return }
        keys.append(fired)
        if keys.count > Self.firedLimit {
            keys.removeFirst(keys.count - Self.firedLimit)
        }
        defaults.set(keys, forKey: Self.firedKey)
    }

    private func clearFired(_ request: PendingScene) {
        let fired = request.sessionID + ":" + request.event
        defaults.set(firedKeys().filter { $0 != fired }, forKey: Self.firedKey)
    }

    /// Runs the start scene now, without a session, so the owner can tell a HomeKit problem from a
    /// workout-path problem.
    func testStartScene() async {
        guard let json = defaults.string(forKey: Self.startKey),
              let scene = SceneSelection.decode(json) else {
            status.lastResult = "No start scene chosen on the iPhone"
            status.lastRunAt = Date()
            return
        }
        status.isRunning = true
        let outcome = await runner.runDetailed(scene)
        status.isRunning = false
        refresh()
        status.lastRunAt = Date()
        status.lastResult = "Test: " + outcome.detail
    }

    private static func mappingExists(in defaults: UserDefaults) -> Bool {
        defaults.string(forKey: startKey) != nil || defaults.string(forKey: endKey) != nil
    }
}
