import Foundation
import FugueCore
import FuguePersistence

/// Device-only evidence that this installation generated an initial KDF before
/// publication. An unauthenticated remote KDF cannot create this proof.
struct SyncInitializationProof: Sendable {
    private struct Publication: Codable, Equatable {
        let digest: String
        let checkpoint: UUID
    }

    private struct Record: Codable {
        let kdf: FugueV2KDFDocument
        var publications: [Publication]
    }

    // Serialize read-modify-write across sync tasks in this process.
    private static let lock = NSLock()
    private static let maximumPendingPublications = 1024
    private let account: String

    init(kind: String, scope: String) {
        account = "sync-initialization-proof/\(kind)/\(scope)"
    }

    private func read() throws -> Record? {
        switch KeychainService.shared.readSecretState(account: account) {
        case .missing: return nil
        case .unavailable: throw ProofError.unavailable
        case .value(let value):
            guard let data = Data(base64Encoded: value) else {
                throw ProofError.unavailable
            }
            if let record = try? JSONDecoder().decode(Record.self, from: data) { return record }
            // Older records prove the KDF only, not a published manifest.
            if let document = try? JSONDecoder().decode(FugueV2KDFDocument.self, from: data) {
                return Record(kdf: document, publications: [])
            }
            throw ProofError.unavailable
        }
    }

    func prepare(_ proposed: FugueV2KDFDocument) throws -> FugueV2KDFDocument {
        try Self.lock.withLock {
            if let existing = try read() { return existing.kdf }
            let encoded = try JSONEncoder().encode(Record(kdf: proposed, publications: [])).base64EncodedString()
            guard KeychainService.shared.restoreSecretIfMissing(encoded, account: account),
                  let stored = try read() else { throw ProofError.unavailable }
            return stored.kdf
        }
    }

    func matches(_ document: FugueV2KDFDocument) throws -> Bool {
        try Self.lock.withLock { try read()?.kdf == document }
    }

    // A timed-out request may still complete after a retry starts, so retain
    // every pending proposal instead of replacing an earlier one.
    func recordPublication(_ encryptedManifest: Data, kdf: FugueV2KDFDocument, checkpoint: UUID) throws {
        try Self.lock.withLock {
            guard var record = try read(), record.kdf == kdf else { throw ProofError.unavailable }
            let proposal = Publication(digest: FugueV2Crypto.sha256Hex(of: encryptedManifest), checkpoint: checkpoint)
            if record.publications.contains(proposal) { return }
            guard record.publications.count < Self.maximumPendingPublications else { throw ProofError.unavailable }
            record.publications.append(proposal)
            let encoded = try JSONEncoder().encode(record).base64EncodedString()
            guard KeychainService.shared.saveSecret(encoded, account: account),
                  let stored = try read(), stored.kdf == kdf, stored.publications == record.publications else {
                throw ProofError.unavailable
            }
        }
    }

    func hasPendingPublication() throws -> Bool {
        try Self.lock.withLock { try !(read()?.publications.isEmpty ?? true) }
    }

    // Conditional-write precondition failures prove this proposal did not commit.
    // Keep proposals for all ambiguous network failures.
    func discardRejectedPublication(_ encryptedManifest: Data, kdf: FugueV2KDFDocument, checkpoint: UUID) throws {
        try Self.lock.withLock {
            guard var record = try read(), record.kdf == kdf else { return }
            let proposal = Publication(digest: FugueV2Crypto.sha256Hex(of: encryptedManifest), checkpoint: checkpoint)
            guard record.publications.contains(proposal) else { return }
            record.publications.removeAll { $0 == proposal }
            let encoded = try JSONEncoder().encode(record).base64EncodedString()
            guard KeychainService.shared.saveSecret(encoded, account: account) else { throw ProofError.unavailable }
        }
    }

    func checkpoint(for encryptedManifest: Data, kdf: FugueV2KDFDocument) throws -> UUID? {
        try Self.lock.withLock {
            guard let record = try read(), record.kdf == kdf else { return nil }
            let digest = FugueV2Crypto.sha256Hex(of: encryptedManifest)
            return record.publications.first { $0.digest == digest }?.checkpoint
        }
    }

    func clear() {
        Self.lock.withLock { KeychainService.shared.deleteSecret(account: account) }
    }

    enum ProofError: LocalizedError {
        case unavailable
        var errorDescription: String? { String(localized: "无法安全保存同步初始化信息，请解锁设备后重试。") }
    }
}
