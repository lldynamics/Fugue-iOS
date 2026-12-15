import Foundation
import os
import FugueCore
import FugueLLM
import PDFKit
import SwiftData
import Testing
import UIKit
@testable import iOSBox
import FuguePersistence

@Suite("BYOK Embedding Hybrid Retrieval & Native PDF Box-Select", .serialized)
@MainActor
struct EmbeddingAndPDFReaderTests {
    @Test("KnowledgeRuntime uses BYOK embeddings, caches vectors in SQLite, and reuses cache on second query")
    func byokEmbeddingHybridRetrievalAndCaching() async throws {
        let target = ResolvedEmbeddingTarget(
            providerID: UUID(),
            providerName: "LocalOllama",
            protocolType: .openAICompatible,
            baseURL: "http://127.0.0.1:11434/v1",
            apiKey: "",
            customHeaders: [],
            modelID: "bge-m3"
        )

        let callCounter = CounterBox()
        let executor = KnowledgeEmbeddingConfig.liveEmbeddingExecutor(
            targetValidator: { $0 == target },
            embedder: { request in
                callCounter.increment(request.inputs.count)
                return request.inputs.map { text -> [Float] in
                    if text.contains("量子纠缠") || text.contains("贝尔不等式") {
                        return [1.0, 0.0, 0.0]
                    }
                    if text.contains("烘焙") || text.contains("面粉") {
                        return [0.0, 1.0, 0.0]
                    }
                    return [0.0, 0.0, 1.0]
                }
            }, consentValidator: {}
        )

        let bookID = UUID()
        let book = BookManuscript(title: "科普文集", chapters: [
            .init(title: "厨房", text: "烘焙面包需要高筋面粉和酵母发酵。"),
            .init(title: "物理", text: "贝尔不等式实验验证了非定域关联现象。")
        ])
        let docs = [KnowledgeDocumentSnapshot(id: bookID, title: book.title, manuscript: try book.encoded())]
        let dbURL = FileManager.default.temporaryDirectory.appendingPathComponent("rag-embed-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: dbURL) }
        let search = KnowledgeRuntime(
            storage: SearchIndexRuntime(databaseURL: dbURL),
            embeddingExecutor: executor
        )

        _ = try await search.retrieve(from: docs, query: "量子纠缠", semantic: true)
        #expect(callCounter.value == 0)

        // First semantic query has zero lexical overlap ("量子纠缠" vs "贝尔不等式") yet BYOK vectors rank chapter 1 top!
        let first = try await search.retrieve(from: docs, query: "量子纠缠原理", maxPassages: 1, semantic: true, embeddingTarget: target)
        #expect(first.passages.first?.sectionTitle == "物理")
        let afterFirstCount = callCounter.value
        #expect(afterFirstCount >= 3) // 1 query + 2 chunks

        // Second semantic query must hit SQLite vector cache for both chunks (only 1 new query embedding call!).
        let second = try await search.retrieve(from: docs, query: "量子纠缠实验", maxPassages: 1, semantic: true, embeddingTarget: target)
        #expect(second.passages.first?.sectionTitle == "物理")
        #expect(callCounter.value == afterFirstCount + 1)
    }

    @Test("Local-network embedding requests recheck consent between batches")
    func embeddingConsentRevocation() async throws {
        let target = ResolvedEmbeddingTarget(providerID: UUID(), providerName: "Fixture", protocolType: .openAICompatible,
            baseURL: "https://192.168.1.10/v1", apiKey: "", customHeaders: [], modelID: "test", consentRevision: "first")
        let consent = OSAllocatedUnfairLock(initialState: (allowed: true, revision: "first"))
        let calls = CounterBox()
        let executor = KnowledgeEmbeddingConfig.liveEmbeddingExecutor(targetValidator: { $0.providerID == target.providerID },
            embedder: { request in calls.increment(request.inputs.count); return request.inputs.map { _ in [1] } },
            consentValidator: { if !consent.withLock({ $0.allowed }) { throw AppCompliance.ConsentRequired() } },
            currentConsentRevision: { consent.withLock { $0.revision } })
        _ = try await executor(["first"], target)
        consent.withLock { $0.allowed = false; $0.revision = "second" }
        do {
            _ = try await executor(["later"], target)
            Issue.record("A later batch must not be sent after consent is withdrawn")
        } catch is AppCompliance.ConsentRequired { }
        consent.withLock { $0.allowed = true }
        do {
            _ = try await executor(["old operation after regrant"], target)
            Issue.record("A new grant must not revive an operation started before revocation")
        } catch { }
        #expect(calls.value == 1)
        var newlyApproved = target
        newlyApproved.consentRevision = "second"
        _ = try await executor(["new operation"], newlyApproved)
        #expect(calls.value == 2)

        let suite = "embedding-consent-revision-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        AppCompliance.setAcceptedAIDisclosure(true, defaults: defaults)
        let oldRevision = AppCompliance.consentRevision(defaults: defaults)
        AppCompliance.setAcceptedAIDisclosure(false, defaults: defaults)
        AppCompliance.setAcceptedAIDisclosure(true, defaults: defaults)
        #expect(AppCompliance.consentRevision(defaults: defaults) != oldRevision)
    }

    @Test("An encrypted backup restores the original PDF bytes into an empty library")
    func originalPDFBackupRoundTrip() async throws {
        let schema = Schema(versionedSchema: CurrentSchema.self)
        let source = try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let peer = try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let input = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pdf")
        let bytes = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 250, height: 180)).pdfData { renderer in
            renderer.beginPage()
            (UUID().uuidString as NSString).draw(at: CGPoint(x: 10, y: 20), withAttributes: nil)
        }
        try bytes.write(to: input)
        defer { try? FileManager.default.removeItem(at: input) }
        let book = try await BookImporter.importToShelf(input, in: source.mainContext)
        let originals = BookPDFSourceStore.shared
        defer { originals.remove(volumeID: book.id) }
        let password = "portable-pdf-test"
        let file = try await EncryptedBackupService.exportEncryptedTemporaryFile(context: source.mainContext, password: password)
        defer { try? FileManager.default.removeItem(at: file) }
        originals.remove(volumeID: book.id)
        let staging = BackupBlobStaging()
        let payload = try FugueV2Packager.readStreamingArchiveFile(at: file, password: password, casStore: staging.store)
        _ = try BackupService.apply(.full(payload.archive), to: peer.mainContext, staging: staging)
        #expect(try BookLibrary.find(book.id, in: peer.mainContext) != nil)
        #expect(try Data(contentsOf: originals.fileURL(for: book.id)) == bytes)
    }

    @Test("BookPDFSourceStore saves original PDF and renders cropped diagram region accurately")
    func pdfSourceStoreAndRegionCrop() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pdf-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = BookPDFSourceStore(rootDirectory: dir)

        let pageBounds = CGRect(x: 0, y: 0, width: 200, height: 200)
        let pdfData = UIGraphicsPDFRenderer(bounds: pageBounds).pdfData { ctx in
            ctx.beginPage()
            // Top-left quadrant red, bottom-right quadrant blue.
            UIColor.red.setFill()
            UIRectFill(CGRect(x: 0, y: 0, width: 100, height: 100))
            UIColor.blue.setFill()
            UIRectFill(CGRect(x: 100, y: 100, width: 100, height: 100))
        }

        let bookID = UUID()
        try store.save(pdfData: pdfData, for: bookID)
        #expect(store.hasOriginalPDF(for: bookID))

        let view = PDFView(frame: CGRect(x: 0, y: 0, width: 640, height: 280))
        let document = try #require(PDFDocument(data: pdfData))
        let page = try #require(document.page(at: 0))
        view.document = document
        view.displayMode = .singlePage
        for zoom: CGFloat in [0.8, 1.5] {
            view.scaleFactor = zoom
            view.layoutIfNeeded()
            let box = view.convert(page.bounds(for: .cropBox), from: page)
            let portion = CGRect(x: box.midX, y: box.midY, width: box.width * 0.1, height: box.height * 0.1)
            let drag = CGRect(x: (portion.minX - view.bounds.minX) / view.bounds.width,
                              y: (portion.minY - view.bounds.minY) / view.bounds.height,
                              width: portion.width / view.bounds.width, height: portion.height / view.bounds.height)
            let converted = try #require(NativePDFReaderView.pageSelection(drag, in: view, page: page))
            #expect(abs(converted.minX - 0.5) < 0.001 && abs(converted.minY - 0.5) < 0.001)
            #expect(abs(converted.width - 0.1) < 0.001)
        }

        // Crop top-left red quadrant (normalized x: 0.05..0.45, y: 0.05..0.45).
        let cropped = try #require(BookPDFSourceStore.renderCroppedRegion(
            pdfURL: store.fileURL(for: bookID),
            pageIndex: 0,
            normalizedRect: CGRect(x: 0.05, y: 0.05, width: 0.4, height: 0.4),
            scale: 2.0
        ))
        #expect(cropped.size.width >= 100)
        #expect(cropped.size.height >= 100)

        // Verify center pixel is strongly red (not flipped to blue!).
        let cg = try #require(cropped.cgImage)
        var rgba = [UInt8](repeating: 0, count: 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmap = try #require(CGContext(
            data: &rgba,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        bitmap.draw(cg, in: CGRect(x: -cg.width / 2, y: -cg.height / 2, width: cg.width, height: cg.height))
        #expect(rgba[0] > 200)
        #expect(rgba[2] < 40)

        store.remove(volumeID: bookID)
        #expect(!store.hasOriginalPDF(for: bookID))
    }
}

private final class CounterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var total = 0

    var value: Int {
        lock.withLock { total }
    }

    func increment(_ delta: Int) {
        lock.withLock { total += delta }
    }
}
