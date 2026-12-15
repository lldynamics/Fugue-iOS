import AppIntents
import Network
import SwiftData
import XCTest
@testable import iOSBox
import FugueCore
import FugueLLM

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

    func testScheduledNativeSearchRequiresOfficialEndpointAndGrounding() throws {
        let direct = ProviderConfig(name: "official", protocolType: .openAIResponses, baseURL: "https://api.openai.com/v1")
        let relay = ProviderConfig(name: "relay", protocolType: .openAIResponses, baseURL: "https://relay.example.org/v1")
        let compatible = ProviderConfig(name: "compatible", protocolType: .openAICompatible, baseURL: "https://api.openai.com/v1")
        XCTAssertTrue(ScheduledNativeSearch.isEligible(direct))
        XCTAssertFalse(ScheduledNativeSearch.isEligible(relay))
        XCTAssertFalse(ScheduledNativeSearch.isEligible(compatible))
        XCTAssertNil(ScheduledNativeSearch.trustedSource("http://www.example.org/current"))
        XCTAssertNil(ScheduledNativeSearch.trustedSource("https://127.0.0.1/private"))
        XCTAssertNil(ScheduledNativeSearch.trustedSource("https://name:pass@example.org/private"))
        let source = try XCTUnwrap(ScheduledNativeSearch.trustedSource("https://www.example.org/market?(latest)"))
        var output = ModelTaskOutput(text: "Synthetic answer")
        XCTAssertThrowsError(try ScheduledNativeSearch.render(output)) { error in
            guard case ScheduledGroupError.noGrounding = error else { return XCTFail("Unexpected error: \(error)") }
        }
        output.groundingSources = [source]
        let result = try ScheduledNativeSearch.render(output)
        XCTAssertTrue(result.contains("Synthetic answer"))
        XCTAssertTrue(result.contains("](<" + source.absoluteString + ">)"))
    }

    func testConversationTaskWritesOnlyToItsAuthorizedChatAndDoesNotResendAfterDeliveryFailure() async throws {
        let groups = try store()
        let schema = Schema(versionedSchema: CurrentSchema.self)
        let chats = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true))
        let context = chats.mainContext
        let destination = Conversation(title: "Authorized conversation")
        let other = Conversation(title: "Unrelated conversation")
        context.insert(destination)
        context.insert(other)
        let previous = ChatMessage(role: .assistant, content: "Existing branch", isStreaming: true)
        context.insert(previous)
        previous.conversation = destination
        if !destination.messages.contains(where: { $0.id == previous.id }) { destination.messages.append(previous) }
        previous.parentMessageID = ConversationTree.virtualRootID
        destination.activeLeafMessageID = previous.id
        try context.save()

        let (group, defaults) = try fixture(in: groups.mainContext)
        let task = ScheduledPrompt(title: "Check fixture", input: "Use only this text", modelID: "fixture",
                                   recipientFingerprint: "approved", destinationConversationID: destination.id)
        group.promptsData = try JSONEncoder().encode([task])
        try groups.mainContext.save()
        let runner = ScheduledGroupRunner()
        var sends = 0
        do {
            try await runner.run(group, in: groups.mainContext, defaults: defaults, providerContext: context) { prompt, _ in
                sends += 1
                XCTAssertEqual(prompt.input, task.input)
                return "Synthetic result"
            }
            XCTFail("A streaming conversation should delay delivery")
        } catch ScheduledGroupError.readOnlyDestination {}
        XCTAssertEqual(sends, 1)
        XCTAssertEqual(group.runs.first?.steps.first?.state, .succeeded)
        XCTAssertEqual(group.runs.first?.steps.first?.deliveryState, .pending)
        XCTAssertEqual(group.runs.first?.finished, false)

        let revisionBeforeRename = group.revision
        group.pause()
        XCTAssertFalse(try group.applyApprovedEdit(name: "Renamed fixture", prompts: [task],
                                                  consentRevision: group.consentRevision))
        XCTAssertFalse(group.enabled)
        XCTAssertEqual(group.revision, revisionBeforeRename)
        try groups.mainContext.save()
        try group.resume(defaults: defaults)
        try groups.mainContext.save()

        previous.isStreaming = false
        try context.save()
        try await runner.run(group, in: groups.mainContext, defaults: defaults, providerContext: context) { _, _ in
            sends += 1
            XCTFail("Retry must only deliver the already saved output")
            return ""
        }

        let readback = ModelContext(chats)
        let chatsAfter = try readback.fetch(FetchDescriptor<Conversation>())
        let restored = try XCTUnwrap(chatsAfter.first { $0.id == destination.id })
        let unrelated = try XCTUnwrap(chatsAfter.first { $0.id == other.id })
        XCTAssertTrue(unrelated.messages.isEmpty)
        let result = try XCTUnwrap(ConversationTree.activeMessages(in: restored).last)
        XCTAssertTrue(result.content.contains("Synthetic result"))
        XCTAssertEqual(result.parentMessageID, previous.id)
        XCTAssertEqual(sends, 1)
        XCTAssertEqual(group.runs.first?.finished, true)
        XCTAssertEqual(group.runs.first?.steps.first?.deliveryState, .written)
        let reloadedSteps = try ModelContext(groups).fetch(FetchDescriptor<ScheduledStepResult>())
        XCTAssertEqual(reloadedSteps.first?.deliveryState, .written)
    }

    func testPausedEditDoesNotReenableAndOldRunCannotUseChangedPrompt() async throws {
        let db = try store()
        let context = db.mainContext
        let (group, defaults) = try fixture(in: context)
        let oldRevision = group.revision
        group.pause()
        var prompts = try group.prompts()
        prompts[0].input = "Changed fixture"
        XCTAssertTrue(try group.applyApprovedEdit(name: group.name, prompts: prompts,
                                                 consentRevision: group.consentRevision))
        XCTAssertFalse(group.enabled)
        XCTAssertNotEqual(group.revision, oldRevision)
        try context.save()
        AppCompliance.setAcceptedAIDisclosure(false, defaults: defaults)
        XCTAssertThrowsError(try group.resume(defaults: defaults))
        XCTAssertFalse(group.enabled)
        AppCompliance.setAcceptedAIDisclosure(true, defaults: defaults)
        // A newly reviewed grant is required if consent was revoked.
        _ = try group.applyApprovedEdit(name: group.name, prompts: prompts,
                                       consentRevision: AppCompliance.consentRevision(defaults: defaults))
        try group.resume(defaults: defaults)
        try context.save()
        let runner = ScheduledGroupRunner()
        do {
            try await runner.run(group, in: context, defaults: defaults) { _, check in
                group.pause()
                try group.resume(defaults: defaults)
                try context.save()
                try check()
                XCTFail("An old active invocation must not regain authorization")
                return "Unexpected"
            }
            XCTFail("The invalidated invocation must stop")
        } catch ScheduledGroupError.authorization {}
    }

    func testGeneratedResultPersistsWhenOriginalDestinationDisappears() async throws {
        let groups = try store()
        let schema = Schema(versionedSchema: CurrentSchema.self)
        let chats = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true))
        let context = chats.mainContext
        let destination = Conversation(title: "Fixture original")
        let unrelated = Conversation(title: "Fixture unrelated")
        context.insert(destination)
        context.insert(unrelated)
        try context.save()
        let (group, defaults) = try fixture(in: groups.mainContext)
        group.promptsData = try JSONEncoder().encode([
            ScheduledPrompt(title: "Check fixture", input: "Prompt only", modelID: "fixture",
                            recipientFingerprint: "approved", destinationConversationID: destination.id)
        ])
        try groups.mainContext.save()
        do {
            try await ScheduledGroupRunner().run(group, in: groups.mainContext, defaults: defaults, providerContext: context) { _, _ in
                context.delete(destination)
                try context.save()
                return "Generated fixture"
            }
            XCTFail("A missing destination must not look delivered")
        } catch ScheduledGroupError.missingDestination {}
        let reloaded = ModelContext(groups)
        let step = try XCTUnwrap(try reloaded.fetch(FetchDescriptor<ScheduledStepResult>()).first)
        XCTAssertEqual(step.state, .succeeded)
        XCTAssertEqual(step.deliveryState, .missing)
        XCTAssertEqual(step.output, "Generated fixture")
        XCTAssertEqual(step.run?.finished, true)
        let remaining = try ModelContext(chats).fetch(FetchDescriptor<Conversation>())
        XCTAssertEqual(remaining.count, 1)
        XCTAssertTrue(remaining.first?.messages.isEmpty == true)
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
        XCTAssertEqual(steps[1].output, ScheduledFailureReason.connectivity.rawValue)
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
        try ctx.save() // A Shortcut may only use the committed authorization.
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
