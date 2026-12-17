import Foundation
import XCTest
@testable import StrengthApp
import StrengthCore

// Reusable phone and watch stacks for the automated fault-injection matrix.

extension FaultWatchConnectivity {
    /// Every watch handoff envelope handed to the transport so far, in order, across both
    /// user-info and file transfers.
    var sentEnvelopes: [WatchHandoffEnvelope] {
        var envelopes: [WatchHandoffEnvelope] = []
        for userInfo in sentUserInfos {
            if let envelope = WatchHandoffEnvelope.decodeMessage(userInfo) {
                envelopes.append(envelope)
            }
        }
        for file in sentFiles {
            if let envelope = WatchHandoffEnvelope.decodeFile(file.data) {
                envelopes.append(envelope)
            }
        }
        return envelopes
    }

    /// Every watch operation sent so far, in transport order and within-envelope order.
    var sentOperations: [WatchHandoffOperation] {
        sentEnvelopes.flatMap(\.operations)
    }
}

/// A phone-side `AppModel` over a temporary capture store, pairing defaults and shared fault
/// transport. `relaunch` builds a fresh model over the same capture and defaults, simulating an
/// app kill and relaunch.
@MainActor
final class FaultPhoneEnvironment {
    let clock: TestClock
    let server: FaultServerTransport
    let transport: any HTTPTransport
    let capture: CaptureStoreHarness
    let defaultsSuite: String
    let settingsSuite: String
    let defaults: UserDefaults
    let settings: UserDefaults
    let pairedStore: PairedStore
    private(set) var connectivity: FaultWatchConnectivity
    private(set) var model: AppModel

    init(
        server: FaultServerTransport,
        clock: TestClock,
        transport: (any HTTPTransport)? = nil,
        connectivity: FaultWatchConnectivity? = nil,
        capture: CaptureStoreHarness? = nil,
        prefix: String = "fault-phone"
    ) throws {
        self.clock = clock
        self.server = server
        self.transport = transport ?? server
        let resolvedConnectivity = connectivity ?? FaultWatchConnectivity()
        self.connectivity = resolvedConnectivity
        let resolvedCapture = try capture ?? CaptureStoreHarness(clock: clock, prefix: prefix)
        self.capture = resolvedCapture
        let suite = "OfflineFaultMatrix-\(UUID().uuidString)"
        let settingsSuite = "OfflineFaultMatrixSettings-\(UUID().uuidString)"
        self.defaultsSuite = suite
        self.settingsSuite = settingsSuite
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        self.defaults = defaults
        let settings = UserDefaults(suiteName: settingsSuite)!
        settings.removePersistentDomain(forName: settingsSuite)
        self.settings = settings
        let paired = PairedStore(defaults: defaults)
        paired.serverURL = server.baseURL
        paired.homeServerURL = server.baseURL
        paired.serverId = "server-fault"
        paired.device = PairingDevice(deviceID: "device-1", label: "iPhone")
        paired.watchLink = FaultTestData.watchLink()
        self.pairedStore = paired
        UserDefaults.standard.removeObject(forKey: "workout.activeExercises")
        UserDefaults.standard.removeObject(forKey: "watch.handoff.addSetIndexes.v1")
        self.model = Self.makeModel(
            transport: self.transport,
            capture: resolvedCapture.store,
            paired: paired,
            settings: settings,
            connectivity: resolvedConnectivity
        )
    }

    /// Launches the current model as the app would after cold start.
    func launch() async {
        await model.onLaunch()
    }

    /// Stops the current coordinator, then builds a fresh model over the same capture file and
    /// pairing defaults as a phone kill and relaunch would.
    @discardableResult
    func relaunch(connectivity: FaultWatchConnectivity? = nil) -> AppModel {
        model.watchPairing.stop()
        let nextConnectivity = connectivity ?? FaultWatchConnectivity()
        self.connectivity = nextConnectivity
        let paired = PairedStore(defaults: defaults)
        paired.serverURL = server.baseURL
        paired.homeServerURL = server.baseURL
        paired.serverId = "server-fault"
        paired.device = PairingDevice(deviceID: "device-1", label: "iPhone")
        paired.watchLink = FaultTestData.watchLink()
        let nextModel = Self.makeModel(
            transport: transport,
            capture: capture.store,
            paired: paired,
            settings: settings,
            connectivity: nextConnectivity
        )
        self.model = nextModel
        return nextModel
    }

    /// Stops the coordinator and removes the temporary capture and defaults.
    func cleanUp() {
        model.watchPairing.stop()
        defaults.removePersistentDomain(forName: defaultsSuite)
        settings.removePersistentDomain(forName: settingsSuite)
        UserDefaults.standard.removeObject(forKey: "workout.activeExercises")
        UserDefaults.standard.removeObject(forKey: "watch.handoff.addSetIndexes.v1")
        capture.cleanUp()
    }

