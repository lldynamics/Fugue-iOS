import SwiftData
import SwiftUI

struct SettingsProviderRows<Row: View>: View {
    @Environment(\.modelContext) private var modelContext
    let workspace: SettingsWorkspaceController
    let providers: [ProviderConfig]
    let displayed: [ProviderConfig]
    let onCloned: (ProviderConfig) -> Void
    @ViewBuilder let row: (ProviderConfig) -> Row

    private func toggleProviderEnabled(_ provider: ProviderConfig) {
        let next = !provider.isEnabled
        provider.setEnabled(next)
        if let pending = try? PendingProviderActivation.find(provider.id, in: modelContext) { modelContext.delete(pending) }
        if !next {
            try? SystemIntegration.shared.setEnabled(false, provider: provider, context: modelContext)
        }
        try? modelContext.save()
    }

    private func cloneProvider(_ source: ProviderConfig) {
        let baseName = "\(source.name) " + String(localized: "副本")
        var candidateName = baseName
        let existingNames = Set(providers.map(\.name))
        var suffix = 2
        while existingNames.contains(candidateName) {
            candidateName = "\(baseName) \(suffix)"
            suffix += 1
        }
        let nonSecretHeaders = source.customHeaders.filter { !$0.isSecret }
        let cloned = ProviderConfig(
            name: candidateName,
            protocolType: source.protocolType,
            baseURL: source.baseURL,
            iconSymbol: source.iconSymbol,
            accentHex: source.accentHex,
            isEnabled: true,
            sortOrder: Int(Date().timeIntervalSince1970),
            models: source.models,
            customHeaders: nonSecretHeaders,
            notes: source.notes
        )
        if source.idleTimeoutSeconds > 0 {
            cloned.idleTimeoutSeconds = source.idleTimeoutSeconds
        }
        modelContext.insert(cloned)
        do {
            try modelContext.save()
            onCloned(cloned)
        } catch {
            modelContext.delete(cloned)
            cloned.deleteAllSecrets()
        }
    }

    var body: some View {
        ForEach(displayed) { provider in
            row(provider)
                .swipeActions(edge: .leading, allowsFullSwipe: true) {
                    Button {
                        toggleProviderEnabled(provider)
                    } label: {
                        Label(
                            provider.isEnabled ? String(localized: "停用") : String(localized: "启用"),
                            systemImage: provider.isEnabled ? "pause.circle" : "play.circle"
                        )
                    }
                    .tint(provider.isEnabled ? .orange : .green)
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button(role: .destructive) { workspace.providerPendingDeletion = provider } label: {
                        Label("删除", systemImage: "trash")
                    }
                    Button {
                        cloneProvider(provider)
                    } label: {
                        Label("克隆", systemImage: "doc.on.doc")
                    }
                    .tint(.indigo)
                }
                .contextMenu {
                    Button {
                        toggleProviderEnabled(provider)
                    } label: {
                        Label(
                            provider.isEnabled ? String(localized: "停用该服务商") : String(localized: "启用该服务商"),
                            systemImage: provider.isEnabled ? "pause.circle" : "play.circle"
                        )
                    }
                    if provider.isReadyForChat {
                        Button {
                            Task { await workspace.probeSingleProvider(provider) }
                        } label: {
                            Label("测试连通性", systemImage: "bolt.horizontal.circle")
                        }
                    }
                    Button {
                        cloneProvider(provider)
                    } label: {
                        Label("克隆服务商配置", systemImage: "doc.on.doc")
                    }
                    Divider()
                    Button(role: .destructive) {
                        workspace.providerPendingDeletion = provider
                    } label: {
                        Label("删除", systemImage: "trash")
                    }
                }
        }
        .onMove { offsets, destination in
            moveProviders(displayed, from: offsets, to: destination)
        }
    }

    private func moveProviders(_ displayed: [ProviderConfig], from source: IndexSet, to destination: Int) {
        var moved = displayed
        moved.move(fromOffsets: source, toOffset: destination)
        let shownIDs = Set(displayed.map(\.id))
        var iterator = moved.makeIterator()
        let reordered = providers.map { shownIDs.contains($0.id) ? (iterator.next() ?? $0) : $0 }
        for (index, provider) in reordered.enumerated() where provider.sortOrder != index {
            provider.sortOrder = index
        }
        try? modelContext.save()
    }

}

struct SettingsProviderLabel: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let provider: ProviderConfig
    let workspace: SettingsWorkspaceController

    var body: some View {
        let keyCount = provider.allAPIKeys.count
        let hasKey = provider.hasAuthentication
        let isLocal = NetworkLocation.isLocalOrPrivate(baseURL: provider.baseURL)
        let statusText: String = {
            if !provider.isEnabled { return String(localized: "已停用") }
            if keyCount >= 2 { return String(localized: "Key 池 (\(keyCount))") }
            if hasKey { return String(localized: "Key 已配置") }
            if isLocal { return String(localized: "本地地址") }
            return String(localized: "待填 Key")
        }()
        let statusColor: Color = {
            if !provider.isEnabled { return .secondary }
            return (hasKey || isLocal) ? .green : .orange
        }()
        let trimmedNote = provider.notes.trimmingCharacters(in: .whitespacesAndNewlines)

        HStack(spacing: DS.Spacing.md) {
            DSIconTile(
                systemImage: provider.iconSymbol,
                tint: provider.isEnabled ? Color(hex: provider.accentHex) : .secondary,
                size: 40,
                cornerRadius: DS.Radius.sm
            )

            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                let titleLayout = dynamicTypeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: DS.Spacing.xxs))
                    : AnyLayout(HStackLayout(spacing: DS.Spacing.xs))
                titleLayout {
                    Text(provider.name)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(provider.isEnabled ? .primary : .secondary)

                    DSBadge(text: provider.protocolType.shortBadge, style: .neutral)
                }

                let statusLayout = dynamicTypeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: DS.Spacing.xxs))
                    : AnyLayout(HStackLayout(spacing: DS.Spacing.sm))
                statusLayout {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(statusColor)
                            .frame(width: 6, height: 6)
                            .accessibilityHidden(true)
                        Text(statusText)
                            .font(.caption2)
                            .foregroundStyle(provider.isEnabled ? .primary : .secondary)
                    }

                    Text("已启用 \(provider.enabledModels.count) 个模型")
                        .font(.caption2)
                        .foregroundStyle(.secondary)

                    let coolingCount = provider.isEnabled
                        ? APIKeyPoolRouter.shared.coolingKeyCount(
                            keys: provider.allAPIKeys,
                            protocolType: provider.protocolType,
                            baseURL: provider.baseURL
                        )
                        : 0
                    if coolingCount > 0 {
                        Text("冷却 \(coolingCount)")
                            .font(.caption2.monospacedDigit().weight(.medium))
                            .foregroundStyle(DS.StatusText.warning)
                    }

                    if let balance = workspace.balanceStore.snapshot(for: provider) {
                        Text(verbatim: balance.formattedAvailable)
                            .font(.caption2.monospacedDigit().weight(.medium))
                            .foregroundStyle(.secondary)
                    }

                    if let probe = workspace.probeStates[provider.id] {
                        switch probe {
                        case .testing:
                            ProgressView().controlSize(.mini)
                        case .ok(let ms):
                            Text("\(ms) ms")
                                .font(.caption2.monospacedDigit().weight(.medium))
                                .foregroundStyle(DS.StatusText.success)
                        case .failed:
                            Text("连接异常")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(DS.StatusText.error)
                        }
                    }
                }

                if !trimmedNote.isEmpty {
                    Text(trimmedNote)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 2)
    }
}
