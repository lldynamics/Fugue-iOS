import XCTest
import FugueCore
@testable import iOSBox

@MainActor
final class RepairBatch2Tests: XCTestCase {
    func testBackgroundInvalidatesPendingUnlockEvenAfterReturn() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = AppPreferences(defaults: defaults)
        prefs.appLockEnabled = true
        let lock = AppLockController()
        lock.handleLaunch(preferences: prefs)
        let result = await lock.authenticate { _ in
            lock.handleScenePhaseChange(.background, preferences: prefs, autoAuthenticate: false)
            lock.handleScenePhaseChange(.active, preferences: prefs, autoAuthenticate: false)
            return true
        }
        XCTAssertFalse(result)
        XCTAssertTrue(lock.isLocked)
        XCTAssertTrue(lock.isPrivacyShieldVisible)
        let disable = await lock.setLockEnabled(false, preferences: prefs) { _ in
            lock.handleScenePhaseChange(.background, preferences: prefs, autoAuthenticate: false)
            return true
        }
        XCTAssertFalse(disable)
        XCTAssertTrue(prefs.appLockEnabled)
        XCTAssertTrue(lock.isPrivacyShieldVisible)
        lock.handleScenePhaseChange(.active, preferences: prefs, autoAuthenticate: false)
        let fresh = await lock.authenticate { _ in true }
        XCTAssertTrue(fresh)
    }

    func testEndpointEditsRevokeTokensEvenForNewServersAndRepeatedChanges() {
        let a = "https://a.example.com"
        let b = "https://b.example.com"
        XCTAssertEqual(MCPEndpointEdit.token(afterChanging: "", to: a, current: "one"), "")
        XCTAssertEqual(MCPEndpointEdit.token(afterChanging: a, to: b, current: "two"), "")
        XCTAssertEqual(MCPEndpointEdit.token(afterChanging: b, to: a, current: "three"), "")
        XCTAssertEqual(MCPEndpointEdit.token(afterChanging: a, to: a + " ", current: "one"), "one")
    }

    func testStructuredAndTruncatedSummariesNeverPersistCredentialValues() {
        let raw = #"{"password":"fixture","nested":[{"x-api-key":"fixture","client_secret":"fixture"}]}"#
        let record = ToolCallRecord(id: "fixture-id", name: "tool", argumentsSummary: raw,
                                    resultSummary: String(raw.prefix(20)), succeeded: false)
        let clean = record.sanitizedForPersistence()
        XCTAssertFalse(clean.argumentsSummary.contains("fixture"))
        XCTAssertFalse(clean.resultSummary.contains("fixture"))
        XCTAssertFalse(ToolCallPayloadSanitizer.sanitizeError(raw)?.contains("fixture") ?? true)
        XCTAssertTrue(clean.argumentsSummary.contains("nested"))
    }
}
