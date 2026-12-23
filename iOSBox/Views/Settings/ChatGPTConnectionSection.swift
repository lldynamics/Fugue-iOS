import SwiftUI
import SwiftData
import FugueCore

struct ChatGPTConnectionSection: View {
    var provider: ProviderConfig? = nil
    var onConnected: ((ProviderConfig, ResolvedModelTarget) -> Void)? = nil
    @Environment(\.modelContext) private var context
    @State private var operation: Task<Void, Never>?
    @State private var message: String?

    var body: some View {
        Section {
            if let provider, let saved = ChatGPTPlanSession.load(provider.credentialID), let email = saved.email {
                Text(verbatim: email).foregroundStyle(.secondary)
            }
            if ChatGPTPlan.isEnabled {
                Button {
                    run { try await connect() }
                } label: {
                    Text("使用 ChatGPT 继续", tableName: "ChatGPTConnection")
                }
                .accessibilityIdentifier("settings.connectChatGPT")
                if let provider, provider.hasAuthentication {
                    Button {
                        run {
                            let id = provider.credentialID
                            let models = try await ChatGPTPlan.catalog(for: id)
                            try Task.checkCancellation()
                            guard provider.modelContext != nil, provider.hasAuthentication else { throw ChatGPTPlanError.expired }
                            let oldModels = provider.models
                            let selection = provider.enabledModels.first { saved in models.contains { $0.id == saved.id } }?.id ?? models.first?.id
                            provider.models = ProviderModelCatalog.merging(models, with: oldModels, choosing: selection)
                            do { try context.save() } catch { provider.models = oldModels; throw error }
                        }
                    } label: { Text("刷新订阅模型", tableName: "ChatGPTConnection") }
                }
            }
            if let provider, let saved = ChatGPTPlanSession.load(provider.credentialID), !saved.refreshToken.isEmpty {
                Button(role: .destructive) {
                    run { try await disconnect(provider) }
                } label: { Text("断开 ChatGPT 连接", tableName: "ChatGPTConnection") }
            }
            if operation != nil { ProgressView() }
            if let message { Text(verbatim: message).font(.footnote).foregroundStyle(.secondary) }
            if provider != nil {
                Link(destination: URL(string: "https://chatgpt.com/settings/usage")!) {
                    Text("在 ChatGPT 管理额度", tableName: "ChatGPTConnection")
                }
            }
        } header: { Text(verbatim: "ChatGPT") } footer: {
            if ChatGPTPlan.isEnabled {
                Text("使用自己账号的订阅额度。对话由此设备直接发送给 OpenAI。", tableName: "ChatGPTConnection")
            } else {
                Text("此版本未开放 ChatGPT 套餐接入，可改用 API 密钥。", tableName: "ChatGPTConnection")
            }
        }
        .disabled(operation != nil)
        .onDisappear { operation?.cancel() }
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard operation == nil else { return }
        message = nil
        operation = Task { @MainActor in
            defer { operation = nil }
            do { try await action() }
            catch is CancellationError { }
            catch { if !Task.isCancelled { message = error.localizedDescription } }
        }
    }

    @MainActor private func connect() async throws {
        let previous = provider.flatMap { ChatGPTPlanSession.load($0.credentialID) }
        var session = try await ChatGPTAuthorization().signIn(previous: previous)
        let catalog = try await ChatGPTPlan.catalog(accessToken: session.accessToken)
        try Task.checkCancellation()
        let account = provider ?? ProviderConfig(name: "ChatGPT (" + String(session.clientID.suffix(6)) + ")",
                                                protocolType: .openAIResponses, baseURL: ChatGPTPlan.resource,
                                                iconSymbol: "bubble.left.and.bubble.right", accentHex: "#10A37F",
                                                sortOrder: Int(Date().timeIntervalSince1970))
        guard provider == nil || (account.modelContext != nil && !account.isDeleted && account.usesChatGPTPlan && account.baseURL == ChatGPTPlan.resource)
        else { throw ChatGPTPlanError.expired }
        if provider != nil { try ChatGPTPlanSession.requireUnchanged(previous, id: account.credentialID) }
        session.authorizationRevision = UUID()
        let oldModels = account.models
        guard let first = catalog.first else { throw ChatGPTPlanError.models }
        let selection = account.enabledModels.first(where: { spec in catalog.contains(where: { $0.id == spec.id }) })?.id ?? first.id
        account.models = ProviderModelCatalog.merging(catalog, with: oldModels, choosing: selection)
        guard let selected = account.enabledModels.first(where: { $0.id == selection }) else {
            account.models = oldModels
            throw ChatGPTPlanError.models
        }
        do {
            try Self.commit(session, to: account) {
                if provider == nil { context.insert(account) }
                try context.save()
            }
        } catch {
            account.models = oldModels
            if provider == nil, account.modelContext != nil { context.delete(account) }
            throw error
        }
        onConnected?(account, account.makeTarget(for: selected))
    }

    @MainActor static func commit(_ session: ChatGPTPlanSession, to account: ProviderConfig, save: () throws -> Void) throws {
        let key = ChatGPTPlanSession.account(account.credentialID)
        let store = KeychainService.shared
        // A background refresh can update the stored tokens while authorization is in progress.
        let previous = store.readSecretState(account: key)
        if case .unavailable = previous { throw ChatGPTPlanError.storage }
        let oldProtocol = account.protocolRaw
        let oldDate = account.updatedAt
        let enabled = account.isEnabled
        try session.save(account.credentialID)
        do {
            account.setProtocolRaw(ChatGPTPlan.protocolMarker)
            account.setEnabled(true)
            account.updatedAt = Date()
            try save()
        } catch {
            account.setProtocolRaw(oldProtocol)
            account.setEnabled(enabled)
            account.updatedAt = oldDate
            switch previous {
            case .value(let raw):
                guard store.saveSecret(raw, account: key) else { throw ChatGPTPlanError.storage }
            case .missing:
                store.deleteSecret(account: key)
                guard store.readSecretState(account: key) == .missing else { throw ChatGPTPlanError.storage }
            case .unavailable: throw ChatGPTPlanError.storage
            }
            throw error
        }
    }

    @MainActor private func disconnect(_ account: ProviderConfig) async throws {
        let id = account.credentialID
        guard let saved = ChatGPTPlanSession.load(id) else { return }
        try saved.signedOut().save(id)
        account.updatedAt = Date()
        try? context.save()
        do { try await ChatGPTPlan.revoke(saved) }
        catch {
            message = String(localized: "已在本机断开。可前往 ChatGPT 设置确认或撤销远程授权。", table: "ChatGPTConnection")
        }
    }
}
