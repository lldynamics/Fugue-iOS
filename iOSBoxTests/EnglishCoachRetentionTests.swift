import Foundation
import XCTest
@testable import iOSBox

@MainActor
final class EnglishCoachRetentionTests: XCTestCase {
    private func archive(_ store: CoachRuntime) throws -> BackupArchive {
        BackupArchive(formatVersion: BackupArchive.currentFormatVersion, exportedAt: Date(), appVersion: "",
                      providers: [], presets: [], conversations: [], englishCoach: try store.snapshotForBackup())
    }

    func testUnconfirmedTurnsAreVisibleButNeverReplayedOrScoredAfterHangup() throws {
        let runtime = CoachRuntime(fileURL: nil)
        let session = CoachPracticeSession(profile: PracticeProfile())
        try runtime.mergeImported(.init(freePracticeSessions: [session]))
        runtime.loadSampleStarterLesson()
        let line = LiveVoiceLine(role: .user, text: "unfinished hit a slight snag", isFinal: false)
        let reply = LiveVoiceLine(role: .assistant, text: "unfinished tutor", isFinal: false)
        runtime.syncRealtimeLinesToFreeSession(sessionID: session.id, lines: [line, reply], ending: true)
        runtime.syncRealtimeLinesToActiveLesson([line, reply], ending: true)
        let free = try XCTUnwrap(runtime.freeSession(id: session.id))
        let lesson = try XCTUnwrap(runtime.activeLesson)
        XCTAssertEqual(free.turns.count, 2)
        XCTAssertTrue(free.turns.allSatisfy { $0.interrupted == true })
        XCTAssertTrue(free.incompleteTranscript)
        XCTAssertEqual(free.learnerTurnCount, 0)
        XCTAssertEqual(lesson.learnerTurnCount, 0)
        XCTAssertTrue(lesson.activatedPhrases.isEmpty)
        XCTAssertEqual(lesson.roleplayTurns.filter { $0.interrupted == true }.count, 2)
        let prompt = CoachTutorPrompts.roleplayReplyPrompts(lesson: lesson, profile: runtime.profile, memory: runtime.memory)
        XCTAssertFalse(prompt.messages.contains { $0.content.contains("unfinished") })
        XCTAssertFalse(CoachTutorPrompts.journalSummaryPrompts(lesson: lesson, memory: runtime.memory).user.contains("unfinished"))
        let next = CoachTutorPrompts.realtimeRoleplayInstructions(isDailyLesson: false, activeLesson: nil, freeSession: free,
            profile: runtime.profile, memory: runtime.memory, sharedTurns: free.turns)
        XCTAssertTrue(next.history.isEmpty)
    }

    func testQueuedVoiceCheckpointsFlushLatestTranscriptBeforeReload() throws {
        let url = try TestStoreDirectory.make().appendingPathComponent("voice.json")
        let runtime = CoachRuntime(fileURL: url)
        let text = String(repeating: "Practice. ", count: 2048)
        let sessions = (0..<250).map { i in
            CoachPracticeSession(profile: PracticeProfile(), turns: [
                EnglishRoleplayTurn(speaker: .learner, text: "\(i) \(text)")
            ])
        }
        try runtime.mergeImported(.init(freePracticeSessions: sessions))
        let id = sessions[0].id
        let lineID = UUID()
        func line(_ number: Int) -> LiveVoiceLine {
            LiveVoiceLine(id: lineID, role: .assistant, text: "reply \(number)", isFinal: true)
        }
        let syncStart = ContinuousClock.now
        runtime.syncRealtimeLinesToFreeSession(sessionID: id, lines: [line(0)])
        let synchronous = syncStart.duration(to: .now)
        let start = ContinuousClock.now
        for i in 1...10 { runtime.checkpointVoiceLines([line(i)], sessionID: id, dailyLesson: false) }
        let queued = start.duration(to: .now)
        runtime.flushVoiceCheckpoint()
        let total = start.duration(to: .now)
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        print("Voice checkpoint bytes=\(size) synchronous=\(synchronous) enqueue10=\(queued) includingFlush=\(total)")
        XCTAssertNil(runtime.storageError)
        let reopened = CoachRuntime(fileURL: url)
        XCTAssertEqual(reopened.freeSession(id: id)?.turns.last?.text, "reply 10")
        XCTAssertEqual(reopened.freeSession(id: sessions[249].id)?.turns.first?.text, sessions[249].turns.first?.text)
        runtime.checkpointVoiceLines([line(11)], sessionID: id, dailyLesson: false)
        runtime.syncRealtimeLinesToFreeSession(sessionID: id, lines: [line(12)], ending: true)
        runtime.reload()
        XCTAssertEqual(runtime.freeSession(id: id)?.turns.last?.text, "reply 12")
    }

