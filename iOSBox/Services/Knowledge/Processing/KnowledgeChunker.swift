import CryptoKit
import Foundation
import FugueCore
import FuguePersistence

/// Pure, sentence-boundary-aware overlapping chunker preserving exact UTF-16 offsets for original text citations.
enum KnowledgeChunker {
    static let targetChunkChars = 480
    static let overlapChars = 96

    static func contentHash(for doc: KnowledgeDocumentSnapshot) -> String {
        var hasher = SHA256()
        hasher.update(data: Data("\(doc.title.utf8.count):\(doc.title)".utf8))
        if let manifest = doc.manifest {
            for meta in manifest {
                hasher.update(data: Data("\(meta.index):\(meta.title.utf8.count):\(meta.title):\(meta.blobDigest)".utf8))
            }
        } else if let manuscript = doc.manuscript {
            hasher.update(data: manuscript)
        }
        return hasher.finalize().prefix(16).lowercaseHexString()
    }

    static func buildChunks(volumeID: UUID, documentTitle: String, chapters: [BookChapter]) -> [KnowledgeChunk] {
        let sentenceStops = CharacterSet(charactersIn: "\n。！？；.!?;")
        var chunks: [KnowledgeChunk] = []

        for (secIdx, chapter) in chapters.enumerated() {
            let cleanText = chapter.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanText.isEmpty else { continue }
            var cursor = cleanText[...]
            var offset = chapter.text.prefix(while: \.isWhitespace).utf16.count
            var ordinal = 0

            while !cursor.isEmpty {
                let rawWindow = cursor.prefix(targetChunkChars)
                let isEnd = rawWindow.endIndex == cursor.endIndex
                let sliceEnd = isEnd ? rawWindow.endIndex : preferredBoundary(in: rawWindow, stops: sentenceStops)

                let slice = cursor[..<sliceEnd]
                let body = slice.trimmingCharacters(in: .whitespacesAndNewlines)
                if !body.isEmpty {
                    let leadingWS = slice.prefix(while: \.isWhitespace).utf16.count
                    chunks.append(KnowledgeChunk(
                        chunkID: "\(volumeID.uuidString):\(secIdx):\(ordinal)",
                        volumeID: volumeID,
                        documentTitle: documentTitle,
                        sectionIndex: secIdx,
                        sectionTitle: chapter.title,
                        text: body,
                        utf16Offset: offset + leadingWS
                    ))
                    ordinal += 1
                }
                if isEnd { break }

                let stepChars = max(1, slice.count - overlapChars)
                let next = cursor.index(cursor.startIndex, offsetBy: stepChars, limitedBy: cursor.endIndex) ?? cursor.endIndex
                guard next > cursor.startIndex else { break }
                offset += cursor[..<next].utf16.count
                cursor = cursor[next...]
            }
        }
        return chunks
    }

    static func preferredBoundary(in window: Substring, stops: CharacterSet) -> Substring.Index {
        let count = window.count
        guard count > 160 else { return window.endIndex }
        let minIndex = window.index(window.startIndex, offsetBy: (count * 65) / 100)
        var idx = window.endIndex
        while idx > minIndex {
            idx = window.index(before: idx)
            if let scalar = window[idx].unicodeScalars.first, stops.contains(scalar) {
                return window.index(after: idx)
            }
        }
        return window.endIndex
    }

    static func toStoredChunks(_ chunks: [KnowledgeChunk]) -> [RAGStoredChunk] {
        chunks.map {
            RAGStoredChunk(
                chunkID: $0.chunkID,
                volumeID: $0.volumeID,
                documentTitle: $0.documentTitle,
                sectionIndex: $0.sectionIndex,
                sectionTitle: $0.sectionTitle,
                utf16Offset: $0.utf16Offset,
                utf16Length: $0.text.utf16.count,
                rawText: $0.text
            )
        }
    }

    static func restoreChunks(from storedMeta: [RAGLexicalCandidate], chapters: [BookChapter]) -> [KnowledgeChunk] {
        storedMeta.compactMap { meta in
            guard chapters.indices.contains(meta.sectionIndex) else { return nil }
            let slice = BookChapterCASHelper.sliceUTF16Text(
                chapterText: chapters[meta.sectionIndex].text,
                utf16Offset: meta.utf16Offset,
                utf16Length: meta.utf16Length
            )
            guard !slice.isEmpty else { return nil }
            return KnowledgeChunk(
                chunkID: meta.chunkID,
                volumeID: meta.volumeID,
                documentTitle: meta.documentTitle,
                sectionIndex: meta.sectionIndex,
                sectionTitle: meta.sectionTitle,
                text: slice,
                utf16Offset: meta.utf16Offset
            )
        }
    }
}
