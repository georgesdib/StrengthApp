import CryptoKit
import Foundation
import StrengthCore

/// Build-time constants for the app: the development-only default server URL and the version
/// string shown in Settings.
enum AppConfig {
    #if DEBUG
    /// Simulator/development convenience only. Release starts empty so a wrong default never
    /// reaches the owner's phone.
    static let defaultServerURL = "http://127.0.0.1:8000"
    #else
    static let defaultServerURL = ""
    #endif

    static var versionText: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        return "\(version ?? "?") (\(build ?? "?"))"
    }
}

/// The non-secret identity of one paired device: a stable id and the label the athlete sees.
struct PairingDevice: Codable, Equatable {
    let deviceID: String
    let label: String
}

/// Non-secret phone-side state for the one watch paired with this phone. The watch token is
/// deliberately absent: it lives only in memory until the watch acknowledges it.
struct PairedWatch: Codable, Equatable {
    var deviceID: String
    var label: String
    var epoch: Int
    var ackEpoch: Int
    var configVersion: Int
    var revoked: Bool
    var lastAckAt: String?
    var homeBaseURL: String? = nil
}

/// Non-secret paired-device metadata. The token lives only in the Keychain.
final class PairedStore {
    private let defaults: UserDefaults
    private let serverURLKey = "ios.serverURL"
    private let serverIdKey = "ios.server.id"
    private let homeServerURLKey = "ios.server.homeURL"
    private let awayServerURLKey = "ios.server.awayURL"
    private let preferHomeKey = "ios.server.preferHome"
    private let deviceKey = "ios.paired.device"
    private let watchConfigVersionKey = "ios.watch.configVersion"
    private let watchMintKeyKey = "ios.watch.mintIdempotencyKey"
    private let watchMintCreatedAtKey = "ios.watch.mintIdempotencyKey.createdAt"
    private let pairingIdempotencyKeyKey = "ios.pairing.idempotencyKey"
    private let pairingIdempotencyKeyCreatedAtKey = "ios.pairing.idempotencyKey.createdAt"
    private let pairingIdempotencyKeyFingerprintKey = "ios.pairing.idempotencyKey.request"
    private let watchLinkKey = SharedDefaultsKeys.watchLink

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// The address currently in use. Kept for compatibility with builds before the Home/Away
    /// split, and refreshed whenever the selected route changes.
    var serverURL: String? {
        get { defaults.string(forKey: serverURLKey) }
        set { defaults.setValue(newValue, forKey: serverURLKey) }
    }

    /// The server's own identity, stored at pairing so caches follow the pairing rather than the
    /// address used to reach it (plan §22.5 P0c).
    var serverId: String? {
        get { defaults.string(forKey: serverIdKey) }
        set { defaults.setValue(newValue, forKey: serverIdKey) }
    }

    var homeServerURL: String? {
        get { defaults.string(forKey: homeServerURLKey) }
        set { defaults.setValue(newValue, forKey: homeServerURLKey) }
    }

    var awayServerURL: String? {
        get { defaults.string(forKey: awayServerURLKey) }
        set { defaults.setValue(newValue, forKey: awayServerURLKey) }
    }

    /// Home is preferred by default. Turning this off is the manual Away override; when it is
    /// on, the app selects Home only if that address answers a short reachability probe.
    var preferHome: Bool {
        get {
            guard defaults.object(forKey: preferHomeKey) != nil else { return true }
            return defaults.bool(forKey: preferHomeKey)
        }
        set { defaults.setValue(newValue, forKey: preferHomeKey) }
    }

    /// Existing installations used one server URL. Treat it as Home; Away stays empty so the
    /// old single-address behaviour is preserved until the owner adds an Away address.
    func migrateServerConfigurationIfNeeded() {
        let hadHome = defaults.object(forKey: homeServerURLKey) != nil
        if !hadHome, let legacy = serverURL, !legacy.isEmpty {
            homeServerURL = legacy
        }
        if defaults.object(forKey: watchConfigVersionKey) == nil {
            watchConfigVersion = 1
        }
        if !hadHome, homeServerURL != nil {
            _ = bumpWatchConfigVersion()
        }
    }

    /// Phone-local monotonic version for the watch's Home URL/config. It is independent of the
    /// server credential epoch and starts at 1 for a new install.
    var watchConfigVersion: Int {
        get {
            let value = defaults.integer(forKey: watchConfigVersionKey)
            return value > 0 ? value : 1
        }
        set { defaults.set(max(1, newValue), forKey: watchConfigVersionKey) }
    }

    /// The Idempotency-Key for a watch-mint attempt that has not been adopted yet.
    ///
    /// Kept across retries and relaunches so a lost 201 retry names the same operation and the
    /// server can replay the original watch credential instead of revoking it and minting a
    /// replacement. Cleared when the minted credential is adopted or the pairing is forgotten.
    var watchMintIdempotencyKey: String? {
        get { defaults.string(forKey: watchMintKeyKey) }
        set {
            defaults.setValue(newValue, forKey: watchMintKeyKey)
            if newValue == nil {
                defaults.removeObject(forKey: watchMintCreatedAtKey)
            } else if defaults.object(forKey: watchMintCreatedAtKey) == nil {
                defaults.set(Date(), forKey: watchMintCreatedAtKey)
            }
        }
    }