    func testVoiceCheckpointPreservesOtherSessionsAcrossReloadAndUnrelatedEdits() throws {
        let path = try TestStoreDirectory.make().appendingPathComponent("history.json")
        let runtime = CoachRuntime(fileURL: path)
        let stamp = Date(timeIntervalSince1970: 1_800_000_000)
        let sessions = (0..<100).map { i in
            CoachPracticeSession(profile: PracticeProfile(), turns: [
                EnglishRoleplayTurn(speaker: .learner, text: String(repeating: "x", count: 2048) + String(i), createdAt: stamp)
            ], createdAt: stamp, updatedAt: stamp)
        }
        try runtime.mergeImported(.init(freePracticeSessions: sessions))
        let id = sessions[0].id
        let line = LiveVoiceLine(role: .assistant, text: "first reply", startedAt: stamp.addingTimeInterval(1), isFinal: true)
        runtime.syncRealtimeLinesToFreeSession(sessionID: id, lines: [line], now: stamp.addingTimeInterval(0.1))
        let reopened = CoachRuntime(fileURL: path)
        XCTAssertEqual(reopened.freeSession(id: id)?.turns.last?.id, line.id)
        XCTAssertEqual(reopened.freeSession(id: sessions[99].id)?.turns, sessions[99].turns)

        // An edit outside the voice checkpoint must invalidate its saved array baseline.
        let other = try XCTUnwrap(runtime.freeSessions.freePracticeSessions.firstIndex { $0.id == sessions[99].id })
        runtime.freeSessions.freePracticeSessions[other].tutorSummary = "other change"
        let amended = LiveVoiceLine(id: line.id, role: .assistant, text: "revised reply", isFinal: true)
        runtime.syncRealtimeLinesToFreeSession(sessionID: id, lines: [amended], now: stamp.addingTimeInterval(0.2))
        reopened.reload()
        XCTAssertEqual(reopened.freeSession(id: id)?.turns.first { $0.id == line.id }?.text, "revised reply")
        XCTAssertEqual(reopened.freeSession(id: sessions[99].id)?.tutorSummary, "other change")
    }

    func testAbandonPendingReplySurvivesRelaunchAndStaleTranscriptMerge() throws {
        let url = try TestStoreDirectory.make().appendingPathComponent("practice.json")
        let original = CoachRuntime(fileURL: url)
        XCTAssertTrue(original.loadSampleStarterLesson())
        let ids = [try XCTUnwrap(original.activeLesson?.id),
                   original.createFreePracticeSession(profile: PracticeProfile(), mode: .turnBased).id]
        for id in ids {
            let first = CoachRuntime(fileURL: url)
            let pending = try first.beginTurnBasedReply(sessionID: id, text: "edit me")
            XCTAssertThrowsError(try first.abandonPendingReply(sessionID: id, turnID: UUID()))
            try first.abandonPendingReply(sessionID: id, turnID: pending.id)
            let reopened = CoachRuntime(fileURL: url)
            let turns = id == ids[0] ? reopened.activeLesson?.roleplayTurns : reopened.freeSession(id: id)?.turns
            let ended = try XCTUnwrap(turns?.last)
            XCTAssertEqual(ended.interrupted, true)
            XCTAssertEqual(EnglishRoleplayTurn.mergedTranscript([pending], [ended]).first?.awaitingTutorReply, false)
            let replacement = try reopened.beginTurnBasedReply(sessionID: id, text: "new text")
            XCTAssertNotEqual(replacement.id, pending.id)
        }
    }

