import SwiftData
import SwiftUI
import UIKit
import FugueCore
import FugueLLM

extension ProviderDetailView {
    @discardableResult
    func commitConnectionAddress(_ raw: String) -> Bool {
        let address = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URLComponents(string: address), ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
              url.host?.isEmpty == false else {
            saveError = String(localized: "保存失败，请保留输入并重试。")
            return false
        }
        let changingOrigin = !ProviderSetupDraft.sameOrigin(provider.baseURL, address)
        do { try provider.updateConnectionAddress(address) } catch {
            saveError = error.localizedDescription
            return false
        }
        if changingOrigin {
            keyCoordinator?.resetInitial("")
            keyCoordinator = nil
            apiKeyInput = ""
            extraAPIKeys = []
            newHeaderValue = ""
            newExtraKeyInput = ""
            keySaved = false
            shareAccessEnabled = false
        }
        editedAddress = nil
        saveError = nil
        return true
    }

    func requestConnectionAddressChange(_ raw: String, newProtocol: APIProtocolType? = nil) {
        let address = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let changingOrigin = !ProviderSetupDraft.sameOrigin(provider.baseURL, address)
        let hasSensitiveSecrets = provider.hasAuthentication || !provider.customHeaders.isEmpty
        if changingOrigin && hasSensitiveSecrets {
            pendingOriginChange = (address: address, newProtocol: newProtocol)
            return
        }
        if commitConnectionAddress(address), let newProtocol {
            provider.protocolType = newProtocol
        }
    }

