import Foundation
import FugueCore
import FuguePersistence
import SQLite3
import SwiftData
import Testing
import UIKit
@testable import iOSBox

private final class AcceptanceMockURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.unknown))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@Suite("Architecture Performance Acceptance Tests", .serialized)
struct ArchitecturePerformanceAcceptanceTests {

    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FugueAcceptance-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @MainActor
    private func makeInMemoryContainer() throws -> ModelContainer {
        let schema = Schema(CurrentSchema.models)
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        return try ModelContainer(for: schema, configurations: [config])
    }

    @Test("CAS blob deduplication, 512px thumbnail downsampling, and 24h grace orphan GC")
    func casDedupThumbnailAndGraceGC() throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let cas = CASBlobStore(rootDirectory: tempDir)

        // 1. Deduplication across duplicate payloads
        let payload = Data("Architecture acceptance CAS payload 🚀".utf8)
        let d1 = try cas.storeData(payload)
        let d2 = try cas.storeData(payload)
        #expect(d1 == d2)
        #expect(cas.contains(digest: d1))
        let filesOnDisk = FileManager.default.enumerator(at: cas.blobsDirectory, includingPropertiesForKeys: nil)?
            .allObjects.compactMap { $0 as? URL }
            .filter { $0.lastPathComponent == d1 } ?? []
        #expect(filesOnDisk.count == 1)

