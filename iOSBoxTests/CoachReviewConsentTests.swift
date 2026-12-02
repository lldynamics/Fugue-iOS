import SwiftData
import XCTest
@testable import iOSBox

@MainActor
final class CoachReviewConsentTests: XCTestCase {
    private func account(_ name: String, _ url: String, protocolType: APIProtocolType = .openAICompatible) -> ProviderConfig {
        ProviderConfig(name: name, protocolType: protocolType, baseURL: url, models: [ModelSpec(id: "tutor")])
    }

    private func tutor(_ account: ProviderConfig) -> EnglishTutorLLMService.TutorTarget {
        let spec = account.models[0]
        return (account.makeTarget(for: spec), account, spec)
    }

    func testReviewUsesTextAccountAndSeparateJournalScope() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        AppCompliance.setAcceptedAIDisclosure(true, defaults: defaults)
        let gate = AIConsentGate(defaults: defaults)
        let voice = account("Voice account", "https://api.openai.com/v1", protocolType: .openAIResponses)
        let review = account("Review account", "https://review.example.net/v1")
        let destination = try XCTUnwrap(CoachReviewDestination { self.tutor(review) })
        var started = false
        CoachReviewDestination.authorizeCall(gate: gate, provider: voice, modelID: "voice", review: destination,
                                             includesJournal: false, isCurrent: { true }) { started = true }
        let sheet = try XCTUnwrap(gate.pending)
        XCTAssertFalse(started)
        XCTAssertTrue(sheet.recipients.contains("Voice account · voice (api.openai.com)"))
        XCTAssertTrue(sheet.recipients.contains(LiveVoiceSession.practiceTranscriptionModel))
        XCTAssertTrue(sheet.recipients.contains("Review account · tutor (review.example.net)"))
        let microphone = LiveVoiceSession.microphoneApproval(provider: voice, model: "voice", coaching: true)
        XCTAssertEqual(sheet.automaticScopes, [destination.entry(.practiceReview).scope, microphone.scope])
        XCTAssertTrue(sheet.automaticRecipients.contains(where: { $0.contains("review.example.net") }))
        XCTAssertThrowsError(try destination.validate(.practiceReview, defaults: defaults))
        gate.approve(sheet.id)
        XCTAssertTrue(started)
        XCTAssertNoThrow(try destination.validate(.practiceReview, defaults: defaults))
        XCTAssertThrowsError(try destination.validate(.lessonJournal, defaults: defaults))
    }

    func testReviewRequestUsesOnlyUnannotatedCompletedLearnerTurns() {
        let valid = (0..<25).map { EnglishRoleplayTurn(speaker: .learner, text: "Sentence \($0)") }
        let ignored: [EnglishRoleplayTurn] = [
            .init(speaker: .tutor, text: "Tutor prompt"),
            .init(speaker: .learner, text: "  "),
            .init(speaker: .learner, text: "unfinished", interrupted: true),
            .init(speaker: .learner, text: "already corrected", grammarCorrection: "correction"),
            .init(speaker: .learner, text: "already recast", nativeRecast: "recast")
        ]
        XCTAssertEqual(EnglishTutorLLMService.turnsAwaitingReview(in: valid + ignored), Array(valid.suffix(24)))
    }

    func testSameAccountStillSeparatesAudioAndJournalConsentAndSupportsTranscriptOnly() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let voice = account("Shared account", "https://api.openai.com/v1", protocolType: .openAIResponses)
        let destination = try XCTUnwrap(CoachReviewDestination { self.tutor(voice) })
        let gate = AIConsentGate(defaults: defaults)
        CoachReviewDestination.authorizeCall(gate: gate, provider: voice, modelID: "voice", review: nil,
                                             includesJournal: true, isCurrent: { true }) {}
        let audioOnly = try XCTUnwrap(gate.pending)
        let microphone = LiveVoiceSession.microphoneApproval(provider: voice, model: "voice", coaching: true)
        XCTAssertEqual(audioOnly.automaticScopes, [microphone.scope])
        XCTAssertFalse(audioOnly.recipients.contains(" · tutor "))
        gate.approve(audioOnly.id)
        XCTAssertThrowsError(try destination.validate(.practiceReview, defaults: defaults))
        CoachReviewDestination.authorizeCall(gate: gate, provider: voice, modelID: "voice", review: destination,
                                             includesJournal: true, isCurrent: { true }) {}
        let daily = try XCTUnwrap(gate.pending)
        XCTAssertEqual(daily.automaticScopes, [destination.entry(.practiceReview).scope, destination.entry(.lessonJournal).scope, microphone.scope])
        gate.approve(daily.id)
        XCTAssertNoThrow(try destination.validate(.practiceReview, defaults: defaults))
        XCTAssertNoThrow(try destination.validate(.lessonJournal, defaults: defaults))
        var resumed = false
        CoachReviewDestination.authorizeCall(gate: gate, provider: voice, modelID: "voice", review: destination,
                                             includesJournal: true, forceConfirmation: true, isCurrent: { true }) { resumed = true }
        XCTAssertFalse(resumed)
        gate.approve(try XCTUnwrap(gate.pending).id)
        XCTAssertTrue(resumed)
        AppCompliance.setAcceptedAIDisclosure(false, defaults: defaults)
        XCTAssertThrowsError(try destination.validate(.lessonJournal, defaults: defaults))
    }

    func testReviewDestinationChangedWhilePendingOrAfterApprovalCannotSend() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = account("First", "https://review.example.net/v1")
        let other = account("Second", "https://review.example.net/v1")
        var selected = first
        let destination = try XCTUnwrap(CoachReviewDestination { self.tutor(selected) })
        let gate = AIConsentGate(defaults: defaults)
        var started = false
        CoachReviewDestination.authorizeCall(gate: gate, provider: first, modelID: "voice", review: destination,
                                             includesJournal: true, isCurrent: { true }) { started = true }
        let pending = try XCTUnwrap(gate.pending)
        selected = other
        gate.approve(pending.id)
        XCTAssertFalse(started)
        XCTAssertTrue(gate.requestChanged)
        XCTAssertThrowsError(try destination.validate(.practiceReview, defaults: defaults))

        selected = first
        AppCompliance.setAcceptedAIDisclosure(true, defaults: defaults)
        AppCompliance.acceptAutomaticRecipients(pending.automaticScopes, defaults: defaults)
        XCTAssertNoThrow(try destination.validate(.lessonJournal, defaults: defaults))
        first.baseURL = "https://review.example.net/another-backend"
        XCTAssertThrowsError(try destination.validate(.practiceReview, defaults: defaults))
        let changed = try XCTUnwrap(CoachReviewDestination { self.tutor(selected) })
        XCTAssertNotEqual(destination.entry(.lessonJournal).scope, changed.entry(.lessonJournal).scope)
        XCTAssertThrowsError(try changed.validate(.lessonJournal, defaults: defaults))

        first.baseURL = "https://review.example.net/v1"
        first.models = [ModelSpec(id: "different-model")]
        XCTAssertThrowsError(try destination.validate(.practiceReview, defaults: defaults))
    }

    func testBothServiceRequestsStopBeforeSendingWhenDisclosedEndpointChanges() async throws {
        let schema = Schema(versionedSchema: CurrentSchema.self)
        let db = try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let provider = account("Text coach", "http://127.0.0.1:1/v1")
        db.mainContext.insert(provider)
        try db.mainContext.save()
        let destination = try XCTUnwrap(CoachReviewDestination { self.tutor(provider) })
        provider.baseURL = "http://127.0.0.1:1/changed"
        let turns: [EnglishRoleplayTurn] = [.init(speaker: .learner, text: "A learner sentence")]
        do {
            _ = try await EnglishTutorLLMService.reviewRealtimeTurns(
                language: "en", level: .b1, sceneTitle: "Bookshop", turns: turns, destination: destination, context: db.mainContext)
            XCTFail("Review sent to a changed backend")
        } catch {
            XCTAssertTrue(error is AppCompliance.RequestChanged, String(describing: error))
        }
        let lesson = EnglishDailyLesson(dateKey: "2026-12-01", dayNumber: 1, title: "Bookshop", scenarioBrief: "",
                                        tutorGreeting: "", roleplayMission: "", chunks: [], drills: [], roleplayTurns: turns)
        do {
            _ = try await EnglishTutorLLMService.summarizeLessonForJournal(
                lesson: lesson, profile: .init(), memory: .init(), destination: destination, context: db.mainContext)
            XCTFail("Journal sent to a changed backend")
        } catch {
            XCTAssertTrue(error is AppCompliance.RequestChanged, String(describing: error))
        }
        XCTAssertEqual(try db.mainContext.fetchCount(FetchDescriptor<RequestRecord>()), 0)
    }
}
