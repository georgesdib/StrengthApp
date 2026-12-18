import Combine
import Foundation
import os
import StrengthCore
import UIKit

/// The two lifecycle moments an automation can run on.
enum WorkoutEvent: String {
    case started
    case ended
}

/// Opens a URL in another app. Injected so the automation is testable without a device.
protocol ShortcutURLOpening {
    func open(_ url: URL) async -> Bool
}

/// The production URL opener, backed by `UIApplication`. Injected so automation is testable.
struct SystemShortcutURLOpener: ShortcutURLOpening {
    func open(_ url: URL) async -> Bool {
        await withCheckedContinuation { continuation in
            UIApplication.shared.open(url, options: [:]) { opened in
                continuation.resume(returning: opened)
            }
        }
    }
}

/// Runs the owner's automations when a workout starts or ends.
///
/// Decisions recorded in the plan (INT-7b-1/7b-2, 2026-11-15; scene confirmation 2026-12-07):
/// - both events are supported;
/// - a filled-in shortcut name or a chosen scene means the channel is on;
/// - a chosen Home scene asks for confirmation by default (Settings toggle); the workout start or
///   finish is never delayed by the question;
/// - nothing is passed to the Shortcut — no session data, no duration, no text;
/// - ordering is scene first, then the Shortcut, because the Shortcut foregrounds Shortcuts;
/// - each channel fires at most once per session and event, even across relaunches.
///
/// Automation is best-effort. It never blocks, delays or rolls back a workout.
@MainActor
final class WorkoutAutomation: ObservableObject {
    static let shared = WorkoutAutomation()

    static let startShortcutKey = "ios.automation.startShortcut"
    static let endShortcutKey = "ios.automation.endShortcut"
    static let startSceneKey = "ios.automation.startScene"
    static let endSceneKey = "ios.automation.endScene"
    /// Whether a chosen Home scene waits for confirmation. Defaults on for a setting that was
    /// absent before the toggle existed.
    static let confirmScenesKey = "ios.automation.confirmScenes"
    private static let firedKey = "ios.automation.fired"
    private static let firedLimit = 20

    /// One scene waiting for the owner's decision. The Shortcut is held with it so the documented
    /// scene-first ordering survives the confirmation.
    struct SceneConfirmationRequest: Identifiable, Equatable {
        let event: WorkoutEvent
        let sessionID: String
        let scene: SceneSelection

        var id: String { "\(sessionID):\(event.rawValue):scene" }

        var prompt: String {
            let moment = event == .started ? "this workout starts" : "this workout ends"
            return "Run \"\(scene.label)\" when \(moment)?"
        }
    }

    @Published private(set) var pendingConfirmations: [SceneConfirmationRequest] = []

    private let defaults: UserDefaults
    private let opener: ShortcutURLOpening
    private let sceneRunner: SceneRunning
    private let logger = Logger(
        subsystem: "com.georgesdibpersonalteam.StrengthApp",
        category: "automation"
    )

    init(
        defaults: UserDefaults = .standard,
        opener: ShortcutURLOpening? = nil,
        sceneRunner: SceneRunning? = nil
    ) {
        self.defaults = defaults
        // A default argument is evaluated outside the actor, so build the main-actor-opener here.
        self.opener = opener ?? SystemShortcutURLOpener()
        self.sceneRunner = sceneRunner ?? HomeKitSceneRunner.shared
    }

    // MARK: - Configuration

