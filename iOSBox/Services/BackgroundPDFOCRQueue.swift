import Foundation
import Observation
import os
import PDFKit
import SwiftData
import FugueCore
import FuguePersistence

final class PDFOCRCancellationToken: @unchecked Sendable {
    private let state = OSAllocatedUnfairLock(initialState: false)
    var isCancelled: Bool { state.withLock { $0 } }
    func cancel() { state.withLock { $0 = true } }
}

private enum PDFOCRInput: Sendable {
    case memory(Data)
    case retained(PDFOCRJobStore)

    var store: PDFOCRJobStore? {
        if case .retained(let store) = self { return store }
        return nil
    }
}

/// PDFKit objects stay on the worker. The main actor only receives committed progress.
private actor PDFOCRWorker {
    private var document: PDFDocument?
    private var documentID: UUID?

    func release(_ id: UUID) {
        if documentID == id { document = nil; documentID = nil }
    }

    func process(_ pages: ArraySlice<Int>, input: PDFOCRInput, id: UUID, total: Int, container: ModelContainer,
                 cancellation: PDFOCRCancellationToken) async throws -> (recognized: Int, changed: Bool) {
        guard !cancellation.isCancelled else { throw CancellationError() }
        if documentID != id || document == nil {
            document = nil
            documentID = nil
            let data: Data
            switch input {
            case .memory(let bytes): data = bytes
            case .retained(let store):
                let url = store.source(id)
                let info = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                guard info.isRegularFile == true, let size = info.fileSize, size <= BookImporter.maximumFileBytes else {
                    throw BookImportError.fileLimit
                }
                data = try Data(contentsOf: url, options: .mappedIfSafe)
            }
            guard data.count <= BookImporter.maximumFileBytes, UUID(contentOf: data) == id,
                  let pdf = PDFDocument(data: data), pdf.pageCount == total else { throw BookImportError.invalidBook }
            guard !pdf.isLocked, pdf.allowsCopying else { throw BookImportError.locked }
            document = pdf
            documentID = id
        }
        guard let document else { throw BookImportError.invalidBook }
        var chapters: [BookChapter] = []
        for index in pages {
            guard !cancellation.isCancelled else { throw CancellationError() }
            let image = try autoreleasepool {
                guard let page = document.page(at: index) else { throw BookImportError.invalidBook }
                return try PDFOCRService.rasterize(page)
            }
            guard let image else { continue }
            let text = try await DocumentOCRService.recognizePageImage(image)
            if !text.isEmpty { chapters.append(BookChapter(title: String(localized: "第 \(index + 1) 页"), text: text)) }
        }
        guard !chapters.isEmpty else { return (0, false) }
        let added = try BookChapterCASHelper.shardChapters(chapters, into: .shared)
        let changed = try BackgroundPDFOCRQueue.mergeIntoStoredBook(bookID: id, additions: added, container: container,
                                                                   cancellation: cancellation).changed
        return (chapters.count, changed)
    }
}

struct PDFOCRJobProgress: Identifiable, Equatable, Sendable {
    let id: UUID
    let bookTitle: String
    var completedPages: Int
    var totalPages: Int
    var recognizedNewPages: Int
    var omittedLegacyPages: [Int] = []
    enum Status: Equatable {
        case running, completed, noReadableText
        case failed(message: String, remaining: [Int], canRetry: Bool)
    }
    var status: Status = .running

    var fractionCompleted: Double {
        totalPages > 0 ? min(max(Double(completedPages) / Double(totalPages), 0), 1) : 1.0
    }
}

/// Runs offline Vision OCR on remaining scanned PDF pages in the background without blocking import,
/// removing the old 120-page ceiling while keeping memory strictly bounded via batched autoreleasepools.
@MainActor
@Observable
final class BackgroundPDFOCRQueue {
    static let shared = BackgroundPDFOCRQueue()

