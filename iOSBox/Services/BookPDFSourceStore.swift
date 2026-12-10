import Foundation
import FugueCore
import FuguePersistence
import PDFKit
import UIKit

/// Sidecar storage preserving original imported PDF files so `BookOriginalView` can toggle
/// seamlessly between text reflow and native `PDFKit` page rendering with high-DPI region crop.
final class BookPDFSourceStore: Sendable {
    static let shared = BookPDFSourceStore()

    let rootDirectory: URL

    init(rootDirectory: URL? = nil) {
        if let rootDirectory {
            self.rootDirectory = rootDirectory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.rootDirectory = appSupport
                .appendingPathComponent("Fugue", isDirectory: true)
                .appendingPathComponent("OriginalPDFs", isDirectory: true)
        }
    }

    func fileURL(for volumeID: UUID) -> URL {
        rootDirectory.appendingPathComponent("\(volumeID.uuidString.lowercased()).pdf", isDirectory: false)
    }

    func hasOriginalPDF(for volumeID: UUID) -> Bool {
        FileManager.default.fileExists(atPath: fileURL(for: volumeID).path)
    }

    private struct FileStamp: Codable, Equatable {
        let inode: UInt64
        let size: Int64
        let modified: Date

        init(at url: URL) throws {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  let inode = attributes[.systemFileNumber] as? NSNumber,
                  let size = attributes[.size] as? NSNumber,
                  let modified = attributes[.modificationDate] as? Date else { throw BackupError.unrecognizedFormat }
            self.inode = inode.uint64Value
            self.size = size.int64Value
            self.modified = modified
        }
    }

    private struct StoredDigest: Codable {
        let digest: String
        let source: FileStamp
        let blob: FileStamp
    }

    private func digestURL(for id: UUID) -> URL { fileURL(for: id).appendingPathExtension("digest") }

    /// Both files are immutable and atomically replaced. A changed or missing file
    /// invalidates its cached digest and is revalidated on the next snapshot.
    func cachedDigest(for id: UUID, in cas: CASBlobStore) -> String? {
        guard let bytes = try? Data(contentsOf: digestURL(for: id)),
              let cached = try? JSONDecoder().decode(StoredDigest.self, from: bytes),
              let blob = try? cas.fileURL(forDigest: cached.digest),
              (try? FileStamp(at: fileURL(for: id))) == cached.source,
              (try? FileStamp(at: blob)) == cached.blob else { return nil }
        return cached.digest
    }

    func backupDigest(for id: UUID, in cas: CASBlobStore) throws -> String {
        if let digest = cachedDigest(for: id, in: cas) { return digest }
        let file = fileURL(for: id)
        let source = try FileStamp(at: file)
        guard source.size <= BookImporter.maximumFileBytes else { throw BackupError.fileTooLarge }
        let data = try Data(contentsOf: file, options: .mappedIfSafe)
        guard UUID(contentOf: data) == id else { throw BackupError.conflictingIDs }
        let digest = try cas.storeData(data)
        let cached = StoredDigest(digest: digest, source: source, blob: try FileStamp(at: cas.fileURL(forDigest: digest)))
        try? JSONEncoder().encode(cached).write(to: digestURL(for: id), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        return digest
    }

    func save(pdfData: Data, for volumeID: UUID) throws {
        guard !pdfData.isEmpty, pdfData.count <= BookImporter.maximumFileBytes else { throw BookImportError.fileLimit }
        let destination = fileURL(for: volumeID)
        if (try? Data(contentsOf: destination, options: .mappedIfSafe)) == pdfData { return }
        try FileManager.default.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
        var dirURL = rootDirectory
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        try? dirURL.setResourceValues(resourceValues)

        try pdfData.write(to: destination, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var fileValues = URLResourceValues()
        fileValues.isExcludedFromBackup = true
        var mutableDest = destination
        try? mutableDest.setResourceValues(fileValues)
    }

    func remove(volumeID: UUID) {
        try? FileManager.default.removeItem(at: fileURL(for: volumeID))
        try? FileManager.default.removeItem(at: digestURL(for: volumeID))
    }

    /// Renders a normalized sub-rectangle (`0...1` in top-left UIKit coordinates) of a PDF page at high DPI.
    static func renderCroppedRegion(
        pdfURL: URL,
        pageIndex: Int,
        normalizedRect: CGRect,
        scale: CGFloat = 2.0
    ) -> UIImage? {
        guard let doc = PDFDocument(url: pdfURL),
              pageIndex >= 0, pageIndex < doc.pageCount,
              let page = doc.page(at: pageIndex) else {
            return nil
        }
        guard let cgPage = page.pageRef else { return nil }
        let box = cgPage.getBoxRect(.cropBox)
        let rotated = cgPage.rotationAngle % 180 != 0
        let fullSize = rotated ? CGSize(width: box.height, height: box.width) : box.size
        let unit = normalizedRect.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !unit.isNull, !unit.isEmpty, fullSize.width > 0, fullSize.height > 0 else { return nil }
        let crop = CGRect(x: unit.minX * fullSize.width, y: (1 - unit.maxY) * fullSize.height,
                          width: unit.width * fullSize.width, height: unit.height * fullSize.height)
        let effectiveScale = min(max(scale, 1), 2400 / max(crop.width, crop.height))
        let targetSize = CGSize(width: max(1, ceil(crop.width * effectiveScale)),
                                height: max(1, ceil(crop.height * effectiveScale)))

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        return renderer.image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: targetSize))

            let cg = ctx.cgContext
            cg.saveGState()
            // Flip UIKit top-left coordinates to PDF bottom-left coordinates and translate to the selected region.
            cg.translateBy(x: 0, y: targetSize.height)
            cg.scaleBy(x: effectiveScale, y: -effectiveScale)
            cg.translateBy(x: -crop.minX, y: -crop.minY)
            cg.concatenate(cgPage.getDrawingTransform(.cropBox, rect: CGRect(origin: .zero, size: fullSize),
                                                      rotate: 0, preserveAspectRatio: true))
            cg.drawPDFPage(cgPage)
            cg.restoreGState()
        }
    }
}
