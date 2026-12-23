import XCTest
import SwiftData
import UniformTypeIdentifiers
import FugueCore
import FuguePersistence
@testable import iOSBox

@MainActor
final class RepairBatch6Tests: XCTestCase {
    private func database() throws -> ModelContainer {
        try ModelContainer(for: Schema(versionedSchema: CurrentSchema.self),
                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testStagingDisposesOnlyOwnedOrExpiredFilesAndRejectsLateWrites() throws {
        let root = try directory()
        let fm = FileManager.default
        let fresh = root.appendingPathComponent("share-staged-\(UUID()).pdf")
        let old = root.appendingPathComponent("share-staged-\(UUID()).pdf")
        let other = root.appendingPathComponent("share-staged-report.pdf")
        for url in [fresh, old, other] {
            try Data([1]).write(to: url)
            if url != fresh { try fm.setAttributes([.modificationDate: Date.distantPast], ofItemAtPath: url.path) }
        }
        ShareStaging.removeExpired(in: root)
        XCTAssertFalse(fm.fileExists(atPath: old.path))
        XCTAssertTrue(fm.fileExists(atPath: fresh.path))
        XCTAssertTrue(fm.fileExists(atPath: other.path))
        let owner = ShareStaging()
        try owner.register(fresh)
        owner.close()
        owner.close()
        XCTAssertFalse(fm.fileExists(atPath: fresh.path))
        XCTAssertThrowsError(try owner.register(other))
        XCTAssertTrue(fm.fileExists(atPath: other.path))
    }

    func testSecondPDFClosesStagingAndPreservesHostFile() async throws {
        let url = try directory().appendingPathComponent("input.pdf")
        try Data("%PDF-1.7\n%%EOF".utf8).write(to: url)
        let provider = NSItemProvider()
        provider.registerFileRepresentation(forTypeIdentifier: UTType.pdf.identifier, fileOptions: [], visibility: .all) { reply in
            reply(url, false, nil)
            return nil
        }
        let item = NSExtensionItem()
        item.attachments = [provider, provider]
        let owner = ShareStaging()
        do {
            _ = try await ShareInputLoader.load([item], staging: owner)
            XCTFail("Multiple PDFs should fail")
        } catch SystemEntryError.pdfLimit {}
        XCTAssertThrowsError(try owner.register(url))
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }

    func testPageLimitIsAppliedBeforeMaterializingAndCompressing() async throws {
        var pages = [Int]()
        let result = await DocumentScannerView.processPages(count: 80, remainingSlots: 2) { index in
            pages.append(index)
            return UIGraphicsImageRenderer(size: CGSize(width: 920, height: 64)).image { context in
                context.fill(CGRect(x: 0, y: 0, width: 120, height: 64))
            }
        }
        XCTAssertEqual(pages, [0, 1])
        XCTAssertEqual(result.map(\.fileName), ["scan-1.jpg", "scan-2.jpg"])
        let data = try XCTUnwrap(result.first?.hydratedData(from: .shared, maximumBytes: AttachmentProcessor.maximumFileBytes))
        XCTAssertLessThanOrEqual(try XCTUnwrap(UIImage(data: data)?.size.width), 1600)
        let empty = await DocumentScannerView.processPages(count: 5, remainingSlots: 0) { _ in
            XCTFail("No pages may be requested")
            return UIImage()
        }
        XCTAssertTrue(empty.isEmpty)
    }

    func testPhotoLoaderRejectsLateCompletionAndReportsActiveFailure() async {
        let voice = LiveVoiceRuntime()
        let first = UUID()
        await voice.sendPickedPhoto(generation: first) { XCTFail("Idle call"); return nil }
        voice.state.phase = .active(generation: first)
        let second = UUID()
        await voice.sendPickedPhoto(generation: first) {
            voice.state.phase = .active(generation: second)
            voice.state.status = "new"
            return nil
        }
        XCTAssertEqual(voice.state.status, "new")
        await voice.sendPickedPhoto(generation: second) { throw AttachmentError.limit }
        XCTAssertEqual(voice.state.status, AttachmentError.unreadableImage.localizedDescription)
    }

    func testWebAndBookDropValidateDestinationAndRollBackOnlyBinding() throws {
        let db = try database()
        let ctx = db.mainContext
        let chat = Conversation(title: "Test")
        let id = UUID()
        let web = "https://example.com/guide?id=42"
        XCTAssertEqual(ComposerDropLink(try XCTUnwrap(URL(string: web))), .text(web))
        XCTAssertEqual(ComposerDropLink(try XCTUnwrap(URL(string: "iosbox://book/\(id)"))), .book(id))
        for suffix in ["folder/\(id)", "\(id)/", "\(id)?x=1", "missing"] {
            XCTAssertNil(ComposerDropLink(try XCTUnwrap(URL(string: "iosbox://book/" + suffix))))
        }
        ctx.insert(chat)
        func bind(_ generating: Bool, _ save: () throws -> Void) throws {
            try ComposerDropLink.bind(id, to: chat, isGenerating: generating, in: ctx, save: save)
        }
        XCTAssertThrowsError(try bind(false) { XCTFail("Missing book") })
        ctx.insert(BookVolume(id: id, title: "Book", chapterManifest: []))
        try ctx.save()
        chat.title = "Unrelated"
        XCTAssertThrowsError(try bind(true) { XCTFail("Busy") })
        XCTAssertThrowsError(try bind(false) { throw CocoaError(.fileWriteUnknown) })
        XCTAssertTrue(chat.assistanceSettings.knowledgeVolumeIDs.isEmpty)
        XCTAssertEqual(chat.title, "Unrelated")
        try bind(false) { try ctx.save() }
        try bind(false) { XCTFail("Duplicate") }
        XCTAssertEqual(chat.assistanceSettings.knowledgeVolumeIDs, [id])
    }

    func testDraftCaptureAndTranscriptAreDurableAndNeverRecreateDeletedDraft() throws {
        let root = try directory()
        let store = ChatDraftStore(directory: root)
        let id = UUID()
        let unloaded = ChatDraftState(id: id, store: store)
        let image = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { _ in }
        let attachment = try XCTUnwrap(AttachmentProcessor.processImage(image))
        XCTAssertThrowsError(try unloaded.insertCapture(attachment))
        XCTAssertThrowsError(try unloaded.insertComposerText("too early"))
        let draft = store.state(for: id)
        draft.text = "earlier"
        try draft.insertCapture(attachment)
        try draft.insertComposerText("later")
        XCTAssertThrowsError(try draft.insertComposerText(String(repeating: "x", count: AttachmentProcessor.maxTextCharacters)))
        let cold = try ChatDraftStore(directory: root).load(id)
        XCTAssertEqual(cold.text, "earlier\n\nlater")
        XCTAssertEqual(cold.attachments.map(\.id), [attachment.id])
        try store.remove(id)
        XCTAssertThrowsError(try draft.insertCapture(attachment))
        XCTAssertThrowsError(try draft.insertComposerText("too late"))
        XCTAssertEqual(try store.load(id).text, "")
    }

    func testFailureRestoresPendingDraftBeforeRetry() throws {
        let root = try directory().appendingPathComponent("drafts")
        let store = ChatDraftStore(directory: root)
        let id = UUID()
        let draft = store.state(for: id)
        draft.text = "unsent"
        try Data([1]).write(to: root)
        XCTAssertThrowsError(try draft.insertComposerText("transcript"))
        XCTAssertEqual(draft.text, "unsent")
        XCTAssertEqual(try store.load(id).text, "unsent")
        try FileManager.default.removeItem(at: root)
        try draft.insertComposerText("transcript")
        XCTAssertEqual(try ChatDraftStore(directory: root).load(id).text, "unsent\n\ntranscript")
    }

    func testExportReplacementAndReleaseCleanTemporaryCopies() throws {
        let root = try directory()
        let first = root.appendingPathComponent("first")
        let second = root.appendingPathComponent("second")
        try Data([1]).write(to: first)
        try Data([2]).write(to: second)
        var controller: SettingsWorkspaceController? = SettingsWorkspaceController()
        controller?.exportedBackupURL = first
        controller?.exportedBackupURL = second
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
        controller = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.path))
    }

