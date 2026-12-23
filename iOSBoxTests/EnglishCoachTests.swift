import SwiftData
import XCTest
@testable import iOSBox

final class EnglishCoachTests: XCTestCase {

    // MARK: - Word-Level Shadowing Alignment & Scoring

    func testShadowingExactAndContractionMatch() {
        let expected = "I'll follow up on the fix and keep you posted."
        let spoken = "I will follow up on the fix and keep you posted"
        let result = ShadowingEvaluator.evaluate(
            expectedSentence: expected,
            spokenTranscript: spoken
        )
        XCTAssertEqual(result.score, 100)
        XCTAssertTrue(result.missedWords.isEmpty)
        XCTAssertTrue(result.fuzzyWords.isEmpty)
        XCTAssertEqual(result.tokens.count, 10)
        XCTAssertTrue(result.tokens.allSatisfy { $0.state == .accurate })

        // Reverse direction: expected "I will" (2 words) vs spoken "I'll" (1 contraction)
        let reverse = ShadowingEvaluator.evaluate(
            expectedSentence: "I will keep you posted.",
            spokenTranscript: "I'll keep you posted"
        )
        XCTAssertEqual(reverse.score, 100)
        XCTAssertEqual(reverse.tokens.count, 5)
        XCTAssertTrue(reverse.tokens.allSatisfy { $0.state == .accurate })
    }

    func testShadowingDetectsMissedAndSubstitutedWords() {
        let expected = "We hit a slight snag with the payment gateway."
        let spoken = "We heat a slight snack with payment"
        let result = ShadowingEvaluator.evaluate(
            expectedSentence: expected,
            spokenTranscript: spoken
        )
        XCTAssertLessThan(result.score, 85)
        XCTAssertTrue(result.missedWords.contains("hit"))
        XCTAssertTrue(result.missedWords.contains("the"))
        XCTAssertTrue(result.missedWords.contains("gateway."))

        let hitToken = result.tokens.first { $0.expectedWord == "hit" }
        XCTAssertEqual(hitToken?.state, .missed)
        XCTAssertEqual(hitToken?.heardWord, "heat")

        // "slight" and "with" should still align accurately despite surrounding errors
        let slightToken = result.tokens.first { $0.expectedWord == "slight" }
        XCTAssertEqual(slightToken?.state, .accurate)
    }

    func testShadowingFuzzyMinorInflection() {
        let expected = "Nothing major, just an unexpected timeout issue."
        let spoken = "Nothing major just an unexpected timeouts issue"
        let result = ShadowingEvaluator.evaluate(
            expectedSentence: expected,
            spokenTranscript: spoken
        )
        let timeoutToken = result.tokens.first { $0.expectedWord == "timeout" }
        XCTAssertEqual(timeoutToken?.state, .fuzzy)
        XCTAssertGreaterThanOrEqual(result.score, 90)
    }

    // MARK: - Persistent Store, Memory & Study Journal

    @MainActor
    private func transferredState(_ store: CoachRuntime) throws -> CoachPersistedState {
        let archive = BackupArchive(formatVersion: BackupArchive.currentFormatVersion, exportedAt: Date(), appVersion: "",
                                    providers: [], presets: [], conversations: [], englishCoach: try store.snapshotForBackup())
        guard case let .full(decoded) = try BackupService.decode(BackupService.encode(archive)) else {
            throw BackupError.unrecognizedFormat
        }
        return try XCTUnwrap(decoded.englishCoach)
    }

