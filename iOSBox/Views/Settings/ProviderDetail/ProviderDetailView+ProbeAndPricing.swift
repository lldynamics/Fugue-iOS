import SwiftData
import SwiftUI
import UIKit
import FugueCore
import FugueLLM

extension ProviderDetailView {
    func promoteExtraKeyToPrimary(at index: Int) {
        guard editsCurrentAccount, extraAPIKeys.indices.contains(index) else { return }
        guard flushPendingAPIKey() else { return }
        let promoted = extraAPIKeys[index]
        guard ProviderTemplate.mismatchedIssuer(apiKey: promoted, baseURL: provider.baseURL) == nil else {
            saveError = String(localized: "保存失败，请保留输入并重试。")
            return
        }
        let previousExtras = extraAPIKeys
        let oldPrimary = provider.apiKey
        var updatedExtras = extraAPIKeys
        updatedExtras.remove(at: index)
        if !oldPrimary.isEmpty && !updatedExtras.contains(oldPrimary) {
            updatedExtras.insert(oldPrimary, at: 0)
        }
        guard ProviderCredentialStore.saveExtraAPIKeys(updatedExtras, for: provider.credentialID) else {
            saveError = String(localized: "保存失败，请保留输入并重试。")
            return
        }
        guard ProviderCredentialStore.saveAPIKey(promoted, for: provider.credentialID) else {
            _ = ProviderCredentialStore.saveExtraAPIKeys(previousExtras, for: provider.credentialID)
            saveError = String(localized: "保存失败，请保留输入并重试。")
            return
        }
        ensureKeyCoordinator().resetInitial(promoted)
        apiKeyInput = promoted
        extraAPIKeys = updatedExtras
        keySaved = true
        saveError = nil
    }

    func removeExtraAPIKey(at index: Int) {
        guard editsCurrentAccount, extraAPIKeys.indices.contains(index) else { return }
        var updated = extraAPIKeys
        updated.remove(at: index)
        guard ProviderCredentialStore.saveExtraAPIKeys(updated, for: provider.credentialID) else {
            saveError = String(localized: "保存失败，请保留输入并重试。")
            return
        }
        extraAPIKeys = updated
        keySaved = !apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !updated.isEmpty
    }
    @ViewBuilder
    var providerBalanceRow: some View {
        let isLoading = balanceStore.loadingIDs.contains(provider.id)
        let snapshot = balanceStore.snapshot(for: provider, overrideKey: apiKeyInput)
        let errText = balanceStore.errors[provider.id]
        let hasKey = !LLMHTTPPolicy.sanitizedAPIKey(apiKeyInput).isEmpty

        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Label("账户可用额度", systemImage: "wallet.bifold")
                    .font(.subheadline)
                Spacer()
                if isLoading {
                    ProgressView().controlSize(.small)
                } else if let snapshot {
                    Text(verbatim: snapshot.formattedAvailable)
                        .font(.subheadline.monospacedDigit().weight(.semibold))
                        .foregroundStyle(DS.StatusText.success)
                }
                Button {
                    guard flushPendingAPIKey() else { return }
                    Task {
                        await balanceStore.refresh(provider: provider, overrideKey: apiKeyInput)
                    }
                } label: {
                    Text(snapshot == nil ? String(localized: "查询余额") : String(localized: "刷新"))
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.secondary.opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isLoading || !hasKey || mismatchedIssuer != nil)
            }

