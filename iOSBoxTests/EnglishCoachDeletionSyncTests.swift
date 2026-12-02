import Foundation
import XCTest
@testable import iOSBox

@MainActor
final class EnglishCoachDeletionSyncTests: XCTestCase {
    private func transfer(_ state: EnglishCoachStore.PersistedState) throws -> EnglishCoachStore.PersistedState {
        let archive = BackupArchive(formatVersion: BackupArchive.currentFormatVersion, exportedAt: .now,
                                    appVersion: "", providers: [], presets: [], conversations: [], englishCoach: state)
        guard case let .full(decoded) = try BackupService.decode(BackupService.encode(archive)) else {
            throw BackupError.unrecognizedFormat
        }
        return try XCTUnwrap(decoded.englishCoach)
    }

    func testOnlyDeletionMarkersSurviveRestartAndMergeInSubsecondOrder() throws {
        let file = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let store = EnglishCoachStore(fileURL: file)
        let originalDate = Date(timeIntervalSince1970: 1_800_000_000.125)
        let deletedDate = originalDate.addingTimeInterval(0.25)
        let newerDate = deletedDate.addingTimeInterval(0.25)
        var card = CoachReviewCard(expression: "Keep track", quote: "", note: "", updatedAt: originalDate)
        var session = store.createFreePracticeSession(profile: .init(), mode: .turnBased, now: originalDate)
        store.upsertReviewCard(card)
        let old = try transfer(XCTUnwrap(store.snapshotForBackup()))
        XCTAssertEqual(old.reviewCards.first?.updatedAt, originalDate)
        XCTAssertEqual(old.freePracticeSessions.first?.updatedAt, originalDate)

        let receiver = EnglishCoachStore(fileURL: nil)
        try receiver.mergeImported(old)
        store.removeReviewCard(id: card.id, now: deletedDate)
        store.deleteFreePracticeSession(id: session.id, now: deletedDate)
        let reopened = EnglishCoachStore(fileURL: file)
        let deletion = try transfer(XCTUnwrap(reopened.snapshotForBackup()))
        XCTAssertFalse(deletion.hasCompletedOnboarding)
        XCTAssertTrue(deletion.reviewCards.isEmpty)
        XCTAssertTrue(deletion.freePracticeSessions.isEmpty)
        XCTAssertEqual(deletion.removedReviewCards?[card.dedupeKey], deletedDate)
        XCTAssertEqual(deletion.deletedFreeSessionIDs?[session.id.uuidString], deletedDate)
        try receiver.mergeImported(deletion)
        try receiver.mergeImported(old)
        XCTAssertTrue(receiver.reviewCards.isEmpty)
        XCTAssertTrue(receiver.freePracticeSessions.isEmpty)

        card.updatedAt = newerDate
        session.updatedAt = newerDate
        let newer = try transfer(.init(reviewCards: [card], freePracticeSessions: [session]))
        try receiver.mergeImported(newer)
        try receiver.mergeImported(deletion)
        XCTAssertEqual(receiver.reviewCards.map(\.updatedAt), [newerDate])
        XCTAssertEqual(receiver.freePracticeSessions.map(\.updatedAt), [newerDate])
    }

    func testLegacyLearningDataWithoutPrecisionFieldsRemainsReadable() throws {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let card = CoachReviewCard(expression: "Follow up", quote: "", note: "", updatedAt: date)
        let session = CoachPracticeSession(profile: .init(), createdAt: date, updatedAt: date)
        let state = EnglishCoachStore.PersistedState(reviewCards: [card], removedReviewCards: ["en|old": date],
                                                     freePracticeSessions: [session], deletedFreeSessionIDs: ["old-session": date])
        let encoded = try BackupService.makeEncoder().encode(state)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object.removeValue(forKey: "syncDates")
        let legacy = try BackupService.makeDecoder().decode(EnglishCoachStore.PersistedState.self,
                                                            from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(legacy.reviewCards.first?.updatedAt, date)
        XCTAssertEqual(legacy.freePracticeSessions.first?.updatedAt, date)
        XCTAssertEqual(legacy.removedReviewCards?["en|old"], date)
        XCTAssertEqual(legacy.deletedFreeSessionIDs?["old-session"], date)
    }
}