    private(set) var activeJobs: [UUID: PDFOCRJobProgress] = [:]
    @ObservationIgnored private var runningTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var cancellationTokens: [UUID: PDFOCRCancellationToken] = [:]
    @ObservationIgnored private var jobTokens: [UUID: UUID] = [:]
    @ObservationIgnored private var retryActions: [UUID: () -> Void] = [:]
    @ObservationIgnored private var retainedStores: [UUID: PDFOCRJobStore] = [:]
    @ObservationIgnored private var owners: [UUID: ObjectIdentifier] = [:]
    @ObservationIgnored private var serialWorkerTail: Task<Void, Never>?
    @ObservationIgnored private let serialOCRWorker = PDFOCRWorker()
    private let beforeBatch: (@MainActor () async -> Void)?

    init(beforeBatch: (@MainActor () async -> Void)? = nil) {
        self.beforeBatch = beforeBatch
    }

    var orderedJobs: [PDFOCRJobProgress] {
        activeJobs.values.sorted { $0.bookTitle < $1.bookTitle }
    }

    func continueImport(_ result: BookImporter.ProgressiveImportResult, book: BookVolume, context: ModelContext) async throws {
        try Task.checkCancellation()
        guard result.totalPDFPages > 0 else { return }
        let id = book.id, container = context.container
        let previous = runningTasks[id]
        if previous != nil || activeJobs[id] != nil { stopInMemory(id) }
        if let previous { await previous.value }
        try Task.checkCancellation()
        var manifest = book.chapterManifest
        let incoming = result.prepared.chapterManifest
        if result.prepared.id == id, previous != nil || incoming != manifest {
            let worker = Task.detached(priority: .utility) {
                try Self.mergeIntoStoredBook(bookID: id, additions: incoming, container: container)
            }
            let update = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
            manifest = update.manifest
            if update.changed { await didUpdateBook(id, in: container) }
        }
        let deferred = Set(result.remainingPDFPageIndices)
        let (pageNumbers, readable) = Self.pageSets(in: manifest)
        let omitted = incoming.compactMap { chapter -> Int? in
            guard let number = Self.extractPageNumber(from: chapter.title), !pageNumbers.contains(number),
                  deferred.contains(number - 1) || !chapter.previewSnippet.isEmpty else { return nil }
            return number
        }
        let remaining = result.remainingPDFPageIndices.filter { pageNumbers.contains($0 + 1) && !readable.contains($0 + 1) }
        try Task.checkCancellation()
        let store = PDFOCRJobStore(container: container)
        if let data = result.pdfDataForContinuation, !remaining.isEmpty {
            let record = PDFOCRJobStore.Record(remaining: remaining, total: result.totalPDFPages, omitted: omitted)
            try store?.save(record, for: id)
            start(id, title: book.title, input: store.map(PDFOCRInput.retained) ?? .memory(data),
                  record: record, container: container)
        } else {
            try store?.remove(id)
            retainedStores.removeValue(forKey: id)
            if !omitted.isEmpty {
                activeJobs[id] = PDFOCRJobProgress(id: id, bookTitle: book.title, completedPages: result.totalPDFPages - omitted.count,
                    totalPages: result.totalPDFPages, recognizedNewPages: 0, omittedLegacyPages: omitted, status: .completed)
            }
        }
    }

