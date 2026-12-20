import XCTest

@testable import StrengthApp
import StrengthCore

/// Direct tests for the A1c #27 credential/forget/restore coordinator.
///
/// The AppModel-level credential-wipe suites remain the end-to-end parity gate; these tests
/// pin the coordinator's own ordering, pairing-identity fallbacks, journal preservation and
/// 401-only forget policy with fakes for the AppModel-owned state and capture bridge.
@MainActor
final class CredentialCoordinatorTests: XCTestCase {
    /// Shared ordered event log for the fake host and capture bridge.
    private final class EventLog {
        private(set) var entries: [String] = []

        func record(_ entry: String) {
            entries.append(entry)
        }
    }

    /// AppModel-owned state and reset hooks used by the coordinator under test.
    private final class FakeCredentialHost: CredentialCoordinatorHosting {
        let log: EventLog
        var credentialSession: IOSSession? {
            didSet {
                if credentialSession == nil, oldValue != nil { log.record("clearSession") }
            }
        }
        var credentialDevice: PairingDevice? {
            didSet {
                if credentialDevice == nil, oldValue != nil { log.record("clearDevice") }
            }
        }
        var credentialOfflinePairingDeviceId: String?
        private(set) var finishedMessage: String?
        private(set) var forgetFinished = false

        init(
            log: EventLog,
            session: IOSSession?,
            device: PairingDevice?,
            offlinePairingDeviceId: String?
        ) {
            self.log = log
            self.credentialSession = session
            self.credentialDevice = device
            self.credentialOfflinePairingDeviceId = offlinePairingDeviceId
        }

        func clearSecuredState() { log.record("clearSecuredState") }

        func resetExerciseState() { log.record("resetExerciseState") }

        func resetProgressState() { log.record("resetProgressState") }

        func resetHealthKitState() { log.record("resetHealthKitState") }

        func finishCredentialForget(message: String?) {
            log.record("finishForget(\(message ?? "nil"))")
            finishedMessage = message
            forgetFinished = true
        }
    }

    /// Capture bridge fake that records the credential coordinator's capture-dependent calls.
    private final class FakeCredentialCapture: CredentialCaptureBridging {
        let log: EventLog
        private(set) var stampCalls: [(serverId: String?, pairingDeviceId: String?)] = []
        private(set) var restoreCount = 0

        init(log: EventLog) {
            self.log = log
        }

        func stampCaptureOwner(serverId: String?, pairingDeviceId: String?) {
            stampCalls.append((serverId: serverId, pairingDeviceId: pairingDeviceId))
            log.record("stampOwner(server: \(serverId ?? "nil"), pairing: \(pairingDeviceId ?? "nil"))")
        }

        func restoreOfflineStateFromCapture() {
            restoreCount += 1
            log.record("restoreFromCapture")
        }
    }

    /// The objects one test needs, with a temporary defaults suite and journal file.
    private struct SUT {
        let coordinator: CredentialCoordinator
        let host: FakeCredentialHost
        let capture: FakeCredentialCapture
        let tokens: InMemoryTokenStore
        let store: PairedStore
        let watch: WatchPairingCoordinator
        let journal: MutationJournal
        let journalURL: URL
        let log: EventLog
        let defaults: UserDefaults
        let suite: String
    }

    private func makeSUT(
        sessionDeviceID: String? = "device-1",
        hasSession: Bool = true,
        device: PairingDevice? = PairingDevice(deviceID: "device-1", label: "iPhone"),
        offlinePairingDeviceId: String? = "offline-device",
        journalDeviceID: String? = "device-1",
        seedJournal: Bool = true,
        seedWatchLink: Bool = true
    ) throws -> SUT {
        let suite = "com.georgesdibpersonalteam.StrengthApp.credential-coordinator.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let store = PairedStore(defaults: defaults)
        store.serverURL = "http://127.0.0.1:8000"
        store.serverId = "server-1"
        store.device = device
        if seedWatchLink {
            store.watchLink = PairedWatch(
                deviceID: "watch-1",
                label: "Apple Watch",
                epoch: 1,
                ackEpoch: 1,
                configVersion: 1,
                revoked: false,
                lastAckAt: nil,
                homeBaseURL: nil
            )
        }
        let journalURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("credential-coordinator-journal-\(UUID().uuidString).json")
        let journal = MutationJournal(fileURL: journalURL)
        if seedJournal {
            try journal.record(PendingMutation(
                operationId: "journal-op",
                deviceId: journalDeviceID,
                serverURL: "http://127.0.0.1:8000",
                kind: .addSet,
                targetId: "workout-1",
                path: "/api/ios/v1/workouts/workout-1/sets",
                bodyData: Data("{}".utf8),
                createdAt: Date()
            ))
        }
        let tokens = InMemoryTokenStore(token: "token-abc")
        let client = IOSAPIClient(
            transport: StubTransport { _ in (500, Data()) },
            journal: journal
        )
        let watch = WatchPairingCoordinator(
            client: client,
            store: store,
            connectivity: nil,
            defaults: defaults
        )
        let log = EventLog()
        let session = hasSession
            ? IOSSession(
                baseURL: URL(string: "http://127.0.0.1:8000")!,
                token: "token-abc",
                deviceID: sessionDeviceID
            )
            : nil
        let host = FakeCredentialHost(
            log: log,
            session: session,
            device: device,
            offlinePairingDeviceId: offlinePairingDeviceId
        )
        let capture = FakeCredentialCapture(log: log)
        let coordinator = CredentialCoordinator(
            client: client,
            tokens: tokens,
            store: store,
            watchPairing: watch,
            host: host,
            capture: capture
        )
        return SUT(
            coordinator: coordinator,
            host: host,
            capture: capture,
            tokens: tokens,
            store: store,
            watch: watch,
            journal: journal,
            journalURL: journalURL,
            log: log,
            defaults: defaults,
            suite: suite
        )
    }

