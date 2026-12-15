import CoreFoundation
import Foundation
import os
import PDFKit
import SwiftData
import UniformTypeIdentifiers
import FuguePersistence

enum BookImporter {
    static let maximumFileBytes = 64 * 1_024 * 1_024
    private static let documentExtensions = ["epub", "docx", "xlsx", "pptx", "md", "markdown"]
    private static let sourceExtensions = Set(documentExtensions + ["pdf", "txt", "text"])
    static let sourceContentTypes: [UTType] = [.plainText, .pdf] + documentExtensions.compactMap { UTType(filenameExtension: $0) }
    static let dropContentTypes = [UTType.fileURL] + sourceContentTypes
    static let maximumDroppedBooks = 8

    final class DropBudget: Sendable {
        private let remaining = OSAllocatedUnfairLock(initialState: 128 * 1_024 * 1_024)

        func consume(_ bytes: Int) throws {
            try remaining.withLock { remaining in
                guard bytes <= remaining else { throw BookImportError.fileLimit }
                remaining -= bytes
            }
        }
    }

    /// Claim the provider during the drop and copy its bytes before the provider's grant or temporary file expires.
    @MainActor
    static func stageDrop(
        _ provider: NSItemProvider,
        budget: DropBudget = .init(),
        completion: @escaping @Sendable (Result<URL, any Error>) -> Void
    ) {
        let contentType = provider.registeredTypeIdentifiers.compactMap { UTType($0) }.first { type in
            sourceContentTypes.contains { type.conforms(to: $0) }
        }
        let suggestedName = provider.suggestedName
        let loadFile: @MainActor (any Error) -> Void = { originalError in
            guard let contentType else { completion(.failure(originalError)); return }
            _ = provider.loadFileRepresentation(forTypeIdentifier: contentType.identifier) { url, error in
                guard let url else { completion(.failure(error ?? originalError)); return }
                completion(Result {
                    let name = suggestedName.map { ($0 as NSString).lastPathComponent } ?? url.lastPathComponent
                    let ext = (name as NSString).pathExtension.lowercased()
                    let filename = sourceExtensions.contains(ext) ? name : "\(name).\(contentType.preferredFilenameExtension ?? url.pathExtension)"
                    return try stageFile(url, filename: filename, budget: budget)
                })
            }
        }

        guard provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) else {
            loadFile(BookImportError.fileType)
            return
        }
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, error in
            let url = (item as? URL) ?? (item as? Data).flatMap { $0.count <= 8_192 ? URL(dataRepresentation: $0, relativeTo: nil) : nil }
            guard let url, url.isFileURL else {
                Task { @MainActor in loadFile(error ?? BookImportError.fileType) }
                return
            }
            do {
                completion(.success(try stageFile(url, filename: url.lastPathComponent, budget: budget)))
            } catch let error as BookImportError {
                completion(.failure(error))
            } catch {
                Task { @MainActor in loadFile(error) }
            }
        }
    }

    private static func stageFile(_ source: URL, filename: String, budget: DropBudget) throws -> URL {
        guard source.isFileURL,
              sourceExtensions.contains((filename as NSString).pathExtension.lowercased()) else {
            throw BookImportError.fileType
        }
        let data = try readBoundedData(source, dropBudget: budget)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Fugue-ShelfDrop-\(UUID())", isDirectory: true)
        let destination = directory.appendingPathComponent(filename, isDirectory: false)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            try data.write(to: destination, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return destination
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    struct ProgressiveImportResult: Sendable {
        let prepared: PreparedBook
        let pdfDataForContinuation: Data?
        let originalPDFData: Data?
        let remainingPDFPageIndices: [Int]
        let totalPDFPages: Int

        init(
            prepared: PreparedBook,
            pdfDataForContinuation: Data?,
            originalPDFData: Data? = nil,
            remainingPDFPageIndices: [Int],
            totalPDFPages: Int
        ) {
            self.prepared = prepared
            self.pdfDataForContinuation = pdfDataForContinuation
            self.originalPDFData = originalPDFData
            self.remainingPDFPageIndices = remainingPDFPageIndices
            self.totalPDFPages = totalPDFPages
        }
    }

    static func read(_ url: URL) throws -> PreparedBook {
        let data = try readBoundedData(url)
        return try PreparedBook(parse(data, filename: url.lastPathComponent))
    }

    @MainActor
    @discardableResult
    static func importToShelf(_ url: URL, in context: ModelContext) async throws -> BookVolume {
        let store = PDFOCRJobStore(container: context.container)
        let importTask = Task.detached(priority: .userInitiated) {
            // Keep selectable text immediately. Queue every scanned page only after its source
            // and book are recoverable, including the very first Vision request.
            let result = try readProgressive(url, initialOCRPageLimit: 0)
            let file = try result.pdfDataForContinuation.flatMap { try store?.stagePDF($0) }
            return (result, file)
        }
        let (result, stagedPDF) = try await withTaskCancellationHandler {
            try await importTask.value
        } onCancel: {
            importTask.cancel()
        }
        defer { if let stagedPDF { try? FileManager.default.removeItem(at: stagedPDF.deletingLastPathComponent()) } }
        try Task.checkCancellation()
        guard PersistenceController.canCommitUserData(in: context) else { throw BookImportError.cannotSave }
        let id = result.prepared.id
        let existing = try BookLibrary.find(id, in: context)
        let stored: BookVolume
        let hadOriginal = BookPDFSourceStore.shared.hasOriginalPDF(for: id)
        do {
            if let stagedPDF, let store {
                // Also cover a kill between publishing the book and starting its worker.
                var pending = Set(result.remainingPDFPageIndices)
                if let existing {
                    let readable = Set(existing.chapterManifest.filter { !$0.previewSnippet.isEmpty }.map(\.title))
                    for (index, chapter) in result.prepared.chapterManifest.enumerated()
                    where !chapter.previewSnippet.isEmpty && !readable.contains(chapter.title) { pending.insert(index) }
                }
                try store.install(stagedPDF, for: id, initial: .init(remaining: pending.sorted(), total: result.totalPDFPages))
            }
            if let originalPDF = result.originalPDFData {
                try BookPDFSourceStore.shared.save(pdfData: originalPDF, for: id)
            }
            stored = try BookLibrary.store(result.prepared, in: context)
        } catch {
            if !hadOriginal, result.originalPDFData != nil { BookPDFSourceStore.shared.remove(volumeID: id) }
            if existing == nil, stagedPDF != nil { try? store?.remove(id) }
            throw error
        }
        try await BackgroundPDFOCRQueue.shared.continueImport(result, book: stored, context: context)
        return stored
    }

    /// Fast-path import that recognizes selectable PDF text plus an initial batch of scanned pages
    /// immediately, returning any remaining scanned page indices for `BackgroundPDFOCRQueue` (no 120-page cap).
    static func readProgressive(_ url: URL, initialOCRPageLimit: Int = 24) throws -> ProgressiveImportResult {
        let data = try readBoundedData(url)
        return try parseProgressive(data, filename: url.lastPathComponent, initialOCRPageLimit: initialOCRPageLimit)
    }

    static func parseProgressive(
        _ data: Data,
        filename: String,
        initialOCRPageLimit: Int = 24,
        recognizePage: (PDFPage) throws -> String = PDFOCRService.recognizePage(on:)
    ) throws -> ProgressiveImportResult {
        guard data.count <= maximumFileBytes else { throw BookImportError.fileLimit }
        let file = URL(fileURLWithPath: filename)
        guard file.pathExtension.lowercased() == "pdf" else {
            let prepared = try PreparedBook(parse(data, filename: filename))
            return ProgressiveImportResult(
                prepared: prepared,
                pdfDataForContinuation: nil,
                originalPDFData: nil,
                remainingPDFPageIndices: [],
                totalPDFPages: 0
            )
        }

        let title = String(file.deletingPathExtension().lastPathComponent.prefix(300))
        guard let pdf = PDFDocument(data: data) else { throw BookImportError.invalidBook }
        guard !pdf.isLocked, pdf.allowsCopying else { throw BookImportError.locked }
        guard pdf.pageCount <= BookManuscript.maximumChapters else { throw BookImportError.textLimit }

        var pages: [BookChapter] = []
        var size = 0
        var ocrPagesUsed = 0
        var hasReadableText = false
        var remainingOCR: [Int] = []
        let initialCap = max(0, initialOCRPageLimit)

        for index in 0..<pdf.pageCount {
            try Task.checkCancellation()
            let (pageText, deferred) = try autoreleasepool { () throws -> (String, Bool) in
                guard let pdfPage = pdf.page(at: index) else { throw BookImportError.invalidBook }
                let direct = PDFOCRService.selectableText(on: pdfPage, maximumCharacters: BookManuscript.maximumTextBytes - size, allowPartial: false)
                guard !direct.truncated else { throw BookImportError.textLimit }
                if !direct.text.isEmpty { return (direct.text, false) }
                guard ocrPagesUsed < initialCap else { return ("", true) }
                ocrPagesUsed += 1
                do { return (try recognizePage(pdfPage), false) }
                catch is CancellationError { throw CancellationError() }
                catch { return ("", true) }
            }
            if deferred { remainingOCR.append(index) }
            if pageText.isEmpty {
                // Preserve page ordinals even if a later retry recognizes a formerly blank page.
                pages.append(BookChapter(title: String(localized: "第 \(index + 1) 页"), text: BackgroundPDFOCRQueue.pendingPageText))
                continue
            }
            hasReadableText = true
            size += pageText.utf8.count
            guard size <= BookManuscript.maximumTextBytes else { throw BookImportError.textLimit }
            pages.append(BookChapter(title: String(localized: "第 \(index + 1) 页"), text: pageText))
        }

        guard hasReadableText || !remainingOCR.isEmpty else { throw BookImportError.noText }
        let prepared = try PreparedBook(BookManuscript(title: title, chapters: pages), sourcePDFID: UUID(contentOf: data))
        return ProgressiveImportResult(
            prepared: prepared,
            pdfDataForContinuation: remainingOCR.isEmpty ? nil : data,
            originalPDFData: data,
            remainingPDFPageIndices: remainingOCR,
            totalPDFPages: pdf.pageCount
        )
    }

    private static func readBoundedData(_ url: URL, dropBudget: DropBudget? = nil) throws -> Data {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard info.isRegularFile == true, let size = info.fileSize, size <= maximumFileBytes else { throw BookImportError.fileLimit }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var data = Data()
        while let part = try file.read(upToCount: 256 * 1_024), !part.isEmpty {
            try Task.checkCancellation()
            guard data.count <= maximumFileBytes - part.count else { throw BookImportError.fileLimit }
            try dropBudget?.consume(part.count)
            data.append(part)
        }
        return data
    }

    static func parse(_ data: Data, filename: String) throws -> BookManuscript {
        guard data.count <= maximumFileBytes else { throw BookImportError.fileLimit }
        let file = URL(fileURLWithPath: filename)
        let title = String(file.deletingPathExtension().lastPathComponent.prefix(300))
        switch file.pathExtension.lowercased() {
        case "epub": return try EPUBBookReader.read(data, fallbackTitle: title)
        case "docx", "xlsx", "pptx":
            return try OfficeDocumentReader.extractChapters(from: data, ext: file.pathExtension, fallbackTitle: title)
        case "pdf":
            guard let pdf = PDFDocument(data: data) else { throw BookImportError.invalidBook }
            guard !pdf.isLocked, pdf.allowsCopying else { throw BookImportError.locked }
            guard pdf.pageCount <= BookManuscript.maximumChapters else { throw BookImportError.textLimit }
            var pages: [BookChapter] = [], size = 0, ocrPagesUsed = 0
            for index in 0..<pdf.pageCount {
                try Task.checkCancellation()
                let pageText: String = try autoreleasepool {
                    guard let pdfPage = pdf.page(at: index) else { return "" }
                    let direct = PDFOCRService.selectableText(on: pdfPage, maximumCharacters: BookManuscript.maximumTextBytes - size, allowPartial: false)
                    guard !direct.truncated else { throw BookImportError.textLimit }
                    var text = direct.text
                    if text.isEmpty && ocrPagesUsed < 120 {
                        ocrPagesUsed += 1
                        text = PDFOCRService.recognizeText(on: pdfPage)
                    }
                    return text
                }
                guard !pageText.isEmpty else { continue }
                size += pageText.utf8.count
                guard size <= BookManuscript.maximumTextBytes else { throw BookImportError.textLimit }
                pages.append(BookChapter(title: String(localized: "第 \(index + 1) 页"), text: pageText))
            }
            guard !pages.isEmpty else { throw BookImportError.noText }
            return BookManuscript(title: title, chapters: pages)
        case "txt", "md", "markdown", "text":
            guard let raw = decodeText(data), !raw.contains("\0") else { throw BookImportError.noText }
            let text = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\u{feff}")).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw BookImportError.noText }
            guard text.utf8.count <= BookManuscript.maximumTextBytes else { throw BookImportError.textLimit }
            return try BookManuscript(title: title, chapters: splitChapters(text))
        default: throw BookImportError.fileType
        }
    }

    static func decodeText(_ data: Data) -> String? {
        if data.starts(with: [0xff, 0xfe]) || data.starts(with: [0xfe, 0xff]) { return String(data: data, encoding: .utf16) }
        if let text = String(data: data, encoding: .utf8) { return text }
        let gb = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        return String(data: data, encoding: String.Encoding(rawValue: gb))
    }

    private static let chapterHeadingRegex = try! NSRegularExpression(
        pattern: #"^(?:#{1,4}\s+\S|第[〇零一二三四五六七八九十百千万两\d壹贰叁肆伍陆柒捌玖拾佰仟]+[章节回卷部篇]|(?:chapter|part|book)\s+(?:\d+|[ivxlcdm]+|one|two|three|four|five|six|seven|eight|nine|ten)\b|序章$|楔子$|尾声$|后记$)"#,
        options: .caseInsensitive
    )

    static func splitChapters(_ text: String) throws -> [BookChapter] {
        let heading = chapterHeadingRegex
        var result: [BookChapter] = [], title = String(localized: "正文"), body = ""
        func flush() {
            let cleaned = body.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty { result.append(BookChapter(title: title, text: cleaned)) }
            body.removeAll(keepingCapacity: true)
        }
        var start = text.startIndex
        while start < text.endIndex {
            try Task.checkCancellation()
            let end = text[start...].firstIndex(where: \.isNewline) ?? text.endIndex
            let raw = text[start..<end]
            start = end == text.endIndex ? end : text.index(after: end)
            if raw.utf8.count <= 300 {
                let line = raw.trimmingCharacters(in: .whitespaces)
                if heading.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil {
                    flush()
                    title = line.trimmingCharacters(in: CharacterSet(charactersIn: "# "))
                    guard result.count < BookManuscript.maximumChapters else { throw BookImportError.textLimit }
                    continue
                }
            }
            body.append(contentsOf: raw)
            body.append("\n")
        }
        flush()
        guard !result.isEmpty else { throw BookImportError.noText }
        return result
    }
}