    var startShortcut: String {
        get { (defaults.string(forKey: Self.startShortcutKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        set { defaults.set(newValue, forKey: Self.startShortcutKey) }
    }

    var endShortcut: String {
        get { (defaults.string(forKey: Self.endShortcutKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        set { defaults.set(newValue, forKey: Self.endShortcutKey) }
    }

    var startScene: SceneSelection? {
        get { SceneSelection.decode(defaults.string(forKey: Self.startSceneKey)) }
        set { defaults.set(newValue?.jsonString, forKey: Self.startSceneKey) }
    }

    var endScene: SceneSelection? {
        get { SceneSelection.decode(defaults.string(forKey: Self.endSceneKey)) }
        set { defaults.set(newValue?.jsonString, forKey: Self.endSceneKey) }
    }

    func shortcut(for event: WorkoutEvent) -> String {
        event == .started ? startShortcut : endShortcut
    }

    func scene(for event: WorkoutEvent) -> SceneSelection? {
        event == .started ? startScene : endScene
    }

    /// True while a scene waits for the owner. Defaults to on when no choice has been stored.
    var confirmScenes: Bool {
        get {
            guard defaults.object(forKey: Self.confirmScenesKey) != nil else { return true }
            return defaults.bool(forKey: Self.confirmScenesKey)
        }
        set { defaults.set(newValue, forKey: Self.confirmScenesKey) }
    }

    // MARK: - Running

    /// Runs the configured channels for one session transition: scene first, then the Shortcut.
    /// Returns whether any channel ran.
    @discardableResult
    func handle(_ event: WorkoutEvent, sessionID: String) async -> Bool {
        let eventKey = "\(sessionID):\(event.rawValue)"
        var ran = false

        if let selection = scene(for: event), !hasFired("\(eventKey):scene") {
            if confirmScenes {
                enqueueConfirmation(
                    event: event, sessionID: sessionID, scene: selection
                )
                // The workout transition is never blocked; the alert resolves the scene and the
                // held Shortcut.
                return false
            }
            ran = await runScene(selection, key: "\(eventKey):scene")
        }
        if await runShortcut(event: event, eventKey: eventKey) {
            ran = true
        }
        return ran
    }

    /// Runs the confirmed scene, then its held Shortcut, preserving the documented order.
    func confirm(_ request: SceneConfirmationRequest) async {
        guard let index = pendingConfirmations.firstIndex(of: request) else { return }
        pendingConfirmations.remove(at: index)
        let eventKey = "\(request.sessionID):\(request.event.rawValue)"
        _ = await runScene(request.scene, key: "\(eventKey):scene")
        _ = await runShortcut(event: request.event, eventKey: eventKey)
    }

    /// Skips the scene but still runs the Shortcut. The scene is marked fired so a later
    /// transition does not ask about the same session and event again.
    func skip(_ request: SceneConfirmationRequest) async {
        guard let index = pendingConfirmations.firstIndex(of: request) else { return }
        pendingConfirmations.remove(at: index)
        let eventKey = "\(request.sessionID):\(request.event.rawValue)"
        markFired("\(eventKey):scene")
        _ = await runShortcut(event: request.event, eventKey: eventKey)
    }

    private func enqueueConfirmation(
        event: WorkoutEvent,
        sessionID: String,
        scene: SceneSelection
    ) {
        let request = SceneConfirmationRequest(
            event: event,
            sessionID: sessionID,
            scene: scene
        )
        guard !pendingConfirmations.contains(where: { $0.id == request.id }) else { return }
        pendingConfirmations.append(request)
    }

    private func runScene(_ selection: SceneSelection, key: String) async -> Bool {
        guard !hasFired(key) else { return false }
        markFired(key)
        if await sceneRunner.run(selection) { return true }
        // A refused or missing scene is retried on a later transition only.
        clearFired(key)
        return false
    }

    private func runShortcut(event: WorkoutEvent, eventKey: String) async -> Bool {
        let name = shortcut(for: event)
        guard !name.isEmpty else { return false }
        let key = "\(eventKey):shortcut"
        guard !hasFired(key), let url = Self.url(forShortcutNamed: name) else { return false }
        markFired(key)
        if await opener.open(url) { return true }
        clearFired(key)
        logger.error("the system refused the shortcut URL")
        return false
    }

    /// Runs a named Shortcut once, for the Settings test button. No dedupe, no session.
    @discardableResult
    func test(_ name: String) async -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = Self.url(forShortcutNamed: trimmed) else { return false }
        return await opener.open(url)
    }

    /// The scenes currently available from HomeKit, for the Settings pickers.
    func availableScenes() async -> [SceneSelection] {
        await sceneRunner.scenes()
    }

    /// Runs one scene once, for the Settings test button. No dedupe, no session.
    @discardableResult
    func testScene(_ selection: SceneSelection) async -> Bool {
        await sceneRunner.run(selection)
    }

    static func url(forShortcutNamed name: String) -> URL? {
        var components = URLComponents()
        components.scheme = "shortcuts"
        components.host = "run-shortcut"
        components.queryItems = [URLQueryItem(name: "name", value: name)]
        return components.url
    }

    // MARK: - Fired log

    private func hasFired(_ key: String) -> Bool {
        firedKeys().contains(key)
    }

    private func markFired(_ key: String) {
        var keys = firedKeys()
        keys.removeAll { $0 == key }
        keys.append(key)
        if keys.count > Self.firedLimit {
            keys.removeFirst(keys.count - Self.firedLimit)
        }
        defaults.set(keys, forKey: Self.firedKey)
    }

    private func clearFired(_ key: String) {
        defaults.set(firedKeys().filter { $0 != key }, forKey: Self.firedKey)
    }

    private func firedKeys() -> [String] {
        defaults.stringArray(forKey: Self.firedKey) ?? []
    }
}
