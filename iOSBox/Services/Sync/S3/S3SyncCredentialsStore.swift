import Foundation
import FugueCore
import FuguePersistence

extension Notification.Name {
    static let iosBoxS3AuthorizationChanged = Notification.Name("IOSBoxS3AuthorizationChanged")
}

/// The active destination and credentials are stored as one device-only Keychain item.
enum S3SyncCredentialsStore {
    static let configDefaultsKey = "iosbox.pref.s3SyncConfig"
    private static let authorizationRevisionKey = "iosbox.s3.authorizationRevision"
    private static let pendingPairKey = "iosbox.s3.pendingCredentialPair"
    // Only used to read records staged by an interrupted migration from an earlier version.
    static let pairedRecordKey = "iosbox.s3.pairedRecord"
    private static let pairedAccountPrefix = "sync/s3/pair/"
    static let activePairAccount = "sync/s3/active-pair-v1"
    static let accessKeyAccount = "sync/s3/accessKey"
    static let secretKeyAccount = "sync/s3/secretKey"
    static let passphraseAccount = "sync/s3/passphrase"
    private static let migrationLock = NSRecursiveLock()

    struct Snapshot: Codable, Equatable, Sendable {
        let config: S3SyncConfig
        let accessKey: String
        let secretKey: String
        let passphrase: String

        var isConfigured: Bool {
            (try? config.validatedEndpointURL()) != nil && !accessKey.isEmpty && !secretKey.isEmpty
                && FugueV2Crypto.isValidExportPassword(passphrase)
        }

        var backupSecrets: [String: String]? {
            var secrets: [String: String] = [:]
            if !accessKey.isEmpty { secrets["accessKey"] = accessKey }
            if !secretKey.isEmpty { secrets["secretKey"] = secretKey }
            if !passphrase.isEmpty { secrets["passphrase"] = passphrase }
            return secrets.isEmpty ? nil : secrets
        }

        var hasBackupConfiguration: Bool {
            !config.endpointURL.isEmpty || !config.bucket.isEmpty || backupSecrets != nil
        }
    }

    enum StoreError: LocalizedError {
        case unavailable
        var errorDescription: String? { String(localized: "无法读取 S3 凭据，请解锁设备并重试。") }
    }

    private static func decodePair(_ state: KeychainService.SecretReadState) throws -> Snapshot? {
        switch state {
        case .missing: return nil
        case .unavailable: throw StoreError.unavailable
        case .value(let value):
            guard let data = Data(base64Encoded: value), let pair = try? JSONDecoder().decode(Snapshot.self, from: data) else {
                throw StoreError.unavailable
            }
            return pair
        }
    }

    private static func legacyValue(_ account: String, keychain: KeychainService) throws -> String {
        switch keychain.readSecretState(account: account) {
        case .missing: return ""
        case .value(let value): return value
        case .unavailable: throw StoreError.unavailable
        }
    }

    /// Returns one immutable pair, so backup export cannot mix independently read versions.
    static func snapshot(defaults: UserDefaults = .standard, keychain: KeychainService = .shared) throws -> Snapshot {
        migrationLock.lock()
        defer { migrationLock.unlock() }
        if let pair = try decodePair(keychain.readSecretState(account: activePairAccount)) { return pair }
        if let identifier = defaults.string(forKey: pairedRecordKey) {
            guard UUID(uuidString: identifier) != nil,
                  let pair = try decodePair(keychain.readSecretState(account: pairedAccountPrefix + identifier)) else {
                throw StoreError.unavailable
            }
            return pair
        }
        guard !defaults.bool(forKey: pendingPairKey) else { throw StoreError.unavailable }
        let config = defaults.data(forKey: configDefaultsKey).flatMap { try? JSONDecoder().decode(S3SyncConfig.self, from: $0) } ?? S3SyncConfig()
        return try Snapshot(config: config, accessKey: legacyValue(accessKeyAccount, keychain: keychain),
                            secretKey: legacyValue(secretKeyAccount, keychain: keychain),
                            passphrase: legacyValue(passphraseAccount, keychain: keychain))
    }

