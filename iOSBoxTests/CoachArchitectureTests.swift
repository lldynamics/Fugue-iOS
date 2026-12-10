import Foundation
import FugueCore
import FugueLLM
import SwiftData
import Testing
@testable import iOSBox

@Suite("Coach Architecture Tests", .serialized)
@MainActor
struct CoachArchitectureTests {

    private func makeIsolatedDefaults() -> (UserDefaults, String) {
        let suite = "com.iosbox.tests.coach.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    private func makeSampleLesson(id: UUID = UUID(), title: String = "Standup Sync", turns: [EnglishRoleplayTurn] = []) -> EnglishDailyLesson {
        EnglishDailyLesson(
            id: id,
            dateKey: "2026-12-03",
            dayNumber: 1,
            title: title,
            scenarioBrief: "Quick team sync",
            tutorGreeting: "How is the rollout going?",
            roleplayMission: "Explain status clearly",
            chunks: [
                EnglishLessonChunk(
                    phrase: "hit a snag",
                    phonetic: "/hɪt ə snæɡ/",
                    meaningZh: "遇到小卡点",
                    usageTip: "口语自然",
                    chinglishTrap: "meet trouble",
                    nativeExample: "We hit a slight snag.",
                    exampleZh: "我们遇到点小阻碍。"
                )
            ],
            drills: [
                EnglishShadowingDrill(
                    sentence: "We hit a snag with the gateway.",
                    translationZh: "我们在网关上遇到小阻碍。",
                    focusTip: "连读",
                    bestScore: 90,
                    lastScore: 90
                )
            ],
            roleplayTurns: turns
        )
    }

    // MARK: - 1. CoachStateMerger (Pure CRDT & Tombstone Merge)

    @Test("CoachStateMerger resolves weak-word, SRS, and free-session tombstones and enforces caps without I/O")
    func stateMergerTombstonesCapsAndPausedLessons() {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let deletedAt = base.addingTimeInterval(10)
        let revivedAt = base.addingTimeInterval(20)

        let deletedWord = EnglishWeakWordItem(word: "thorough", heardAs: ["through"], missCount: 2, lastMissedAt: base)
        let revivedWordIncoming = EnglishWeakWordItem(word: "schedule", heardAs: ["skedule"], missCount: 4, lastMissedAt: revivedAt)
        let deletedWordIncoming = EnglishWeakWordItem(word: "thorough", heardAs: ["sore"], missCount: 5, lastMissedAt: base)

        let blindspots = (0..<45).map { idx in
            EnglishGrammarBlindspot(
                pattern: "pattern-\(idx)",
                userExample: "example \(idx)",
                nativeFix: "fix \(idx)",
                occurrences: 1,
                updatedAt: base.addingTimeInterval(Double(idx))
            )
        }

        let cardKeptNewer = CoachReviewCard(id: UUID(), language: "en", expression: "follow up on", quote: "q", note: "n", updatedAt: revivedAt)
        let cardDeletedStale = CoachReviewCard(id: UUID(), language: "en", expression: "stale card", quote: "q", note: "n", updatedAt: base)

        let sessionDeleted = CoachPracticeSession(id: UUID(), profile: .init(language: "ja", scene: "Hotel"), isResumable: true, updatedAt: base)
        let sessionKept = CoachPracticeSession(id: UUID(), profile: .init(language: "en", scene: "Cafe"), isResumable: true, updatedAt: revivedAt)

        let sharedTurn = EnglishRoleplayTurn(speaker: .learner, text: "Turn 1")
        let pausedA = makeSampleLesson(id: UUID(), title: "Paused A", turns: [sharedTurn])
        let pausedB = makeSampleLesson(id: pausedA.id, title: "Paused A", turns: [
            sharedTurn,
            .init(speaker: .tutor, text: "Great!")
        ])

        var localMemory = EnglishLearnerMemory(
            weakWords: [deletedWord],
            removedWeakWords: ["thorough": deletedAt, "schedule": deletedAt]
        )
        localMemory.tutorNotes = "old notes"
        localMemory.tutorNotesUpdatedAt = base

        let local = CoachPersistedState(
            hasCompletedOnboarding: false,
            memory: localMemory,
            pausedLessons: [pausedA],
            reviewCards: [cardDeletedStale],
            removedReviewCards: [cardKeptNewer.dedupeKey: deletedAt, cardDeletedStale.dedupeKey: deletedAt],
            freePracticeSessions: [sessionDeleted],
            deletedFreeSessionIDs: [sessionDeleted.id.uuidString: deletedAt]
        )

        var incomingMemory = EnglishLearnerMemory(
            weakWords: [deletedWordIncoming, revivedWordIncoming],
            grammarBlindspots: blindspots
        )
        incomingMemory.tutorNotes = "updated tutor notes"
        incomingMemory.tutorNotesUpdatedAt = revivedAt

        let incoming = CoachPersistedState(
            hasCompletedOnboarding: true,
            profile: EnglishLearnerProfile(difficultyAdjustment: 99),
            memory: incomingMemory,
            pausedLessons: [pausedB],
            reviewCards: [cardKeptNewer, cardDeletedStale],
            freePracticeSessions: [sessionKept, sessionDeleted]
        )

        let merged = CoachStateMerger.merge(local: local, incoming: incoming)

        #expect(merged.hasCompletedOnboarding)
        #expect(merged.profile.difficultyAdjustment == 2)
        #expect(merged.memory.weakWords.map(\.word) == ["schedule"])
        #expect(merged.memory.grammarBlindspots.count == 40)
        #expect(merged.memory.grammarBlindspots.first?.pattern == "pattern-44")
        #expect(merged.memory.tutorNotes == "updated tutor notes")
        #expect(merged.reviewCards.map(\.dedupeKey) == [cardKeptNewer.dedupeKey])
        #expect(merged.freePracticeSessions.map(\.id) == [sessionKept.id])
        #expect(merged.pausedLessons.count == 1)
        #expect(merged.pausedLessons.first?.roleplayTurns.count == 2)
    }