    private func cleanUp(_ sut: SUT) {
        try? FileManager.default.removeItem(at: sut.journalURL)
        sut.defaults.removePersistentDomain(forName: sut.suite)
    }

    /// Explicit forget stamps and preserves work, drops credentials and watch link, resets the
    /// host state, restores the capture and only then returns to pairing.
    func testForgetDeviceOrdersRevokeResetRestoreAndPreserve() throws {
        let sut = try makeSUT()
        defer { cleanUp(sut) }
        XCTAssertEqual(sut.watch.link?.deviceID, "watch-1")

        sut.coordinator.forgetDevice()

        XCTAssertEqual(sut.log.entries, [
            "stampOwner(server: server-1, pairing: device-1)",
            "clearDevice",
            "clearSession",
            "clearSecuredState",
            "resetExerciseState",
            "resetProgressState",
            "resetHealthKitState",
            "restoreFromCapture",
            "finishForget(nil)"
        ])
        XCTAssertEqual(sut.capture.stampCalls.count, 1)
        XCTAssertEqual(sut.capture.stampCalls.first?.serverId, "server-1")
        XCTAssertEqual(sut.capture.stampCalls.first?.pairingDeviceId, "device-1")
        XCTAssertEqual(sut.capture.restoreCount, 1)
        XCTAssertNil(sut.tokens.token)
        XCTAssertNil(sut.store.device)
        XCTAssertNil(sut.store.watchLink)
        XCTAssertNil(sut.watch.link)
        XCTAssertNil(sut.host.credentialSession)
        XCTAssertNil(sut.host.credentialDevice)
        XCTAssertTrue(sut.host.forgetFinished)
        XCTAssertNil(sut.host.finishedMessage)
        XCTAssertEqual(sut.journal.preservedCount(serverId: "server-1"), 1)
        let preserved = sut.journal.all(
            for: "device-1",
            serverURL: "http://127.0.0.1:8000",
            preservedServerId: "server-1"
        )
        XCTAssertEqual(preserved.map(\.operationId), ["journal-op"])
        XCTAssertEqual(preserved.first?.preservedPairingDeviceId, "device-1")
    }

    /// A 401 passes its message through to the pairing error and clears the pairing.
    func testForgetLocallyCarriesTheServerMessageToPairing() throws {
        let sut = try makeSUT()
        defer { cleanUp(sut) }

        sut.coordinator.forgetLocally(message: "This device is no longer paired.")

        XCTAssertTrue(sut.host.forgetFinished)
        XCTAssertEqual(sut.host.finishedMessage, "This device is no longer paired.")
        XCTAssertEqual(sut.log.entries.last, "finishForget(This device is no longer paired.)")
        XCTAssertNil(sut.tokens.token)
        XCTAssertNil(sut.store.device)
    }