    func testPendingTutorRepliesSurviveExitAndRetryExactlyOnce() throws {
        let url = try TestStoreDirectory.make().appendingPathComponent("practice.json")
        let original = CoachRuntime(fileURL: url)
        XCTAssertTrue(original.loadSampleStarterLesson())
        let lessonID = try XCTUnwrap(original.activeLesson?.id)
        let freeID = original.createFreePracticeSession(profile: PracticeProfile(), mode: .turnBased).id
        let text = "Could we follow up tomorrow?"
        for id in [lessonID, freeID] {
            let first = CoachRuntime(fileURL: url)
            let pending = try first.beginTurnBasedReply(sessionID: id, text: text)
            let resumed = CoachRuntime(fileURL: url)
            XCTAssertEqual(try resumed.beginTurnBasedReply(sessionID: id, text: text).id, pending.id)
            XCTAssertThrowsError(try resumed.beginTurnBasedReply(sessionID: id, text: "Different"))
            let exchange = RoleplayExchangeResponse(tutorReply: "Of course.", tutorHintZh: nil,
                grammarCorrection: nil, nativeRecast: nil, blindspotPattern: nil)
            XCTAssertThrowsError(try resumed.finishTurnBasedReply(sessionID: id, turnID: UUID(), exchange: exchange))
            try resumed.finishTurnBasedReply(sessionID: id, turnID: pending.id, exchange: exchange)
            XCTAssertThrowsError(try resumed.finishTurnBasedReply(sessionID: id, turnID: pending.id, exchange: exchange))
            let reopened = CoachRuntime(fileURL: url)
            let turns = id == lessonID ? reopened.activeLesson?.roleplayTurns : reopened.freeSession(id: id)?.turns
            XCTAssertEqual(turns?.filter { $0.text == text }.map(\.id), [pending.id])
            let completed = try XCTUnwrap(turns?.first { $0.id == pending.id })
            XCTAssertEqual(completed.awaitingTutorReply, false)
            var legacy = pending
            legacy.awaitingTutorReply = nil
            XCTAssertEqual(EnglishRoleplayTurn.mergedTranscript([legacy], [pending]).first?.awaitingTutorReply, true)
            XCTAssertEqual(EnglishRoleplayTurn.mergedTranscript([pending], [completed]).first?.awaitingTutorReply, false)
            XCTAssertEqual(turns?.last?.text, exchange.tutorReply)
        }
    }