        // 2. Oversized image downsampling <= 512px thumbnail
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 2048, height: 1024))
        let pngData = renderer.pngData { ctx in
            UIColor.systemIndigo.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 2048, height: 1024))
        }
        let stored = try cas.storeImageWithThumbnail(pngData, maxThumbnailPixelSize: 512)
        let thumbDigest = try #require(stored.thumbnailDigest)
        let thumbData = try #require(cas.loadData(forDigest: thumbDigest))
        let thumbDims = try #require(CASBlobStore.probeImageDimensions(thumbData))
        #expect(max(thumbDims.width, thumbDims.height) <= 512)

        // 3. 24h orphan GC preserves fresh orphans & referenced blobs while deleting expired orphans
        let freshOrphan = try cas.storeData(Data("fresh-orphan".utf8))
        let expiredOrphan = try cas.storeData(Data("expired-orphan".utf8))
        let expiredURL = try cas.fileURL(forDigest: expiredOrphan)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-90_000)],
            ofItemAtPath: expiredURL.path
        )

        let report = cas.sweepOrphans(
            referencedDigests: [d1, stored.blobDigest, thumbDigest],
            gracePeriod: 86_400
        )
        #expect(report.deletedCount == 1)
        #expect(cas.contains(digest: d1))
        #expect(cas.contains(digest: stored.blobDigest))
        #expect(cas.contains(digest: freshOrphan))
        #expect(!cas.contains(digest: expiredOrphan))
    }

    @Test("Reusing or restoring an old blob protects it from a concurrent reference scan")
    func reusedCASBlobSurvivesStaleSnapshot() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cas = CASBlobStore(rootDirectory: directory)
        let bytes = Data("renewed attachment".utf8)
        let digest = try cas.storeData(bytes)
        let url = try cas.fileURL(forDigest: digest)
        let scanStarted = Date().addingTimeInterval(-10)
        for operation in 0..<3 {
            try FileManager.default.setAttributes([.modificationDate: scanStarted.addingTimeInterval(-100)], ofItemAtPath: url.path)
            switch operation {
            case 0: _ = try cas.storeData(bytes)
            case 1: try cas.restoreData(bytes, digest: digest)
            default: #expect(try cas.retainVerifiedBlob(digest: digest))
            }
            #expect(cas.sweepOrphans(referencedDigests: [], gracePeriod: 0, now: scanStarted).deletedCount == 0)
        }
        try Data("broken".utf8).write(to: url)
        #expect(try !cas.retainVerifiedBlob(digest: digest))
        try cas.restoreData(bytes, digest: digest)
        #expect(cas.loadData(forDigest: digest) == bytes)
    }

    @Test("Contentless-delete FTS5 handles 5,000 messages under 200ms with zero raw_text columns")
    func contentlessDeleteFTS5At5000Messages() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let dbURL = tempDir.appendingPathComponent("acceptance-fts.sqlite")
        let fts = FullTextSearchIndex(databaseURL: dbURL)

        let convID = UUID()
        let baseDate = Date()
        var docs: [FTSIndexedDocument] = []
        docs.reserveCapacity(5_000)
        for idx in 0..<5_000 {
            let itemID = UUID()
            let body = idx == 4_242
                ? "夜奔架构验收唯一锚点 NebulaQuantum77 与内容寻址索引检索测试。"
                : "第 \(idx) 条历史消息用于评估大规模全文检索性能與中文分词稳定性。"
            docs.append(
                FTSIndexedDocument(
                    docKey: "msg:\(itemID.uuidString)",
                    entityType: .message,
                    parentID: convID.uuidString,
                    itemID: itemID.uuidString,
                    title: "性能测试对话",
                    subtitle: "",
                    rawBody: body,
                    rawAux: "",
                    folderTag: "bench",
                    isBookmarked: idx == 4_242,
                    isOtherBranch: false,
                    role: "assistant",
                    speaker: nil,
                    chapterIndex: nil,
                    utf16Offset: nil,
                    createdAt: baseDate.addingTimeInterval(Double(idx)),
                    updatedAt: baseDate.addingTimeInterval(Double(idx)),
                    fingerprint: FullTextSearchIndex.textHashHex(body)
                )
            )
        }

        try await fts.syncDocuments(entityType: .message, documents: docs)

        let metaCols = try await fts.columnNames(forTable: "search_meta")
        let ftsCols = try await fts.columnNames(forTable: "search_docs")
        #expect(!metaCols.contains("raw_text"))
        #expect(!metaCols.contains("raw_body"))
        #expect(!ftsCols.contains("raw_text"))

        let queryStart = ContinuousClock.now
        let hits = try await fts.search(query: "NebulaQuantum77", entityTypes: [.message], limit: 20)
        let elapsed = queryStart.duration(to: .now)
        let elapsedMs = Double(elapsed.components.seconds) * 1_000.0
            + Double(elapsed.components.attoseconds) / 1_000_000_000_000_000.0
        #expect(hits.count == 1)
        #expect(elapsedMs < 200.0, "BM25 search latency at 5,000 docs should stay fast, got \(elapsedMs)ms")

        // In-place update removes stale token & indexes replacement token immediately
        var updatedDocs = docs
        let targetDoc = updatedDocs[4_242]
        let replacedText = "已替换的新关键词 SolarisMatrix99 完成内容更新。"
        updatedDocs[4_242] = FTSIndexedDocument(
            docKey: targetDoc.docKey,
            entityType: .message,
            parentID: targetDoc.parentID,
            itemID: targetDoc.itemID,
            title: targetDoc.title,
            subtitle: targetDoc.subtitle,
            rawBody: replacedText,
            rawAux: "",
            folderTag: targetDoc.folderTag,
            isBookmarked: true,
            isOtherBranch: false,
            role: targetDoc.role,
            speaker: nil,
            chapterIndex: nil,
            utf16Offset: nil,
            createdAt: targetDoc.createdAt,
            updatedAt: Date(),
            fingerprint: FullTextSearchIndex.textHashHex(replacedText)
        )
        try await fts.syncDocuments(entityType: .message, documents: updatedDocs)
        let staleHits = try await fts.search(query: "NebulaQuantum77", entityTypes: [.message], limit: 20)
        let freshHits = try await fts.search(query: "SolarisMatrix99", entityTypes: [.message], limit: 20)
        #expect(staleHits.isEmpty)
        #expect(freshHits.count == 1)

        await fts.removeConversation(convID)
        let afterDelete = try await fts.search(query: "SolarisMatrix99", entityTypes: [.message], limit: 20)
        #expect(afterDelete.isEmpty)
    }

    @Test("Legacy default sync directory stays accessible and named backup collections are distinct")
    func backupCollectionPaths() {
        #expect(FugueV2WebDAVSyncEngine.v2DirectoryPath(from: "Fugue/fugue-sync.enc.json") == "Fugue/v2")
        #expect(FugueV2WebDAVSyncEngine.v2DirectoryPath(from: "Fugue/v2") == "Fugue/v2")
        #expect(FugueV2WebDAVSyncEngine.v2DirectoryPath(from: "Fugue/work.json") !=
                FugueV2WebDAVSyncEngine.v2DirectoryPath(from: "Fugue/personal.json"))
    }

    @MainActor
    @Test("CAS maintenance preserves originals when recovery or an unreadable draft prevents a complete scan")
    func incompleteCASScanSkipsDeletion() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = CASBlobStore(rootDirectory: dir.appendingPathComponent("cas"))
        let digest = try store.storeData(Data("original".utf8))
        let recovery = try PersistenceController.makeRecoveryContainer(schema: Schema(CurrentSchema.models))
        let first = await CASMaintenanceCoordinator.sweepOrphans(in: recovery, draftDirectory: dir, casStore: store, gracePeriod: 0)
        #expect(first.deletedCount == 0)
        #expect(store.contains(digest: digest))
        try Data("unreadable draft".utf8).write(to: dir.appendingPathComponent("recovery.json"))
        let second = await CASMaintenanceCoordinator.sweepOrphans(in: try makeInMemoryContainer(), draftDirectory: dir, casStore: store, gracePeriod: 0)
        #expect(second.deletedCount == 0)
        #expect(store.contains(digest: digest))
    }

    @Test("Fugue v2 incremental sync skips unchanged CAS blobs and .fuguebackup round-trip restores blobs")
    @MainActor
    func fugueV2IncrementalSyncAndStreamingArchive() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let cas = CASBlobStore(rootDirectory: tempDir.appendingPathComponent("cas", isDirectory: true))

        let container = try makeInMemoryContainer()
        let context = container.mainContext

        let chat = Conversation(title: "增量同步验证")
        context.insert(chat)
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 24))
        let imageData = renderer.pngData { ctx in
            UIColor.systemTeal.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 24, height: 24))
        }
        let storedDigest = try cas.storeData(imageData)
        let attachment = MessageAttachment(
            id: UUID(),
            kind: .image,
            fileName: "sample.png",
            mimeType: "image/png",
            dataBase64: imageData.base64EncodedString(),
            byteSize: imageData.count,
            blobDigest: storedDigest
        )
        let msg = ChatMessage(role: .user, content: "检查流式归档与增量上传", attachments: [attachment], sortIndex: 1)
        msg.conversation = chat
        chat.messages.append(msg)
        chat.recomputeSummary()
        context.insert(msg)
        try context.save()

        // 1. Streaming .fuguebackup round-trip restores records and CAS blobs
        let archiveURL = tempDir.appendingPathComponent("backup.fuguebackup")
        let fullPayload = try EncryptedBackupService.makeExportPayload(context: context, tombstoneStore: .shared)
        try FugueV2Packager.writeStreamingArchiveFile(
            fullPayload: fullPayload,
            password: "AcceptancePass-2026!",
            to: archiveURL,
            casStore: cas
        )
        #expect(try FugueV2Packager.inspectArchiveFile(at: archiveURL) == true)

        let restoreCAS = CASBlobStore(rootDirectory: tempDir.appendingPathComponent("restore-cas", isDirectory: true))
        let restored = try FugueV2Packager.readStreamingArchiveFile(
            at: archiveURL,
            password: "AcceptancePass-2026!",
            casStore: restoreCAS
        )
        #expect(restored.archive.conversations.count == 1)
        #expect(restoreCAS.loadData(forDigest: storedDigest) == imageData)

        let entries = try ZIPFoundationContainerReader(openingAt: archiveURL).entryPaths()
        #expect(!entries.contains(where: { $0.contains(storedDigest) }))
        let staging = BackupBlobStaging()
        let preview = try EncryptedBackupService.decryptFile(at: archiveURL, password: "AcceptancePass-2026!", staging: staging)
        let selected = CASBlobStore(rootDirectory: tempDir.appendingPathComponent("selected"))
        #expect(!selected.contains(digest: storedDigest))
        try staging.commit(archive: preview.archive, drafts: nil, to: selected)
        #expect(selected.loadData(forDigest: storedDigest) == imageData)

        // 2. Incremental WebDAV push skips previously uploaded immutable CAS blobs
        final class RemoteState {
            var files: [String: Data] = [:]
            var etags: [String: String] = [:]
        }
        let remote = RemoteState()
        let lock = NSLock()
        AcceptanceMockURLProtocol.handler = { req in
            let method = req.httpMethod ?? "GET"
            let url = req.url!
            let key = FugueV2TestServerHelpers.relativeV2Key(from: url)
            lock.lock()
            defer { lock.unlock() }

            func data(for req: URLRequest) -> Data {
                if let body = req.httpBody { return body }
                if let stream = req.httpBodyStream {
                    stream.open()
                    defer { stream.close() }
                    var out = Data()
                    var buf = [UInt8](repeating: 0, count: 4096)
                    while stream.hasBytesAvailable {
                        let n = stream.read(&buf, maxLength: buf.count)
                        if n > 0 { out.append(buf, count: n) } else { break }
                    }
                    return out
                }
                return Data()
            }

            switch method {
            case "MKCOL":
                return (HTTPURLResponse(url: url, statusCode: 201, httpVersion: nil, headerFields: nil)!, Data())
            case "HEAD":
                if remote.files[key] != nil {
                    let headers = remote.etags[key].map { ["ETag": $0] } ?? [:]
                    return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!, Data())
                }
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            case "GET":
                guard let payload = remote.files[key] else {
                    return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
                }
                let headers = remote.etags[key].map { ["ETag": $0] } ?? [:]
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!, payload)
            case "PUT":
                let payload = data(for: req)
                remote.files[key] = payload
                let etag = "\"etag-\(UUID().uuidString)\""
                remote.etags[key] = etag
                return (HTTPURLResponse(url: url, statusCode: 201, httpVersion: nil, headerFields: ["ETag": etag])!, Data())
            default:
                return (HTTPURLResponse(url: url, statusCode: 405, httpVersion: nil, headerFields: nil)!, Data())
            }
        }
        defer { AcceptanceMockURLProtocol.handler = nil }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [AcceptanceMockURLProtocol.self]
        let session = URLSession(configuration: sessionConfig)

        let firstPush = try await FugueV2WebDAVSyncEngine.push(
            fullPayload: fullPayload,
            serverURL: "https://dav.example.test",
            remotePath: "/Fugue/v2/sync",
            username: "u",
            password: "p",
            passphrase: "sync-passphrase",
            expectedManifestMeta: .missing,
            overwriteUnconditionally: true,
            casStore: cas,
            session: session
        )
        #expect(firstPush.stats.uploadedBlobCount >= 1)

        // Mutate conversation text slightly without touching blobs -> second push uploads 0 blobs
        msg.content = "更新了消息文本但附件完全未变"
        chat.updatedAt = Date()
        chat.recomputeSummary()
        let secondPayload = try EncryptedBackupService.makeExportPayload(context: context, tombstoneStore: .shared)
        let secondPush = try await FugueV2WebDAVSyncEngine.push(
            fullPayload: secondPayload,
            serverURL: "https://dav.example.test",
            remotePath: "/Fugue/v2/sync",
            username: "u",
            password: "p",
            passphrase: "sync-passphrase",
            expectedManifestMeta: firstPush.metadata,
            casStore: cas,
            session: session
        )
        #expect(secondPush.stats.uploadedBlobCount == 0)
        #expect(secondPush.stats.skippedBlobCount >= 1)
        let oldRevision = "hot-\(firstPush.manifest.hotRevisionDigest).enc"
        let newRevision = "hot-\(secondPush.manifest.hotRevisionDigest).enc"
        #expect(oldRevision != newRevision)
        #expect(remote.files[oldRevision] != nil && remote.files[newRevision] != nil)
        // A stale but correctly encrypted state must be rejected before it reaches the database.
        remote.files[newRevision] = remote.files[oldRevision]
        await #expect(throws: FugueV2CryptoError.self) {
            _ = try await FugueV2WebDAVSyncEngine.pull(
                serverURL: "https://dav.example.test", remotePath: "/Fugue/v2/sync",
                username: "u", password: "p", passphrase: "sync-passphrase", casStore: selected, session: session
            )
        }
    }

    @Test("StreamingSlotState coalesces 200 tokens with zero mid-stream checkpoints and accurate final summary")
    @MainActor
    func streamingCoalescingAndScalarSummary() async throws {
        let container = try makeInMemoryContainer()
        let context = container.mainContext
        let chat = Conversation(title: "流式零写库验收")
        context.insert(chat)
        let msg = ChatMessage(role: .assistant, content: "", sortIndex: 1)
        msg.conversation = chat
        chat.messages.append(msg)
        context.insert(msg)
        try context.save()

        var swiftDataSaveCount = 0
        let observer = NotificationCenter.default.addObserver(
            forName: ModelContext.didSave,
            object: context,
            queue: .main
        ) { _ in
            swiftDataSaveCount += 1
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let slot = StreamingSlotState(
            messageID: msg.id,
            conversationID: chat.id,
            frameBudget: .milliseconds(28),
            checkpointInterval: .seconds(4)
        ) { content, reasoning, _ in
            msg.content = content
            msg.reasoningContent = reasoning
        }

        // Burst 200 tokens tightly; 4-second checkpoint window must stay quiet
        for i in 1...200 {
            slot.appendContent(i == 100 ? " $E=mc^2$ \n\n" : "词\(i)")
        }
        #expect(slot.checkpointSaveCount == 0)
        #expect(swiftDataSaveCount == 0)
        #expect(slot.framePublishCount < 200)

        slot.complete()
        #expect(slot.checkpointSaveCount == 1)
        #expect(!slot.isStreaming)
        chat.recomputeSummary()
        try context.save()

        #expect(swiftDataSaveCount == 1)
        #expect(chat.messageCount == 1)
        #expect(!chat.lastMessagePreview.isEmpty)
        #expect(msg.content.contains("$E=mc^2$"))
    }

    @Test("MathRenderer renders off-MainActor with baseline descent and warm cache hits")
    func offMainMathRenderingAndCaching() async throws {
        let fracResult = await Task.detached(priority: .userInitiated) {
            MathRenderer.render(latex: "\\frac{1}{3}", fontSize: 17, colorScheme: .light, displayStyle: true)
        }.value
        let rendered = try #require(fracResult)
        #expect(rendered.image.size.width > 0)
        #expect(rendered.descent > 0)

        let cachedHit = await Task.detached(priority: .utility) {
            MathRenderer.render(latex: "\\frac{1}{3}", fontSize: 17, colorScheme: .light, displayStyle: true)
        }.value
        #expect(cachedHit != nil)
    }

    @Test("Mirrored underlying migration error triggers rebuild even when SQLite file is healthy")
    func mirroredUnderlyingMigrationErrorTriggersRebuild() throws {
        struct MirroredSwiftDataError: Error {
            let _explanation: String
            let _underlyingCocoaError: Error?
        }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fugue-mirror-rebuild-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let healthyURL = dir.appendingPathComponent("healthy.store")
        var db: OpaquePointer?
        #expect(sqlite3_open(healthyURL.path, &db) == SQLITE_OK)
        #expect(sqlite3_exec(db, "CREATE TABLE t(id INTEGER PRIMARY KEY);", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)

        let migrationError = MirroredSwiftDataError(
            _explanation: "Failed to load model container",
            _underlyingCocoaError: NSError(
                domain: NSCocoaErrorDomain,
                code: 134110,
                userInfo: ["reason": "Cannot migrate store in-place"]
            )
        )

        #expect(
            PersistenceController.shouldRebuildCorruptedStore(
                after: migrationError,
                storeURL: healthyURL,
                isProtectedDataAvailable: true
            ) == true
        )
        #expect(
            PersistenceController.shouldRebuildCorruptedStore(
                after: migrationError,
                storeURL: healthyURL,
                isProtectedDataAvailable: false
            ) == false
        )
    }
}
