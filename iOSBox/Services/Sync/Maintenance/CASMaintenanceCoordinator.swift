import Foundation
import FugueCore
import FuguePersistence
import SwiftData

// MARK: - Background CAS Garbage Collection

@ModelActor
private actor CASDigestScanner {
    /// Decodes only the attachment-bearing metadata fields so an incompatible or damaged
    /// unrelated extension field never blocks orphan collection, while still failing closed
    /// if the JSON itself or attachment-bearing arrays cannot be parsed.
    private struct MetadataAttachmentsProjection: Decodable {
        struct RevisionAttachments: Decodable {
            let attachments: [MessageAttachment]
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                attachments = try c.decodeIfPresent([MessageAttachment].self, forKey: .attachments) ?? []
            }
            private enum CodingKeys: String, CodingKey { case attachments }
        }
        struct DecisionAttachments: Decodable {
            struct Answer: Decodable {
                let attachments: [MessageAttachment]
                init(from decoder: Decoder) throws {
                    let c = try decoder.container(keyedBy: CodingKeys.self)
                    attachments = try c.decodeIfPresent([MessageAttachment].self, forKey: .attachments) ?? []
                }
                private enum CodingKeys: String, CodingKey { case attachments }
            }
            let answers: [Answer]
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                answers = try c.decodeIfPresent([Answer].self, forKey: .answers) ?? []
            }
            private enum CodingKeys: String, CodingKey { case answers }
        }
        let revisions: [RevisionAttachments]
        let arenaDecisions: [DecisionAttachments]

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            revisions = try c.decodeIfPresent([RevisionAttachments].self, forKey: .revisions) ?? []
            arenaDecisions = try c.decodeIfPresent([DecisionAttachments].self, forKey: .arenaDecisions) ?? []
        }

        private enum CodingKeys: String, CodingKey { case revisions, arenaDecisions }
    }

    func collectReferencedDigests(in cas: CASBlobStore) throws -> Set<String> {
        var digests = Set<String>()
        guard PersistenceController.canCommitUserData(in: modelContext),
              modelContainer.schema.entities.contains(where: { $0.name == "ChatMessage" }),
              modelContainer.schema.entities.contains(where: { $0.name == "BookVolume" }) else {
            throw CocoaError(.fileReadUnknown)
        }
        for config in modelContainer.configurations where !config.isStoredInMemoryOnly {
            let directory = config.url.deletingLastPathComponent()
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            guard !files.contains(where: { $0.lastPathComponent.hasSuffix(".archive-in-progress") }) else {
                throw CocoaError(.fileReadUnknown)
            }
            for folder in files where folder.lastPathComponent.hasPrefix("StoreBackup-") {
                digests.formUnion(try recoveryDigests(in: folder, cas: cas))
            }
        }
        do {
            var committed = FetchDescriptor<ChatMessage>()
            committed.includePendingChanges = false
            try modelContext.enumerate(committed, batchSize: 128) { msg in
                try Task.checkCancellation()
                let attachments = msg.attachmentsData.isEmpty ? [] : try JSONDecoder().decode([MessageAttachment].self, from: msg.attachmentsData)
                for attachment in attachments {
                    digests.formUnion(attachment.referencedCASDigests())
                }
                if let data = msg.assistanceMetadataData, !data.isEmpty {
                    let meta = try JSONDecoder().decode(MetadataAttachmentsProjection.self, from: data)
                    for rev in meta.revisions {
                        for att in rev.attachments {
                            digests.formUnion(att.referencedCASDigests())
                        }
                    }
                    for dec in meta.arenaDecisions {
                        for ans in dec.answers {
                            for att in ans.attachments {
                                digests.formUnion(att.referencedCASDigests())
                            }
                        }
                    }
                }
            }
        }
        do {
            var committed = FetchDescriptor<BookVolume>()
            committed.includePendingChanges = false
            try modelContext.enumerate(committed, batchSize: 64) { book in
                try Task.checkCancellation()
                if let pdf = BookPDFSourceStore.shared.cachedDigest(for: book.id, in: cas) { digests.insert(pdf) }
                if let manifest = book.chapterManifestData, !manifest.isEmpty {
                    let chapters = try JSONDecoder().decode([BookChapterMeta].self, from: manifest)
                    digests.formUnion(chapters.map { $0.blobDigest.lowercased() })
                }
            }
        }
        return digests
    }
    // A damaged archived database cannot enumerate its references. Pin all CAS
    // objects present on its first maintenance pass, including for legacy archives.
    // Blobs added by the rebuilt store can then follow normal collection.
    private func recoveryDigests(in folder: URL, cas: CASBlobStore) throws -> Set<String> {
        let file = folder.appendingPathComponent(".retained-cas-digests.json")
        do {
            let digests = try JSONDecoder().decode(Set<String>.self, from: Data(contentsOf: file))
            guard digests.allSatisfy(CASBlobStore.isValidDigest) else { throw CocoaError(.fileReadCorruptFile) }
            return digests
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            // An unreadable existing inventory must stop collection.
        }

        let fm = FileManager.default
        var digests = Set<String>()
        let shards: [URL]
        do {
            shards = try fm.contentsOfDirectory(at: cas.blobsDirectory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            shards = []
        }
        for shard in shards {
            try Task.checkCancellation()
            for blob in try fm.contentsOfDirectory(at: shard, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                let name = blob.lastPathComponent
                if CASBlobStore.isValidDigest(name) { digests.insert(name) }
            }
        }
        try JSONEncoder().encode(digests.sorted()).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        return digests
    }

}