    func testLongPracticeHistoryRoundTripsThroughPlainAndEncryptedArchives() throws {
        let directory = try TestStoreDirectory.make()
        let sourceURL = directory.appendingPathComponent("source.json")
        let passage = String(repeating: "A sample practice line. ", count: 90)
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let sessions = (0..<250).map { index in
            let turns = (0..<32).map { turn in
                EnglishRoleplayTurn(speaker: turn.isMultiple(of: 2) ? .learner : .tutor,
                                    text: "\(index)-\(turn) \(passage)", createdAt: date.addingTimeInterval(Double(turn)))
            }
            return CoachPracticeSession(profile: PracticeProfile(), turns: turns, createdAt: date, updatedAt: date)
        }
        let store = CoachRuntime(fileURL: sourceURL)
        try store.mergeImported(.init(freePracticeSessions: sessions))
        let size = try XCTUnwrap(sourceURL.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        XCTAssertGreaterThan(size, 16 * 1024 * 1024)
        let source = CoachRuntime(fileURL: sourceURL)
        let payload = EncryptedBackupService.FullPayload(archive: try archive(source), providerSecrets: [], tavilyAPIKey: "")

        for password in [nil, "long-history-fixture"] as [String?] {
            let backupURL = directory.appendingPathComponent(UUID().uuidString)
            try FugueV2Packager.writeStreamingArchiveFile(fullPayload: payload, password: password, to: backupURL)
            let decoded = try FugueV2Packager.readStreamingArchiveFile(at: backupURL, password: password)
            let history = try XCTUnwrap(decoded.archive.englishCoach)
            let destinationURL = directory.appendingPathComponent(UUID().uuidString)
            let destination = CoachRuntime(fileURL: destinationURL)
            let local = destination.createFreePracticeSession(profile: PracticeProfile(), mode: .turnBased)
            try destination.mergeImported(history)
            try destination.mergeImported(history)
            let reopened = CoachRuntime(fileURL: destinationURL)
            XCTAssertNil(reopened.loadFailure)
            XCTAssertEqual(reopened.freePracticeSessions.count, sessions.count + 1)
            XCTAssertNotNil(reopened.freeSession(id: local.id))
            for session in sessions {
                XCTAssertEqual(reopened.freeSession(id: session.id)?.turns, session.turns)
            }
        }
    }

    func testSession101AndCard201PreserveOldPracticeAndSchedulesOnDiskAndImport() throws {
        let file = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let store = CoachRuntime(fileURL: file)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let profile = PracticeProfile()
        let first = store.createFreePracticeSession(profile: profile, mode: .turnBased, now: start)
        store.appendTurnBasedExchangeToFreeSession(
            sessionID: first.id, learnerText: "My first answer.", grammarCorrection: nil,
            nativeRecast: nil, blindspotPattern: nil, tutorReply: "Tell me more.", tutorHintZh: nil, now: start
        )
        let scheduled = CoachReviewCard(expression: "First expression", quote: "My example", note: "My note")
        store.upsertReviewCard(scheduled, scheduleImmediately: true, now: start)
        let sessions = (1..<100).map { index in
            let date = start.addingTimeInterval(Double(index))
            return CoachPracticeSession(profile: profile, createdAt: date, updatedAt: date)
        }
        let cards = (1..<200).map { index in
            CoachReviewCard(expression: "Card \(index)", quote: "", note: "", updatedAt: start.addingTimeInterval(Double(index)))
        }
        try store.mergeImported(.init(reviewCards: cards, freePracticeSessions: sessions))
        XCTAssertEqual(store.freePracticeSessions.count, 100)
        XCTAssertEqual(store.reviewCards.count, 200)

        let latest = store.createFreePracticeSession(profile: profile, mode: .turnBased, now: start.addingTimeInterval(100))
        let latestCard = CoachReviewCard(expression: "Last expression", quote: "", note: "")
        store.upsertReviewCard(latestCard)
        let reopened = CoachRuntime(fileURL: file)
        guard case let .full(decoded) = try BackupService.decode(BackupService.encode(archive(reopened))) else {
            return XCTFail("Expected a full backup")
        }
        let restored = CoachRuntime(fileURL: nil)
        let backup = try XCTUnwrap(decoded.englishCoach)
        try restored.mergeImported(backup)
        try restored.mergeImported(backup)
        for copy in [reopened, restored] {
            XCTAssertNil(copy.loadFailure)
            XCTAssertEqual(copy.freePracticeSessions.count, 101)
            XCTAssertEqual(copy.reviewCards.count, 201)
            XCTAssertEqual(copy.freeSession(id: first.id)?.isResumable, true)
            XCTAssertEqual(copy.freeSession(id: first.id)?.turns.first(where: { $0.speaker == .learner })?.text, "My first answer.")
            XCTAssertNotNil(copy.freeSession(id: latest.id))
            XCTAssertEqual(copy.dueReviewCards(now: start).map(\.id), [scheduled.id])
            XCTAssertTrue(copy.reviewCards.contains { $0.id == latestCard.id })
        }
    }

    func testRepeatedImportKeepsTheLearnerTurnBeforeItsSameSecondReply() throws {
        let learnerID = try XCTUnwrap(UUID(uuidString: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF"))
        let replyID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000001"))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let turns = [
            EnglishRoleplayTurn(id: learnerID, speaker: .learner, text: "Where is it?", createdAt: now),
            EnglishRoleplayTurn(id: replyID, speaker: .tutor, text: "Over here.", createdAt: now.addingTimeInterval(0.01))
        ]
        let targets = [
            CoachPracticeTargetOutcome(id: learnerID, expression: "Where is it?"),
            CoachPracticeTargetOutcome(id: replyID, expression: "Over here.")
        ]
        let session = CoachPracticeSession(profile: PracticeProfile(), turns: turns, targets: targets)
        let store = CoachRuntime(fileURL: nil)
        try store.mergeImported(.init(freePracticeSessions: [session]))
        guard case let .full(decoded) = try BackupService.decode(BackupService.encode(archive(store))) else {
            return XCTFail("Expected a full backup")
        }
        let backup = try XCTUnwrap(decoded.englishCoach)
        let restored = CoachRuntime(fileURL: nil)
        try restored.mergeImported(backup)
        try restored.mergeImported(backup)
        let record = try XCTUnwrap(restored.freeSession(id: session.id))
        XCTAssertEqual(record.turns.map(\.id), [learnerID, replyID])
        XCTAssertEqual(record.targets, targets)
    }

    func testUnfinishedLessonsCanSwitchAndResumeAfterReloadAndEncryptedRestore() throws {
        let file = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let encryptedFile = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: encryptedFile)
        }
        let store = CoachRuntime(fileURL: file)
        XCTAssertTrue(store.loadSampleStarterLesson())
        let original = try XCTUnwrap(store.activeLesson)
        let drill = try XCTUnwrap(original.drills.first)
        store.recordShadowingEvaluation(drillID: drill.id, evaluation: .init(score: 62, spokenTranscript: "my attempt", tokens: []))
        XCTAssertTrue(store.loadSampleStarterLesson())
        let second = try XCTUnwrap(store.activeLesson)
        store.appendRoleplayExchange(learnerText: "My unfinished reply.", grammarCorrection: nil, nativeRecast: nil,
                                     blindspotPattern: nil, tutorReply: "Tell me more.", tutorHintZh: nil)
        var generated = original
        generated.id = UUID()
        generated.title = "New generated lesson"
        try store.setActiveLesson(generated)
        let reopened = CoachRuntime(fileURL: file)
        XCTAssertEqual(reopened.activeLesson?.id, generated.id)
        XCTAssertEqual(Set(reopened.pausedLessons.map(\.id)), [original.id, second.id])
        XCTAssertTrue(reopened.journalEntries.isEmpty)

        let payload = EncryptedBackupService.FullPayload(archive: try archive(reopened), providerSecrets: [], tavilyAPIKey: "", drafts: nil)
        let password = "Fixture-Passphrase-2026!"
        try FugueV2Packager.writeStreamingArchiveFile(fullPayload: payload, password: password, to: encryptedFile)
        let decoded = try FugueV2Packager.readStreamingArchiveFile(at: encryptedFile, password: password)
        let backup = try XCTUnwrap(decoded.archive.englishCoach)
        let restored = CoachRuntime(fileURL: nil)
        try restored.mergeImported(backup)
        try restored.mergeImported(backup)
        let pausedDrill = try XCTUnwrap(restored.pausedLessons.first { $0.id == original.id })
        XCTAssertEqual(pausedDrill.drills.first?.lastSpokenTranscript, "my attempt")
        XCTAssertEqual(pausedDrill.drills.first?.bestScore, 62)
        let pausedRoleplay = try XCTUnwrap(restored.pausedLessons.first { $0.id == second.id })
        XCTAssertEqual(pausedRoleplay.roleplayTurns.first { $0.speaker == .learner }?.text, "My unfinished reply.")
        try restored.setActiveLesson(pausedRoleplay)
        try restored.mergeImported(backup)
        XCTAssertEqual(restored.activeLesson?.learnerTurnCount, 1)
        XCTAssertEqual(restored.pausedLessons.map(\.id), [original.id])
        XCTAssertTrue(restored.journalEntries.isEmpty)
        try restored.finalizeLessonToJournal(tutorSummary: "Finished", updatedTutorNotes: nil)
        try restored.setActiveLesson(pausedDrill)
        try restored.mergeImported(backup)
        XCTAssertEqual(restored.activeLesson?.id, original.id)
        XCTAssertTrue(restored.pausedLessons.isEmpty)
        XCTAssertEqual(restored.journalEntries.map(\.lessonID), [second.id])
        XCTAssertEqual(restored.journalEntries.first?.spokenTurnCount, 1)
    }

