import XCTest

@testable import StrengthApp
import StrengthCore

/// #42 item 12, client half: one persisted Idempotency-Key per pairing flow, reused unchanged
/// on an identical retry (including after a relaunch) so the server can replay a lost success
/// response, and rotated or cleared whenever a new flow starts.
@MainActor
final class PairingIdempotencyKeyTests: XCTestCase {
    private func makeDefaults() -> (UserDefaults, String) {
        let suite = "com.georgesdibpersonalteam.StrengthApp.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    private var baseURL: URL { URL(string: "http://127.0.0.1:8000")! }

    // MARK: Stored key lifecycle

    func testPairingKeyPersistsAndIsReusedForTheIdenticalRequestAcrossRelaunch() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PairedStore(defaults: defaults)

        let key = store.pairingKey(baseURL: baseURL, code: "12345678", label: "iPhone")

        XCTAssertNotNil(UUID(uuidString: key), "the server requires a UUID key")
        XCTAssertEqual(store.pairingIdempotencyKey, key)
        XCTAssertNotNil(store.pairingIdempotencyKeyCreatedAt)

        // Relaunch-equivalent: a fresh store over the same defaults reuses the key unchanged
        // for the identical request instead of minting a second operation.
        let relaunched = PairedStore(defaults: defaults)
        XCTAssertEqual(
            relaunched.pairingKey(baseURL: baseURL, code: "12345678", label: "iPhone"),
            key
        )
    }

    func testPairingKeyRotatesWhenTheRequestChanges() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PairedStore(defaults: defaults)

