import Foundation
import Observation
import os
import PDFKit
import SwiftData

private final class PDFOCRCancellationToken: @unchecked Sendable {
    private let state = OSAllocatedUnfairLock(initialState: false)
    var isCancelled: Bool { state.withLock { $0 } }
    func cancel() { state.withLock { $0 = true } }
}

private final class SendablePDFBox: @unchecked Sendable {
    let document: PDFDocument?
    init(data: Data) {
        self.document = PDFDocument(data: data)
    }
}

struct PDFOCRJobProgress: Identifiable, Equatable, Sendable {
    let id: UUID
    let bookTitle: String
    var completedPages: Int
    var totalPages: Int
    var recognizedNewPages: Int
    var isFinished: Bool = false
    var errorMessage: String? = nil

    var fractionCompleted: Double {
        guard totalPages > 0 else { return 1.0 }
        return min(max(Double(completedPages) / Double(totalPages), 0), 1)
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
    @ObservationIgnored private var serialWorkerTail: Task<Void, Never>?

    var orderedJobs: [PDFOCRJobProgress] {
        activeJobs.values.sorted { $0.bookTitle < $1.bookTitle }
    }

    func enqueue(
        bookID: UUID,
        bookTitle: String,
        pdfData: Data,
        remainingPageIndices: [Int],
        totalPDFPages: Int,
        modelContext: ModelContext,
        batchSize: Int = 8
    ) {
        guard !remainingPageIndices.isEmpty else { return }
        cancel(bookID: bookID)

        let jobToken = UUID()
        let cancelToken = PDFOCRCancellationToken()
        jobTokens[bookID] = jobToken
        cancellationTokens[bookID] = cancelToken

        let alreadyDone = max(0, totalPDFPages - remainingPageIndices.count)
        activeJobs[bookID] = PDFOCRJobProgress(
            id: bookID,
            bookTitle: bookTitle,
            completedPages: alreadyDone,
            totalPages: max(totalPDFPages, remainingPageIndices.count),
            recognizedNewPages: 0
        )

        let safeBatch = max(1, batchSize)
        let container = modelContext.container
        let previousTail = serialWorkerTail

        let task = Task { [weak self] in
            if let previousTail {
                await previousTail.value
            }
            guard !Task.isCancelled && !cancelToken.isCancelled else {
                await MainActor.run { [weak self] in
                    guard let self, self.jobTokens[bookID] == jobToken else { return }
                    self.runningTasks.removeValue(forKey: bookID)
                    self.cancellationTokens.removeValue(forKey: bookID)
                    self.jobTokens.removeValue(forKey: bookID)
                    self.activeJobs.removeValue(forKey: bookID)
                }
                return
            }

            let pdfBox = await Task.detached(priority: .utility) {
                UUID(contentOf: pdfData) == bookID ? SendablePDFBox(data: pdfData) : nil
            }.value

            guard let pdfBox, pdfBox.document?.pageCount == totalPDFPages else {
                if self?.jobTokens[bookID] == jobToken {
                    self?.activeJobs[bookID]?.errorMessage = BookImportError.invalidBook.localizedDescription
                    self?.activeJobs[bookID]?.isFinished = true
                    self?.runningTasks.removeValue(forKey: bookID)
                    self?.cancellationTokens.removeValue(forKey: bookID)
                }
                return
            }
            var pendingIndex = 0
            while pendingIndex < remainingPageIndices.count {
                if Task.isCancelled || cancelToken.isCancelled { break }
                let end = min(pendingIndex + safeBatch, remainingPageIndices.count)
                let slice = Array(remainingPageIndices[pendingIndex..<end])
                pendingIndex = end

                let recognized: [BookChapter] = await Task.detached(priority: .utility) {
                    guard !cancelToken.isCancelled, let pdf = pdfBox.document, !pdf.isLocked else { return [] }
                    var found: [BookChapter] = []
                    for pageIndex in slice {
                        if Task.isCancelled || cancelToken.isCancelled { break }
                        let text: String = autoreleasepool {
                            guard let page = pdf.page(at: pageIndex) else { return "" }
                            return PDFOCRService.recognizeText(on: page)
                        }
                        if !text.isEmpty {
                            found.append(BookChapter(
                                title: String(localized: "第 \(pageIndex + 1) 页"),
                                text: text
                            ))
                        }
                    }
                    return found
                }.value

                if Task.isCancelled || cancelToken.isCancelled { break }

                guard let self, self.jobTokens[bookID] == jobToken else { return }
                do {
                    if !recognized.isEmpty {
                        try self.mergeIntoStoredBook(bookID: bookID, additions: recognized, container: container)
                    }
                    if var progress = self.activeJobs[bookID] {
                        progress.completedPages = min(progress.totalPages, progress.completedPages + slice.count)
                        progress.recognizedNewPages += recognized.count
                        self.activeJobs[bookID] = progress
                    }
                } catch {
                    self.activeJobs[bookID]?.errorMessage = error.localizedDescription
                    break
                }
            }

            await MainActor.run { [weak self] in
                guard let self, self.jobTokens[bookID] == jobToken else { return }
                self.runningTasks.removeValue(forKey: bookID)
                self.cancellationTokens.removeValue(forKey: bookID)
                guard !Task.isCancelled && !cancelToken.isCancelled else {
                    self.jobTokens.removeValue(forKey: bookID)
                    self.activeJobs.removeValue(forKey: bookID)
                    return
                }
                if var progress = self.activeJobs[bookID] {
                    if progress.errorMessage == nil { progress.completedPages = progress.totalPages }
                    progress.isFinished = true
                    self.activeJobs[bookID] = progress
                }
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(5))
                    guard let self, self.jobTokens[bookID] == jobToken else { return }
                    if self.activeJobs[bookID]?.isFinished == true && self.activeJobs[bookID]?.errorMessage == nil {
                        self.activeJobs.removeValue(forKey: bookID)
                        self.jobTokens.removeValue(forKey: bookID)
                    }
                }
            }
        }
        runningTasks[bookID] = task
        serialWorkerTail = task
    }

    func cancel(bookID: UUID) {
        cancellationTokens.removeValue(forKey: bookID)?.cancel()
        runningTasks.removeValue(forKey: bookID)?.cancel()
        jobTokens.removeValue(forKey: bookID)
        activeJobs.removeValue(forKey: bookID)
    }

    func dismissFinished(bookID: UUID) {
        if activeJobs[bookID]?.isFinished == true {
            activeJobs.removeValue(forKey: bookID)
            jobTokens.removeValue(forKey: bookID)
        }
    }

    private func mergeIntoStoredBook(bookID: UUID, additions: [BookChapter], container: ModelContainer) throws {
        let ctx = ModelContext(container)
        guard let book = try BookLibrary.find(bookID, in: ctx) else { throw BookImportError.unavailable }
        let existing = try book.loadChapters()
        guard !existing.isEmpty else { throw BookImportError.invalidBook }
        let merged = Self.mergeChaptersInPageOrder(existing: existing, additions: additions)
        let manuscript = BookManuscript(title: book.title, chapters: merged)
        let encoded = try manuscript.encoded()
        let bookTitle = book.title
        let importedAt = book.importedAt
        let isPersistent = !container.configurations.allSatisfy(\.isStoredInMemoryOnly)
        try book.setChapters(merged, canonicalByteCount: encoded.count)
        try ctx.save()
        if isPersistent {
            WebDAVAutoSyncCoordinator.shared.markLocalDataChanged()
        }
        Task {
            await ProjectKnowledgeSearch.shared.invalidate(volumeID: bookID)
            await BookReferenceSearch.shared.invalidate(bookID: bookID)
            if isPersistent {
                try? await FullTextSearchIndex.shared.indexBookVolume(
                    volumeID: bookID,
                    title: bookTitle,
                    importedAt: importedAt,
                    chapters: merged
                )
            }
        }
    }

    enum PageTitleStyle: Sendable {
        case english
        case simplifiedChinese
        case traditionalChinese
        case japanese

        func format(page: Int) -> String {
            switch self {
            case .english: return "Page \(page)"
            case .simplifiedChinese: return "第 \(page) 页"
            case .traditionalChinese: return "第 \(page) 頁"
            case .japanese: return "\(page) ページ"
            }
        }

        static func detect(from title: String) -> PageTitleStyle? {
            guard let page = BackgroundPDFOCRQueue.extractPageNumber(from: title) else { return nil }
            if title == "Page \(page)" { return .english }
            if title == "第 \(page) 页" { return .simplifiedChinese }
            if title == "第 \(page) 頁" { return .traditionalChinese }
            if title == "\(page) ページ" { return .japanese }
            return nil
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
        let preferredStyle = existing.first.flatMap { PageTitleStyle.detect(from: $0.title) }
        var seenPages = Set<Int>()
        var seenTitles = Set<String>()
        var pendingSlots: [Int: Int] = [:]
        var ordered: [BookChapter] = []

        for ch in existing {
            if let page = extractPageNumber(from: ch.title) {
                guard seenPages.insert(page).inserted else { continue }
                if ch.text == pendingPageText { pendingSlots[page] = ordered.count }
            } else {
                guard seenTitles.insert(ch.title).inserted else { continue }
            }
            ordered.append(ch)
        }
        for var add in additions {
            if let page = extractPageNumber(from: add.title) {
                if let index = pendingSlots.removeValue(forKey: page) {
                    ordered[index] = BookChapter(title: ordered[index].title, text: add.text)
                    continue
                }
                guard seenPages.insert(page).inserted else { continue }
                if let preferredStyle, PageTitleStyle.detect(from: add.title) != nil {
                    add.title = preferredStyle.format(page: page)
                }
            } else {
                guard seenTitles.insert(add.title).inserted else { continue }
            }
            ordered.append(add)
        }
        return ordered.sorted { lhs, rhs in
            let lNum = extractPageNumber(from: lhs.title) ?? Int.max
            let rNum = extractPageNumber(from: rhs.title) ?? Int.max
            if lNum != rNum { return lNum < rNum }
            return lhs.title < rhs.title
        }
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