    @MainActor
    func testUnreadableLearningFileSurvivesOnboardingSyncAndRetry() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("english.json")
        let original = CoachRuntime(fileURL: url)
        original.completeOnboarding(with: EnglishLearnerProfile())
        original.loadSampleStarterLesson()
        try original.finalizeLessonToJournal(tutorSummary: "Keep this lesson", updatedTutorNotes: nil)
        let good = try Data(contentsOf: url)
        var document = try XCTUnwrap(JSONSerialization.jsonObject(with: good) as? [String: Any])
        var profile = try XCTUnwrap(document["profile"] as? [String: Any])
        profile["level"] = "future-level"
        document["profile"] = profile
        let unsupported = try JSONSerialization.data(withJSONObject: document)
        try unsupported.write(to: url)
        let reopened = CoachRuntime(fileURL: url)
        XCTAssertNotNil(reopened.loadFailure)
        XCTAssertEqual(reopened.unreadableFileURL, url)
        reopened.completeOnboarding(with: EnglishLearnerProfile())
        XCTAssertThrowsError(try reopened.mergeImported(.init(hasCompletedOnboarding: true)))
        reopened.save()
        XCTAssertThrowsError(try reopened.snapshotForBackup())
        XCTAssertFalse(reopened.hasCompletedOnboarding)
        XCTAssertEqual(try Data(contentsOf: url), unsupported)

