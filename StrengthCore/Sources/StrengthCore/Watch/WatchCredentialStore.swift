import Foundation

/// The watch's credential store. The token is the only secret and stays in the Watch Keychain;
/// the non-secret epoch/config/URL metadata stays in UserDefaults.
public final class WatchCredentialStore {
    public static let keychainService = "com.georgesdibpersonalteam.StrengthApp.watch"
    public static let keychainAccount = "api-token"

    private let defaults: UserDefaults
    private let tokens: TokenStoring
    private let metadataKey = "ios.watch.credential"

    public init(
        defaults: UserDefaults = .standard,
        tokens: TokenStoring = KeychainTokenStore(
            service: WatchCredentialStore.keychainService,
            account: WatchCredentialStore.keychainAccount
        )
    ) {
        self.defaults = defaults
        self.tokens = tokens
    }

    public var stored: WatchStoredCredential? {
        guard let data = defaults.data(forKey: metadataKey) else { return nil }
        return try? JSONDecoder().decode(WatchStoredCredential.self, from: data)
    }

    public var hasToken: Bool { tokens.load() != nil }

    public func loadToken() -> String? { tokens.load() }

    /// True when the stored credential is revoked. A revoked credential stops every
    /// WatchConnectivity channel, including the live relay fallback.
    public var isRevoked: Bool { stored?.revoked == true }

    /// True when the watch holds a live token it may authenticate with. A revoked credential or
    /// a missing token cannot send the durable handoff or a direct request.
    public var canSend: Bool {
        guard let stored, !stored.revoked else { return false }
        return hasToken
    }

    /// Applies one validated context using the shared epoch/configVersion policy.
    ///
    /// The policy reads the stored metadata and a fresh keychain `hasToken` *before* anything is
    /// written, so the decision describes the state the watch actually holds. Persistence then
    /// orders secret before metadata: the token is saved or deleted first, and the metadata that
    /// advertises it is written second. A failed keychain write therefore aborts the whole apply
    /// with the previous metadata intact, instead of recording a token the watch does not have.
    ///
    /// - Parameter context: The phone-pushed context; it is validated before the policy runs.
    /// - Returns: The decision that was applied, so the caller can acknowledge it.
    /// - Throws: `WatchCredentialError.invalidField` when the context lacks a token or the stored
    ///   record a decision requires. Nothing is persisted in that case.
    @discardableResult
    public func apply(_ context: WatchCredentialContext) throws -> WatchCredentialDecision {
        let context = try context.validated()
        let decision = WatchCredentialPolicy.decision(
            for: context, stored: stored, hasToken: hasToken
        )
        switch decision {
        case .applyToken:
            // A token decision without a usable token is a protocol error, not a state to save.
            guard let token = context.token, !token.isEmpty else {
                throw WatchCredentialError.invalidField("token")
            }
            try tokens.save(token)
            save(WatchStoredCredential(
                deviceID: context.deviceID,
                epoch: context.epoch,
                configVersion: context.configVersion,
                homeBaseURL: context.homeBaseURL,
                serverId: context.serverId,
                pairingDeviceId: context.pairingDeviceId,
                // The last acknowledgement is this watch's local fact, absent from the context.
                lastAckAt: stored?.lastAckAt,
                revoked: false
            ))
        case .applyConfiguration:
            // Configuration updates metadata the watch already has; a missing record is a
            // mismatch to report, not something to invent.
            guard var next = stored else {
                throw WatchCredentialError.invalidField("credential")
            }
            // A configuration push may carry a rotated token. Save it before the metadata that
            // starts advertising it.
            if let token = context.token, !token.isEmpty {
                try tokens.save(token)
            }
            next.homeBaseURL = context.homeBaseURL
            next.serverId = context.serverId ?? next.serverId
            next.pairingDeviceId = context.pairingDeviceId ?? next.pairingDeviceId
            next.configVersion = context.configVersion
            next.revoked = false
            save(next)
        case .revoke:
            // Secret first: once the token is gone no request can succeed, whatever the metadata
            // write below does.
            tokens.delete()
            if var next = stored {
                next.revoked = true
                // Revocation only moves forward; an older context must not lower the epoch or
                // config the watch reports.
                next.epoch = max(next.epoch, context.epoch)
                next.configVersion = max(next.configVersion, context.configVersion)
                save(next)
            } else {
                save(WatchStoredCredential(
                    deviceID: context.deviceID,
                    epoch: context.epoch,
                    configVersion: context.configVersion,
                    homeBaseURL: context.homeBaseURL,
                    serverId: context.serverId,
                    pairingDeviceId: context.pairingDeviceId,
                    lastAckAt: nil,
                    revoked: true
                ))
            }
        case .adoptMissingProbe:
            // A probe is metadata only. Replace stale, tokenless metadata with the phone's
            // current identity so the acknowledgement names the state we actually hold. A
            // token is deliberately absent; the phone must mint a new epoch to grant access.
            tokens.delete()
            save(WatchStoredCredential(
                deviceID: context.deviceID,
                epoch: context.epoch,
                configVersion: context.configVersion,
                homeBaseURL: context.homeBaseURL,
                serverId: context.serverId,
                pairingDeviceId: context.pairingDeviceId,
                lastAckAt: nil,
                revoked: false
            ))
        case .ignoreAndReack:
            // Nothing is written; the acknowledgement still reports the state the watch holds.
            break
        }
        return decision
    }

    /// The acknowledgement the watch sends after applying (or ignoring) a context.
    public func acknowledgement() -> WatchAcknowledgement? {
        guard let stored else { return nil }
        let status: WatchCredentialStatus
        if stored.revoked {
            status = .revoked
        } else if hasToken {
            status = .ready
        } else {
            status = .missing
        }
        return WatchAcknowledgement(
            ackEpoch: stored.epoch,
            configVersion: stored.configVersion,
            deviceID: stored.deviceID,
            status: status,
            homeBaseURL: stored.homeBaseURL
        )
    }

    public func markAcknowledged(at date: Date = Date()) {
        guard var next = stored else { return }
        next.lastAckAt = ISO8601DateFormatter().string(from: date)
        save(next)
    }

    public func markCredentialsMissing() {
        tokens.delete()
    }

    public func clear() {
        tokens.delete()
        defaults.removeObject(forKey: metadataKey)
    }

    private func save(_ value: WatchStoredCredential) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        defaults.set(data, forKey: metadataKey)
    }
}
