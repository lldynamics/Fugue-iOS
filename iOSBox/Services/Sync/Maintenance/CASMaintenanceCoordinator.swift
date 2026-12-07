import Foundation
import FugueCore
import FuguePersistence
import SwiftData

// MARK: - Background CAS Garbage Collection

@ModelActor
private actor CASDigestScanner {
    func collectReferencedDigests() throws -> Set<String> {
        var digests = Set<String>()
        guard PersistenceController.canCommitUserData(in: modelContext),
              modelContainer.schema.entities.contains(where: { $0.name == "ChatMessage" }),
              modelContainer.schema.entities.contains(where: { $0.name == "BookVolume" }) else {
            throw CocoaError(.fileReadUnknown)
        }
        for config in modelContainer.configurations where !config.isStoredInMemoryOnly {
            let directory = config.url.deletingLastPathComponent()
            let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            guard !files.contains(where: { $0.hasPrefix("StoreBackup-") || $0.hasSuffix(".archive-in-progress") }) else {
                throw CocoaError(.fileReadUnknown)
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
                    let meta = try JSONDecoder().decode(AssistanceMetadata.self, from: data)
                    for rev in meta.revisions {
                        for att in rev.attachments {
                            digests.formUnion(att.referencedCASDigests())
                        }
                    }
                    for dec in meta.arenaDecisions ?? [] {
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
                if let manifest = book.chapterManifestData, !manifest.isEmpty {
                    let chapters = try JSONDecoder().decode([BookChapterMeta].self, from: manifest)
                    digests.formUnion(chapters.map { $0.blobDigest.lowercased() })
                }
            }
        }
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
            var referenced = try await scanner.collectReferencedDigests()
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
                try BlindLibrary.read().flatMap { $0.attachments.flatMap { $0.referencedCASDigests() } }
            }
            referenced.formUnion(libraryDigests)
            try Task.checkCancellation()
            return casStore.sweepOrphans(referencedDigests: referenced, gracePeriod: gracePeriod, now: scanStarted)
        } catch {
            return nil
        }
    }
}