        try good.write(to: url)
        XCTAssertThrowsError(try reopened.resetAfterExport(of: unsupported))
        XCTAssertEqual(try Data(contentsOf: url), good)
        reopened.reload()
        XCTAssertNil(reopened.loadFailure)
        XCTAssertEqual(reopened.journalEntries.first?.tutorSummary, "Keep this lesson")
        try unsupported.write(to: url)
        reopened.reload()
        try reopened.resetAfterExport(of: unsupported)
        let fresh = CoachRuntime(fileURL: url)
        XCTAssertNil(fresh.loadFailure)
        XCTAssertFalse(fresh.hasCompletedOnboarding)
        XCTAssertTrue(fresh.journalEntries.isEmpty)
    }

    @MainActor
    func testCoachRuntimeLifecycleAndPersistence() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("english-coach-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let storeURL = tempDir.appendingPathComponent("coach.json")

        let store = CoachRuntime(fileURL: storeURL)
        XCTAssertFalse(store.hasCompletedOnboarding)
        XCTAssertEqual(store.currentStreakDays, 0)

        var customProfile = EnglishLearnerProfile()
        customProfile.level = .b2
        customProfile.goal = .techAndWork
        customProfile.accent = .uk
        customProfile.customInterest = "SwiftUI architecture"
        store.completeOnboarding(with: customProfile)
        XCTAssertTrue(store.hasCompletedOnboarding)

        store.loadSampleStarterLesson()
        let lesson = try XCTUnwrap(store.activeLesson)
        XCTAssertEqual(lesson.chunks.count, 3)
        XCTAssertEqual(lesson.drills.count, 3)
        XCTAssertEqual(lesson.roleplayTurns.count, 1) // Tutor greeting seeded

        // Evaluate a shadowing drill with one mispronounced word
        let firstDrill = lesson.drills[0]
        let eval = ShadowingEvaluator.evaluate(
            expectedSentence: firstDrill.sentence,
            spokenTranscript: "We heat a slight snag with the payment gateway"
        )
        store.recordShadowingEvaluation(drillID: firstDrill.id, evaluation: eval)
        XCTAssertTrue(store.memory.weakWords.contains { $0.word == "hit" && $0.heardAs.contains("heat") })

        // Append a roleplay exchange using one target chunk and recording a grammar blindspot
        store.appendRoleplayExchange(
            learnerText: "We hit a slight snag, I will follow this thing tomorrow.",
            grammarCorrection: "follow 后需接 up on 表示跟进事项",
            nativeRecast: "We hit a slight snag, and I'll follow up on it tomorrow.",
            blindspotPattern: "follow up 漏介词",
            tutorReply: "Got it, thanks for the heads-up! Keep me posted.",
            tutorHintZh: "明白，谢谢提前同步！"
        )

        XCTAssertEqual(store.activeLesson?.activatedPhrases, ["hit a slight snag"])
        XCTAssertEqual(store.memory.grammarBlindspots.first?.pattern, "follow up 漏介词")

        // Finalize to journal
        try store.finalizeLessonToJournal(
            tutorSummary: "表现很棒，注意 hit 的短元音 /ɪ/ 与 follow up on 的搭配。",
            updatedTutorNotes: "职场表达意愿强，需巩固短元音与短语动词介词。"
        )
        XCTAssertEqual(store.journalEntries.count, 1)
        XCTAssertEqual(store.currentStreakDays, 1)
        XCTAssertEqual(store.independentlyUsedPhraseCount, 1)
        XCTAssertEqual(store.journalEntries.first?.recastPairs.count, 1)

        // Reload from disk into a fresh instance to verify atomic JSON persistence
        let reloaded = CoachRuntime(fileURL: storeURL)
        XCTAssertTrue(reloaded.hasCompletedOnboarding)
        XCTAssertEqual(reloaded.profile.level, .b2)
        XCTAssertEqual(reloaded.profile.accent, .uk)
        XCTAssertEqual(reloaded.journalEntries.count, 1)
        XCTAssertEqual(reloaded.memory.weakWords.first?.word, "hit")
        XCTAssertTrue(reloaded.memory.promptContextSummary().contains("hit"))
        XCTAssertTrue(reloaded.memory.promptContextSummary().contains("follow up 漏介词"))
    }

    @MainActor
    func testFreeCompletionSeparatesExposureFromIndependentUse() throws {
        let store = CoachRuntime(fileURL: nil)
        store.loadSampleStarterLesson()
        try store.finalizeLessonToJournal(tutorSummary: "Read the lesson", updatedTutorNotes: nil)
        let lesson = try XCTUnwrap(store.activeLesson)
        let log = try XCTUnwrap(store.journalEntries.first)
        XCTAssertTrue(lesson.isCompleted)
        XCTAssertEqual(log.newChunks, lesson.chunks.map(\.phrase))
        XCTAssertEqual(log.shadowingCompletedCount, 0)
        XCTAssertEqual(log.spokenTurnCount, 0)
        XCTAssertTrue(log.recordedPractice.usedPhrases.isEmpty)
        XCTAssertEqual(store.independentlyUsedPhraseCount, 0)
        XCTAssertTrue(store.memory.promptContextSummary().contains("Previously presented"))
        XCTAssertFalse(store.memory.promptContextSummary().contains("independently used in roleplay"))
        XCTAssertTrue(try XCTUnwrap(store.nextLessonPracticeContext).contains("Shadowing drills: 0. Learner roleplay turns: 0."))

        let drill = lesson.drills[2]
        store.recordShadowingEvaluation(drillID: drill.id, evaluation: .init(score: 99, spokenTranscript: drill.sentence, tokens: []))
        XCTAssertEqual(store.journalEntries.first?.shadowingCompletedCount, 1)
        XCTAssertEqual(store.independentlyUsedPhraseCount, 0)
        store.appendRoleplayExchange(learnerText: "I'll FOLLOW up on it; we can keep you postedness.",
            grammarCorrection: nil, nativeRecast: "I'll keep you posted.", blindspotPattern: nil,
            tutorReply: "We hit a slight snag.", tutorHintZh: nil)
        XCTAssertEqual(store.activeLesson?.activatedPhrases, ["follow up on"])
        XCTAssertEqual(store.journalEntries.first?.recordedPractice.usedPhrases, ["follow up on"])
        XCTAssertEqual(store.independentlyUsedPhraseCount, 1)
        XCTAssertTrue(store.memory.promptContextSummary().contains("independently used in roleplay: follow up on"))
        XCTAssertTrue(try XCTUnwrap(store.nextLessonPracticeContext).contains("Shadowing drills: 1. Learner roleplay turns: 1."))
    }

    @MainActor
    func testEditingSummaryKeepsFirstCheckInAcrossReloadAndSync() throws {
        let url = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let store = CoachRuntime(fileURL: url)
        store.loadSampleStarterLesson()
        let yesterday = Date(timeIntervalSince1970: 1_800_000_000)
        let today = yesterday.addingTimeInterval(86400)
        try store.finalizeLessonToJournal(tutorSummary: "First", updatedTutorNotes: nil, now: yesterday)
        let first = try XCTUnwrap(store.journalEntries.first)
        let old = try XCTUnwrap(store.snapshotForBackup())
        let editor = CoachRuntime(fileURL: url)
        try editor.finalizeLessonToJournal(tutorSummary: "Updated", updatedTutorNotes: nil, now: today)
        try editor.mergeImported(old)
        let peer = CoachRuntime(fileURL: nil)
        try peer.mergeImported(old)
        try peer.mergeImported(try XCTUnwrap(editor.snapshotForBackup()))
        for checked in [peer, CoachRuntime(fileURL: url)] {
            XCTAssertEqual(checked.journalEntries.count, 1)
            let log = try XCTUnwrap(checked.journalEntries.first)
            XCTAssertEqual(log.id, first.id)
            XCTAssertEqual(log.createdAt, yesterday)
            XCTAssertEqual(log.dateKey, CoachRuntime.todayDateKey(now: yesterday))
            XCTAssertEqual(log.summaryUpdatedAt, today)
            XCTAssertEqual(log.tutorSummary, "Updated")
        }
        // Two edits inside one ISO-8601 second must keep their order through a real archive.
        try editor.finalizeLessonToJournal(tutorSummary: "Z", updatedTutorNotes: nil, now: today.addingTimeInterval(0.1))
        let previous = try transferredState(editor)
        try editor.finalizeLessonToJournal(tutorSummary: "A", updatedTutorNotes: nil, now: today.addingTimeInterval(0.2))
        try peer.mergeImported(try transferredState(editor))
        try peer.mergeImported(previous)
        XCTAssertEqual(peer.journalEntries.first?.tutorSummary, "A")
    }

    @MainActor
    func testSameLessonReconcilesDrillsTurnsAndCompletionEvenAfterRemoteMovesOn() throws {
        let a = CoachRuntime(fileURL: nil)
        a.loadSampleStarterLesson()
        let lesson = try XCTUnwrap(a.activeLesson)
        let seed = try XCTUnwrap(a.snapshotForBackup())
        let b = CoachRuntime(fileURL: nil)
        try b.mergeImported(seed)
        func practice(_ store: CoachRuntime, at index: Int, score: Int, utterance: String) {
            let drill = lesson.drills[index]
            store.recordShadowingEvaluation(drillID: drill.id, evaluation: .init(score: score, spokenTranscript: drill.sentence, tokens: []))
            store.appendRoleplayExchange(learnerText: utterance, grammarCorrection: nil, nativeRecast: nil,
                                         blindspotPattern: nil, tutorReply: "Thanks.", tutorHintZh: nil)
        }
        practice(a, at: 0, score: 90, utterance: "We hit a slight snag.")
        try a.finalizeLessonToJournal(tutorSummary: "A", updatedTutorNotes: nil)
        let completed = try transferredState(a)
        let receiver = CoachRuntime(fileURL: nil)
        try receiver.mergeImported(seed)
        try receiver.mergeImported(completed)
        XCTAssertEqual(receiver.activeLesson?.isCompleted, true)
        XCTAssertEqual(receiver.activeLesson?.drills[0].bestScore, 90)
        XCTAssertEqual(receiver.activeLesson?.completedDrillCount, receiver.journalEntries.first?.shadowingCompletedCount)

        practice(b, at: 1, score: 70, utterance: "I'll keep you posted.")
        let bOnly = try transferredState(b)
        try b.mergeImported(completed)
        try a.mergeImported(bOnly)
        try b.mergeImported(completed)
        try a.mergeImported(try XCTUnwrap(b.snapshotForBackup()))
        let archive = try XCTUnwrap(a.snapshotForBackup())
        a.loadSampleStarterLesson()
        let moved = try transferredState(a)
        try receiver.mergeImported(moved)
        for checked in [a, b, receiver] {
            let entry = try XCTUnwrap(checked.journalEntries.first)
            XCTAssertEqual(entry.shadowingCompletedCount, 2)
            XCTAssertEqual(entry.averagePronunciationScore, 80)
            XCTAssertEqual(entry.spokenTurnCount, 2)
            XCTAssertEqual(Set(entry.recordedPractice.usedPhrases), ["hit a slight snag", "keep you posted"])
            XCTAssertEqual(checked.independentlyUsedPhraseCount, 2)
        }
        for checked in [receiver, b] {
            let current = try XCTUnwrap(checked.activeLesson)
            XCTAssertEqual(current.id, lesson.id)
            XCTAssertTrue(current.isCompleted)
            XCTAssertEqual(current.completedDrillCount, 2)
            XCTAssertEqual(current.drills[1].bestScore, 70)
            XCTAssertEqual(current.learnerTurnCount, 2)
            XCTAssertEqual(current.averageDrillScore, 80)
            XCTAssertEqual(current.activatedPhrases, archive.journalEntries.first?.recordedPractice.usedPhrases)
            XCTAssertTrue(try XCTUnwrap(checked.nextLessonPracticeContext).contains("Shadowing drills: 2. Learner roleplay turns: 2."))
        }
        XCTAssertEqual(b.activeLesson?.roleplayTurns.filter { $0.speaker == .learner }.count, 2)
        XCTAssertNotEqual(a.activeLesson?.id, lesson.id)
    }

    @MainActor
    func testLegacyArchiveTreatsCatalogAsExposureAndKeepsUnattributedTotals() throws {
        let source = CoachRuntime(fileURL: nil)
        source.loadSampleStarterLesson()
        try source.finalizeLessonToJournal(tutorSummary: "Legacy", updatedTutorNotes: nil)
        let snapshot = try XCTUnwrap(source.snapshotForBackup())
        let data = try JSONEncoder().encode(snapshot)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var logs = try XCTUnwrap(json["journalEntries"] as? [[String: Any]])
        logs[0].removeValue(forKey: "summaryEditTimestamp")
        logs[0].removeValue(forKey: "practice")
        logs[0]["shadowingCompletedCount"] = 2
        logs[0]["averagePronunciationScore"] = 82
        logs[0]["spokenTurnCount"] = 3
        json["journalEntries"] = logs
        var memory = try XCTUnwrap(json["memory"] as? [String: Any])
        var words = try XCTUnwrap(memory["masteredChunks"] as? [[String: Any]])
        for i in words.indices { words[i].removeValue(forKey: "usedIndependently") }
        memory["masteredChunks"] = words
        json["memory"] = memory
        var rawLesson = try XCTUnwrap(json["activeLesson"] as? [String: Any])
        rawLesson["activatedPhrases"] = ["keep you posted"]
        rawLesson["isCompleted"] = false
        json["activeLesson"] = rawLesson
        let old = try JSONDecoder().decode(CoachPersistedState.self, from: JSONSerialization.data(withJSONObject: json))
        let store = CoachRuntime(fileURL: nil)
        try store.mergeImported(old)
        XCTAssertEqual(store.memory.seenChunks.count, 3)
        XCTAssertEqual(store.independentlyUsedPhraseCount, 0)
        XCTAssertEqual(store.activeLesson?.activatedPhrases, [])
        XCTAssertEqual(store.activeLesson?.completedDrillCount, 2)
        XCTAssertEqual(store.activeLesson?.learnerTurnCount, 3)
        XCTAssertEqual(store.activeLesson?.averageDrillScore, 82)
        XCTAssertTrue(try XCTUnwrap(store.activeLesson).drills.allSatisfy { $0.bestScore == nil })
        try store.finalizeLessonToJournal(tutorSummary: "Revised", updatedTutorNotes: nil)
        XCTAssertEqual(store.journalEntries.first?.shadowingCompletedCount, 2)
        XCTAssertEqual(store.journalEntries.first?.spokenTurnCount, 3)
        XCTAssertEqual(store.journalEntries.first?.averagePronunciationScore, 82)
    }

    @MainActor
    func testFailedArchiveKeepsTheLessonRetryable() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("store", isDirectory: true)
        let moved = root.appendingPathComponent("previous-store", isDirectory: true)
        let url = folder.appendingPathComponent("coach.json")
        let store = CoachRuntime(fileURL: url)
        store.loadSampleStarterLesson()
        let lesson = try XCTUnwrap(store.activeLesson)
        store.updateTutorNotes("Existing notes")

        try FileManager.default.moveItem(at: folder, to: moved)
        try Data().write(to: folder)
        XCTAssertThrowsError(try store.finalizeLessonToJournal(tutorSummary: "New summary", updatedTutorNotes: "New notes"))
        XCTAssertEqual(store.activeLesson, lesson)
        XCTAssertTrue(store.journalEntries.isEmpty)
        XCTAssertTrue(store.independentlyUsedPhraseCount == 0)
        XCTAssertEqual(store.memory.tutorNotes, "Existing notes")
        XCTAssertNotNil(store.storageError)

        let peer = CoachRuntime(fileURL: nil)
        try peer.mergeImported(try transferredState(store))
        try peer.finalizeLessonToJournal(tutorSummary: "From peer", updatedTutorNotes: nil)
        XCTAssertThrowsError(try store.mergeImported(try transferredState(peer)))
        XCTAssertEqual(store.activeLesson, lesson)
        XCTAssertTrue(store.journalEntries.isEmpty)

        try FileManager.default.removeItem(at: folder)
        try FileManager.default.moveItem(at: moved, to: folder)
        XCTAssertTrue(CoachRuntime(fileURL: url).journalEntries.isEmpty)
        try store.finalizeLessonToJournal(tutorSummary: "New summary", updatedTutorNotes: "New notes")
        let reopened = CoachRuntime(fileURL: url)
        XCTAssertEqual(reopened.journalEntries.map(\.lessonID), [lesson.id])
        XCTAssertEqual(reopened.activeLesson?.isCompleted, true)
        XCTAssertEqual(reopened.memory.tutorNotes, "New notes")
        XCTAssertNil(store.storageError)
    }

    // MARK: - LLM JSON Parsers (Reasoning <think> & Code Fence Resilience)

    func testParseLessonAndRoleplayJSONWithThinkBlockAndFences() throws {
        let rawLesson = """
        <think>Designing a B2 tech standup lesson...</think>
        ```json
        {
          "title": "Pushing Back on Scope Creep",
          "scenarioBrief": "在需求评审中温和拒绝临时加塞的需求。",
          "tutorGreeting": "Can we squeeze this extra dashboard widget into Friday's sprint?",
          "roleplayMission": "礼貌说明排期已满，提议放入下个迭代。",
          "chunks": [
            {
              "phrase": "have a full plate",
              "phonetic": "/hæv ə fʊl pleɪt/",
              "meaningZh": "手头任务已排满",
              "usageTip": "委婉表达工作饱和",
              "chinglishTrap": "不要说 my work is very full",
              "nativeExample": "Our team already has a full plate this sprint.",
              "exampleZh": "我们团队这个迭代手头已经排满了。"
            }
          ],
          "drills": [
            {
              "sentence": "We already have a full plate for Friday's release.",
              "translationZh": "周五发版我们手头已经排满了。",
              "focusTip": "have a 连读为 /hæv‿ə/。"
            }
          ]
        }
        ```
        """
        let parsed = try CoachTutorParsers.parseLessonJSON(rawLesson, dayNumber: 3)
        XCTAssertEqual(parsed.dayNumber, 3)
        XCTAssertEqual(parsed.title, "Pushing Back on Scope Creep")
        XCTAssertEqual(parsed.chunks.first?.phrase, "have a full plate")
        XCTAssertEqual(parsed.drills.count, 1)

        let rawRoleplay = """
        <think>Checking learner grammar...</think>
        {"tutorReply":"Fair point! Should we slot it into next sprint instead?","tutorHintZh":"说得有道理，放进下个迭代如何？","grammarCorrection":"","nativeRecast":"","blindspotPattern":"","usedTargetPhrases":["have a full plate"]}
        """
        let exchange = try CoachTutorParsers.parseRoleplayJSON(rawRoleplay)
        XCTAssertEqual(exchange.tutorReply, "Fair point! Should we slot it into next sprint instead?")
        XCTAssertEqual(exchange.tutorHintZh, "说得有道理，放进下个迭代如何？")
    }

    // MARK: - Dual-Mode Roleplay, Cross-Provider Multi-Language SRS, Legacy Migration & TTS Cache

    @MainActor
    func testDualModeRealtimeSyncAndCrossProviderSRSAndLegacyAbsorption() throws {
        let storeA = CoachRuntime(fileURL: nil)
        storeA.loadSampleStarterLesson()

        // 1. Sync realtime call turns into active English lesson & apply post-call recast annotations
        let learnerLineID = UUID()
        let tutorLineID = UUID()
        storeA.syncRealtimeLinesToActiveLesson([
            LiveVoiceLine(id: learnerLineID, role: .user, text: "We hit a slight snag, I follow this bug.", isFinal: true),
            LiveVoiceLine(id: tutorLineID, role: .assistant, text: "Got it, when will it be ready?", isFinal: true)
        ], ending: true)
        XCTAssertEqual(storeA.activeLesson?.activatedPhrases, ["hit a slight snag"])

        storeA.applyTurnAnnotationsToActiveLesson([
            RoleplayTurnAnnotation(
                turnID: learnerLineID,
                grammarCorrection: "使用 follow up on 表示跟进",
                nativeRecast: "We hit a slight snag; I'll follow up on this bug.",
                blindspotPattern: "follow up 漏介词 on"
            )
        ])
        XCTAssertEqual(storeA.memory.grammarBlindspots.first?.pattern, "follow up 漏介词 on")
        XCTAssertEqual(
            storeA.activeLesson?.roleplayTurns.first(where: { $0.id == learnerLineID })?.nativeRecast,
            "We hit a slight snag; I'll follow up on this bug."
        )

        // 2. Multi-language Free Practice Session & Cross-Provider SRS Review Cards (zero main chat pollution)
        let now = Date(timeIntervalSince1970: 1_800_100_000)
        let jaCard = CoachReviewCard(
            language: "ja",
            expression: "ホットコーヒーを一つお願いします",
            quote: "コーヒーください",
            note: "点单更自然礼貌的表达",
            due: now,
            successes: 0,
            updatedAt: now
        )
        storeA.upsertReviewCard(jaCard, scheduleImmediately: true, now: now)
        XCTAssertEqual(storeA.dueReviewCards(forLanguage: "ja", now: now).map(\.expression), [jaCard.expression])
        XCTAssertTrue(storeA.dueReviewCards(forLanguage: "en", now: now).isEmpty)

        var jaProfile = PracticeProfile(language: "ja", level: .b1, scene: "在咖啡店点单")
        let session = storeA.createFreePracticeSession(
            profile: jaProfile,
            mode: .turnBased,
            initialTutorGreeting: CoachTutorPrompts.defaultOpeningGreeting(for: jaProfile),
            now: now
        )
        XCTAssertEqual(session.targets.map(\.expression), [jaCard.expression])
        storeA.appendTurnBasedExchangeToFreeSession(
            sessionID: session.id,
            learnerText: "ホットコーヒーを一つお願いします。",
            grammarCorrection: nil,
            nativeRecast: nil,
            blindspotPattern: nil,
            tutorReply: "かしこまりました。店内でお召し上がりですか？",
            tutorHintZh: "明白，请问是堂食吗？",
            now: now.addingTimeInterval(10)
        )
        storeA.rateReviewCard(cardID: session.targets[0].id, recalled: true, inSessionID: session.id, now: now)
        XCTAssertTrue(storeA.dueReviewCards(forLanguage: "ja", now: now).isEmpty)
        XCTAssertEqual(storeA.reviewCards.first(where: { $0.id == session.targets[0].id })?.successes, 1)

        // 3. Sync merge across devices preserves SRS progress, free practice sessions, and tombstones
        let peer = CoachRuntime(fileURL: nil)
        try peer.mergeImported(try transferredState(storeA))
        XCTAssertEqual(peer.freePracticeSessions.count, 1)
        XCTAssertEqual(peer.freePracticeSessions.first?.learnerTurnCount, 1)
        XCTAssertEqual(peer.reviewCards.first?.successes, 1)

        storeA.removeReviewCard(id: session.targets[0].id, now: now.addingTimeInterval(60))
        try peer.mergeImported(try transferredState(storeA))
        XCTAssertTrue(peer.reviewCards.isEmpty)

        // 4. Non-destructive legacy voicePractice absorption & explicit export to Conversation
        let schema = Schema(versionedSchema: CurrentSchema.self)
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let ctx = container.mainContext
        jaProfile.scene = "酒店前台寄存行李"
        let legacyLesson = PracticeLesson(profile: jaProfile, providerID: UUID(), reviewModelID: "gpt-4.1", targets: [], reviewed: true, isResumable: false, callSeconds: 42)
        let msgID = UUID()
        let legacyChat = try LanguagePractice.saveTranscript(
            [LiveVoiceLine(id: msgID, role: .user, text: "荷物を預かってもらえますか", isFinal: true)],
            model: "gpt-realtime",
            lesson: legacyLesson,
            in: ctx
        )
        legacyChat.messages.first?.assistanceMetadata.practiceCard = PracticeCard(
            messageID: msgID,
            quote: "荷物を預かって",
            expression: "荷物を預かっていただけますか",
            note: "更得体的敬语请求",
            due: now,
            successes: 2,
            updatedAt: now
        )
        try ctx.save()

        let folder = try TestStoreDirectory.make()
        let target = folder.appendingPathComponent("migration")
        let retry = CoachRuntime(fileURL: target.appendingPathComponent("coach.json"))
        try Data().write(to: target)
        retry.absorbLegacyVoicePracticeIfNeeded(in: ctx)
        XCTAssertFalse(retry.didAbsorbLegacySessions)
        XCTAssertNotNil(retry.storageError)
        XCTAssertTrue(retry.freePracticeSessions.isEmpty)
        try FileManager.default.removeItem(at: target)
        retry.absorbLegacyVoicePracticeIfNeeded(in: ctx)
        XCTAssertTrue(retry.didAbsorbLegacySessions)
        XCTAssertEqual(retry.freePracticeSessions.map(\.id), [legacyChat.id])

        let migrator = CoachRuntime(fileURL: nil)
        migrator.absorbLegacyVoicePracticeIfNeeded(in: ctx, force: true)
        XCTAssertEqual(migrator.freePracticeSessions.map(\.id), [legacyChat.id])
        XCTAssertEqual(migrator.freePracticeSessions.first?.callSeconds, 42)
        XCTAssertEqual(migrator.reviewCards.map(\.expression), ["荷物を預かっていただけますか"])
        // Legacy chat remains untouched until user chooses to delete, and exporting a Coach session creates a standard chat
        let exported = try migrator.exportFreeSessionToConversation(migrator.freePracticeSessions[0], in: ctx)
        XCTAssertEqual(exported.sortedMessages.count, 1)
    }

    @MainActor
    func testCoachSpeechDiskCacheEvictsOldestEntriesCleanly() throws {
        let cacheDir = FileManager.default.temporaryDirectory.appendingPathComponent("tts-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: cacheDir) }
        let service = CoachSpeechRuntime(audioSession: .shared, cacheDirectory: cacheDir)
        let k1 = CoachSpeechRuntime.cacheKey(baseURL: "https://api.openai.com/v1", model: "tts-1", voice: "nova", text: "Phrase 1")
        let k2 = CoachSpeechRuntime.cacheKey(baseURL: "https://api.openai.com/v1", model: "tts-1", voice: "nova", text: "Phrase 2")
        let k3 = CoachSpeechRuntime.cacheKey(baseURL: "https://api.openai.com/v1", model: "tts-1", voice: "nova", text: "Phrase 3")

        service.storeCachedCloudAudio(Data([1, 2, 3]), for: k1, maxEntries: 2)
        Thread.sleep(forTimeInterval: 0.02)
        service.storeCachedCloudAudio(Data([4, 5, 6]), for: k2, maxEntries: 2)
        XCTAssertEqual(service.cachedCloudAudio(for: k1), Data([1, 2, 3])) // Touch k1 so k2 becomes oldest
        Thread.sleep(forTimeInterval: 0.02)
        service.storeCachedCloudAudio(Data([7, 8, 9]), for: k3, maxEntries: 2)

        XCTAssertNotNil(service.cachedCloudAudio(for: k1))
        XCTAssertNil(service.cachedCloudAudio(for: k2))
        XCTAssertEqual(service.cachedCloudAudio(for: k3), Data([7, 8, 9]))
    }
}
