import Foundation
import FugueCore
import FuguePersistence

/// Resolves or verifies inline binary payloads for legacy JSON backups while enforcing strict byte budgets
/// and SHA-256 digest integrity. Only a local export may read missing payloads from `CASBlobStore`.
struct BackupInlineContentResolver {
    let exportStore: CASBlobStore?
    var remaining: Int

    private mutating func bytes(_ digest: String, inline: Data?, base64: Bool) throws -> Data {
        let data: Data
        if let inline {
            data = inline
        } else if let exportStore {
            let file = try exportStore.fileURL(forDigest: digest)
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            let limit = base64 ? remaining / 4 * 3 : remaining
            guard try handle.seekToEnd() <= UInt64(limit) else { throw BackupError.fileTooLarge }
            try handle.seek(toOffset: 0)
            data = try handle.read(upToCount: limit + 1) ?? Data()
        } else {
            throw BackupError.unrecognizedFormat
        }
        let size = base64 ? ((data.count + 2) / 3) * 4 : data.count
        guard size <= remaining else { throw BackupError.fileTooLarge }
        remaining -= size
        guard CASBlobStore.sha256Hex(of: data) == digest.lowercased() else { throw BackupError.unrecognizedFormat }
        return data
    }

    mutating func attachment(_ item: MessageAttachment) throws -> MessageAttachment {
        var copy = item
        if let digest = copy.blobDigest {
            let inline = copy.dataBase64.flatMap { Data(base64Encoded: $0) }
            copy.dataBase64 = try bytes(digest, inline: inline, base64: true).base64EncodedString()
            copy.blobDigest = nil
        }
        copy.thumbnailDigest = nil
        if let digest = copy.extractedTextDigest {
            let raw = try bytes(digest, inline: copy.extractedText.map { Data($0.utf8) }, base64: false)
            guard let text = String(data: raw, encoding: .utf8) else { throw BackupError.unrecognizedFormat }
            copy.extractedText = text
            copy.extractedTextDigest = nil
        }
        if var versions = copy.editedVersions {
            for i in versions.indices {
                if let digest = versions[i].blobDigest {
                    versions[i].png = try bytes(digest, inline: versions[i].png.isEmpty ? nil : versions[i].png, base64: true)
                    versions[i].blobDigest = nil
                }
            }
            copy.editedVersions = versions
        }
        return copy
    }

    mutating func prepare(_ archive: inout BackupArchive) throws {
        for ci in archive.conversations.indices {
            for mi in archive.conversations[ci].messages.indices {
                var msg = archive.conversations[ci].messages[mi]
                msg.attachments = try msg.attachments.map { try attachment($0) }
                if var meta = msg.assistanceMetadata {
                    for ri in meta.revisions.indices {
                        meta.revisions[ri].attachments = try meta.revisions[ri].attachments.map { try attachment($0) }
                    }
                    if var decisions = meta.arenaDecisions {
                        for di in decisions.indices {
                            for ai in decisions[di].answers.indices {
                                decisions[di].answers[ai].attachments = try decisions[di].answers[ai].attachments.map { try attachment($0) }
                            }
                        }
                        meta.arenaDecisions = decisions
                    }
                    msg.assistanceMetadata = meta
                }
                archive.conversations[ci].messages[mi] = msg
            }
        }
        if var books = archive.books {
            for i in books.indices {
                if let digest = books[i].originalPDFDigest {
                    books[i].originalPDFData = try bytes(digest, inline: books[i].originalPDFData, base64: true)
                    books[i].originalPDFDigest = nil
                }
                guard let manifest = books[i].chapterManifest, !manifest.isEmpty else { continue }
                guard manifest.count <= BookManuscript.maximumChapters else { throw BackupError.fileTooLarge }
                if books[i].chapters.isEmpty {
                    guard exportStore != nil else { throw BackupError.unrecognizedFormat }
                    var chapterBudget = BookManuscript.maximumTextBytes
                    for meta in manifest {
                        let raw = try bytes(meta.blobDigest, inline: nil, base64: false)
                        guard raw.count <= chapterBudget, let text = String(data: raw, encoding: .utf8) else { throw BackupError.fileTooLarge }
                        chapterBudget -= raw.count
                        books[i].chapters.append(BookChapter(title: meta.title, text: text))
                    }
                }
                books[i].chapterManifest = nil
            }
            archive.books = books
        }
        if var blindCases = archive.blindCases {
            for i in blindCases.indices {
                blindCases[i].attachments = try blindCases[i].attachments.map { try attachment($0) }
            }
            archive.blindCases = blindCases
        }
    }

    mutating func prepare(_ payload: inout EncryptedBackupFullPayload) throws {
        try prepare(&payload.archive)
        if var drafts = payload.drafts {
            for id in drafts.keys {
                guard var draft = drafts[id] else { continue }
                draft.attachments = try draft.attachments.map { try attachment($0) }
                drafts[id] = draft
            }
            payload.drafts = drafts
        }
    }
}
