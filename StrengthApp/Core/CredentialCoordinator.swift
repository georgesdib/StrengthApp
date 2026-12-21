import Combine
import Foundation
import StrengthCore

/// AppModel-owned state and reset surfaces the credential coordinator drives during a forget.
///
/// The #27 pilot moves credential behavior, not published state: `AppModel` keeps its
/// `@Published` properties and implements these hooks. A later slice that moves credential
/// state to the coordinator updates this interface instead of duplicating state in both places.
@MainActor
protocol CredentialCoordinatorHosting: AnyObject {
    /// The live session, used to preserve its journal before the credentials are dropped.
    var credentialSession: IOSSession? { get set }
    /// The paired phone identity; nil once the credentials have been revoked.
    var credentialDevice: PairingDevice? { get set }
    /// Fallback pairing identity from the preserved capture when there is no live session or
    /// paired device left to read it from.
    var credentialOfflinePairingDeviceId: String? { get }

    /// Clear every authenticated read that belonged to the old pairing.
    func clearSecuredState()
    /// Clear the exercise catalogue, detail and history state.
    func resetExerciseState()
    /// Clear progress, prescription, mutation and saving state.
    func resetProgressState()
    /// Turn Health integration off for a device that is no longer paired.
    func resetHealthKitState()
    /// Return the app to pairing after the resets and capture restore have finished.
    func finishCredentialForget(message: String?)
}

/// The capture-dependent steps the credential flow runs.
///
/// Only the two steps the credential flow actually calls live here: stamping the owner before
/// revocation and restoring the capture-backed surfaces after a forget. Since #28 this interface
/// is implemented by `OfflineCaptureCoordinator`, so the credential coordinator never holds the
/// store.
@MainActor
protocol CredentialCaptureBridging: AnyObject {
    /// Stamp the capture with its server and pairing identity while it is empty or unowned.
    func stampCaptureOwner(serverId: String?, pairingDeviceId: String?)
    /// Rebuild the capture-backed in-memory surfaces without touching disk.
    func restoreOfflineStateFromCapture()
}

/// Coordinates local credential revocation and the forget/restore path (A1c #27).
///
/// The pilot extracts credential behavior from `AppModel`, which stays the `ObservableObject`
/// facade and state owner. This coordinator owns the order and policy of a forget: stamp and
/// preserve the work that must survive, drop the watch link, token and device identity, reset the
/// authenticated surfaces through the host, restore the preserved capture through the capture
/// bridge, and only then return to pairing.
///
/// It owns no published state in this slice, so no view observes it yet. It conforms to
/// `ObservableObject` so a later slice can move published credential state here without changing
/// the observation contract. It is created by `AppModel`, never a `.shared` singleton.
@MainActor
final class CredentialCoordinator: ObservableObject {
    private let client: IOSAPIClient
    private let tokens: TokenStoring
    private let store: PairedStore
    private let watchPairing: WatchPairingCoordinator

    /// AppModel-owned state and reset hooks; wired by `AppModel` after initialization.
    weak var host: (any CredentialCoordinatorHosting)?
    /// Capture-dependent steps; wired to `OfflineCaptureCoordinator` since #28.
    weak var capture: (any CredentialCaptureBridging)?

    /// Creates the coordinator with the shared client, credential store and watch pairing.
    ///
    /// `host` and `capture` are assigned by the owner after initialization because the owner
    /// supplies them as itself; tests can pass fakes directly.
    init(
        client: IOSAPIClient,
        tokens: TokenStoring,
        store: PairedStore,
        watchPairing: WatchPairingCoordinator,
        host: (any CredentialCoordinatorHosting)? = nil,
        capture: (any CredentialCaptureBridging)? = nil
    ) {
        self.client = client
        self.tokens = tokens
        self.store = store
        self.watchPairing = watchPairing
        self.host = host
        self.capture = capture
    }

    /// Explicitly forget the pairing from Settings.
    func forgetDevice() {
        forgetLocally(message: nil)
    }

    /// Forget the credentials after a revoked or invalid credential, or an explicit forget.
    ///
    /// Only credentials and session identity are dropped. The offline capture and mutation
    /// journal are kept so captured work survives and can sync after a re-pair; in-memory
    /// surfaces are reset and the app returns to pairing with the preserved capture available.
    func forgetLocally(message: String?) {
        guard let host, let capture else {
            assertionFailure("CredentialCoordinator must be wired to its host and capture bridge.")
            return
        }
        revokeCredentials(host: host, capture: capture)
        host.clearSecuredState()
        host.resetExerciseState()
        host.resetProgressState()
        host.resetHealthKitState()
        capture.restoreOfflineStateFromCapture()
        host.finishCredentialForget(message: message)
    }

    /// Forget only when the error is an authentication failure (HTTP 401 or 403 `device_revoked`).
    ///
    /// A 403 is a permission failure and keeps the pairing and captured work; transport,
    /// decoding and 5xx errors are not credential failures either. The optional callback runs
    /// before the forget starts so a caller can apply its own pre-forget transition in the
    /// original order.
    ///
    /// - Returns: true when the error caused a forget.
    @discardableResult
    func forgetIfAuthenticationFailure(
        _ error: Error,
        beforeForgetting: () -> Void = {}
    ) -> Bool {
        guard let api = error as? APIError, api.isAuthenticationFailure else { return false }
        beforeForgetting()
        forgetLocally(message: api.errorDescription)
        return true
    }

    /// Drop the watch link, token and device identity; keep the journal and offline capture and
    /// mark both with the server/pairing identity they belong to.
    private func revokeCredentials(
        host: any CredentialCoordinatorHosting,
        capture: any CredentialCaptureBridging
    ) {
        if let session = host.credentialSession {
            let pairing = session.deviceID
                ?? host.credentialDevice?.deviceID
                ?? host.credentialOfflinePairingDeviceId
            capture.stampCaptureOwner(serverId: store.serverId, pairingDeviceId: pairing)
            client.preserveJournal(
                for: session,
                serverId: store.serverId,
                pairingDeviceId: pairing
            )
        }
        watchPairing.reset()
        tokens.delete()
        store.device = nil
        // Forgetting ends any pairing flow: the next pairing attempt mints a fresh
        // Idempotency-Key instead of reusing one bound to the forgotten pairing's request.
        store.pairingIdempotencyKey = nil
        store.clearWatchLink()
        host.credentialDevice = nil
        host.credentialSession = nil
    }
}