            if let detail = snapshot?.formattedSecondaryDetail {
                Text(detail)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            } else if let errText {
                Text(errText)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @MainActor
    func pingSpecificKey(_ rawKey: String) async {
        guard editsCurrentAccount, let spec = activeProbeSpec else { return }
        let clean = LLMHTTPPolicy.sanitizedAPIKey(rawKey)
        guard ProviderTemplate.mismatchedIssuer(apiKey: clean, baseURL: provider.baseURL) == nil else { return }
        let digest = ProviderConnectionSettingsStore.keyDigest(for: clean)
        guard !clean.isEmpty, !digest.isEmpty, provider.allAPIKeys.contains(clean) else { return }
        let validate = provider.transmissionCheck()
        probingKeyDigest = digest
        defer { probingKeyDigest = nil }
        do {
            let result = try await ProviderConnectivityService.pingModel(
                providerName: provider.name,
                protocolType: provider.protocolType,
                baseURL: provider.baseURL,
                apiKey: clean,
                apiKeys: [],
                customHeaders: provider.resolvedCustomHeaders,
                modelID: spec.id,
                supportsReasoning: spec.supportsReasoning,
                idleTimeoutSeconds: provider.customIdleTimeout,
                validateBeforeSending: validate
            )
            recordProbeUsage(result, spec: spec)
            APIKeyPoolRouter.shared.markHealthy(key: clean, protocolType: provider.protocolType, baseURL: provider.baseURL)
            keyProbeStatus[digest] = (true, "\(result.ttftMs) ms")
        } catch {
            keyProbeStatus[digest] = (false, String(localized: "异常"))
        }
    }

    func pingProviderModel(_ spec: ModelSpec) async {
        guard editsCurrentAccount, mismatchedIssuer == nil, flushPendingAPIKey() else { return }
        isPinging = true
        fetchBannerMessage = nil
        defer { isPinging = false }

        do {
            guard LLMHTTPPolicy.sanitizedAPIKey(apiKeyInput) == provider.apiKey,
                  extraAPIKeys == provider.extraAPIKeys else { throw AppCompliance.RequestChanged() }
            let validate = provider.transmissionCheck()
            let ping = try await ProviderConnectivityService.pingModel(
                providerName: provider.name,
                protocolType: provider.protocolType,
                baseURL: provider.baseURL,
                apiKey: LLMHTTPPolicy.sanitizedAPIKey(apiKeyInput),
                apiKeys: extraAPIKeys,
                customHeaders: provider.resolvedCustomHeaders,
                modelID: spec.id,
                supportsReasoning: spec.supportsReasoning,
                idleTimeoutSeconds: provider.customIdleTimeout,
                validateBeforeSending: validate
            )
            recordProbeUsage(ping, spec: spec)
            fetchBannerIsError = false
            fetchBannerMessage = String(localized: "连通正常 · 首字响应 \(ping.ttftMs) ms（总耗时 \(ping.totalMs) ms）")
        } catch {
            fetchBannerIsError = true
            fetchBannerMessage = "[\(spec.id)] \(error.localizedDescription)"
        }
    }

    @MainActor
    func recordProbeUsage(_ ping: LLMPingResult, spec: ModelSpec) {
        guard PersistenceController.canCommitUserData(in: modelContext),
              !provider.isDeleted else { return }
        let record = RequestRecord(
            target: provider.makeTarget(for: spec),
            spec: spec,
            conversationID: UUID(),
            messageID: UUID(),
            kind: .connectivityProbe
        )
        record.isStreamed = false
        record.promptTokens = ping.promptTokens
        record.completionTokens = ping.completionTokens
        record.cachedTokens = ping.cachedTokens
        record.cacheWriteTokens = ping.cacheWriteTokens
        if let cost = ping.providerCostUSD {
            record.observe(.providerCost(cost), elapsedMs: ping.totalMs)
        }
        record.finish(.succeeded, elapsedMs: ping.totalMs)
        modelContext.insert(record)
        try? modelContext.save()
    }

    @discardableResult
    func ensureKeyCoordinator() -> APIKeySaveCoordinator {
        if let existing = keyCoordinator {
            return existing
        }
        let credentialID = provider.credentialID
        let coordinator = APIKeySaveCoordinator(
            initialValue: provider.apiKey,
            saveHandler: { trimmed in
                guard provider.credentialID == credentialID else { return false }
                return ProviderCredentialStore.saveAPIKey(trimmed, for: credentialID)
            }
        )
        coordinator.onResult = { ok, trimmed in
            keySaved = ok && (!trimmed.isEmpty || !extraAPIKeys.isEmpty)
            keyWriteFailed = !ok
            saveError = ok ? nil : String(localized: "保存失败，请保留输入并重试。")
        }
        keyCoordinator = coordinator
        return coordinator
    }

    @discardableResult
    func flushPendingAPIKey(overrideValue: String? = nil) -> Bool {
        guard editsCurrentAccount else { return false }
        let coordinator = ensureKeyCoordinator()
        if ProviderTemplate.mismatchedIssuer(apiKey: overrideValue ?? apiKeyInput, baseURL: provider.baseURL) != nil {
            coordinator.resetInitial(coordinator.lastSavedValue)
            return false
        }
        return coordinator.flushNow(overrideValue: overrideValue) != false
    }
}
