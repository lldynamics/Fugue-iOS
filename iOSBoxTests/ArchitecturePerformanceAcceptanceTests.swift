import os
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

    @MainActor
    @Test("Foreground maintenance coalesces overlapping scans, retries failures and throttles successful work")
    func foregroundCASMaintenanceCoalesces() async throws {
        let container = try makeInMemoryContainer()
        let gate = ForegroundCASMaintenance()
        let now = Date()
        let runs = OSAllocatedUnfairLock(initialState: 0)
        let (events, started) = AsyncStream<Void>.makeStream()
        let (releases, release) = AsyncStream<Void>.makeStream()
        let first = Task {
            await gate.runIfNeeded(in: container, now: now) { _ in
                runs.withLock { $0 += 1 }
                started.yield()
                for await _ in releases { break }
                return false
            }
        }
        for await _ in events { break }
        let success: @Sendable (ModelContainer) async -> Bool = { _ in
            runs.withLock { $0 += 1 }
            return true
        }
        for _ in 0..<10 { await gate.runIfNeeded(in: container, now: now, sweep: success) }
        #expect(runs.withLock { $0 } == 1)
        release.yield()
        await first.value
        await gate.runIfNeeded(in: container, now: now, sweep: success)
        await gate.runIfNeeded(in: container, now: now.addingTimeInterval(30), sweep: success)
        #expect(runs.withLock { $0 } == 2)
        await gate.runIfNeeded(in: container, now: now.addingTimeInterval(86_401), sweep: success)
        #expect(runs.withLock { $0 } == 3)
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

    @Test("Streaming paragraphs preserve split delimiters, Unicode and the open paragraph on continuation")
    func incrementalMathParagraphs() {
        var scanner = StreamingMathParagraphs(initialText: "旧段落\n\n公式 $α")
        var warmed: [String] = []
        for part in ["+β$\n", "\n", "普通段\n\n", "\\", "(x\\)\n\n尾段"] {
            scanner.append(part) { warmed.append($0) }
        }
        #expect(warmed == ["公式 $α+β$\n\n", "\\(x\\)\n\n"])
        for _ in 0..<4_000 { scanner.append("abcdefgh") { warmed.append($0) } }
        scanner.append("\n\n") { warmed.append($0) }
        #expect(warmed.count == 2)
    }

    @Test("The same relevance scores have one order across all six permutations")
    func transitiveSearchOrder() {
        let scores = [-1.3013, -1.2499, -1.0438]
        let ids = scores.map { _ in UUID() }
        func precedes(_ a: Int, _ b: Int) -> Bool {
            ConversationHistorySearch.precedes(rank: scores[a], date: Date(timeIntervalSince1970: Double(a)), id: ids[a],
                                               otherRank: scores[b], otherDate: Date(timeIntervalSince1970: Double(b)), otherID: ids[b])
        }
        for order in [[0, 1, 2], [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0]] {
            #expect(order.sorted(by: precedes) == [0, 2, 1])
        }
        let sameDate = Date()
        let ordered = ids.sorted { $0.uuidString < $1.uuidString }
        #expect(ConversationHistorySearch.precedes(rank: -1, date: sameDate, id: ordered[0],
                                                  otherRank: -1, otherDate: sameDate, otherID: ordered[1]))
    }

    @Test("Linear send and reply summaries agree with a rebuild and reject a concurrent history change")
    @MainActor
    func appendedSummaryMatchesRebuild() {
        let chat = Conversation()
        let old = ChatMessage(role: .assistant, content: "old", sortIndex: 0)
        old.isBookmarked = true
        chat.messages = [old]
        chat.recomputeSummary()
        let user = ChatMessage(role: .user, content: "question", sortIndex: 1)
        let reply = ChatMessage(role: .assistant, sortIndex: 2)
        chat.messages = [old, user, reply]
        reply.conversation = chat
        #expect(chat.summarizeLinearAppend(user: user, reply: reply, previousCount: 1))
        #expect(chat.messageCount == 3 && chat.lastMessagePreview == "question")
        reply.content = "answer"
        reply.attachments = [.init(kind: .document, fileName: "a.txt", mimeType: "text/plain", byteSize: 0)]
        #expect(chat.finishLinearAppend(reply: reply))
        #expect(chat.messageCount == 3 && chat.bookmarkedCount == 1 && chat.attachmentCount == 1 && chat.lastMessagePreview == "answer")
        chat.recomputeSummary()
        #expect(chat.messageCount == 3 && chat.bookmarkedCount == 1 && chat.attachmentCount == 1 && chat.lastMessagePreview == "answer")
        #expect(!chat.finishLinearAppend(reply: reply))
    }

    @Test("Partial message indexing retains other searchable messages and repairs changed and removed rows")
    @MainActor
    func partialMessageSearchUpdates() async throws {
        let container = try makeInMemoryContainer()
        let context = container.mainContext
        let chat = Conversation()
        context.insert(chat)
        let old = ChatMessage(role: .user, content: "orchid")
        old.conversation = chat
        context.insert(old)
        try context.save()
        let index = FullTextSearchIndex(databaseURL: nil)
        let driver = SearchModelDriver(modelContainer: container)
        try await driver.extractAndIndexConversation(id: chat.id, into: index)
        // A pending edit outside this batch must be left to the full reconciliation.
        old.content = "hyacinth"
        let next = ChatMessage(role: .assistant, content: "tulip")
        next.conversation = chat
        context.insert(next)
        try context.save()
        let id = next.id
        let appendDriver = SearchModelDriver(modelContainer: container)
        try await appendDriver.indexChangedMessages([id], conversationID: chat.id, into: index)
        #expect(try await index.search(query: "orchid", entityTypes: [.message]).count == 1)
        #expect(try await index.search(query: "hyacinth", entityTypes: [.message]).isEmpty)
        #expect(try await index.search(query: "tulip", entityTypes: [.message]).first?.itemID == id.uuidString)
        context.delete(next)
        try context.save()
        let fresh = SearchModelDriver(modelContainer: container)
        try await fresh.indexChangedMessages([id], conversationID: chat.id, into: index)
        #expect(try await index.search(query: "tulip", entityTypes: [.message]).isEmpty)
        #expect(try await index.search(query: "orchid", entityTypes: [.message]).count == 1)
        try await fresh.extractAndIndexConversation(id: chat.id, into: index)
        #expect(try await index.search(query: "orchid", entityTypes: [.message]).isEmpty)
        #expect(try await index.search(query: "hyacinth", entityTypes: [.message]).count == 1)
    }

    @Test("Estimating a cold history keeps PDF metadata and extracted text without materializing the binary")
    @MainActor
    func metadataOnlyEstimateMatchesSending() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CASBlobStore(rootDirectory: directory)
        let binary = Data(repeating: 97, count: 512_000)
        let text = String(repeating: "sample ", count: 200)
        let pdf = MessageAttachment(kind: .document, fileName: "sample.pdf", mimeType: "application/pdf",
                                    byteSize: binary.count, textCoverage: .init(totalPages: 10, pagesWithText: 10, ocrPages: 0, isTruncated: false),
                                    sendOriginalPDF: true, blobDigest: try store.storeData(binary),
                                    extractedTextDigest: try store.storeText(text))
        let message = ChatMessage(role: .user, attachments: [pdf])
        var estimateWindow = PromptHistoryAttachments(contextLimit: 20, loadBinaryPayloads: false, store: store)
        let estimated = try #require(estimateWindow.attachments(for: message).first)
        var sendWindow = PromptHistoryAttachments(contextLimit: 20, store: store)
        let sent = try #require(sendWindow.attachments(for: message).first)
        #expect(estimated.dataBase64 == nil && estimated.extractedText == text)
        #expect(sent.dataBase64 == binary.base64EncodedString())
        for api in APIProtocolType.allCases {
            #expect(TokenEstimator.estimateTokens(for: "", attachments: [estimated], api: api)
                    == TokenEstimator.estimateTokens(for: "", attachments: [sent], api: api))
        }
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

    @Test("A migration error preserves a healthy SQLite store")
    func mirroredMigrationErrorPreservesHealthyStore() throws {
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
            ) == false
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
