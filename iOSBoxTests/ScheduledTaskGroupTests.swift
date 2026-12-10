import AppIntents
import Network
import SwiftData
import XCTest
@testable import iOSBox

@MainActor final class ScheduledTaskGroupTests: XCTestCase {
    private func store() throws -> ModelContainer {
        let schema = Schema([ScheduledTaskGroup.self, ScheduledGroupRun.self, ScheduledStepResult.self])
        return try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true))
    }

    private func fixture(in context: ModelContext) throws -> (ScheduledTaskGroup, UserDefaults) {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        AppCompliance.setAcceptedAIDisclosure(true, defaults: defaults)
        let prompts = ["morning", "evening", "review"].map {
            ScheduledPrompt(title: $0, input: $0, modelID: "fixture", recipientFingerprint: "approved")
        }
        let group = try ScheduledTaskGroup(name: "fixture", prompts: prompts, consentRevision: AppCompliance.consentRevision(defaults: defaults))
        context.insert(group)
        try context.save()
        return (group, defaults)
    }

    func testFailureDoesNotDiscardOrSkipIndependentResultsAndOverlapIsRejected() async throws {
        let db = try store()
        let ctx = db.mainContext
        let (group, defaults) = try fixture(in: ctx)
        let runner = ScheduledGroupRunner()
        let progress = Progress(totalUnitCount: 0)
        var inputs = [String]()
        do {
            try await runner.run(group, in: ctx, defaults: defaults, progress: progress) { prompt, check in
                try check()
                inputs.append(prompt.input)
                if inputs.count == 1 {
                    do {
                        try await runner.run(group, in: ctx, defaults: defaults) { _, _ in XCTFail(); return "" }
                        XCTFail("Overlapping runs must be refused")
                    } catch ScheduledGroupError.busy {}
                }
                if prompt.input == "evening" { throw URLError(.notConnectedToInternet) }
                return prompt.input + "!"
            }
            XCTFail("A partial batch must report an error")
        } catch ScheduledGroupError.incomplete {}
        XCTAssertEqual(inputs, ["morning", "evening", "review"])
        XCTAssertEqual(progress.completedUnitCount, 3)
        XCTAssertEqual(progress.totalUnitCount, 3)
        let reloaded = ModelContext(db)
        let run = try XCTUnwrap(ScheduledGroupStorage.group(group.id, in: reloaded).runs.first)
        let steps = run.steps.sorted { $0.position < $1.position }
        XCTAssertTrue(run.finished)
        XCTAssertEqual(steps.map(\.state), [.succeeded, .failed, .succeeded])
        XCTAssertEqual(steps.first?.output, "morning!")
        XCTAssertEqual(steps.last?.output, "review!")
    }

    func testColdResumeSkipsCompletedAndPossiblySentSteps() async throws {
        let db = try store()
        let (group, defaults) = try fixture(in: db.mainContext)
        let old = ScheduledGroupRun(group: group)
        db.mainContext.insert(old)
        for (index, item) in try group.prompts().enumerated() {
            let step = ScheduledStepResult(title: item.title, position: index, run: old)
            if index == 0 { step.state = .succeeded; step.output = "saved" }
            if index == 1 { step.state = .running }
            db.mainContext.insert(step)
        }
        try db.mainContext.save()
        let newContext = ModelContext(db)
        let fresh = try ScheduledGroupStorage.group(group.id, in: newContext)
        var sent = [String]()
        do {
            try await ScheduledGroupRunner().run(fresh, in: newContext, defaults: defaults) { prompt, _ in
                sent.append(prompt.input)
                return "new"
            }
            XCTFail()
        } catch ScheduledGroupError.incomplete {}
        XCTAssertEqual(sent, ["review"])
        XCTAssertEqual(fresh.runs.count, 1)
        let steps = try XCTUnwrap(fresh.runs.first).steps.sorted { $0.position < $1.position }
        XCTAssertEqual(steps.map(\.state), [.succeeded, .interrupted, .succeeded])
        XCTAssertEqual(steps.first?.output, "saved")
    }

    func testPausedAndRevokedGrantsCannotSend() async throws {
        let db = try store()
        let ctx = db.mainContext
        let (group, defaults) = try fixture(in: ctx)
        let runner = ScheduledGroupRunner()
        group.enabled = false
        do {
            try await runner.run(group, in: ctx, defaults: defaults) { _, _ in XCTFail(); return "" }
            XCTFail()
        } catch ScheduledGroupError.authorization {}
        group.enabled = true
        AppCompliance.setAcceptedAIDisclosure(false, defaults: defaults)
        AppCompliance.setAcceptedAIDisclosure(true, defaults: defaults)
        do {
            try await runner.run(group, in: ctx, defaults: defaults) { _, _ in XCTFail(); return "" }
            XCTFail()
        } catch ScheduledGroupError.authorization {}
        XCTAssertTrue(group.runs.isEmpty)
        group.consentRevision = AppCompliance.consentRevision(defaults: defaults)
        var attempts = 0
        do {
            try await runner.run(group, in: ctx, defaults: defaults) { _, check in
                attempts += 1
                group.revision = UUID()
                XCTAssertThrowsError(try check())
                throw ScheduledGroupError.authorization
            }
            XCTFail()
        } catch ScheduledGroupError.authorization {}
        XCTAssertEqual(attempts, 1)
    }

    func testColdProviderStoreReopensCurrentDatabaseAndRejectsMissingStore() throws {
        let folder = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let schema = Schema(versionedSchema: CurrentSchema.self)
        let config = ModelConfiguration(schema: schema, url: folder.appending(path: "db.store"), cloudKitDatabase: .none)
        XCTAssertThrowsError(try ScheduledGroupStorage.openCurrentProviderStore(schema: schema, config: config))
        XCTAssertFalse(FileManager.default.fileExists(atPath: config.url.path))
        let id = UUID()
        try autoreleasepool {
            let db = try ModelContainer(for: schema, configurations: config)
            db.mainContext.insert(ProviderConfig(id: id, name: "existing", protocolType: .openAICompatible, baseURL: "http://localhost/v1"))
            try db.mainContext.save()
        }
        let opened = try ScheduledGroupStorage.openCurrentProviderStore(schema: schema, config: config)
        XCTAssertEqual(try opened.mainContext.fetch(FetchDescriptor<ProviderConfig>()).map(\.id), [id])
    }

    func testShortcutRunsTwoApprovedPromptsThroughLoopbackAndRejectsRecipientChange() async throws {
        let ready = expectation(description: "Local model ready")
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let server = try NWListener(using: params)
        let queue = DispatchQueue(label: "ScheduledTaskGroupTests.HTTP")
        server.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        server.newConnectionHandler = { connection in
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { _, _, _, _ in
                let body = "data: {\"choices\":[{\"delta\":{\"content\":\"saved answer\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n"
                let header = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n"
                connection.send(content: Data((header + body).utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        server.start(queue: queue)
        defer { server.cancel() }
        await fulfillment(of: [ready], timeout: 5)
        let port = try XCTUnwrap(server.port).rawValue
        let providerContext = try ScheduledGroupStorage.providerContainer().mainContext
        var spec = ModelSpec(id: "fixture")
        spec.catalogStatus = .manual
        let provider = ProviderConfig(name: "fixture", protocolType: .openAICompatible, baseURL: "http://127.0.0.1:\(port)/v1", models: [spec])
        providerContext.insert(provider)
        try providerContext.save()
        defer {
            let providerID = provider.id
            let records = FetchDescriptor<RequestRecord>(predicate: #Predicate { $0.providerID == providerID })
            for record in (try? providerContext.fetch(records)) ?? [] { providerContext.delete(record) }
            providerContext.delete(provider)
            try? providerContext.save()
        }
        let model = TaskModel(provider: provider, spec: spec)
        let prompts = ["first", "second"].map {
            ScheduledPrompt(title: $0, input: $0, modelID: model.id, recipientFingerprint: AutomaticAIRecipientPlan.Entry.connectionIdentity(for: provider))
        }
        let prior = AppCompliance.consentDefaults.object(forKey: AppCompliance.consentKey)
        AppCompliance.setAcceptedAIDisclosure(true)
        defer {
            if let prior { AppCompliance.consentDefaults.set(prior, forKey: AppCompliance.consentKey) }
            else { AppCompliance.consentDefaults.removeObject(forKey: AppCompliance.consentKey) }
        }
        let group = try ScheduledTaskGroup(name: "Shortcut test", prompts: prompts, consentRevision: AppCompliance.consentRevision())
        let context = try ScheduledGroupStorage.container().mainContext
        context.insert(group)
        try context.save()
        defer { context.delete(group); try? context.save() }
        let entities = try await ScheduledGroupQuery().entities(for: [group.id])
        let intent = RunScheduledGroupIntent()
        intent.group = try XCTUnwrap(entities.first)
        XCTAssertEqual(RunScheduledGroupIntent.authenticationPolicy, .alwaysAllowed)
        _ = try await intent.perform()
        let steps = try XCTUnwrap(group.runs.first).steps
        XCTAssertEqual(steps.count, 2)
        XCTAssertTrue(steps.allSatisfy { $0.state == .succeeded && $0.output == "saved answer" })
        provider.baseURL += "/changed"
        try providerContext.save()
        do { _ = try await intent.perform(); XCTFail() } catch ScheduledGroupError.incomplete {}
        XCTAssertEqual(group.runs.count, 2)
        XCTAssertEqual(group.runs.flatMap(\.steps).filter { $0.state == .failed }.count, 2)
    }
}