    static func isConfigured(defaults: UserDefaults = .standard, keychain: KeychainService = .shared) -> Bool {
        (try? snapshot(defaults: defaults, keychain: keychain).isConfigured) ?? false
    }

    static func loadConfig(defaults: UserDefaults = .standard, keychain: KeychainService = .shared) -> S3SyncConfig {
        (try? snapshot(defaults: defaults, keychain: keychain).config) ?? S3SyncConfig()
    }

    static func loadCredentials(keychain: KeychainService = .shared, defaults: UserDefaults = .standard) -> (accessKey: String, secretKey: String, passphrase: String) {
        guard let pair = try? snapshot(defaults: defaults, keychain: keychain) else { return ("", "", "") }
        return (pair.accessKey, pair.secretKey, pair.passphrase)
    }

    // Legacy migration helpers. New user-facing writes use savePairedConfiguration.
    static func saveConfig(_ config: S3SyncConfig, defaults: UserDefaults = .standard, keychain: KeychainService = .shared) {
        migrationLock.lock()
        defer { migrationLock.unlock() }
        guard let current = try? snapshot(defaults: defaults, keychain: keychain) else { return }
        if case .value = keychain.readSecretState(account: activePairAccount) {
            _ = savePairedConfiguration(config, accessKey: current.accessKey, secretKey: current.secretKey,
                                        passphrase: current.passphrase, defaults: defaults, keychain: keychain)
        } else if let data = try? JSONEncoder().encode(config) {
            if current.config != config { invalidateAuthorization(defaults: defaults) }
            defaults.set(data, forKey: configDefaultsKey)
        }
    }

    static func authorizationRevision(defaults: UserDefaults = .standard) -> String? {
        defaults.string(forKey: authorizationRevisionKey)
    }

    static func hasPendingCredentialPair(defaults: UserDefaults = .standard, keychain: KeychainService = .shared) -> Bool {
        if let _ = try? decodePair(keychain.readSecretState(account: activePairAccount)) { return false }
        return defaults.bool(forKey: pendingPairKey)
    }

    private static func invalidateAuthorization(defaults: UserDefaults) {
        defaults.set(UUID().uuidString, forKey: authorizationRevisionKey)
        NotificationCenter.default.post(name: .iosBoxS3AuthorizationChanged, object: nil)
    }

    static func saveCredentials(accessKey: String, secretKey: String, passphrase: String,
                                keychain: KeychainService = .shared, defaults: UserDefaults = .standard) -> Bool {
        migrationLock.lock()
        defer { migrationLock.unlock() }
        guard let current = try? snapshot(defaults: defaults, keychain: keychain) else { return false }
        if case .value = keychain.readSecretState(account: activePairAccount) {
            return savePairedConfiguration(current.config, accessKey: accessKey, secretKey: secretKey,
                                           passphrase: passphrase, defaults: defaults, keychain: keychain)
        }
        if current.accessKey != accessKey || current.secretKey != secretKey || current.passphrase != passphrase {
            invalidateAuthorization(defaults: defaults)
        }
        let a = keychain.saveRevocableSecret(accessKey, account: accessKeyAccount)
        let b = keychain.saveRevocableSecret(secretKey, account: secretKeyAccount)
        let c = keychain.saveRevocableExactSecret(passphrase, account: passphraseAccount)
        return a && b && c
    }

    static func savePairedConfiguration(_ config: S3SyncConfig, accessKey: String, secretKey: String, passphrase: String,
                                        defaults: UserDefaults = .standard, keychain: KeychainService = .shared,
                                        expectedOriginal: Snapshot? = nil, expectedRevision: String? = nil) -> Bool {
        savePairedConfiguration(config, accessKey: accessKey, secretKey: secretKey, passphrase: passphrase,
                                defaults: defaults, keychain: keychain, expectedOriginal: expectedOriginal, expectedRevision: expectedRevision,
                                save: { keychain.saveRevocableExactSecret($0, account: $1) })
    }