    /// Only an authentication failure forgets; permission, transport and decoding errors keep
    /// the pairing and run no pre-forget work.
    func testForgetIfAuthenticationFailureForgetsOn401Only() throws {
        let sut = try makeSUT()
        defer { cleanUp(sut) }

        var beforeCalled = false
        XCTAssertFalse(sut.coordinator.forgetIfAuthenticationFailure(APIError.transport("offline")) {
            beforeCalled = true
        })
        XCTAssertFalse(sut.coordinator.forgetIfAuthenticationFailure(APIError.forbidden))
        XCTAssertFalse(sut.coordinator.forgetIfAuthenticationFailure(APIError.decoding))
        XCTAssertFalse(beforeCalled)
        XCTAssertTrue(sut.log.entries.isEmpty)
        XCTAssertEqual(sut.tokens.token, "token-abc")
        XCTAssertEqual(sut.store.device?.deviceID, "device-1")
        XCTAssertFalse(sut.host.forgetFinished)

        let forgot = sut.coordinator.forgetIfAuthenticationFailure(APIError.unauthorized) {
            beforeCalled = true
            sut.log.record("beforeForgetting")
        }

        XCTAssertTrue(forgot)
        XCTAssertTrue(beforeCalled)
        XCTAssertEqual(sut.log.entries.first, "beforeForgetting")
        XCTAssertEqual(sut.host.finishedMessage, APIError.unauthorized.errorDescription)
        XCTAssertNil(sut.tokens.token)
        XCTAssertNil(sut.store.device)
    }

    /// A coded `device_revoked` 403 is credential death and takes the same forget path as a 401.
    func testForgetIfAuthenticationFailureForgetsOnDeviceRevoked() throws {
        let sut = try makeSUT()
        defer { cleanUp(sut) }

        let revoked = APIError.server(
            status: 403,
            code: "device_revoked",
            message: "device revoked",
            fields: [:],
            details: [:]
        )

        XCTAssertTrue(sut.coordinator.forgetIfAuthenticationFailure(revoked))
        XCTAssertEqual(sut.host.finishedMessage, revoked.errorDescription)
        XCTAssertNil(sut.tokens.token)
        XCTAssertNil(sut.store.device)
    }

    /// The session's device id wins over the paired device and preserved capture owner.
    func testRevokePrefersTheSessionDeviceIdentity() throws {
        let sut = try makeSUT(
            sessionDeviceID: "session-device",
            device: PairingDevice(deviceID: "device-2", label: "iPhone"),
            offlinePairingDeviceId: "offline-3",
            journalDeviceID: "session-device"
        )
        defer { cleanUp(sut) }

        sut.coordinator.forgetDevice()

        XCTAssertEqual(sut.capture.stampCalls.first?.pairingDeviceId, "session-device")
        XCTAssertEqual(
            sut.journal.all(
                for: "session-device",
                serverURL: "http://127.0.0.1:8000",
                preservedServerId: "server-1"
            ).first?.preservedPairingDeviceId,
            "session-device"
        )
    }

    /// Without a session device id, the paired device identity is used for stamping and replay.
    func testRevokeFallsBackToThePairedDeviceIdentity() throws {
        let sut = try makeSUT(
            sessionDeviceID: nil,
            device: PairingDevice(deviceID: "device-2", label: "iPhone"),
            offlinePairingDeviceId: "offline-3",
            journalDeviceID: nil
        )
        defer { cleanUp(sut) }

        sut.coordinator.forgetDevice()

        XCTAssertEqual(sut.capture.stampCalls.first?.pairingDeviceId, "device-2")
        XCTAssertEqual(
            sut.journal.all(
                for: nil,
                serverURL: "http://127.0.0.1:8000",
                preservedServerId: "server-1"
            ).first?.preservedPairingDeviceId,
            "device-2"
        )
    }

    /// With no session or paired device, the preserved capture's owner is the last identity.
    func testRevokeFallsBackToThePreservedCaptureOwner() throws {
        let sut = try makeSUT(
            sessionDeviceID: nil,
            device: nil,
            offlinePairingDeviceId: "offline-3",
            journalDeviceID: nil
        )
        defer { cleanUp(sut) }

        sut.coordinator.forgetDevice()

        XCTAssertEqual(sut.capture.stampCalls.first?.pairingDeviceId, "offline-3")
        XCTAssertEqual(
            sut.journal.all(
                for: nil,
                serverURL: "http://127.0.0.1:8000",
                preservedServerId: "server-1"
            ).first?.preservedPairingDeviceId,
            "offline-3"
        )
    }

    /// A forget without a live session still clears the stored credentials, restores the
    /// preserved capture and returns to pairing, but cannot stamp or preserve a session journal.
    func testForgetWithoutALiveSessionStillClearsAndRestores() throws {
        let sut = try makeSUT(hasSession: false, seedJournal: false)
        defer { cleanUp(sut) }

        sut.coordinator.forgetLocally(message: nil)

        XCTAssertTrue(sut.capture.stampCalls.isEmpty)
        XCTAssertEqual(sut.capture.restoreCount, 1)
        XCTAssertNil(sut.tokens.token)
        XCTAssertNil(sut.store.device)
        XCTAssertTrue(sut.host.forgetFinished)
        XCTAssertNil(sut.host.credentialSession)
        XCTAssertNil(sut.host.credentialDevice)
        XCTAssertFalse(sut.log.entries.contains { $0.hasPrefix("stampOwner") })
    }

}
