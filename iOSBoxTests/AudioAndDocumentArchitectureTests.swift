import Foundation
import Testing
@testable import iOSBox
import FugueCore
import FuguePersistence

@Suite("Audio & Office Document Architecture Tests", .serialized)
struct AudioAndDocumentArchitectureTests {

    @Test("AudioEndpointPolicy distinguishes chat-only hosts from transcription and TTS endpoints")
    func audioEndpointPolicyClassification() {
        #expect(AudioEndpointPolicy.supportsOpenAIAudioTranscriptions(baseURL: "https://api.openai.com/v1"))
        #expect(AudioEndpointPolicy.supportsOpenAIAudioSpeech(baseURL: "https://api.openai.com/v1"))

        // Groq supports Whisper transcription but not OpenAI TTS speech.
        #expect(AudioEndpointPolicy.supportsOpenAIAudioTranscriptions(baseURL: "https://api.groq.com/openai/v1"))
        #expect(!AudioEndpointPolicy.supportsOpenAIAudioSpeech(baseURL: "https://api.groq.com/openai/v1"))

        // Explicit audio path override is respected.
        #expect(AudioEndpointPolicy.supportsOpenAIAudioSpeech(baseURL: "https://relay.example.com/custom/audio/speech"))

        // Known chat-only hosts are excluded for both capabilities.
        #expect(!AudioEndpointPolicy.supportsOpenAIAudioTranscriptions(baseURL: "https://api.deepseek.com/v1"))
        #expect(!AudioEndpointPolicy.supportsOpenAIAudioSpeech(baseURL: "https://openrouter.ai/api/v1"))
        #expect(!AudioEndpointPolicy.supportsOpenAIAudioSpeech(baseURL: "https://dashscope.aliyuncs.com/compatible-mode/v1"))
        #expect(!AudioEndpointPolicy.supportsOpenAIAudioTranscriptions(baseURL: "ftp://invalid.example.com/v1"))
    }

    @Test("AudioMultipartCodec sanitizes filenames, infers MIME types, and formats multipart payload")
    func audioMultipartCodecSanitizationAndEncoding() {
        #expect(AudioMultipartCodec.sanitizeFileName("../../evil\";\r\nname.mp3") == "evil___name.mp3")
        #expect(AudioMultipartCodec.sanitizeFileName("   ...   ") == "recording.m4a")
        #expect(AudioMultipartCodec.mimeType(forFileName: "meeting.wav") == "audio/wav")
        #expect(AudioMultipartCodec.mimeType(forFileName: "clip.opus") == "audio/ogg")
        #expect(AudioMultipartCodec.mimeType(forFileName: "unknown.bin") == "audio/mp4")

        let body = AudioMultipartCodec.buildMultipartBody(
            boundary: "TestBoundary",
            fileName: "talk;\"1.m4a",
            mimeType: "audio/mp4; evil=1",
            audioData: Data([0x01, 0x02, 0x03]),
            model: "",
            language: "zh"
        )
        let text = String(decoding: body, as: UTF8.self)
        #expect(text.contains("filename=\"talk__1.m4a\""))
        #expect(text.contains("Content-Type: audio/mp4 evil=1\r\n"))
        #expect(text.contains("name=\"model\"\r\n\r\nwhisper-1\r\n"))
        #expect(text.contains("name=\"language\"\r\n\r\nzh\r\n"))
        #expect(text.hasSuffix("--TestBoundary--\r\n"))
    }

    @Test("AudioTranscriptionResponseParser extracts nested text, usage metrics, and surfaces API errors")
    func audioTranscriptionResponseParserContracts() throws {
        let json = """
        {
          "data": {
            "text": "  Hello world  ",
            "duration": 12.5,
            "usage": {
              "type": "tokens",
              "input_tokens": 120,
              "output_tokens": 45,
              "input_token_details": {
                "audio_tokens": 100,
                "cached_tokens": 10
              }
            }
          }
        }
        """
        let payload = try AudioTranscriptionResponseParser.parsePayload(data: Data(json.utf8), contentType: "application/json")
        #expect(payload.text == "Hello world")
        #expect(payload.durationSeconds == 12.5)
        #expect(payload.usage?.inputTokens == 120)
        #expect(payload.usage?.audioInputTokens == 100)

        let errJSON = #"{"error":{"message":"quota exceeded"}}"#
        #expect(throws: LLMError.self) {
            _ = try AudioTranscriptionResponseParser.parsePayload(data: Data(errJSON.utf8), contentType: "application/json")
        }