    func resumePending(in context: ModelContext) async {
        let container = context.container
        guard PersistenceController.canCommitUserData(in: context), let store = PDFOCRJobStore(container: container) else { return }
        let ids: [UUID]
        do { ids = try await Task.detached(priority: .utility) { try store.ids() }.value }
        catch {
            FugueLog.ocr.error("Could not enumerate saved OCR jobs: \(error.localizedDescription, privacy: .public)")
            return
        }
        let reader = ModelContext(container)
        for id in ids {
            guard !Task.isCancelled else { return }
            guard activeJobs[id] == nil else { continue }
            var title = id.uuidString
            do {
                guard let book = try BookLibrary.find(id, in: reader) else { try store.remove(id); continue }
                title = book.title
                var record = try store.load(id)
                let (available, readable) = Self.pageSets(in: book.chapterManifest)
                // A process may have stopped after committing a batch but before advancing the cursor.
                let missing = record.remaining.filter { !available.contains($0 + 1) }.map { $0 + 1 }
                record.omitted = Set(record.omitted).union(missing).sorted()
                record.recognized += record.remaining.filter { readable.contains($0 + 1) }.count
                record.remaining.removeAll { readable.contains($0 + 1) || !available.contains($0 + 1) }
                if record.noReadableText && !readable.isEmpty { record.noReadableText = false }
                start(id, title: title, input: .retained(store), record: record, container: container)
            } catch {
                retainedStores[id] = store
                owners[id] = ObjectIdentifier(container)
                activeJobs[id] = Self.failedJob(id: id, title: title, message: error.localizedDescription, canRetry: true)
                retryActions[id] = { [weak self] in
                    self?.stopInMemory(id)
                    Task { await self?.resumePending(in: container.mainContext) }
                }
            }
        }
    }

    /// iOS can suspend the process at any point after backgrounding. The next foreground
    /// uses the same checkpoint path as launching in a new process.
    func suspend(in container: ModelContainer) {
        let ids = runningTasks.keys.filter { owners[$0] == ObjectIdentifier(container) && retainedStores[$0] != nil }
        for id in ids { stopInMemory(id) }
    }

    private func didUpdateBook(_ id: UUID, in container: ModelContainer) async {
        if !container.configurations.allSatisfy(\.isStoredInMemoryOnly) {
            CloudSyncRuntime.shared.markLocalDataChanged()
            SearchIndexer.shared.markBookDirty(id, in: container)
        }
        await KnowledgeRuntime.shared.invalidateBook(id, removeFromPersistentIndex: false)
    }

    func enqueue(
        bookID: UUID, bookTitle: String, pdfData: Data, remainingPageIndices: [Int],
        totalPDFPages: Int, modelContext: ModelContext, batchSize: Int = 8,
        previouslyRecognized: Int = 0, omittedLegacyPages: [Int] = []
    ) {
        guard !remainingPageIndices.isEmpty else { return }
        start(bookID, title: bookTitle, input: .memory(pdfData),
              record: .init(remaining: remainingPageIndices, total: totalPDFPages, recognized: previouslyRecognized,
                            omitted: omittedLegacyPages), container: modelContext.container, batchSize: batchSize)
    }

