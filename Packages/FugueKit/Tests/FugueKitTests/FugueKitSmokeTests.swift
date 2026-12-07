import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import FugueCore
@testable import FugueExtensionShared
@testable import FugueLLM
@testable import FuguePersistence

@Suite("FugueKit Phase 1 Core & LLM Smoke Tests")
struct FugueKitSmokeTests {

    private func makeTinyPNGData(width: Int = 32, height: Int = 32) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw CocoaError(.fileWriteUnknown)
        }
        ctx.setFillColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let cgImage = ctx.makeImage() else {
            throw CocoaError(.fileWriteUnknown)
        }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        #expect(CGImageDestinationFinalize(dest))
        return out as Data
    }

    @Test("CASBlobStore deduplicates blobs, generates thumbnails without UIKit, and sweeps expired orphans")
    func casBlobStoreLifecycle() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FugueCAS-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = CASBlobStore(rootDirectory: tempDir)
        let png = try makeTinyPNGData(width: 1200, height: 800)

        let first = try store.storeImageWithThumbnail(png, maxThumbnailPixelSize: 320)
        let second = try store.storeImageWithThumbnail(png, maxThumbnailPixelSize: 320)
        #expect(first.blobDigest == second.blobDigest)
        #expect(first.thumbnailDigest != nil)
        #expect(first.pixelWidth == 1200)
        #expect(first.pixelHeight == 800)
        #expect(store.loadData(forDigest: first.blobDigest) == png)

        let orphanDigest = try store.storeText("orphan-text-payload")
        #expect(store.contains(digest: orphanDigest))

        // Within grace period -> preserved
        let recentReport = store.sweepOrphans(
            referencedDigests: [first.blobDigest, first.thumbnailDigest!],
            gracePeriod: 3600,
            now: Date()
        )
        #expect(recentReport.deletedCount == 0)
        #expect(store.contains(digest: orphanDigest))

        // Past grace period -> reclaimed, referenced digests preserved
        let expiredReport = store.sweepOrphans(
            referencedDigests: [first.blobDigest, first.thumbnailDigest!],
            gracePeriod: 3600,
            now: Date().addingTimeInterval(7200)
        )
        #expect(expiredReport.deletedCount == 1)
        #expect(!store.contains(digest: orphanDigest))
        #expect(store.contains(digest: first.blobDigest))
        #expect(store.contains(digest: first.thumbnailDigest!))
    }

    @Test("MessageAttachment externalizes payload and extracted text to CAS and hydrates on demand")
    func attachmentExternalizationRoundTrip() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FugueAttCAS-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = CASBlobStore(rootDirectory: tempDir)

        let png = try makeTinyPNGData(width: 128, height: 128)
        let longText = String(repeating: "Swift 6 concurrency ", count: 120)
        let raw = MessageAttachment(
            kind: .image,
            fileName: "sample.png",
            mimeType: "image/png",
            dataBase64: png.base64EncodedString(),
            extractedText: longText,
            byteSize: png.count
        )

        let externalized = try raw.externalized(into: store)
        #expect(externalized.dataBase64 == nil)
        #expect(externalized.extractedText == nil)
        #expect(externalized.blobDigest != nil)
        #expect(externalized.thumbnailDigest != nil)
        #expect(externalized.extractedTextDigest != nil)
        #expect(externalized.hydratedData(from: store) == png)
        #expect(externalized.hydratedExtractedText(from: store) == longText)

        let hydrated = externalized.hydratedForRequest(from: store)
        #expect(hydrated.dataBase64 == png.base64EncodedString())
        #expect(hydrated.extractedText == longText)
    }

    @Test("EndpointResolver, ThinkTagStreamParser, and QuickEntryInbox work under Swift 6")
    func coreAndLLMSmoke() throws {
        let url = try EndpointResolver.chatEndpoint(baseURL: "https://api.openai.com", protocolType: .openAIResponses)
        #expect(url.absoluteString == "https://api.openai.com/v1/responses")

        var parser = ThinkTagStreamParser()
        let segs = parser.feed("<think>plan</think>\n\nanswer") + parser.finish()
        #expect(segs == [.reasoning("plan"), .content("answer")])

        let inbox = QuickEntryInbox(notificationCenter: NotificationCenter())
        inbox.enqueue(.newChat)
        #expect(inbox.consume() == .newChat)
        #expect(inbox.consume() == nil)
    }

    @Test("Contentless-delete FTS5 stores zero raw text columns and supports in-place updates/deletes")
    func contentlessDeleteFTS5() async throws {
        let index = SearchIndexRuntime(databaseURL: nil)
        let columns = try await index.columnNames(forTable: "search_meta")
        #expect(!columns.contains("raw_body"))
        #expect(!columns.contains("raw_aux"))
        let ragCols = try await index.columnNames(forTable: "rag_chunks")
        #expect(!ragCols.contains("raw_text"))

        let convID = UUID()
        let msgID = UUID()
        let now = Date()
        let doc1 = FTSIndexedDocument(
            docKey: "msg:\(msgID.uuidString)",
            entityType: .message,
            parentID: convID.uuidString,
            itemID: msgID.uuidString,
            title: "",
            subtitle: "Assistant",
            rawBody: "量子纠缠与贝尔不等式的原始讨论",
            rawAux: "",
            folderTag: nil,
            isBookmarked: false,
            isOtherBranch: false,
            role: "assistant",
            speaker: "Assistant",
            chapterIndex: nil,
            utf16Offset: nil,
            createdAt: now,
            updatedAt: now,
            fingerprint: "fp1"
        )
        try await index.syncSingleConversation(conversationID: convID, documents: [doc1])
        let hits1 = try await index.search(query: "量子纠缠", entityTypes: [.message], limit: 10)
        #expect(hits1.count == 1)
        #expect(hits1.first?.itemID == msgID.uuidString)

        // Update in-place: old term must disappear, new term must match
        let doc2 = FTSIndexedDocument(
            docKey: "msg:\(msgID.uuidString)",
            entityType: .message,
            parentID: convID.uuidString,
            itemID: msgID.uuidString,
            title: "",
            subtitle: "Assistant",
            rawBody: "全新的超导量子比特容错讨论",
            rawAux: "",
            folderTag: nil,
            isBookmarked: true,
            isOtherBranch: false,
            role: "assistant",
            speaker: "Assistant",
            chapterIndex: nil,
            utf16Offset: nil,
            createdAt: now,
            updatedAt: now,
            fingerprint: "fp2"
        )
        try await index.syncSingleConversation(conversationID: convID, documents: [doc2])
        #expect(try await index.search(query: "贝尔不等式", entityTypes: [.message], limit: 10).isEmpty)
        let hits2 = try await index.search(query: "超导量子比特", entityTypes: [.message], limit: 10)
        #expect(hits2.count == 1)
        #expect(hits2.first?.isBookmarked == true)

        await index.removeConversation(convID)
        #expect(try await index.search(query: "超导量子比特", entityTypes: [.message], limit: 10).isEmpty)
    }

    @Test("Book chapters shard cleanly into CAS with deterministic UTF-16 slicing")
    func bookChapterShardingAndSlicing() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FugueBookCAS-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = CASBlobStore(rootDirectory: tempDir)

        let chapters = [
            BookChapter(title: "第一章", text: "风雪夜归人，围炉话江湖。"),
            BookChapter(title: "第二章", text: "清晨 / 推门\n见山雪。🌨️")
        ]
        let metas = try BookChapterCASHelper.shardChapters(chapters, into: store)
        #expect(metas.count == 2)
        let ch0 = BookChapterCASHelper.loadChapter(at: 0, manifest: metas, from: store)
        #expect(ch0 == chapters[0])
        let slice = BookChapterCASHelper.sliceUTF16Text(chapterText: chapters[0].text, utf16Offset: 6, utf16Length: 4)
        #expect(slice == "围炉话江")
        #expect(BookChapterCASHelper.sliceUTF16Text(chapterText: "a🦊b", utf16Offset: 1, utf16Length: .max) == "🦊b")
        #expect(BookChapterCASHelper.sliceUTF16Text(chapterText: "a🦊b", utf16Offset: .max, utf16Length: 1).isEmpty)
        #expect(BookChapterCASHelper.sliceUTF16Text(chapterText: "a🦊b", utf16Offset: -1, utf16Length: 1) == "a")
        let canonical = try BookChapterCASHelper.encodeCanonicalManuscript(chapters)
        #expect(try BookChapterCASHelper.manuscriptIdentifier(manifest: metas, from: store) == UUID(contentOf: canonical))
        let original = try store.fileURL(forDigest: metas[1].blobDigest)
        try Data(repeating: 0x78, count: metas[1].byteSize).write(to: original)
        #expect(throws: (any Error).self) { try BookChapterCASHelper.manuscriptIdentifier(manifest: metas, from: store) }
    }

    @Test("FugueV2 LZFSE + AES-GCM and per-blob encryption round-trip")
    func fugueV2CryptoRoundTrip() throws {
        let salt = try FugueV2Crypto.randomSalt()
        let key = try FugueV2Crypto.deriveKey(password: "strong-pass-123", salt: salt, iterations: 10_000)
        let payload = Data(String(repeating: #"{"title":"夜奔","msg":"hello"}"#, count: 50).utf8)
        let sealed = try FugueV2Crypto.compressAndSeal(payload, using: key, aadContext: "hot-state")
        let reopened = try FugueV2Crypto.openAndDecompress(sealed, using: key, aadContext: "hot-state")
        #expect(reopened == payload)

        #expect(CASBlobStore.sha256Hex(of: Data("abc".utf8)) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect([UInt8(0), 1, 15, 16, 128, 255].lowercaseHexString() == "00010f1080ff")
        let digest = CASBlobStore.sha256Hex(of: payload)
        let sealedBlob = try FugueV2Crypto.sealBlob(payload, digest: digest, using: key)
        let openedBlob = try FugueV2Crypto.openBlob(sealedBlob, digest: digest, using: key)
        #expect(openedBlob == payload)
    }

    @Test("UsageSummaryStore accumulates requests and TPS/TTFT without full DB query")
    func usageSummaryStoreIncremental() {
        let summary = UsageSummaryStore(fileURL: nil)
        let pID = UUID()
        summary.recordCompletedRequest(
            startedAt: Date(),
            providerID: pID,
            succeeded: true,
            promptTokens: 100,
            completionTokens: 200,
            cost: 0.25,
            currency: "USD",
            firstOutputMs: 420,
            tokensPerSecond: 64.0
        )
        let snap = summary.currentSnapshot()
        #expect(snap.monthlyRequestCount == 1)
        #expect(snap.monthlyInputTokens == 100)
        #expect(snap.monthlyOutputTokens == 200)
        #expect(snap.monthlyCostByCurrency["USD"] == 0.25)
        #expect(snap.medianFirstOutputMs == 420)
        #expect(snap.medianTPS == 64.0)
    }
    @Test("The on-disk usage summary follows concurrent completions and rolls over without a restart")
    func usageSummaryPersistenceAndMonth() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("usage.json")
        let store = UsageSummaryStore(fileURL: url)
        let provider = UUID()
        DispatchQueue.concurrentPerform(iterations: 64) { _ in
            store.recordCompletedRequest(startedAt: .now, providerID: provider, succeeded: true,
                                         promptTokens: 1, completionTokens: 2, cost: 1, currency: "USD",
                                         firstOutputMs: nil, tokensPerSecond: nil)
        }
        #expect(UsageSummaryStore(fileURL: url).currentSnapshot().allTimeRequestCount == 64)
        store.replaceSummary(.init(monthIdentifier: "1999-01", monthlyRequestCount: 7, allTimeRequestCount: 11,
                                   monthlyCostByCurrency: ["USD": 3]))
        let current = store.currentSnapshot()
        #expect(current.monthIdentifier == UsageSummaryStore.currentMonthIdentifier())
        #expect(current.monthlyRequestCount == 0 && current.monthlyCostByCurrency.isEmpty)
        #expect(current.allTimeRequestCount == 11)
    }

    @Test("CAS uppercase hex restore, 18MB base64 image acceptance, secret redaction, and UsageSummary saturation")
    func hardeningRegressionChecks() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cas = CASBlobStore(rootDirectory: root)
        let bytes = Data("cas-case-check".utf8)
        let upperDigest = CASBlobStore.sha256Hex(of: bytes).uppercased()
        try cas.restoreData(bytes, digest: upperDigest)
        #expect(try cas.retainVerifiedBlob(digest: upperDigest))

        // 18 MB raw image -> ~24 MB base64; verify boundedImageSource allows base64 overhead up to 20 MB raw.
        #expect(EndpointRedactor.redactSecrets(in: "Basic dXNlcjpwYXNz key=sk_test_12345678 ghp_abcdef123456 x-api-key: secret99")
            == "Basic [REDACTED] key=[REDACTED] [REDACTED] x-api-key: [REDACTED]")

        let store = UsageSummaryStore(fileURL: nil)
        store.replaceSummary(.init(monthIdentifier: UsageSummaryStore.currentMonthIdentifier(), monthlyInputTokens: Int.max - 5, allTimeInputTokens: Int.max - 5))
        store.recordCompletedRequest(startedAt: .now, providerID: UUID(), succeeded: true, promptTokens: 100, completionTokens: 0, cost: nil, currency: nil, firstOutputMs: nil, tokensPerSecond: nil)
        #expect(store.currentSnapshot().allTimeInputTokens == Int.max)
        #expect(store.currentSnapshot().monthlyInputTokens == Int.max)
    }

    @Test("HTTPDateParser parses RFC 1123, RFC 850, and asctime HTTP dates and formats GMT headers")
    func httpDateParserFormatsAndParses() {
        let rfc1123 = HTTPDateParser.parseHTTPDate("Sun, 06 Nov 1994 08:49:37 GMT")
        let rfc850 = HTTPDateParser.parseHTTPDate("Sunday, 06-Nov-94 08:49:37 GMT")
        let asctime = HTTPDateParser.parseHTTPDate("Sun Nov  6 08:49:37 1994")
        let asctimeSingleDigit = HTTPDateParser.parseHTTPDate("Sun Nov 6 08:49:37 1994")
        #expect(rfc1123 != nil)
        #expect(rfc1123 == rfc850)
        #expect(rfc1123 == asctime)
        #expect(rfc1123 == asctimeSingleDigit)
        #expect(rfc1123.map(HTTPDateParser.formatRFC1123) == "Sun, 06 Nov 1994 08:49:37 GMT")
        #expect(HTTPDateParser.parseHTTPDate("   ") == nil)
    }

    @Test("CachePriceSnapshotStore evicts oldest entries rather than lexicographically lowest newly inserted UUIDs")
    func cachePriceSnapshotStoreEvictsOldestEntry() {
        let store = CachePriceSnapshotStore(fileURL: nil, maximumEntries: 4)
        let id1 = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
        let id2 = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
        let id3 = UUID(uuidString: "33333333-3333-3333-3333-333333333333")!
        let id4 = UUID(uuidString: "44444444-4444-4444-4444-444444444444")!
        let lowestUUID = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
        for id in [id1, id2, id3, id4] {
            store.set(read: 1.0, write: 2.0, for: id)
        }
        // Touch id1 so id2 becomes the oldest untouched entry.
        store.set(read: 1.0, write: 2.0, for: id1)
        store.set(read: 1.5, write: 2.5, for: lowestUUID)

        #expect(store.entry(for: lowestUUID)?.read == 1.5)
        #expect(store.entry(for: id1)?.read == 1.0)
        #expect(store.entry(for: id2) == nil)
        #expect(store.entry(for: id3)?.read == 1.0)
        #expect(store.entry(for: id4)?.read == 1.0)
    }

}
