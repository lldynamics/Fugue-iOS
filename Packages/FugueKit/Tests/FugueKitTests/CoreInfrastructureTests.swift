import Foundation
import FugueCore
import Testing

@Suite("Core Infrastructure Persistence & Diagnostics Tests")
struct CoreInfrastructureTests {
    @Test("BackgroundFilePersistenceQueue coalesces writes and serves linearizable reads immediately")
    func backgroundFilePersistenceLinearizability() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("bg-persist-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("state.json")

        let writer = BackgroundFilePersistenceQueue(label: "test.bg-persist.\(UUID().uuidString)")
        for step in 1...10 {
            writer.enqueueWrite(Data("v\(step)".utf8), to: file)
        }

        // Immediate read observes latest enqueued snapshot even before flush completes.
        let immediate = try writer.readData(from: file)
        #expect(String(decoding: immediate, as: UTF8.self) == "v10")

        // After flush, on-disk contents match latest snapshot atomically.
        writer.flush()
        let onDisk = try Data(contentsOf: file)
        #expect(String(decoding: onDisk, as: UTF8.self) == "v10")
    }

    @Test("DiagnosticLogExporter formats redacted header cleanly and KeychainService.clearCache is safe")
    func diagnosticExportAndKeychainClearCache() throws {
        KeychainService.shared.clearCache()
        let text = try DiagnosticLogExporter.collectRedactedText(lastHours: 1, appVersion: "1.0 (test)")
        #expect(text.contains("# Fugue Redacted Diagnostics"))
        #expect(text.contains("# AppVersion: 1.0 (test)"))
        #expect(text.contains("# Subsystem: \(FugueLog.subsystem)"))
    }

    @Test("ZIPArchivePreflight validates minimal empty ZIP and rejects malformed archives in FugueCore")
    func zipArchivePreflightInFugueCore() throws {
        // Minimal valid 22-byte End of Central Directory record (0 entries).
        let emptyZip = Data([
            0x50, 0x4b, 0x05, 0x06,
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00
        ])
        #expect(try ZIPArchivePreflight.validate(emptyZip) == 0)
        #expect(throws: (any Error).self) {
            try ZIPArchivePreflight.validate(Data("not-a-zip".utf8))
        }
    }
}