    private func start(_ id: UUID, title: String, input: PDFOCRInput, record: PDFOCRJobStore.Record,
                       container: ModelContainer, batchSize: Int = 8) {
        stopInMemory(id)
        let generation = UUID()
        jobTokens[id] = generation
        owners[id] = ObjectIdentifier(container)
        retainedStores[id] = input.store
        activeJobs[id] = PDFOCRJobProgress(id: id, bookTitle: title, completedPages: Self.completedCount(for: record),
            totalPages: record.total, recognizedNewPages: record.recognized, omittedLegacyPages: record.omitted)
        if record.noReadableText {
            offerBlankRetry(id, title: title, input: input, record: record, container: container, batchSize: batchSize)
            return
        }

        let token = PDFOCRCancellationToken()
        cancellationTokens[id] = token
        let task = Task(priority: .utility) { [weak self] in
            guard let self, !token.isCancelled else { return }
            defer {
                self.releaseQueuedDocument(id)
                if self.jobTokens[id] == generation {
                    self.runningTasks[id] = nil
                    self.cancellationTokens[id] = nil
                }
            }
            var cursor = record
            do {
                while !cursor.remaining.isEmpty {
                    guard !token.isCancelled, self.jobTokens[id] == generation else { return }
                    if let beforeBatch = self.beforeBatch {
                        await beforeBatch()
                        guard !token.isCancelled, self.jobTokens[id] == generation else { return }
                    }
                    let pages = cursor.remaining.prefix(min(4, max(1, batchSize)))
                    let batch = try await self.processQueuedBatch(pages, input: input, id: id, total: record.total,
                                                                  container: container, cancellation: token)
                    // A committed batch still needs index invalidation if its owner
                    // was suspended while the worker was saving. Never advance a stale cursor.
                    if batch.changed { await self.didUpdateBook(id, in: container) }
                    guard !token.isCancelled, self.jobTokens[id] == generation else { return }
                    var next = cursor
                    next.recognized += batch.recognized
                    next.remaining.removeFirst(pages.count)
                    try input.store?.save(next, for: id)
                    cursor = next
                    self.activeJobs[id]?.completedPages = Self.completedCount(for: cursor)
                    self.activeJobs[id]?.recognizedNewPages = cursor.recognized
                }
                guard !token.isCancelled else { return }
                if cursor.recognized == 0 && cursor.omitted.isEmpty {
                    guard let book = try BookLibrary.find(id, in: ModelContext(container)) else { throw BookImportError.unavailable }
                    if !book.chapterManifest.contains(where: { !$0.previewSnippet.isEmpty }) {
                        cursor.noReadableText = true
                        try input.store?.save(cursor, for: id)
                        self.offerBlankRetry(id, title: title, input: input, record: cursor, container: container, batchSize: batchSize)
                        return
                    }
                }
                try input.store?.remove(id)
                self.retainedStores[id] = nil
                self.activeJobs[id]?.status = .completed
                if cursor.omitted.isEmpty {
                    Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .seconds(5))
                        guard let self, self.jobTokens[id] == generation else { return }
                        self.stopInMemory(id)
                    }
                }
            } catch {
                guard !token.isCancelled, self.jobTokens[id] == generation else { return }
                self.activeJobs[id]?.status = .failed(message: error.localizedDescription, remaining: cursor.remaining, canRetry: true)
                self.retryActions[id] = { [weak self] in
                    self?.start(id, title: title, input: input, record: cursor, container: container, batchSize: batchSize)
                }
            }
        }
        runningTasks[id] = task
    }

    private func processQueuedBatch(_ pages: ArraySlice<Int>, input: PDFOCRInput, id: UUID, total: Int,
                                    container: ModelContainer, cancellation: PDFOCRCancellationToken) async throws -> (recognized: Int, changed: Bool) {
        let previous = serialWorkerTail
        let worker = serialOCRWorker
        // Keep the queue at utility priority, but give each bounded Vision batch
        // normal priority so a busy device can still make progress on a scan.
        let batch = Task(priority: .medium) {
            await previous?.value
            try Task.checkCancellation()
            return try await worker.process(pages, input: input, id: id, total: total,
                                            container: container, cancellation: cancellation)
        }
        serialWorkerTail = Task { _ = await batch.result }
        return try await withTaskCancellationHandler { try await batch.value } onCancel: { batch.cancel() }
    }

    private func releaseQueuedDocument(_ id: UUID) {
        let previous = serialWorkerTail
        let worker = serialOCRWorker
        serialWorkerTail = Task {
            await previous?.value
            await worker.release(id)
        }
    }

    private func offerBlankRetry(_ id: UUID, title: String, input: PDFOCRInput, record: PDFOCRJobStore.Record,
                                 container: ModelContainer, batchSize: Int) {
        activeJobs[id]?.status = .noReadableText
        retryActions[id] = { [weak self] in
            guard let self else { return }
            let retry = PDFOCRJobStore.Record(remaining: Array(0..<record.total), total: record.total)
            do {
                try input.store?.save(retry, for: id)
                self.start(id, title: title, input: input, record: retry, container: container, batchSize: batchSize)
            } catch {
                self.activeJobs[id]?.status = .failed(message: error.localizedDescription, remaining: retry.remaining, canRetry: true)
            }
        }
    }

    func retry(bookID: UUID) { retryActions[bookID]?() }

    private func stopInMemory(_ id: UUID) {
        retryActions[id] = nil
        cancellationTokens.removeValue(forKey: id)?.cancel()
        runningTasks.removeValue(forKey: id)?.cancel()
        jobTokens[id] = nil
        owners[id] = nil
        retainedStores[id] = nil
        activeJobs[id] = nil
    }

    func cancelAndWait(bookID: UUID, in container: ModelContainer) async {
        let task = owners[bookID] == ObjectIdentifier(container) ? runningTasks[bookID] : nil
        cancel(bookID: bookID, in: container)
        await task?.value
    }

    func cancel(bookID: UUID, in container: ModelContainer? = nil) {
        let store: PDFOCRJobStore?
        if let container { store = PDFOCRJobStore(container: container) }
        else { store = retainedStores[bookID] }
        if let container, let owner = owners[bookID], owner != ObjectIdentifier(container) {
            do { try store?.remove(bookID) }
            catch { FugueLog.ocr.error("Could not remove a saved OCR job: \(error.localizedDescription, privacy: .public)") }
            return
        }
        let title = activeJobs[bookID]?.bookTitle ?? bookID.uuidString
        stopInMemory(bookID)
        do {
            try store?.remove(bookID)
            retainedStores[bookID] = nil
        } catch {
            retainedStores[bookID] = store
            activeJobs[bookID] = Self.failedJob(id: bookID, title: title, message: error.localizedDescription, canRetry: false)
        }
    }

    private nonisolated static func pageSets(in manifest: [BookChapterMeta]) -> (available: Set<Int>, readable: Set<Int>) {
        var available = Set<Int>(), readable = Set<Int>()
        for chapter in manifest {
            guard let page = extractPageNumber(from: chapter.title) else { continue }
            available.insert(page)
            if !chapter.previewSnippet.isEmpty { readable.insert(page) }
        }
        return (available, readable)
    }

    private static func completedCount(for record: PDFOCRJobStore.Record) -> Int {
        record.total - record.remaining.count - record.omitted.count
    }

    private static func failedJob(id: UUID, title: String, message: String, canRetry: Bool) -> PDFOCRJobProgress {
        PDFOCRJobProgress(id: id, bookTitle: title, completedPages: 0, totalPages: 0, recognizedNewPages: 0,
                          status: .failed(message: message, remaining: [], canRetry: canRetry))
    }

    func dismissFinished(bookID: UUID) {
        guard let job = activeJobs[bookID], job.status != .running else { return }
        cancel(bookID: bookID)
    }

    nonisolated static func mergeIntoStoredBook(bookID: UUID, additions: [BookChapterMeta],
                container: ModelContainer, cancellation: PDFOCRCancellationToken? = nil) throws -> (manifest: [BookChapterMeta], changed: Bool) {
        try Task.checkCancellation()
        let context = ModelContext(container)
        var fetch = FetchDescriptor<BookVolume>(predicate: #Predicate { $0.id == bookID })
        fetch.fetchLimit = 1
        guard let book = try context.fetch(fetch).first else { throw BookImportError.unavailable }
        let existing = book.chapterManifest
        guard !existing.isEmpty else { throw BookImportError.invalidBook }
        // Older sparse manifests may already have citations, reading positions and spoiler limits keyed by ordinal.
        // Fill an existing slot or append after the last page. Never shift an existing chapter.
        let numbers = Set(existing.compactMap { extractPageNumber(from: $0.title) })
        let maximum = numbers.max() ?? 0
        let added = additions.filter { chapter in
            guard let page = extractPageNumber(from: chapter.title) else { return false }
            return numbers.contains(page) || page > maximum
        }
        let blankDigest = FugueV2Crypto.sha256Hex(of: Data(pendingPageText.utf8))
        var merged = mergePages(existing: existing, additions: added, title: \.title) { $0.blobDigest == blankDigest }
        guard merged.count <= BookManuscript.maximumChapters else { throw BookImportError.textLimit }
        var size = 0
        for index in merged.indices {
            merged[index].index = index
            let remaining = BookManuscript.maximumTextBytes - size - merged[index].title.utf8.count
            guard merged[index].byteSize >= 0, merged[index].byteSize <= remaining else { throw BookImportError.textLimit }
            size += merged[index].byteSize + merged[index].title.utf8.count
        }
        try Task.checkCancellation()
        guard cancellation?.isCancelled != true else { throw CancellationError() }
        guard merged != existing else { return (existing, false) }
        book.chapterManifest = merged
        // Legacy archives serialize dates to whole seconds.
        book.importedAt = max(Date(), book.importedAt.addingTimeInterval(1))
        try context.save()
        return (merged, true)
    }

    enum PageTitleStyle: CaseIterable, Sendable {
        case english, simplifiedChinese, traditionalChinese, japanese

        func format(page: Int) -> String {
            switch self {
            case .english: "Page \(page)"
            case .simplifiedChinese: "第 \(page) 页"
            case .traditionalChinese: "第 \(page) 頁"
            case .japanese: "\(page) ページ"
            }
        }

        static func detect(from title: String) -> PageTitleStyle? {
            guard let page = BackgroundPDFOCRQueue.extractPageNumber(from: title) else { return nil }
            return allCases.first { $0.format(page: page) == title }
        }
    }

    // A form feed represents a blank PDF page until background recognition supplies its text.
    nonisolated static let pendingPageText = "\u{000C}"

    /// Merges newly recognized PDF page chapters into existing chapters while maintaining ascending page order
    /// and deduplicating by 1-based page index across UI locales (`"第 5 页"`, `"第 5 頁"`, `"5 ページ"`, `"Page 5"`).
    nonisolated static func mergeChaptersInPageOrder(
        existing: [BookChapter],
        additions: [BookChapter]
    ) -> [BookChapter] {
        mergePages(existing: existing, additions: additions, title: \.title) { $0.text == pendingPageText }
    }

    private nonisolated static func mergePages<Page>(existing: [Page], additions: [Page],
                                                      title: WritableKeyPath<Page, String>,
                                                      isPending: (Page) -> Bool) -> [Page] {
        let preferredStyle = existing.first.flatMap { PageTitleStyle.detect(from: $0[keyPath: title]) }
        var seenPages = Set<Int>()
        var seenTitles = Set<String>()
        var pendingSlots: [Int: Int] = [:]
        var ordered: [Page] = []
        for item in existing {
            let label = item[keyPath: title]
            if let page = extractPageNumber(from: label) {
                guard seenPages.insert(page).inserted else { continue }
                if isPending(item) { pendingSlots[page] = ordered.count }
            } else {
                guard seenTitles.insert(label).inserted else { continue }
            }
            ordered.append(item)
        }
        for var item in additions {
            let label = item[keyPath: title]
            if let page = extractPageNumber(from: label) {
                if let index = pendingSlots.removeValue(forKey: page) {
                    item[keyPath: title] = ordered[index][keyPath: title]
                    ordered[index] = item
                    continue
                }
                guard seenPages.insert(page).inserted else { continue }
                if let preferredStyle, PageTitleStyle.detect(from: label) != nil {
                    item[keyPath: title] = preferredStyle.format(page: page)
                }
            } else {
                guard seenTitles.insert(label).inserted else { continue }
            }
            ordered.append(item)
        }
        // Legacy PDFs could omit empty pages or have unsorted chapters.
        let pageKeys = ordered.map {
            let label = $0[keyPath: title]
            return (extractPageNumber(from: label) ?? Int.max, label)
        }
        guard zip(pageKeys, pageKeys.dropFirst()).contains(where: { $0.0 > $0.1 }) else { return ordered }
        return ordered.indices.sorted { pageKeys[$0] < pageKeys[$1] }.map { ordered[$0] }
    }

    nonisolated static func extractPageNumber(from title: String) -> Int? {
        var digits = ""
        for ch in title {
            if ch.isNumber && ch.isASCII {
                digits.append(ch)
            } else if !digits.isEmpty {
                break
            }
        }
        return digits.isEmpty ? nil : Int(digits)
    }
}