        let original = store.pairingKey(baseURL: baseURL, code: "12345678", label: "iPhone")
        // A corrected code, a changed label and a different server address are each a new
        // pairing flow: reusing the old key would draw a server idempotency_conflict.
        let correctedCode = store.pairingKey(baseURL: baseURL, code: "87654321", label: "iPhone")
        let changedLabel = store.pairingKey(baseURL: baseURL, code: "87654321", label: "Gym iPhone")
        let changedServer = store.pairingKey(
            baseURL: URL(string: "http://192.168.1.10:8000")!,
            code: "87654321",
            label: "Gym iPhone"
        )
        XCTAssertNotEqual(correctedCode, original)
        XCTAssertNotEqual(changedLabel, correctedCode)
        XCTAssertNotEqual(changedServer, changedLabel)
        XCTAssertEqual(store.pairingIdempotencyKey, changedServer)
    }

    func testPairingKeyRotatesAfterTheServerReplayWindow() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PairedStore(defaults: defaults)
        let start = Date(timeIntervalSince1970: 1_700_000_000)

        let key = store.pairingKey(
            baseURL: baseURL, code: "12345678", label: "iPhone", now: start
        )
        XCTAssertEqual(
            store.pairingKey(
                baseURL: baseURL, code: "12345678", label: "iPhone",
                now: start.addingTimeInterval(59 * 60)
            ),
            key,
            "inside the one-hour replay window the identical retry reuses the key"
        )

        let rotated = store.pairingKey(
            baseURL: baseURL, code: "12345678", label: "iPhone",
            now: start.addingTimeInterval(61 * 60)
        )
        XCTAssertNotEqual(rotated, key)
        XCTAssertEqual(store.pairingIdempotencyKey, rotated)
        XCTAssertEqual(
            store.pairingIdempotencyKeyCreatedAt,
            start.addingTimeInterval(61 * 60)
        )
    }

    func testClearingThePairingKeyClearsItsMetadataAndStartsAFreshFlow() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PairedStore(defaults: defaults)
        let key = store.pairingKey(baseURL: baseURL, code: "12345678", label: "iPhone")

        store.pairingIdempotencyKey = nil

        XCTAssertNil(store.pairingIdempotencyKey)
        XCTAssertNil(store.pairingIdempotencyKeyCreatedAt)
        XCTAssertNotEqual(
            store.pairingKey(baseURL: baseURL, code: "12345678", label: "iPhone"),
            key
        )
    }

    // MARK: Pairing flow

    private func preparePairing(_ model: AppModel, code: String = "1234 5678") {
        model.serverURLText = "http://127.0.0.1:8000"
        model.pairingCodeText = code
        model.pairingLabelText = "iPhone"
    }

    func testLostPairingResponseRetriesWithTheSameKeyAcrossRelaunchAndClearsOnSuccess() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PairedStore(defaults: defaults)
        var pairKeys: [String] = []
        var pairAttempts = 0
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/pair":
                pairKeys.append(request.value(forHTTPHeaderField: "Idempotency-Key") ?? "")
                pairAttempts += 1
                // The success response is lost: the server may have minted the device, but
                // this phone never saw its token.
                if pairAttempts == 1 { throw URLError(.timedOut) }
                return (200, Data(Fixtures.pair.utf8))
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrap.utf8))
            case "/api/ios/v1/today":
                return (200, Data(Fixtures.today.utf8))
            default:
                return (404, Data())
            }
        }

        let model = AppModel(
            client: IOSAPIClient(transport: transport),
            tokens: InMemoryTokenStore(),
            store: store
        )
        await model.onLaunch()
        preparePairing(model)
        await model.pair()

        XCTAssertEqual(model.phase, .pairing)
        XCTAssertEqual(pairKeys.count, 1)
        XCTAssertFalse(pairKeys[0].isEmpty)
        XCTAssertEqual(store.pairingIdempotencyKey, pairKeys[0])

        // Relaunch-equivalent: a new model over the same store re-enters the identical
        // request and must name the same operation so the server replays the original token.
        let relaunched = AppModel(
            client: IOSAPIClient(transport: transport),
            tokens: InMemoryTokenStore(),
            store: PairedStore(defaults: defaults)
        )
        preparePairing(relaunched)
        await relaunched.pair()

        XCTAssertEqual(relaunched.phase, .paired)
        XCTAssertEqual(pairKeys.count, 2)
        XCTAssertEqual(pairKeys[1], pairKeys[0])
        // Success ends the flow: no key is left for a later pairing to reuse.
        XCTAssertNil(store.pairingIdempotencyKey)
        XCTAssertNil(store.pairingIdempotencyKeyCreatedAt)
    }

    func testPairingConflictClearsTheStoredKeyAndGuidesToAFreshCode() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PairedStore(defaults: defaults)
        var pairKeys: [String] = []
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/pair":
                pairKeys.append(request.value(forHTTPHeaderField: "Idempotency-Key") ?? "")
                let body = #"{"error":"idempotency key was already used with a different pairing request","code":"idempotency_conflict"}"#
                return (409, Data(body.utf8))
            default:
                return (404, Data())
            }
        }
        let model = AppModel(
            client: IOSAPIClient(transport: transport),
            tokens: InMemoryTokenStore(),
            store: store
        )
        await model.onLaunch()
        preparePairing(model)

        await model.pair()

        XCTAssertEqual(model.phase, .pairing)
        XCTAssertTrue(model.pairingError?.contains("fresh code") == true)
        XCTAssertEqual(pairKeys.count, 1)
        // The conflicted key is dropped so the next attempt is a new flow, not a reuse.
        XCTAssertNil(store.pairingIdempotencyKey)

        transport.handler = { request in
            switch request.url?.path {
            case "/api/ios/v1/pair":
                pairKeys.append(request.value(forHTTPHeaderField: "Idempotency-Key") ?? "")
                return (200, Data(Fixtures.pair.utf8))
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrap.utf8))
            case "/api/ios/v1/today":
                return (200, Data(Fixtures.today.utf8))
            default:
                return (404, Data())
            }
        }
        preparePairing(model, code: "8765 4321")
        await model.pair()

        XCTAssertEqual(model.phase, .paired)
        XCTAssertEqual(pairKeys.count, 2)
        XCTAssertNotEqual(pairKeys[1], pairKeys[0])
    }

    func testCorrectedPairingCodeStartsANewFlowWithAFreshKey() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PairedStore(defaults: defaults)
        var pairKeys: [String] = []
        var pairAttempts = 0
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/pair":
                pairKeys.append(request.value(forHTTPHeaderField: "Idempotency-Key") ?? "")
                pairAttempts += 1
                if pairAttempts == 1 {
                    return (401, Data(#"{"error":"wrong pairing code"}"#.utf8))
                }
                return (200, Data(Fixtures.pair.utf8))
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrap.utf8))
            case "/api/ios/v1/today":
                return (200, Data(Fixtures.today.utf8))
            default:
                return (404, Data())
            }
        }
        let model = AppModel(
            client: IOSAPIClient(transport: transport),
            tokens: InMemoryTokenStore(),
            store: store
        )
        await model.onLaunch()
        preparePairing(model)
        await model.pair()
        XCTAssertEqual(model.phase, .pairing)

        // Restarting code entry with a different code is a new flow with a fresh key, so the
        // corrected attempt cannot conflict with the wrong-code attempt.
        preparePairing(model, code: "8765 4321")
        await model.pair()

        XCTAssertEqual(model.phase, .paired)
        XCTAssertEqual(pairKeys.count, 2)
        XCTAssertNotEqual(pairKeys[1], pairKeys[0])
        XCTAssertNil(store.pairingIdempotencyKey)
    }

    func testForgettingThePairingClearsAnyStoredPairingKey() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PairedStore(defaults: defaults)
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/pair":
                return (200, Data(Fixtures.pair.utf8))
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrap.utf8))
            case "/api/ios/v1/today":
                return (200, Data(Fixtures.today.utf8))
            default:
                return (404, Data())
            }
        }
        let model = AppModel(
            client: IOSAPIClient(transport: transport),
            tokens: InMemoryTokenStore(),
            store: store
        )
        preparePairing(model)
        await model.pair()
        XCTAssertEqual(model.phase, .paired)

        // A stale key from an interrupted flow must not survive the forget into the next
        // pairing.
        _ = store.pairingKey(baseURL: baseURL, code: "12345678", label: "iPhone")
        XCTAssertNotNil(store.pairingIdempotencyKey)

        model.forgetDevice()

        XCTAssertEqual(model.phase, .pairing)
        XCTAssertNil(store.pairingIdempotencyKey)
        XCTAssertNil(store.pairingIdempotencyKeyCreatedAt)
    }
}