    func testModalTimeoutNeverForcesAnotherSheet() async throws {
        var fired = false
        ModalPresentationGate.performWhenClear(extraCheck: { true }) { fired = true }
        try await Task.sleep(for: .milliseconds(1800))
        XCTAssertFalse(fired)
    }

    func testWrongPasswordRetainsFileAndShowsOnlyInlineErrorUntilRetry() async throws {
        let db = try database()
        let controller = SettingsWorkspaceController()
        let url = try directory().appendingPathComponent("fixture")
        let data = try EncryptedBackupService.exportEncryptedData(context: db.mainContext, password: "sample-pass")
        try data.write(to: url)
        await controller.applyEncryptedBackup(from: url, password: "wrong-password", in: db.mainContext)
        XCTAssertEqual(controller.pendingEncryptedImportURL, url)
        XCTAssertNotNil(controller.importPasswordError)
        XCTAssertNil(controller.actionAlert)
        XCTAssertEqual(try Data(contentsOf: url), data)
        await controller.applyEncryptedBackup(from: url, password: "sample-pass", in: db.mainContext)
        XCTAssertNil(controller.pendingEncryptedImportURL)
        XCTAssertNil(controller.importPasswordError)
        XCTAssertNotNil(controller.recoveryPlan)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testDiscardLeavesOtherWindowsNewerDraftUntouched() throws {
        let db = try database()
        let context = db.mainContext
        let base = WorkDocument(title: "A", body: "1")
        let first = try DocumentDraft.write(title: "A", body: "2", seed: base, saved: nil, replacing: nil, in: context)
        let second = try DocumentDraft.write(title: "A", body: "3", seed: base, saved: nil, replacing: first, in: context)
        try first.discardIfCurrent(in: context)
        XCTAssertEqual(try WorkspaceRecord.find(first.id, in: context)?.documentDraft, second)
        try second.discardIfCurrent(in: context)
        try second.discardIfCurrent(in: context)
        XCTAssertNil(try WorkspaceRecord.find(first.id, in: context))
    }

    func testReconnectRollsBackCredentialAndMetadataOnSaveFailure() throws {
        let account = ProviderConfig(name: "Fixture", protocolType: .openAIResponses, baseURL: ChatGPTPlan.resource, isEnabled: false)
        let id = account.credentialID
        defer { ProviderCredentialStore.deleteChatGPTSession(for: id) }
        let original = ChatGPTPlanSession(clientID: "sample", subject: "fixture", email: nil, idToken: "",
                                          accessToken: "old", refreshToken: "", expiresAt: .distantFuture, scopes: [])
        let protocolRaw = account.protocolRaw
        let date = account.updatedAt
        try original.save(id)
        var fresh = original
        fresh.accessToken = "new"
        XCTAssertThrowsError(try ChatGPTConnectionSection.commit(fresh, to: account) {
            XCTAssertEqual(ChatGPTPlanSession.load(id)?.accessToken, "new")
            throw CocoaError(.fileWriteUnknown)
        })
        XCTAssertEqual(ChatGPTPlanSession.load(id)?.accessToken, "old")
        XCTAssertEqual(account.protocolRaw, protocolRaw)
        XCTAssertEqual(account.updatedAt, date)
        XCTAssertFalse(account.isEnabled)
    }
}
