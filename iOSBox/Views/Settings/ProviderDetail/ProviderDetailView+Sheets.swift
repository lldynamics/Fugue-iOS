import SwiftData
import SwiftUI
import UIKit
import FugueCore
import FugueLLM

extension ProviderDetailView {
    var appearanceEditorSheet: some View {
        NavigationStack {
            Form {
                Section("主题颜色") {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 5), spacing: 14) {
                        ForEach(Self.accentHexOptions, id: \.self) { hex in
                            let selected = provider.accentHex.uppercased() == hex.uppercased()
                            Button {
                                provider.accentHex = hex
                                provider.updatedAt = Date()
                                try? modelContext.save()
                            } label: {
                                ZStack {
                                    Circle()
                                        .fill(Color(hex: hex))
                                        .frame(width: 34, height: 34)
                                    if selected {
                                        Image(systemName: "checkmark")
                                            .font(.caption.weight(.bold))
                                            .foregroundStyle(.white)
                                    }
                                }
                                .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)
                }

                Section("服务商图标") {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 4), spacing: 12) {
                        ForEach(Self.iconOptions, id: \.self) { symbol in
                            let selected = provider.iconSymbol == symbol
                            Button {
                                provider.iconSymbol = symbol
                                provider.updatedAt = Date()
                                try? modelContext.save()
                            } label: {
                                DSIconTile(
                                    systemImage: symbol,
                                    tint: Color(hex: provider.accentHex),
                                    size: 44,
                                    cornerRadius: DS.Radius.sm
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous)
                                        .strokeBorder(selected ? Color(hex: provider.accentHex) : .clear, lineWidth: 2)
                                )
                                .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            .navigationTitle("图标与主题颜色")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showAppearanceSheet = false }
                }
            }
        }
        .presentationDetents([.medium])
    }

    private var genericSaveFailureMessage: String {
        String(localized: "保存失败，请保留输入并重试。")
    }

    private func parsedExtraKeyCandidates() -> [String] {
        newExtraKeyInput
            .components(separatedBy: CharacterSet.newlines.union(CharacterSet(charactersIn: ",;，；")))
            .map { LLMHTTPPolicy.sanitizedAPIKey($0) }
            .filter { !$0.isEmpty }
    }

    private func editorSheet<Content: View>(
        title: String, cancelAction: @escaping () -> Void,
        confirmTitle: LocalizedStringKey, confirmDisabled: Bool, confirmBold: Bool = false,
        confirmAction: @escaping () -> Void, @ViewBuilder content: () -> Content
    ) -> some View {
        NavigationStack {
            Form {
                if let saveError { Text(saveError).foregroundStyle(DS.StatusText.error) }
                content()
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消", action: cancelAction) }
                ToolbarItem(placement: .confirmationAction) {
                    Button(confirmTitle, action: confirmAction)
                        .fontWeight(confirmBold ? .semibold : .regular)
                        .disabled(confirmDisabled)
                }
            }
        }
        .presentationDetents([.medium])
    }

    var addModelSheet: some View {
        editorSheet(
            title: String(localized: "手动添加模型"),
            cancelAction: { showAddModelSheet = false },
            confirmTitle: "添加",
            confirmDisabled: newModelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            confirmBold: true,
            confirmAction: {
                let trimmedID = newModelID.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedID.isEmpty else { return }
                var list = provider.models
                let disp = newModelDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
                let index = list.firstIndex { $0.id == trimmedID }
                var spec = index.map { list[$0] } ?? ModelSpec(id: trimmedID)
                if !disp.isEmpty { spec.displayName = disp }
                spec.supportsVision = newModelVision
                spec.supportsReasoning = newModelReasoning
                spec.isEnabled = true
                spec.catalogStatus = .manual
                if let existingIdx = index { list[existingIdx] = spec } else { list.insert(spec, at: 0) }
                provider.models = list
                try? modelContext.save()
                if onVerifiedModel != nil {
                    catalog.reset()
                    setupModelID = trimmedID
                }
                showAddModelSheet = false
            }
        ) {
            Section("模型标识") {
                TextField("模型 ID（必填，如 deepseek-reasoner）", text: $newModelID)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.subheadline.monospaced())
                    .onChange(of: newModelID) { _, val in
                        newModelVision = ModelSpec.inferVisionSupport(modelID: val)
                        newModelReasoning = ModelSpec.inferReasoningSupport(modelID: val)
                    }
                TextField("显示名称（选填，留空则同 ID）", text: $newModelDisplayName)
            }
            Section("模型能力标记") {
                Toggle("支持图片多模态输入", isOn: $newModelVision)
                Toggle("支持深度思考过程展示", isOn: $newModelReasoning)
            }
        }
    }

    var headerEditorSheet: some View {
        editorSheet(
            title: editingHeaderID == nil ? String(localized: "添加自定义 Header") : String(localized: "编辑自定义 Header"),
            cancelAction: { showHeaderEditorSheet = false },
            confirmTitle: "保存",
            confirmDisabled: newHeaderKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            confirmAction: saveEditedOrNewHeader
        ) {
            Section("HTTP 请求头") {
                TextField("Header 名称（如 HTTP-Referer）", text: $newHeaderKey)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onChange(of: newHeaderKey) { _, key in
                        if CustomHeader.looksSensitive(key) { newHeaderIsSecret = true }
                    }
                Group {
                    if newHeaderIsSecret {
                        SecureField(editingHeaderID != nil ? "留空则保留原敏感值，输入可覆盖" : "Header 值", text: $newHeaderValue)
                    } else {
                        TextField("Header 值", text: $newHeaderValue)
                    }
                }
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            }
            Section {
                Toggle("敏感信息（存入钥匙串）", isOn: $newHeaderIsSecret)
            } footer: {
                Text("用于鉴权 Token 等敏感值：只保存在 iOS 钥匙串中，不写入本地数据库，界面上也不再显示明文。")
            }
        }
    }

    func saveEditedOrNewHeader() {
        guard editsCurrentAccount else { return }
        let k = newHeaderKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty else { return }

        if let editingID = editingHeaderID,
           let existingIdx = provider.customHeaders.firstIndex(where: { $0.id == editingID }) {
            let oldHeaders = provider.customHeaders
            var headers = oldHeaders
            let previous = headers[existingIdx]
            let previousSecret = previous.isSecret
                ? ProviderCredentialStore.loadHeaderSecret(providerID: provider.credentialID, headerID: editingID)
                : nil
            if newHeaderIsSecret {
                let secretToStore = newHeaderValue.isEmpty ? (!previous.isSecret ? previous.value : nil) : newHeaderValue
                if let secretToStore, !ProviderCredentialStore.saveHeaderSecret(secretToStore, providerID: provider.credentialID, headerID: editingID) {
                    saveError = genericSaveFailureMessage
                    return
                }
                headers[existingIdx] = CustomHeader(id: editingID, key: k, value: "", isEnabled: previous.isEnabled, isSecret: true)
            } else {
                let resolvedPlain = (previous.isSecret && newHeaderValue.isEmpty) ? (previousSecret ?? "") : newHeaderValue
                headers[existingIdx] = CustomHeader(id: editingID, key: k, value: resolvedPlain, isEnabled: previous.isEnabled, isSecret: false)
            }
            provider.customHeaders = headers
            do {
                try modelContext.save()
                if previous.isSecret && !newHeaderIsSecret {
                    ProviderCredentialStore.deleteHeaderSecret(providerID: provider.credentialID, headerID: editingID)
                }
                newHeaderValue = ""
                saveError = nil
                showHeaderEditorSheet = false
            } catch {
                provider.customHeaders = oldHeaders
                if let previousSecret, previous.isSecret {
                    _ = ProviderCredentialStore.saveHeaderSecret(previousSecret, providerID: provider.credentialID, headerID: editingID)
                } else if !previous.isSecret && newHeaderIsSecret {
                    ProviderCredentialStore.deleteHeaderSecret(providerID: provider.credentialID, headerID: editingID)
                }
                saveError = error.localizedDescription
            }
            return
        }

        let oldHeaders = provider.customHeaders
        guard provider.addCustomHeader(key: k, value: newHeaderValue, isSecret: newHeaderIsSecret) else {
            saveError = genericSaveFailureMessage
            return
        }
        do { try modelContext.save() } catch {
            for header in provider.customHeaders where !oldHeaders.contains(where: { $0.id == header.id }) {
                provider.removeCustomHeader(id: header.id)
            }
            saveError = error.localizedDescription
            return
        }
        newHeaderValue = ""
        saveError = nil
        showHeaderEditorSheet = false
    }

    var addExtraKeySheet: some View {
        let candidates = parsedExtraKeyCandidates()
        return editorSheet(
            title: String(localized: "添加轮询 Key"),
            cancelAction: { newExtraKeyInput = ""; showAddExtraKeySheet = false },
            confirmTitle: "保存",
            confirmDisabled: newExtraKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            confirmBold: true,
            confirmAction: {
                guard editsCurrentAccount, !candidates.isEmpty else { return }
                if let mismatch = candidates.compactMap({ ProviderTemplate.mismatchedIssuer(apiKey: $0, baseURL: provider.baseURL) }).first {
                    saveError = String(localized: "这把密钥的格式属于「\(mismatch.setupName)」，不会发送给当前服务商。")
                    return
                }
                _ = flushPendingAPIKey()
                var remaining = candidates
                var primaryTrimmed = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
                if primaryTrimmed.isEmpty, let first = remaining.first {
                    guard flushPendingAPIKey(overrideValue: first) else {
                        saveError = genericSaveFailureMessage
                        return
                    }
                    apiKeyInput = first
                    primaryTrimmed = first
                    remaining.removeFirst()
                }
                var updated = extraAPIKeys
                for item in remaining where item != primaryTrimmed && !updated.contains(item) {
                    updated.append(item)
                }
                if updated != extraAPIKeys {
                    guard ProviderCredentialStore.saveExtraAPIKeys(updated, for: provider.credentialID) else {
                        saveError = genericSaveFailureMessage
                        return
                    }
                    extraAPIKeys = updated
                }
                newExtraKeyInput = ""
                keySaved = !primaryTrimmed.isEmpty || !extraAPIKeys.isEmpty
                saveError = nil
                showAddExtraKeySheet = false
            }
        ) {
            Section {
                HStack(alignment: .top, spacing: 8) {
                    TextField("输入或粘贴备用 API Key（支持换行或逗号批量粘贴多个）", text: $newExtraKeyInput, axis: .vertical)
                        .lineLimit(2...6)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.subheadline.monospaced())
                    Button {
                        if let clip = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines), !clip.isEmpty {
                            newExtraKeyInput = clip
                        }
                    } label: {
                        Text("粘贴")
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(Color.secondary.opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
                if !candidates.isEmpty {
                    Label("已识别 \(candidates.count) 把有效 Key", systemImage: "key.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } footer: {
                Text("支持一次粘贴多把 Key（按换行或逗号自动拆分去重）。多个 API Key 会按轮询分摊请求；遇 429 限流或 401/402/403 异常时自动冷却并秒切下一个 Key。")
            }
        }
    }
}