    @ViewBuilder
    var fullSettingsSections: some View {
        if let saveError { Text(saveError).foregroundStyle(DS.StatusText.error) }
        Section("基础连接配置") {
            Toggle("启用该服务商", isOn: Binding(
                get: { provider.isEnabled },
                set: { newValue in
                    let previous = provider.isEnabled
                    provider.setEnabled(newValue)
                    if let pending = try? PendingProviderActivation.find(provider.id, in: modelContext) { modelContext.delete(pending) }
                    if !newValue {
                        do {
                            try SystemIntegration.shared.setEnabled(false, provider: provider, context: modelContext)
                            shareAccessEnabled = false
                        } catch {
                            saveError = error.localizedDescription
                        }
                    }
                    do {
                        try modelContext.save()
                        saveError = nil
                    } catch {
                        provider.setEnabled(previous)
                        saveError = error.localizedDescription
                        FugueLog.persistence.error("Failed to save provider enable toggle (code \((error as NSError).code))")
                    }
                }
            ))
            .accessibilityIdentifier("provider.enabled")

            HStack(spacing: DS.Spacing.sm) {
                Button {
                    showAppearanceSheet = true
                } label: {
                    DSIconTile(
                        systemImage: provider.iconSymbol,
                        tint: Color(hex: provider.accentHex),
                        size: 38,
                        cornerRadius: DS.Radius.sm
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("自定义图标与颜色")

                VStack(alignment: .leading, spacing: 4) {
                    Text("服务商名称").font(.caption).foregroundStyle(.secondary)
                    TextField("例如：我的服务商", text: $provider.name)
                        .accessibilityLabel("服务商名称")
                }
            }

            Picker("接口协议", selection: Binding(
                get: { provider.protocolType },
                set: { newProtocol in
                    let oldProtocol = provider.protocolType
                    let address = ProviderTemplate.baseURLAfterProtocolChange(
                        currentBaseURL: provider.baseURL,
                        from: oldProtocol,
                        to: newProtocol
                    )
                    requestConnectionAddressChange(address, newProtocol: newProtocol)
                }
            )) {
                ForEach(APIProtocolType.allCases) { proto in
                    Text(proto.displayName).tag(proto)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                let previewURL = editedAddress ?? provider.baseURL
                Text("Base URL")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                TextField("https://api.example.com/v1", text: Binding(get: { editedAddress ?? provider.baseURL }, set: { editedAddress = $0 }))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .font(.subheadline.monospaced())
                    .onSubmit { requestConnectionAddressChange(editedAddress ?? provider.baseURL) }
                if let editedAddress, editedAddress != provider.baseURL {
                    HStack(spacing: DS.Spacing.sm) {
                        Button("保存地址") { requestConnectionAddressChange(editedAddress) }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        Button("放弃修改") { self.editedAddress = nil }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                }

                Text("请求预览：\(EndpointResolver.previewChatEndpoint(baseURL: previewURL, protocolType: provider.protocolType, sampleModel: provider.models.first?.id ?? "model-id"))")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)

                InsecureHTTPWarningView(baseURL: previewURL)
            }
            .confirmationDialog(
                "修改服务器域名会清除已保存密钥",
                isPresented: Binding(
                    get: { pendingOriginChange != nil },
                    set: { if !$0 { pendingOriginChange = nil } }
                ),
                titleVisibility: .visible,
                presenting: pendingOriginChange
            ) { change in
                Button("确认修改并清除密钥", role: .destructive) {
                    if commitConnectionAddress(change.address), let proto = change.newProtocol {
                        provider.protocolType = proto
                    }
                    pendingOriginChange = nil
                }
                Button("取消", role: .cancel) {
                    pendingOriginChange = nil
                }
            } message: { _ in
                Text("出于安全保护，切换不同域名或协议会自动移除当前服务商的主 Key、备用 Key 池与自定义请求头，避免误发到其他服务器。")
            }

            if ProviderBalanceService.supportsBalanceQuery(protocolType: provider.protocolType, baseURL: provider.baseURL) {
                providerBalanceRow
            }
        }

        apiKeySection

        modelsManagementSection

        advancedConnectionSection
    }

    @ViewBuilder
    var advancedConnectionSection: some View {
        let degradedCount = GatewayCapabilityCache.shared.degradedModelCount(
            protocolType: provider.protocolType,
            baseURL: provider.baseURL,
            modelIDs: provider.models.map(\.id), chatGPTPlan: provider.usesChatGPTPlan
        )
        Section {
            DisclosureGroup(isExpanded: $showMoreConnectionSettings) {
                Button {
                    showAppearanceSheet = true
                } label: {
                    HStack {
                        Label("图标与主题颜色", systemImage: "paintpalette")
                            .foregroundStyle(.primary)
                        Spacer()
                        DSIconTile(
                            systemImage: provider.iconSymbol,
                            tint: Color(hex: provider.accentHex),
                            size: 26,
                            cornerRadius: 6
                        )
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("备注说明（选填）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("记录充值后台网址、令牌分组说明或到期时间…", text: $provider.notes, axis: .vertical)
                        .lineLimit(1...4)
                        .font(.subheadline)
                        .onChange(of: provider.notes) { _, _ in
                            provider.updatedAt = Date()
                            do {
                                try modelContext.save()
                                saveError = nil
                            } catch {
                                saveError = error.localizedDescription
                                FugueLog.persistence.error("Failed to save provider notes (code \((error as NSError).code))")
                            }
                        }
                }

                Picker("流式空闲超时", selection: Binding(
                    get: { idleTimeoutSelection },
                    set: { newTimeout in
                        let previous = idleTimeoutSelection
                        idleTimeoutSelection = newTimeout
                        provider.idleTimeoutSeconds = newTimeout
                        do {
                            try modelContext.save()
                            saveError = nil
                        } catch {
                            idleTimeoutSelection = previous
                            provider.idleTimeoutSeconds = previous
                            saveError = error.localizedDescription
                            FugueLog.persistence.error("Failed to save provider idle timeout (code \((error as NSError).code))")
                        }
                    }
                )) {
                    ForEach(ProviderConnectionSettingsStore.supportedTimeoutOptions, id: \.self) { secs in
                        Text(ProviderConnectionSettingsStore.timeoutLabel(for: secs)).tag(secs)
                    }
                }

                Toggle("允许系统分享使用此服务商", isOn: Binding(
                    get: { shareAccessEnabled },
                    set: { enabled in
                        _ = flushPendingAPIKey()
                        shareAccessEnabled = enabled
                        do {
                            try SystemIntegration.shared.setEnabled(enabled, provider: provider, context: modelContext)
                            shareAccessError = nil
                        } catch {
                            shareAccessEnabled = SystemIntegration.shared.isEnabled(provider)
                            shareAccessError = error.localizedDescription
                        }
                    }
                ))
                if let shareAccessError {
                    Text(shareAccessError)
                        .font(.caption)
                        .foregroundStyle(DS.StatusText.error)
                }

                ForEach(provider.customHeaders) { header in
                    HStack(spacing: 10) {
                        Button {
                            openHeaderEditor(header)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 4) {
                                    Text(header.key)
                                        .font(.caption.monospaced().weight(.semibold))
                                        .foregroundStyle(header.isEnabled ? .primary : .secondary)
                                    if header.isSecret {
                                        Image(systemName: "lock.fill")
                                            .font(.caption2)
                                            .foregroundStyle(DS.StatusText.success)
                                    }
                                }
                                Text(header.isSecret ? String(localized: "••••••••（已存入钥匙串）") : header.value)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        Toggle("启用请求头 \(header.key)", isOn: Binding(
                            get: { header.isEnabled },
                            set: { val in
                                let previous = provider.customHeaders
                                var headers = previous
                                if let idx = headers.firstIndex(where: { $0.id == header.id }) {
                                    headers[idx].isEnabled = val
                                    provider.customHeaders = headers
                                    do {
                                        try modelContext.save()
                                        saveError = nil
                                    } catch {
                                        provider.customHeaders = previous
                                        saveError = error.localizedDescription
                                        FugueLog.persistence.error("Failed to save custom header toggle (code \((error as NSError).code))")
                                    }
                                }
                            }
                        ))
                        .labelsHidden()
                        .controlSize(.small)

                        Button(role: .destructive) {
                            provider.removeCustomHeader(id: header.id)
                            do {
                                try modelContext.save()
                                saveError = nil
                            } catch {
                                saveError = error.localizedDescription
                                FugueLog.persistence.error("Failed to save custom header removal (code \((error as NSError).code))")
                            }
                        } label: {
                            Image(systemName: "minus.circle.fill")
                                .foregroundStyle(DS.StatusText.error)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("删除请求头 \(header.key)")
                    }
                }

                Button {
                    openHeaderEditor()
                } label: {
                    Label("添加自定义 HTTP Header", systemImage: "plus.circle")
                        .font(.footnote)
                }

                Button {
                    let cleared = GatewayCapabilityCache.shared.clear(
                        protocolType: provider.protocolType,
                        baseURL: provider.baseURL,
                        modelIDs: provider.models.map(\.id), chatGPTPlan: provider.usesChatGPTPlan
                    )
                    fetchBannerIsError = false
                    fetchBannerMessage = cleared > 0
                        ? String(localized: "已重置 \(cleared) 个模型的网关参数兼容缓存。")
                        : String(localized: "当前服务商没有被降级屏蔽的网关参数。")
                } label: {
                    HStack {
                        Label("重置网关参数兼容缓存", systemImage: "arrow.counterclockwise")
                            .font(.footnote)
                        if degradedCount > 0 {
                            Spacer()
                            Text("\(degradedCount) 项已降级")
                                .font(.caption2)
                                .foregroundStyle(DS.StatusText.warning)
                        }
                    }
                }
            } label: {
                HStack {
                    Label("连接参数、请求头与备注", systemImage: "slider.horizontal.3")
                    Spacer()
                    let activeHeaders = provider.customHeaders.filter(\.isEnabled).count
                    if activeHeaders > 0 {
                        DSBadge(text: "Header \(activeHeaders)", style: .neutral)
                    }
                }
            }
        } footer: {
            Text("包含图标配色、服务商备注、系统分享授权、流式超时、自定义 HTTP Header 与网关兼容性排障。")
        }
    }

    @ViewBuilder
    var firstSetupSections: some View {
        if !provider.isEnabled {
            Section {
                Toggle("启用该服务商", isOn: $provider.isEnabled)
                    .accessibilityIdentifier("provider.enabled")
            } footer: {
                Text("启用后才能验证并使用此服务商。")
            }
        }
        apiKeySection
        if let onVerifiedModel {
            Section {
                ModelCatalogPicker(catalog: catalog, request: catalogRequest, fallback: provider.models.filter { $0.catalogStatus != .unlisted },
                                   fallbackTitle: "已配置的模型", selected: setupSelection, refresh: { refreshModels() },
                                   choose: { chooseSetupModel($0) })
                ModelCatalogRefreshButton(catalog: catalog, request: catalogRequest, refresh: { refreshModels() })
                Button {
                    newModelID = ""
                    newModelDisplayName = ""
                    newModelVision = true
                    newModelReasoning = false
                    showAddModelSheet = true
                } label: {
                    Label("手动添加模型 ID", systemImage: "plus")
                }
                Button {
                    flushPendingAPIKey()
                    guard !keyWriteFailed else { return }
                    let id = setupSelection
                    saveError = nil
                    isPinging = true
                    setupTask = Task {
                        defer { isPinging = false }
                        do {
                            let target = try await ModelSetup.verify(provider: provider, modelID: id, context: modelContext)
                            onVerifiedModel(target)
                        } catch {
                            if !Task.isCancelled { saveError = ModelSetup.verificationAdvice(for: error, checkingModel: true) }
                        }
                    }
                } label: {
                    if isPinging {
                        HStack { ProgressView(); Text("正在验证连接…") }
                    } else {
                        Text("验证连接并使用此模型").fontWeight(.semibold)
                    }
                }
                .accessibilityIdentifier("provider.setup.verify")
                .disabled(!isReadyWithDraftKey || setupSelection.isEmpty || keyWriteFailed || catalog.isLoading || mismatchedIssuer != nil)
                if let saveError {
                    Text(saveError).foregroundStyle(DS.StatusText.error)
                }
            } header: {
                Text("选择模型并验证")
            } footer: {
                Text("验证仅发送一条固定测试消息，可能产生少量 API 费用。验证成功后返回对话。")
            }
        }
        Section {
            NavigationLink {
                ProviderDetailView(provider: provider, correctKey: correctKey)
                    .id(provider.credentialID)
            } label: {
                Label("高级设置", systemImage: "slider.horizontal.3")
            }
            .accessibilityIdentifier("provider.setup.advanced")
        } footer: {
            Text("修改接口地址、协议、请求头或管理模型。")
        }
    }

    var apiKeySection: some View {
        Section {
            HStack(spacing: 8) {
                Group {
                    if revealAPIKey {
                        TextField("输入或粘贴 API Key", text: $apiKeyInput)
                    } else {
                        SecureField("输入或粘贴 API Key", text: $apiKeyInput)
                    }
                }
                .focused($isAPIKeyFocused)
                .accessibilityIdentifier("provider.setup.key")
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.subheadline.monospaced())
                .submitLabel(.done)
                .onSubmit { isAPIKeyFocused = false }
                .onChange(of: isAPIKeyFocused) { _, focused in
                    if !focused { flushPendingAPIKey() }
                }
                .onChange(of: apiKeyInput) { _, newValue in
                    guard editsCurrentAccount else { return }
                    let coordinator = ensureKeyCoordinator()
                    if mismatchedIssuer != nil {
                        coordinator.resetInitial(coordinator.lastSavedValue)
                        keySaved = false
                        keyWriteFailed = false
                        return
                    }
                    let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed != coordinator.lastSavedValue {
                        keySaved = false
                    } else {
                        keySaved = !trimmed.isEmpty
                    }
                    coordinator.scheduleSave(newValue)
                }

                Button {
                    revealAPIKey.toggle()
                } label: {
                    Image(systemName: revealAPIKey ? "eye.slash" : "eye")
                        .foregroundStyle(.secondary)
                        .frame(width: DS.TouchTarget.minimum + 2, height: DS.TouchTarget.minimum + 2)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(revealAPIKey ? String(localized: "隐藏 API Key") : String(localized: "显示 API Key"))

                Button {
                    if let clip = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !clip.isEmpty {
                        apiKeyInput = clip
                        flushPendingAPIKey(overrideValue: clip)
                    }
                } label: {
                    Text("粘贴")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.secondary.opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)
            }

            if let issuer = mismatchedIssuer {
                ProviderKeyCorrection(issuer: issuer) { template in
                    let draft = ProviderSetupDraft(template: template, apiKey: apiKeyInput)
                    apiKeyInput = ensureKeyCoordinator().lastSavedValue
                    isAPIKeyFocused = false
                    correctKey(draft)
                }
            }

            let _ = cooldownTick
            if onVerifiedModel == nil, !apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let primaryLabel = ProviderConnectionSettingsStore.shared.keyLabel(for: apiKeyInput, providerID: provider.id)
                let primaryCooling = cooldownSeconds(for: apiKeyInput)
                if primaryLabel != nil || primaryCooling != nil {
                    HStack(spacing: 8) {
                        if let primaryLabel {
                            DSBadge(text: primaryLabel, style: .neutral)
                        }
                        if let secs = primaryCooling {
                            Text("主 Key 限流冷却剩余 \(secs)s")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(DS.StatusText.warning)
                            Spacer()
                            Button("解除冷却") {
                                clearCooldown(for: apiKeyInput)
                            }
                            .font(.caption2)
                            .buttonStyle(.borderless)
                        }
                    }
                }
            }

            if onVerifiedModel == nil {
                ForEach(Array(extraAPIKeys.enumerated()), id: \.offset) { idx, extraKey in
                    let digest = ProviderConnectionSettingsStore.keyDigest(for: extraKey)
                    let customLabel = ProviderConnectionSettingsStore.shared.keyLabel(for: extraKey, providerID: provider.id)
                    let coolingSecs = cooldownSeconds(for: extraKey)
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(customLabel ?? String(localized: "备用 Key #\(idx + 1)"))
                                    .font(.caption.weight(.semibold))
                                if let coolingSecs {
                                    Text("冷却 \(coolingSecs)s")
                                        .font(.caption2.monospacedDigit().weight(.medium))
                                        .foregroundStyle(DS.StatusText.warning)
                                } else if let probe = keyProbeStatus[digest] {
                                    Text(probe.text)
                                        .font(.caption2.monospacedDigit().weight(.medium))
                                        .foregroundStyle(probe.ok ? DS.StatusText.success : DS.StatusText.error)
                                }
                            }
                            Text(KeychainService.maskedKeyPreview(extraKey))
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if probingKeyDigest == digest {
                            ProgressView().controlSize(.mini)
                        }
                        if coolingSecs != nil {
                            Button("恢复") { clearCooldown(for: extraKey) }
                                .font(.caption2)
                                .buttonStyle(.borderless)
                        }
                        Menu {
                            if activeProbeSpec != nil {
                                Button {
                                    Task { await pingSpecificKey(extraKey) }
                                } label: {
                                    Label("单独测速此 Key", systemImage: "bolt.horizontal.circle")
                                }
                            }
                            Button {
                                openKeyLabelEditor(for: extraKey, existingLabel: customLabel)
                            } label: {
                                Label("设置备注标签…", systemImage: "tag")
                            }
                            Button {
                                promoteExtraKeyToPrimary(at: idx)
                            } label: {
                                Label("提升为主 Key", systemImage: "arrow.up.circle")
                            }
                            if coolingSecs != nil {
                                Button { clearCooldown(for: extraKey) } label: {
                                    Label("解除限流冷却", systemImage: "flame")
                                }
                            }
                            Divider()
                            Button(role: .destructive) {
                                ProviderConnectionSettingsStore.shared.setKeyLabel(nil, for: extraKey, providerID: provider.id)
                                removeExtraAPIKey(at: idx)
                            } label: {
                                Label("移除轮询 Key", systemImage: "trash")
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                                .foregroundStyle(.secondary)
                                .frame(width: DS.TouchTarget.minimum, height: DS.TouchTarget.minimum)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("管理备用 Key #\(idx + 1)")
                    }
                }

                HStack {
                    Button {
                        newExtraKeyInput = ""
                        showAddExtraKeySheet = true
                    } label: {
                        Label("添加轮询 / 备用 API Key", systemImage: "key.radiowaves.forward")
                            .font(.footnote)
                    }
                    if !apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Spacer()
                        Button {
                            openKeyLabelEditor(
                                for: apiKeyInput,
                                existingLabel: ProviderConnectionSettingsStore.shared.keyLabel(for: apiKeyInput, providerID: provider.id)
                            )
                        } label: {
                            Text("主 Key 备注")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                    }
                }
            } else if !extraAPIKeys.isEmpty {
                Text("已配置备用 Key，可在高级设置中管理。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } header: {
            HStack {
                if onVerifiedModel != nil {
                    Text("输入 API Key")
                } else {
                    Text("API Key（iOS 钥匙串加密存储）")
                }
                if keyWriteFailed {
                    Button("重试") {
                        flushPendingAPIKey(overrideValue: apiKeyInput)
                    }
                }
                Spacer()
                if keySaved && activePoolKeyCount > 0 {
                    Text("已保存")
                        .font(.caption2)
                        .foregroundStyle(DS.StatusText.success)
                }
            }
        } footer: {
            if onVerifiedModel != nil {
                Text("在服务商控制台创建 API Key 后粘贴到这里，密钥保存在本机钥匙串。免鉴权的局域网服务可留空。")
            } else if activePoolKeyCount >= 2 {
                Text("已启用 \(activePoolKeyCount) 个 Key 自动轮询，遇 429 限流或额度耗尽自动熔断切换。")
            } else {
                Text("支持随时修改；若使用末尾带 # 的自定义网关地址可跳过自动拼接 /v1。")
            }
        }
    }

    private func cooldownSeconds(for key: String) -> Int? {
        APIKeyPoolRouter.shared.remainingCooldownSeconds(key: key, protocolType: provider.protocolType, baseURL: provider.baseURL)
    }

    private func clearCooldown(for key: String) {
        APIKeyPoolRouter.shared.markHealthy(key: key, protocolType: provider.protocolType, baseURL: provider.baseURL)
        cooldownTick &+= 1
    }

    private func openHeaderEditor(_ header: CustomHeader? = nil) {
        editingHeaderID = header?.id
        newHeaderKey = header?.key ?? ""
        newHeaderValue = header.map { $0.isSecret ? "" : $0.value } ?? ""
        newHeaderIsSecret = header?.isSecret ?? false
        showHeaderEditorSheet = true
    }

    private func openKeyLabelEditor(for key: String, existingLabel: String?) {
        keyLabelDraft = existingLabel ?? ""
        editingLabelKeyRaw = key
    }
}