    private static func makeModel(
        transport: any HTTPTransport,
        capture: OfflineCaptureStore,
        paired: PairedStore,
        settings: UserDefaults,
        connectivity: FaultWatchConnectivity
    ) -> AppModel {
        AppModel(
            client: IOSAPIClient(transport: transport),
            tokens: InMemoryTokenStore(token: "token-abc"),
            store: paired,
            healthKitDefaults: settings,
            offlineStore: capture,
            watchConnectivity: connectivity,
            phoneHealthKitWriter: FakePhoneHealthKitWorkoutWriter()
        )
    }
}

/// Awaits acknowledgement progress from the shared transport without polling or fixed sleeps.
/// The deadline is only a bounded failure guard for a broken implementation.
@MainActor
func awaitFaultAcks(
    _ connectivity: FaultWatchConnectivity,
    count: Int,
    file: StaticString = #filePath,
    line: UInt = #line
) async -> [WatchHandoffAck] {
    do {
        return try await AsyncDeadline.run(seconds: 4) {
            await connectivity.waitForAcks(count: count)
        }
    } catch {
        XCTFail("timed out waiting for \(count) acknowledgement(s)", file: file, line: line)
        return connectivity.acks
    }
}

/// A watch-side engine stack over a temporary capture store and the shared handoff transport.
@MainActor
final class FaultWatchEnvironment {
    let clock: TestClock
    let capture: CaptureStoreHarness

    init(clock: TestClock, prefix: String = "fault-watch") throws {
        self.clock = clock
        self.capture = try CaptureStoreHarness(clock: clock, prefix: prefix)
    }

    /// Builds a watch engine over a fresh store handle on the same capture file, optionally
    /// wired to the durable handoff transport.
    func makeEngine(handoff: FaultWatchConnectivity? = nil) -> WatchExecutionEngine {
        let client = IOSAPIClient(transport: AsyncStubTransport { _ in
            throw APIError.transport("the watch has no server connection")
        })
        let store = OfflineCaptureStore(fileURL: capture.fileURL, now: clock.provider)
        let engine = WatchExecutionEngine(
            client: client,
            store: store,
            relay: nil,
            requiresPhoneRelay: true,
            now: clock.provider
        )
        engine.cachedPlan = FaultTestData.watchPlanCache()
        engine.handoffTransport = handoff
        return engine
    }

    /// Wires the watch engine's acknowledgement consumption to the shared transport.
    func bind(_ engine: WatchExecutionEngine, to connectivity: FaultWatchConnectivity) {
        connectivity.onAck = { [weak engine] ack in
            _ = engine?.applyHandoffAck(ack)
        }
    }

    /// Starts a local session without a phone, then accepts the start operation so a test can
    /// isolate the operation it is exercising.
    func startLocal(_ engine: WatchExecutionEngine) async throws {
        engine.cachedPlan = FaultTestData.watchPlanCache()
        let started = await engine.start(
            issuedPlanID: "plan-1",
            session: watchSession()
        )
        XCTAssertTrue(started)
        try acceptOperations(engine, kind: .start)
    }

    /// Accepts every pending operation of the given kind directly on the engine, without a phone.
    func acceptOperations(_ engine: WatchExecutionEngine, kind: OfflineOperationKind) throws {
        let operations = try capture.store.load().operations.filter { $0.kind == kind }
        for operation in operations {
            _ = engine.applyHandoffAck(WatchHandoffAck(
                operationId: operation.operationId,
                status: .accepted,
                held: true
            ))
        }
    }

    /// Records one set locally and clears its telemetry batch, leaving only the add-set queued.
    @discardableResult
    func recordIsolatedSet(
        _ engine: WatchExecutionEngine,
        entry: WatchExecutionEngine.SetEntry = WatchExecutionEngine.SetEntry(
            exerciseId: "competition_squat",
            planItemIndex: 0,
            setIndex: 1,
            loadKg: 140,
            reps: 3,
            rir: 2,
            velocityMps: 0.62
        )
    ) throws -> WatchExecutionEngine.CaptureResult {
        try engine.selectItem(0)
        try engine.beginSet(loadKg: entry.loadKg ?? 140, reps: entry.reps)
        let result = engine.recordSet(entry)
        XCTAssertTrue(result.persisted)
        try acceptOperations(engine, kind: .executionEvents)
        return result
    }

    /// The watch session used by the engine's ledger operations.
    func watchSession() -> IOSSession {
        IOSSession(
            baseURL: URL(string: FaultTestData.baseURL)!,
            token: "watch-token",
            deviceID: FaultTestData.watchDeviceID
        )
    }

    /// Removes the temporary capture directory.
    func cleanUp() {
        capture.cleanUp()
    }
}