    // MARK: - 2. CoachRuntime & Sub-store Isolation + Load Failure Guard

    @Test("CoachRuntime isolates sub-stores, skips default CloudSync marks for custom URLs, and blocks writes when corrupted")
    func coachRuntimeIsolationAndCorruptionGuard() throws {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("coach-arch-runtime-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let sync = CloudSyncRuntime(defaults: defaults)
        let storeURL = tempDir.appendingPathComponent("custom-coach.json")
        let runtime = CoachRuntime(fileURL: storeURL, cloudSync: sync)

        #expect(runtime.loadFailure == nil)
        #expect(runtime.loadSampleStarterLesson())
        #expect(runtime.lessons.activeLesson != nil)
        #expect(!sync.webDAV.hasLocalChangesPending)
        #expect(!sync.s3.hasLocalChangesPending)

        // Corrupted file sets loadFailure and refuses mutating in-memory state.
        let corruptURL = tempDir.appendingPathComponent("corrupt-coach.json")
        try Data("{corrupt".utf8).write(to: corruptURL)
        let failingRuntime = CoachRuntime(fileURL: corruptURL, cloudSync: sync)
        #expect(failingRuntime.loadFailure != nil)
        #expect(failingRuntime.unreadableFileURL == corruptURL)

        let sample = makeSampleLesson()
        var threwOnSetLesson = false
        do {
            try failingRuntime.setActiveLesson(sample)
        } catch {
            threwOnSetLesson = true
        }
        #expect(threwOnSetLesson)
        #expect(failingRuntime.lessons.activeLesson == nil)

        var threwOnMerge = false
        do {
            try failingRuntime.mergeImported(CoachPersistedState(hasCompletedOnboarding: true))
        } catch {
            threwOnMerge = true
        }
        #expect(threwOnMerge)
        #expect(!failingRuntime.memoryStore.hasCompletedOnboarding)
    }

    // MARK: - 3. ShadowingEvaluator

    @Test("ShadowingEvaluator aligns contractions, Levenshtein fuzzies, low-confidence tokens, and misses")
    func shadowingEvaluatorScoringAndTokens() {
        let summary = ShadowingEvaluator.evaluate(
            expectedSentence: "I'll schedule tomorrow definitely",
            spokenTranscript: "I will skedule tomorrow",
            segmentConfidences: [
                ("I", 0.95),
                ("will", 0.95),
                ("skedule", 0.90),
                ("tomorrow", 0.30)
            ]
        )

        #expect(summary.tokens.count == 4)
        #expect(summary.tokens[0].state == .accurate) // "I" + "will" matches "I'll"
        #expect(summary.tokens[1].state == .fuzzy)    // 1 edit on len >= 4
        #expect(summary.tokens[2].state == .fuzzy)    // confidence < 0.48
        #expect(summary.tokens[3].state == .missed)   // omitted word
        #expect(summary.missedWords == ["definitely"])
        #expect(summary.fuzzyWords == ["schedule", "tomorrow"])
        // (1.0 + 0.65 + 0.65 + 0.0) / 4 * 100 in binary64 = 57.49999999999999 -> 57
        #expect(summary.score == 57)
    }

    // MARK: - 4. CoachTTSAudioCache

    @Test("CoachTTSAudioCache computes deterministic keys, refreshes LRU on read, and evicts oldest entry")
    func ttsAudioCacheDeterminismAndLRUEviction() {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("coach-tts-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let cache = CoachTTSAudioCache(directory: dir)
        let k1 = CoachTTSAudioCache.cacheKey(baseURL: "HTTPS://API.OPENAI.COM/v1 ", model: "TTS-1", voice: "Nova", text: " Hello ")
        let k1Same = CoachTTSAudioCache.cacheKey(baseURL: "https://api.openai.com/v1", model: "tts-1", voice: "nova", text: "Hello")
        let k2 = CoachTTSAudioCache.cacheKey(baseURL: "https://api.openai.com/v1", model: "tts-1", voice: "nova", text: "World")
        let k3 = CoachTTSAudioCache.cacheKey(baseURL: "https://api.openai.com/v1", model: "tts-1", voice: "nova", text: "Third")
        #expect(k1 == k1Same)
        #expect(k1 != k2)

        cache.store(Data([1]), for: k1, maxEntries: 2)
        Thread.sleep(forTimeInterval: 0.02)
        cache.store(Data([2]), for: k2, maxEntries: 2)
        // Reading k1 touches mtime so k2 becomes the oldest entry.
        #expect(cache.cachedAudio(for: k1) == Data([1]))
        Thread.sleep(forTimeInterval: 0.02)
        cache.store(Data([3]), for: k3, maxEntries: 2)

        #expect(cache.cachedAudio(for: k1) == Data([1]))
        #expect(cache.cachedAudio(for: k2) == nil)
        #expect(cache.cachedAudio(for: k3) == Data([3]))
    }

    // MARK: - 5. CoachTutorPrompts & CoachTutorParsers

    @Test("CoachTutorPrompts and CoachTutorParsers handle JSON, fallback summary, review validation, and realtime history")
    func tutorPromptsAndParsers() throws {
        let lessonRaw = """
        <think>reasoning</think>
        ```json
        {
          "title": "Coffee Shop Request",
          "scenarioBrief": "在咖啡馆礼貌换单",
          "tutorGreeting": "What can I get for you?",
          "roleplayMission": "用出目标表达换饮品",
          "chunks": [
            {
              "phrase": "swap it out for",
              "phonetic": "/swɑːp/",
              "meaningZh": "换成",
              "usageTip": "日常口语",
              "chinglishTrap": "change to",
              "nativeExample": "Could I swap it out for oat milk?",
              "exampleZh": "能换成燕麦奶吗？"
            }
          ],
          "drills": [
            {
              "sentence": "Could I swap it out for oat milk?",
              "translationZh": "能换成燕麦奶吗？",
              "focusTip": "连读"
            }
          ]
        }
        ```
        """
        let lesson = try CoachTutorParsers.parseLessonJSON(lessonRaw, dayNumber: 4)
        #expect(lesson.title == "Coffee Shop Request")
        #expect(lesson.dayNumber == 4)
        #expect(lesson.chunks.map(\.phrase) == ["swap it out for"])

        let roleplayFallback = try CoachTutorParsers.parseRoleplayJSON("Sure, happy to help with that!")
        #expect(roleplayFallback.tutorReply == "Sure, happy to help with that!")
        #expect(roleplayFallback.nativeRecast == nil)

        let summaryFallback = CoachTutorParsers.parseJournalSummaryJSON(
            "not valid json",
            lessonTitle: "Coffee Shop",
            fallbackNotes: "keep practicing articles"
        )
        #expect(summaryFallback.tutorSummary.contains("Coffee Shop"))
        #expect(summaryFallback.updatedTutorNotes == "keep practicing articles")

        let turns = [
            EnglishRoleplayTurn(speaker: .learner, text: "I want change to oat milk please"),
            EnglishRoleplayTurn(speaker: .learner, text: "Can I have receipt too"),
            EnglishRoleplayTurn(speaker: .learner, text: "Thanks for the warm coffee"),
            EnglishRoleplayTurn(speaker: .learner, text: "See you next time around")
        ]
        let batchJSON = """
        {
          "summary": "整体不错",
          "cards": [
            { "source": 1, "quote": "not inside text", "expression": "rejected-quote", "note": "n" },
            { "source": 1, "quote": "want change to", "expression": "swap it out for", "note": "用 swap it out for" },
            { "source": 2, "quote": "have receipt", "expression": "get a receipt", "note": "加冠词 a" },
            { "source": 3, "quote": "warm coffee", "expression": "hot coffee", "note": "常用搭配" },
            { "source": 4, "quote": "next time around", "expression": "next time", "note": "更简洁" }
          ]
        }
        """
        let batch = CoachTutorParsers.parseBatchReviewJSON(batchJSON, learnerTurns: turns, language: "en")
        #expect(batch.cards.count == 3)
        #expect(!batch.cards.contains { $0.expression == "rejected-quote" })

        // Realtime instructions omit history when learnerTurnCount == 0, and include turns afterward.
        let initialPayload = CoachTutorPrompts.realtimeRoleplayInstructions(
            isDailyLesson: true,
            activeLesson: lesson,
            freeSession: nil,
            profile: EnglishLearnerProfile(),
            memory: EnglishLearnerMemory(),
            sharedTurns: [EnglishRoleplayTurn(speaker: .tutor, text: "What can I get for you?")]
        )
        #expect(initialPayload.history.isEmpty)

        var practicedLesson = lesson
        practicedLesson.roleplayTurns = [
            EnglishRoleplayTurn(speaker: .tutor, text: "What can I get for you?"),
            EnglishRoleplayTurn(speaker: .learner, text: "Could I swap it out for oat milk?")
        ]
        let continuedPayload = CoachTutorPrompts.realtimeRoleplayInstructions(
            isDailyLesson: true,
            activeLesson: practicedLesson,
            freeSession: nil,
            profile: EnglishLearnerProfile(),
            memory: EnglishLearnerMemory(),
            sharedTurns: practicedLesson.roleplayTurns
        )
        #expect(continuedPayload.history.count == 2)

        var beginner = EnglishLearnerProfile()
        beginner.level = .a1
        let visible = CoachTutorPrompts.beginnerVoiceLines(for: practicedLesson)
        let payload = CoachTutorPrompts.realtimeRoleplayInstructions(
            isDailyLesson: true, activeLesson: practicedLesson, freeSession: nil,
            profile: beginner, memory: EnglishLearnerMemory(), sharedTurns: practicedLesson.roleplayTurns
        )
        #expect(visible.map(\.phrase) == ["swap it out for"])
        #expect(payload.instructions.contains("swap it out for = 换成"))
        #expect(payload.instructions.contains("Never infer pronunciation from transcripts"))
        #expect(payload.instructions.contains("Resume from the last saved exchange"))
        #expect(payload.history.count == 2)
        #expect(CoachTutorPrompts.beginnerVoiceLines(for: nil).isEmpty)
    }

    @Test("An encrypted backup restores an unfinished beginner lesson without replacing local work")
    func beginnerVoiceLessonRestoresAndResumes() throws {
        let folder = try TestStoreDirectory.make()
        let source = CoachRuntime(fileURL: folder.appendingPathComponent("source.json"))
        let target = folder.appendingPathComponent("destination.json")
        let backup = folder.appendingPathComponent("resume.fuguebackup")
        var profile = EnglishLearnerProfile()
        profile.level = .a1
        var memory = EnglishLearnerMemory()
        memory.tutorNotes = "先看文字，再开口"
        memory.tutorNotesUpdatedAt = Date()
        let spoken = EnglishRoleplayTurn(speaker: .learner, text: "I get up in the morning.")
        let incoming = makeSampleLesson(title: "Morning routine", turns: [spoken])
        try source.mergeImported(.init(hasCompletedOnboarding: true, profile: profile, memory: memory, activeLesson: incoming))
        let archive = BackupArchive(formatVersion: BackupArchive.currentFormatVersion, exportedAt: Date(), appVersion: "",
                                    providers: [], presets: [], conversations: [], englishCoach: try source.snapshotForBackup())
        let payload = EncryptedBackupService.FullPayload(archive: archive, providerSecrets: [], tavilyAPIKey: "")
        try FugueV2Packager.writeStreamingArchiveFile(fullPayload: payload, password: "synthetic-test", to: backup)
        let decoded = try FugueV2Packager.readStreamingArchiveFile(at: backup, password: "synthetic-test")
        let saved = try #require(decoded.archive.englishCoach)
        let destination = CoachRuntime(fileURL: target)
        let local = makeSampleLesson(title: "Existing local lesson", turns: [.init(speaker: .learner, text: "Keep this.")])
        try destination.mergeImported(.init(activeLesson: local))
        try destination.mergeImported(saved)
        try destination.mergeImported(saved)
        let reopened = CoachRuntime(fileURL: target)
        #expect(reopened.loadFailure == nil)
        #expect(reopened.profile.level == .a1)
        #expect(reopened.memory.tutorNotes == memory.tutorNotes)
        #expect(reopened.activeLesson?.id == local.id)
        let resumed = try #require(reopened.pausedLessons.first { $0.id == incoming.id })
        #expect(resumed.roleplayTurns.map(\.id) == [spoken.id])
        let next = CoachTutorPrompts.realtimeRoleplayInstructions(
            isDailyLesson: true, activeLesson: resumed, freeSession: nil,
            profile: reopened.profile, memory: reopened.memory, sharedTurns: resumed.roleplayTurns
        )
        #expect(next.history.map(\.text) == [spoken.text])
    }

    // MARK: - 6. CoachRoleplayController

    @Test("CoachRoleplayController falls back without realtime providers, seeds greetings, syncs voice lines, and archives")
    func roleplayControllerLifecycleAndArchive() throws {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("coach-controller-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let coach = CoachRuntime(
            fileURL: tempDir.appendingPathComponent("coach.json"),
            cloudSync: CloudSyncRuntime(defaults: defaults)
        )
        let session = coach.createFreePracticeSession(
            profile: PracticeProfile(language: "ja", scene: "Station"),
            mode: .realtime
        )

        let freeController = CoachRoleplayController(
            target: .freePractice(sessionID: session.id, initialMode: .realtime),
            providers: [],
            coach: coach,
            speech: CoachSpeechRuntime(audioSession: .shared),
            preferences: AppPreferences(defaults: defaults),
            voice: LiveVoiceRuntime(),
            consent: AIConsentGate(defaults: defaults)
        )
        freeController.handleAppear()
        #expect(freeController.mode == .turnBased)
        #expect(freeController.sharedTurns.first?.speaker == .tutor)

        // Daily lesson controller: canSendTurn, beginTurnBasedReply -> pendingTurn, voice flush, archive.
        let lesson = makeSampleLesson(turns: [
            EnglishRoleplayTurn(speaker: .tutor, text: "How is the rollout going?")
        ])
        try coach.setActiveLesson(lesson)

        var archivedCallbackFired = false
        let dailyController = CoachRoleplayController(
            target: .dailyEnglishLesson(initialMode: .realtime),
            providers: [],
            coach: coach,
            speech: CoachSpeechRuntime(audioSession: .shared),
            preferences: AppPreferences(defaults: defaults),
            voice: LiveVoiceRuntime(),
            consent: AIConsentGate(defaults: defaults),
            onFinishAndArchive: { archivedCallbackFired = true }
        )

        #expect(!dailyController.canSendTurn)
        dailyController.draftInput = "We hit a snag."
        #expect(dailyController.canSendTurn)

        _ = try coach.beginTurnBasedReply(sessionID: lesson.id, text: "We hit a snag.")
        #expect(dailyController.pendingTurn != nil)
        #expect(!dailyController.canSendTurn)

        try dailyController.voice.transcript.transcribe(
            item: "turn-1",
            role: .user,
            text: "We will follow up soon.",
            replaceIfExisting: true,
            final: true
        )
        dailyController.flushVoiceLines(ending: true)
        #expect(coach.activeLesson?.roleplayTurns.contains { $0.text == "We will follow up soon." } == true)

        var dismissed = false
        dailyController.archivePractice(summary: "Great sync practice!", updatedNotes: "Fluent", onDismiss: { dismissed = true })
        #expect(dismissed)
        #expect(archivedCallbackFired)
        #expect(coach.journalEntries.first?.tutorSummary == "Great sync practice!")
    }
}