    var watchMintIdempotencyKeyCreatedAt: Date? {
        get { defaults.object(forKey: watchMintCreatedAtKey) as? Date }
        set {
            if let newValue {
                defaults.set(newValue, forKey: watchMintCreatedAtKey)
            } else {
                defaults.removeObject(forKey: watchMintCreatedAtKey)
            }
        }
    }

    /// How long the server replays a pairing under the same Idempotency-Key and identical
    /// request (one hour). A stored key older than this can no longer recover a lost success
    /// response, so the next attempt rotates to a fresh key instead of naming a dead operation.
    static let pairingKeyReplayWindow: TimeInterval = 60 * 60

    /// The Idempotency-Key for a phone-pairing attempt that has not succeeded yet.
    ///
    /// Persisted before the first attempt and kept across retries and relaunches so a lost
    /// success response can be replayed by the server (same key, identical request) instead of
    /// stranding the minted device's token. The key is bound to a fingerprint of the exact
    /// request it first named (see `pairingKey(baseURL:code:label:now:)`): editing the server
    /// address, code or label is a new pairing flow and rotates to a fresh key at the next
    /// attempt, while re-entering the identical request after a relaunch reuses it. Cleared on
    /// successful pairing, on a server `idempotency_conflict`, and when the pairing is forgotten.
    var pairingIdempotencyKey: String? {
        get { defaults.string(forKey: pairingIdempotencyKeyKey) }
        set {
            defaults.setValue(newValue, forKey: pairingIdempotencyKeyKey)
            if newValue == nil {
                defaults.removeObject(forKey: pairingIdempotencyKeyCreatedAtKey)
                defaults.removeObject(forKey: pairingIdempotencyKeyFingerprintKey)
            } else if defaults.object(forKey: pairingIdempotencyKeyCreatedAtKey) == nil {
                defaults.set(Date(), forKey: pairingIdempotencyKeyCreatedAtKey)
            }
        }
    }

    var pairingIdempotencyKeyCreatedAt: Date? {
        get { defaults.object(forKey: pairingIdempotencyKeyCreatedAtKey) as? Date }
        set {
            if let newValue {
                defaults.set(newValue, forKey: pairingIdempotencyKeyCreatedAtKey)
            } else {
                defaults.removeObject(forKey: pairingIdempotencyKeyCreatedAtKey)
            }
        }
    }

    /// The Idempotency-Key to send with one pairing attempt, generating and persisting it
    /// before the attempt when this request has none yet.
    ///
    /// The stored key is reused only while it still names this exact request and is inside the
    /// server's replay window; a changed address, code or label, or an aged-out key, starts a
    /// new pairing flow with a fresh key rather than risking a server `idempotency_conflict`.
    /// `code` and `label` must already be normalized, as the fingerprint binds the key to the
    /// request as sent.
    func pairingKey(baseURL: URL, code: String, label: String, now: Date = Date()) -> String {
        let fingerprint = Self.pairingRequestFingerprint(
            baseURL: baseURL, code: code, label: label
        )
        if let existing = pairingIdempotencyKey, !existing.isEmpty,
           defaults.string(forKey: pairingIdempotencyKeyFingerprintKey) == fingerprint {
            if let createdAt = pairingIdempotencyKeyCreatedAt {
                if now.timeIntervalSince(createdAt) <= Self.pairingKeyReplayWindow {
                    return existing
                }
            } else {
                // A key without age metadata gets one full replay window from now before
                // rotating, preserving a potentially lost success response.
                pairingIdempotencyKeyCreatedAt = now
                return existing
            }
        }
        let key = UUID().uuidString.lowercased()
        pairingIdempotencyKey = key
        pairingIdempotencyKeyCreatedAt = now
        defaults.set(fingerprint, forKey: pairingIdempotencyKeyFingerprintKey)
        return key
    }

    /// A digest of the exact pairing request a key names. The pairing code itself is never
    /// stored; the digest only answers whether a retry is the identical request.
    private static func pairingRequestFingerprint(
        baseURL: URL, code: String, label: String
    ) -> String {
        let material = baseURL.absoluteString + "\n" + code + "\n" + label
        return SHA256.hash(data: Data(material.utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    @discardableResult
    func bumpWatchConfigVersion() -> Int {
        let next = watchConfigVersion + 1
        watchConfigVersion = next
        return next
    }

    var watchLink: PairedWatch? {
        get {
            guard let data = defaults.data(forKey: watchLinkKey) else { return nil }
            return try? JSONDecoder().decode(PairedWatch.self, from: data)
        }
        set {
            guard let newValue, let data = try? JSONEncoder().encode(newValue) else {
                defaults.removeObject(forKey: watchLinkKey)
                return
            }
            defaults.set(data, forKey: watchLinkKey)
        }
    }

    func clearWatchLink() {
        defaults.removeObject(forKey: watchLinkKey)
    }

    var serverConfiguration: ServerConfiguration {
        ServerConfiguration(
            homeURL: homeServerURL ?? "",
            awayURL: awayServerURL ?? "",
            preferHome: preferHome
        )
    }

    var device: PairingDevice? {
        get {
            guard let data = defaults.data(forKey: deviceKey) else { return nil }
            return try? JSONDecoder().decode(PairingDevice.self, from: data)
        }
        set {
            guard let newValue, let data = try? JSONEncoder().encode(newValue) else {
                defaults.removeObject(forKey: deviceKey)
                return
            }
            defaults.set(data, forKey: deviceKey)
        }
    }
}
