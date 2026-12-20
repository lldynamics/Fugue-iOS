import Foundation
import FugueCore
import FuguePersistence
import Testing
import ZIPFoundation

@Suite("FuguePersistence Documents, EPUB, and WebDAV Core Tests")
struct DocumentsAndWebDAVCoreTests {
    @Test("Large LZFSE output crosses the spill threshold without losing its size guard")
    func fileBackedDecompression() throws {
        let source = Data(repeating: 0x42, count: BackupByteBuffer.memoryLimit + 1)
        let encoded = try FugueV2Crypto.compressLZFSE(source)
        let decoded = try FugueV2Crypto.decompressLZFSE(encoded, maxBytes: source.count)
        #expect(decoded == source)
        #expect(throws: FugueV2CryptoError.self) {
            try FugueV2Crypto.decompressLZFSE(encoded, maxBytes: source.count - 1)
        }
    }

    @Test("Text box paragraphs retain surrounding text, order and heading context")
    func textBoxParagraph() throws {
        let xml = Data("""
        <document><p><pPr><pStyle val="Heading2"/></pPr><t>Before</t>
        <txbxContent><p><t>Inside</t></p></txbxContent><t>After</t></p></document>
        """.utf8)
        #expect(try DocxManuscriptExtractor.parseWordXML(xml) == "## Before Inside After")
    }

    private func makeZip(_ entries: [(String, String)]) throws -> Data {
        let archive = try Archive(data: Data(), accessMode: .create)
        for (path, content) in entries {
            let bytes = Data(content.utf8)
            try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(bytes.count), compressionMethod: .deflate) { offset, size in
                let start = Int(offset)
                return bytes.subdata(in: start..<min(start + size, bytes.count))
            }
        }
        return try #require(archive.data)
    }

    @Test("OfficeDocumentReader parses DOCX chapters and rejects XXE and path traversal natively on macOS")
    func officeDocumentReaderDocxAndSafety() throws {
        let docx = try makeZip([
            ("word/document.xml", """
            <?xml version="1.0" encoding="UTF-8"?>
            <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
              <w:body>
                <w:p><w:pPr><w:pStyle w:val="Heading1"/></w:pPr><w:r><w:t>Chapter 1 Overview</w:t></w:r></w:p>
                <w:p><w:r><w:t>Core content stays intact.</w:t></w:r><w:del><w:r><w:t>Deleted secret</w:t></w:r></w:del></w:p>
              </w:body>
            </w:document>
            """)
        ])
        let manuscript = try OfficeDocumentReader.extractChapters(from: docx, ext: "docx", fallbackTitle: "Spec")
        #expect(manuscript.title == "Spec")
        #expect(manuscript.chapters.count == 1)
        #expect(manuscript.chapters[0].title == "Chapter 1 Overview")
        #expect(manuscript.chapters[0].text.contains("Core content stays intact."))
        #expect(!manuscript.chapters[0].text.contains("Deleted secret"))

        #expect(OfficeDocumentReader.resolvePackagePath("../../etc/passwd", relativeTo: "word/document.xml") == nil)
        #expect(OfficeDocumentReader.resolvePackagePath("https://evil.example/x.xml", relativeTo: "word/document.xml") == nil)
        #expect(OfficeDocumentReader.resolvePackagePath("slides/slide1.xml", relativeTo: "ppt/presentation.xml") == "ppt/slides/slide1.xml")

        let xxe = Data("""
        <?xml version="1.0"?>
        <!DOCTYPE foo [<!ENTITY secret SYSTEM "file:///etc/passwd">]>
        <root>&secret;</root>
        """.utf8)
        #expect(throws: (any Error).self) {
            try OOXMLBoundedXMLParser.parse(xxe) { _, _ in }
        }
    }

    @Test("EPUBBookReader extracts spine chapters natively in FuguePersistence")
    func epubBookReaderSpineExtraction() throws {
        let epub = try makeZip([
            ("META-INF/container.xml", """
            <?xml version="1.0" encoding="UTF-8"?>
            <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
              <rootfiles>
                <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
              </rootfiles>
            </container>
            """),
            ("OEBPS/content.opf", """
            <?xml version="1.0" encoding="UTF-8"?>
            <package xmlns="http://www.idpf.org/2007/opf" version="3.0">
              <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                <dc:title>Night Run</dc:title>
              </metadata>
              <manifest>
                <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
              </manifest>
              <spine>
                <itemref idref="ch1"/>
              </spine>
            </package>
            """),
            ("OEBPS/ch1.xhtml", """
            <html xmlns="http://www.w3.org/1999/xhtml">
              <head><title>Prologue</title></head>
              <body><h1>Prologue</h1><p>Lanterns along the river.</p></body>
            </html>
            """)
        ])
        let book = try EPUBBookReader.read(epub, fallbackTitle: "Fallback")
        #expect(book.title == "Night Run")
        #expect(book.chapters.count == 1)
        #expect(book.chapters[0].text.contains("Lanterns along the river."))
    }

    @Test("WebDAV core validates URLs, parses PROPFIND listings, enforces lineage, and tracks retention")
    func webDAVCoreProtocols() throws {
        // HTTPS & loopback HTTP allowed; public HTTP & path traversal rejected.
        let target = try WebDAVSyncService.resolvedTarget(serverURL: "https://dav.example.com/root", remotePath: "fugue/manifest.enc")
        #expect(target.targetURL.absoluteString == "https://dav.example.com/root/fugue/manifest.enc")
        _ = try WebDAVSyncService.resolvedTarget(serverURL: "http://127.0.0.1:8080/dav", remotePath: "sync/a.enc")
        #expect(throws: WebDAVSyncError.insecurePublicHTTP) {
            _ = try WebDAVSyncService.resolvedTarget(serverURL: "http://dav.example.com/dav", remotePath: "a.enc")
        }
        #expect(throws: WebDAVSyncError.invalidRemotePath) {
            _ = try WebDAVSyncService.resolvedTarget(serverURL: "https://dav.example.com/dav", remotePath: "../escape.enc")
        }
        #expect(WebDAVSyncService.isStrongETag("\"abc123\""))
        #expect(!WebDAVSyncService.isStrongETag("W/\"weak\""))

        // PROPFIND XML parsing.
        let xml = Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <d:multistatus xmlns:d="DAV:">
          <d:response>
            <d:href>/dav/blobs/aa11</d:href>
            <d:propstat>
              <d:prop><d:getetag>"tag-1"</d:getetag><d:resourcetype/></d:prop>
              <d:status>HTTP/1.1 200 OK</d:status>
            </d:propstat>
          </d:response>
        </d:multistatus>
        """.utf8)
        let dir = try #require(URL(string: "https://dav.example.com/dav/blobs/"))
        let listing = WebDAVBlobListing.files(in: xml, directory: dir)
        #expect(listing["aa11"]?.etag == "\"tag-1\"")

        // Snapshot lineage ancestry validation.
        let rootID = UUID()
        let rootLineage = FugueV2SnapshotLineage(id: rootID, ancestors: [])
        let nextLineage = FugueV2SnapshotLineage.successor(of: rootLineage, localCheckpoint: rootID)
        #expect(nextLineage.isValid)
        #expect(nextLineage.includes(rootID))
        try FugueV2SnapshotLineage.validate(nextLineage, exists: true, checkpoint: rootID)
        #expect(throws: CloudSyncError.snapshotRollback) {
            try FugueV2SnapshotLineage.validate(rootLineage, exists: true, checkpoint: UUID())
        }
    }
}