actor ForegroundCASMaintenance {
    static let shared = ForegroundCASMaintenance()
    private var running = Set<ObjectIdentifier>()
    private weak var completedContainer: ModelContainer?
    private var lastSuccess = Date.distantPast

    func runIfNeeded(in container: ModelContainer, now: Date = Date(),
                     sweep: @Sendable (ModelContainer) async -> Bool = { container in
                         await CASMaintenanceCoordinator.sweepIfComplete(in: container) != nil
                     }) async {
        let id = ObjectIdentifier(container)
        if completedContainer === container, now >= lastSuccess, now.timeIntervalSince(lastSuccess) < 24 * 3600 { return }
        guard running.insert(id).inserted else { return }
        defer { running.remove(id) }
        if await sweep(container) {
            completedContainer = container
            lastSuccess = now
        }
    }
}

enum CASMaintenanceCoordinator {
    @discardableResult
    static func sweepOrphans(
        in container: ModelContainer,
        draftDirectory: URL? = nil,
        casStore: CASBlobStore = .shared,
        gracePeriod: TimeInterval = 86_400
    ) async -> CASGarbageCollectionReport {
        await sweepIfComplete(in: container, draftDirectory: draftDirectory, casStore: casStore, gracePeriod: gracePeriod)
            ?? CASGarbageCollectionReport(scannedCount: 0, deletedCount: 0, reclaimedBytes: 0)
    }

    fileprivate static func sweepIfComplete(
        in container: ModelContainer, draftDirectory: URL? = nil, casStore: CASBlobStore = .shared,
        gracePeriod: TimeInterval = 86_400
    ) async -> CASGarbageCollectionReport? {
        let scanStarted = Date()
        let scanner = CASDigestScanner(modelContainer: container)
        do {
            var referenced = try await scanner.collectReferencedDigests(in: casStore)
            let target = draftDirectory ?? URL.applicationSupportDirectory.appendingPathComponent("Drafts")
            let files: [URL]
            do {
                files = try FileManager.default.contentsOfDirectory(at: target, includingPropertiesForKeys: nil)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                files = []
            }
            for file in files where file.pathExtension == "json" && !file.lastPathComponent.contains(".corrupt-") {
                try Task.checkCancellation()
                let draft = try JSONDecoder().decode(ChatDraft.self, from: Data(contentsOf: file))
                for attachment in draft.attachments { referenced.formUnion(attachment.referencedCASDigests()) }
            }
            let libraryDigests = try await MainActor.run {
                try LegacyModelEvaluations.read().flatMap { $0.attachments.flatMap { $0.referencedCASDigests() } }
            }
            referenced.formUnion(libraryDigests)
            try Task.checkCancellation()
            return casStore.sweepOrphans(referencedDigests: referenced, gracePeriod: gracePeriod, now: scanStarted)
        } catch is CancellationError {
            return nil
        } catch {
            FugueLog.persistence.error("CAS collection deferred (error code \((error as NSError).code))")
            return nil
        }
    }
}