    static func savePairedConfiguration(_ config: S3SyncConfig, accessKey: String, secretKey: String, passphrase: String,
                                        defaults: UserDefaults, keychain: KeychainService, expectedOriginal: Snapshot? = nil,
                                        expectedRevision: String? = nil,
                                        save: (String, String) -> Bool) -> Bool {
        migrationLock.lock()
        defer { migrationLock.unlock() }
        guard (try? config.validatedEndpointURL()) != nil,
              let current = try? snapshot(defaults: defaults, keychain: keychain) else { return false }
        guard expectedOriginal == nil || (expectedOriginal == current && authorizationRevision(defaults: defaults) == expectedRevision) else { return false }
        let next = Snapshot(config: config, accessKey: accessKey.trimmingCharacters(in: .whitespacesAndNewlines),
                            secretKey: secretKey.trimmingCharacters(in: .whitespacesAndNewlines), passphrase: passphrase)
        if current == next, case .value = keychain.readSecretState(account: activePairAccount) { return true }
        guard let data = try? JSONEncoder().encode(next) else { return false }
        let encoded = data.base64EncodedString()
        // SecItemUpdate commits the entire pair in one Keychain item, not in separate domains.
        guard save(encoded, activePairAccount) else { return false }
        invalidateAuthorization(defaults: defaults)
        defaults.removeObject(forKey: pendingPairKey)
        if let oldIdentifier = defaults.string(forKey: pairedRecordKey), UUID(uuidString: oldIdentifier) != nil {
            keychain.deleteSecret(account: pairedAccountPrefix + oldIdentifier)
        }
        defaults.removeObject(forKey: pairedRecordKey)
        for account in [accessKeyAccount, secretKeyAccount, passphraseAccount] { keychain.deleteSecret(account: account) }
        return true
    }

    static func exportCredentialsForBackup(keychain: KeychainService = .shared, defaults: UserDefaults = .standard) -> [String: String]? {
        guard let pair = try? snapshot(defaults: defaults, keychain: keychain) else { return nil }
        var out: [String: String] = [:]
        if !pair.accessKey.isEmpty { out["accessKey"] = pair.accessKey }
        if !pair.secretKey.isEmpty { out["secretKey"] = pair.secretKey }
        if FugueV2Crypto.isValidExportPassword(pair.passphrase) { out["passphrase"] = pair.passphrase }
        return out.isEmpty ? nil : out
    }

    @discardableResult
    static func restoreFromEncryptedBackup(config: S3SyncConfig?, secrets: [String: String]?,
        defaults: UserDefaults = .standard, keychain: KeychainService = .shared, approvedDestination: Bool = false) -> Bool {
        migrationLock.lock()
        defer { migrationLock.unlock() }
        guard approvedDestination, let config, (try? config.validatedEndpointURL()) != nil, let secrets,
              let ak = secrets["accessKey"]?.trimmingCharacters(in: .whitespacesAndNewlines), !ak.isEmpty,
              let sk = secrets["secretKey"]?.trimmingCharacters(in: .whitespacesAndNewlines), !sk.isEmpty,
              let pass = secrets["passphrase"], FugueV2Crypto.isValidExportPassword(pass),
              defaults.object(forKey: pairedRecordKey) == nil, !hasPendingCredentialPair(defaults: defaults, keychain: keychain),
              keychain.readSecretState(account: activePairAccount) == .missing,
              [accessKeyAccount, secretKeyAccount, passphraseAccount].allSatisfy({ keychain.readSecretState(account: $0) == .missing }),
              let current = try? snapshot(defaults: defaults, keychain: keychain) else { return false }
        let emptyConfig = current.config.endpointURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && current.config.bucket.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard emptyConfig || current.config == config else { return false }
        return savePairedConfiguration(config, accessKey: ak, secretKey: sk, passphrase: pass, defaults: defaults, keychain: keychain)
    }
}