        let plain = try AudioTranscriptionResponseParser.parseText(data: Data("Plain transcript".utf8), contentType: "text/plain")
        #expect(plain == "Plain transcript")
    }

    @Test("CloudSpeechTextChunker splits along sentence boundaries and builds JSON TTS payload")
    func cloudSpeechTextChunkerBoundariesAndPayload() throws {
        let sentences = (1...20).map { "第 \($0) 句是一段用于测试云端语音合成流式切分的完整中文句子。" }.joined()
        let chunks = CloudSpeechTextChunker.splitForStreaming(sentences, firstChunkMax: 160, subsequentMax: 420)
        #expect(chunks.count >= 2)
        #expect(chunks[0].count <= 160)
        #expect(chunks[0].hasSuffix("。"))
        #expect(chunks.joined() == sentences)
        #expect(CloudSpeechTextChunker.splitForStreaming(" \r\n ").isEmpty)
        #expect(CloudSpeechTextChunker.prepareInputText("abc", maxCharacters: -1).isEmpty)
        let cluster = "👩🏽‍💻e\u{301}"
        let joined = String(repeating: cluster, count: 241)
        let bounded = CloudSpeechTextChunker.splitForStreaming(joined, firstChunkMax: 120, subsequentMax: 400)
        #expect(bounded.map(\.count) == [120, 362])
        #expect(bounded.joined() == joined)
        let plain = String(repeating: "a", count: 90)
        let decoratedStop = "。\u{301}" + String(repeating: "b", count: 45)
        #expect(CloudSpeechTextChunker.splitForStreaming(plain + decoratedStop, firstChunkMax: 120) == [plain, decoratedStop])

        let body = try CloudSpeechTextChunker.buildRequestBody(model: "", voice: "", input: "Hello")
        let decoded = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(decoded["model"] as? String == "tts-1")
        #expect(decoded["voice"] as? String == "alloy")
        #expect(decoded["response_format"] as? String == "mp3")
        #expect(decoded["input"] as? String == "Hello")
    }

    @Test("OOXMLPackageReader resolves safe relative paths and rejects traversal or external schemes")
    func ooxmlPackagePathResolution() {
        #expect(OOXMLPackageReader.resolvePackagePath("worksheets/sheet1.xml", relativeTo: "xl/workbook.xml") == "xl/worksheets/sheet1.xml")
        #expect(OOXMLPackageReader.resolvePackagePath("../notesSlides/notesSlide1.xml", relativeTo: "ppt/slides/slide1.xml") == "ppt/notesSlides/notesSlide1.xml")
        #expect(OOXMLPackageReader.resolvePackagePath("/word/document.xml", relativeTo: "") == "word/document.xml")
        #expect(OOXMLPackageReader.resolvePackagePath("../../etc/passwd", relativeTo: "xl/workbook.xml") == nil)
        #expect(OOXMLPackageReader.resolvePackagePath("https://evil.example/doc.xml", relativeTo: "word/document.xml") == nil)
        #expect(OOXMLPackageReader.resolvePackagePath("word\\document.xml", relativeTo: "") == nil)
        #expect(OOXMLPackageReader.resolvePackagePath(String(repeating: "a/", count: 300) + "b", relativeTo: "") == nil)
        #expect(OOXMLPackageReader.resolvePackagePath("word%5Cdocument.xml", relativeTo: "") == nil)
    }

    @Test("XLSX shared strings have a bounded number of entries")
    func xlsxSharedStringEntryBudget() throws {
        let normal = Data("<sst><si><t>A</t></si><si><t>B</t></si></sst>".utf8)
        #expect(try XlsxManuscriptExtractor.parseSharedStrings(normal) == ["A", "B"])
        var manyUnused = "<sst>"
        for i in 0..<100_001 { manyUnused += "<si><t>\(i)</t></si>" }
        manyUnused += "</sst>"
        #expect(try XlsxManuscriptExtractor.parseSharedStrings(Data(manyUnused.utf8)).count == 100_001)
        let tooMany = Data(("<sst>" + String(repeating: "<si><t>x</t></si>", count: 250_001) + "</sst>").utf8)
        #expect(throws: Error.self) { _ = try XlsxManuscriptExtractor.parseSharedStrings(tooMany) }
    }

    @Test("Shared string normalization remains bounded when the cache is full")
    func xlsxSharedStringNormalizationBudget() throws {
        let cache = XlsxManuscriptExtractor.CleanedSharedStrings(count: 1, normalizationByteBudget: 32)
        for index in 1...10_000 { cache.values[index] = "cached" }
        let value = String(repeating: " ", count: 15) + "x"
        let oneCell = "<c t='s'><v>0</v></c>"
        let one = Data("<worksheet><row>\(oneCell)</row></worksheet>".utf8)
        #expect(try XlsxManuscriptExtractor.parseWorksheetXML(one, sharedStrings: [value], cleanedSharedStrings: cache) == "x")
        let two = Data("<worksheet><row>\(oneCell)\(oneCell)</row></worksheet>".utf8)
        #expect(throws: Error.self) {
            _ = try XlsxManuscriptExtractor.parseWorksheetXML(two, sharedStrings: [value], cleanedSharedStrings: cache)
        }
    }

    @Test("Word XML rejects excessive structural elements before materializing output")
    func wordXMLStructureBudget() throws {
        let ordinary = Data("<document><p><t>Hello</t></p></document>".utf8)
        #expect(try DocxManuscriptExtractor.parseWordXML(ordinary) == "Hello")
        #expect(throws: Error.self) { _ = try DocxManuscriptExtractor.parseWordXML(ordinary, maxOutputBytes: 4) }
        let excessive = Data(("<document>" + String(repeating: "<p/>", count: 100_001) + "</document>").utf8)
        #expect(throws: Error.self) { _ = try DocxManuscriptExtractor.parseWordXML(excessive) }
    }

    @Test("OOXMLBoundedXMLParser rejects DOCTYPE/ENTITY payloads and excessive element nesting")
    func ooxmlBoundedXMLParserSecurityGuards() {
        let xxe = Data(#"<?xml version="1.0"?><!DOCTYPE foo [<!ENTITY xxe "boom">]><root>&xxe;</root>"#.utf8)
        #expect(throws: BookImportError.self) {
            try OOXMLBoundedXMLParser.parse(xxe) { _, _ in }
        }

        let openTags = String(repeating: "<a>", count: 140)
        let closeTags = String(repeating: "</a>", count: 140)
        let deepXML = Data((openTags + "x" + closeTags).utf8)
        #expect(throws: BookImportError.self) {
            try OOXMLBoundedXMLParser.parse(deepXML) { _, _ in }
        }
    }

    @Test("Docx, Xlsx, and Pptx XML extractors parse headings, cells, and slide notes cleanly")
    func formatExtractorsDirectXMLParsing() throws {
        // DOCX: heading + tracked deletion ignored + table row
        let wordXML = Data("""
        <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
          <w:body>
            <w:p><w:pPr><w:pStyle w:val="Heading1"/></w:pPr><w:r><w:t>Intro</w:t></w:r></w:p>
            <w:p><w:r><w:t>Keep</w:t></w:r><w:del><w:r><w:t>Drop</w:t></w:r></w:del></w:p>
            <w:tbl><w:tr><w:tc><w:p><w:r><w:t>A</w:t></w:r></w:p></w:tc><w:tc><w:p><w:r><w:t>B</w:t></w:r></w:p></w:tc></w:tr></w:tbl>
          </w:body>
        </w:document>
        """.utf8)
        let docText = try DocxManuscriptExtractor.parseWordXML(wordXML)
        #expect(docText == "# Intro\n\nKeep\n\nA | B")
        let words = String(repeating: "word  ", count: 10_000)
        let longParagraph = Data("<document><p><r><t>\(words)</t></r></p></document>".utf8)
        #expect(try DocxManuscriptExtractor.parseWordXML(longParagraph) == words.trimmingCharacters(in: .whitespacesAndNewlines))
        #expect(OOXMLBoundedXMLParser.collapseWhitespace("  A\n\tB  ") == "A B")

        // XLSX: shared strings (ignoring phonetic rPh) + sparse column indexing
        let sharedXML = Data("""
        <sst><si><t>Hello</t><rPh><t>ignored</t></rPh></si></sst>
        """.utf8)
        let shared = try XlsxManuscriptExtractor.parseSharedStrings(sharedXML)
        #expect(shared == ["Hello"])
        #expect(XlsxManuscriptExtractor.parseColumnIndex("A1") == 0)
        #expect(XlsxManuscriptExtractor.parseColumnIndex("C5") == 2)
        let sheetXML = Data("""
        <worksheet><sheetData><row><c r="A1" t="s"><v>0</v></c><c r="C1" t="b"><v>1</v></c></row></sheetData></worksheet>
        """.utf8)
        let sheetText = try XlsxManuscriptExtractor.parseWorksheetXML(
            sheetXML,
            sharedStrings: shared,
            cleanedSharedStrings: XlsxManuscriptExtractor.CleanedSharedStrings(count: shared.count)
        )
        #expect(sheetText == "Hello |  | TRUE")

        // PPTX: slide body + suppressed slide number field in notes
        let notesXML = Data("""
        <p:notes xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main" xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main">
          <a:p><a:r><a:t>Speaker note</a:t></a:r><a:fld type="slidenum"><a:t>9</a:t></a:fld></a:p>
        </p:notes>
        """.utf8)
        let notesText = try PptxManuscriptExtractor.parsePresentationTextXML(notesXML, ignoreSlideNumbers: true)
        #expect(notesText == "Speaker note")
    }
}