    func testLegacyLearningFileWithoutPausedLessonsKeepsActivePractice() throws {
        let file = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let original = CoachRuntime(fileURL: file)
        XCTAssertTrue(original.loadSampleStarterLesson())
        original.appendRoleplayExchange(learnerText: "Legacy answer", grammarCorrection: nil, nativeRecast: nil,
                                        blindspotPattern: nil, tutorReply: "OK", tutorHintZh: nil)
        let lesson = try XCTUnwrap(original.activeLesson)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        legacy.removeValue(forKey: "pausedLessons")
        try JSONSerialization.data(withJSONObject: legacy).write(to: file)
        let reopened = CoachRuntime(fileURL: file)
        XCTAssertNil(reopened.loadFailure)
        XCTAssertEqual(reopened.activeLesson?.id, lesson.id)
        XCTAssertTrue(reopened.pausedLessons.isEmpty)
        XCTAssertTrue(reopened.loadSampleStarterLesson())
        XCTAssertEqual(reopened.pausedLessons.first?.roleplayTurns.first { $0.speaker == .learner }?.text, "Legacy answer")
    }

    func testFailedLessonReplacementLeavesPriorProgressActiveForRetry() throws {
        let folder = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let moved = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: moved)
        }
        let url = folder.appendingPathComponent("learning.json")
        let store = CoachRuntime(fileURL: url)
        XCTAssertTrue(store.loadSampleStarterLesson())
        store.appendRoleplayExchange(learnerText: "Keep this answer", grammarCorrection: nil, nativeRecast: nil,
                                     blindspotPattern: nil, tutorReply: "OK", tutorHintZh: nil)
        let original = try XCTUnwrap(store.activeLesson)
        try FileManager.default.moveItem(at: folder, to: moved)
        try Data().write(to: folder)
        XCTAssertFalse(store.loadSampleStarterLesson())
        XCTAssertNotNil(store.storageError)
        XCTAssertEqual(store.activeLesson, original)
        XCTAssertTrue(store.pausedLessons.isEmpty)
        try FileManager.default.removeItem(at: folder)
        try FileManager.default.moveItem(at: moved, to: folder)
        XCTAssertEqual(CoachRuntime(fileURL: url).activeLesson?.id, original.id)
        XCTAssertTrue(store.loadSampleStarterLesson())
        XCTAssertEqual(store.pausedLessons.map(\.id), [original.id])
    }
}
