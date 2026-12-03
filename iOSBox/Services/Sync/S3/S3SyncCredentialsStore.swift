import Foundation
import FugueCore
import FuguePersistence

/// Stateless configuration and Keychain credential store for S3 / R2 encrypted sync.
enum S3SyncCredentialsStore {
    static let configDefaultsKey = "iosbox.pref.s3SyncConfig"
    static let accessKeyAccount = "sync/s3/accessKey"
    static let secretKeyAccount = "sync/s3/secretKey"
    static let passphraseAccount = "sync/s3/passphrase"

    static func isConfigured(
        defaults: UserDefaults = .standard,
        keychain: KeychainService = .shared
    ) -> Bool {
        let cfg = loadConfig(defaults: defaults)
        guard (try? cfg.validatedEndpointURL()) != nil else {
            return false
        }
        let creds = loadCredentials(keychain: keychain)
        return !creds.accessKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !creds.secretKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && FugueV2Crypto.isValidExportPassword(creds.passphrase)
    }

    static func loadConfig(defaults: UserDefaults = .standard) -> S3SyncConfig {
        guard let data = defaults.data(forKey: configDefaultsKey),
              let decoded = try? JSONDecoder().decode(S3SyncConfig.self, from: data) else {
            return S3SyncConfig()
        }
        return decoded
    }

    static func saveConfig(_ config: S3SyncConfig, defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(config) {
            defaults.set(data, forKey: configDefaultsKey)
        }
    }

    static func loadCredentials(keychain: KeychainService = .shared) -> (accessKey: String, secretKey: String, passphrase: String) {
        (
            keychain.loadSecret(account: accessKeyAccount),
            keychain.loadSecret(account: secretKeyAccount),
            keychain.loadSecret(account: passphraseAccount)
        )
    }

    static func saveCredentials(
        accessKey: String,
        secretKey: String,
        passphrase: String,
        keychain: KeychainService = .shared
    ) -> Bool {
        let a = keychain.saveRevocableSecret(accessKey.trimmingCharacters(in: .whitespacesAndNewlines), account: accessKeyAccount)
        let b = keychain.saveRevocableSecret(secretKey.trimmingCharacters(in: .whitespacesAndNewlines), account: secretKeyAccount)
        let c = keychain.saveRevocableSecret(passphrase, account: passphraseAccount)
        return a && b && c
    }

    /// Exports non-empty S3/R2 credentials for password-encrypted backups only. Never called for plain backups.
    static func exportCredentialsForBackup(keychain: KeychainService = .shared) -> [String: String]? {
        let creds = loadCredentials(keychain: keychain)
        var out: [String: String] = [:]
        let ak = creds.accessKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let sk = creds.secretKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !ak.isEmpty { out["accessKey"] = ak }
        if !sk.isEmpty { out["secretKey"] = sk }
        if FugueV2Crypto.isValidExportPassword(creds.passphrase) { out["passphrase"] = creds.passphrase }
        return out.isEmpty ? nil : out
    }

    /// Restores S3/R2 config & Keychain credentials from an encrypted backup only if local S3 sync is not yet configured.
    static func restoreFromEncryptedBackup(
        config: S3SyncConfig?,
        secrets: [String: String]?,
        defaults: UserDefaults = .standard,
        keychain: KeychainService = .shared
    ) {
        if let config,
           (try? config.validatedEndpointURL()) != nil {
            let current = loadConfig(defaults: defaults)
            if current.endpointURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && current.bucket.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                saveConfig(config, defaults: defaults)
            }
        }
        guard let secrets else { return }
        if let ak = secrets["accessKey"]?.trimmingCharacters(in: .whitespacesAndNewlines), !ak.isEmpty {
            _ = keychain.restoreSecretIfMissing(ak, account: accessKeyAccount)
        }
        if let sk = secrets["secretKey"]?.trimmingCharacters(in: .whitespacesAndNewlines), !sk.isEmpty {
            _ = keychain.restoreSecretIfMissing(sk, account: secretKeyAccount)
        }
        if let pass = secrets["passphrase"], FugueV2Crypto.isValidExportPassword(pass) {
            _ = keychain.restoreSecretIfMissing(pass, account: passphraseAccount)
        }
    }
}
