import SwiftData
import SwiftUI
import UniformTypeIdentifiers

/// Dual-column iPadOS Settings.app-style workspace that renders the full Provider & Settings
/// directory on the left and displays the selected provider or setting panel live on the right.
struct PadSettingsSplitView: View {
    typealias Destination = SettingsDirectory.Destination

    @Environment(\.modelContext) private var modelContext
    @Query(sort: \ProviderConfig.sortOrder) private var providers: [ProviderConfig]

    @Binding var selection: Destination
    var onClose: (() -> Void)? = nil
    @State private var searchText = ""
    @State private var workspace = SettingsWorkspaceController()
    @State private var preferences = AppPreferences.shared

    private var theme: DS.AccentTheme { preferences.accentTheme }

    private var directory: SettingsDirectory {
        SettingsDirectory(providers: providers, searchText: searchText)
    }

    private var showsProviderToolbarActions: Bool {
        switch selection {
        case .overview, .provider:
            return true
        default:
            return false
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let wide = geometry.size.width >= 660
            NavigationStack {
                HStack(spacing: 0) {
                    if wide || selection == .overview {
                        VStack(spacing: 0) {
                            PadDirectorySearchBar(
                                text: $searchText,
                                placeholder: String(localized: "搜索设置或服务商")
                            )
                            .padding(.horizontal, DS.Spacing.sm)
                            .padding(.top, DS.Spacing.xs)
                            leftDirectory
                        }
                        .frame(width: wide ? min(336, max(248, geometry.size.width * 0.34)) : nil)
                        .background(DS.Surface.grouped)
                    }
                    if wide { Divider() }
                    if wide || selection != .overview {
                        constrainedRightDetail
                            .id(selection)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .navigationTitle(activeNavigationTitle)
                .navigationBarTitleDisplayMode(.inline)
                .navigationBarBackButtonHidden(!wide && selection != .overview)
                .toolbar {
                    if !wide && selection != .overview {
                        ToolbarItem(placement: .topBarLeading) {
                            Button { selection = .overview } label: {
                                Label("设置目录", systemImage: "chevron.backward")
                                    .labelStyle(.titleAndIcon)
                            }
                            .hoverEffect(.highlight)
                        }
                    } else {
                        if let onClose {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("完成", action: onClose)
                            }
                        } else {
                            PadCompactSpaceToolbarContent()
                        }
                    }
                    if showsProviderToolbarActions && (wide || selection == .overview) {
                        settingsToolbarItems
                    } else if let onClose, !wide && selection != .overview {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("完成", action: onClose)
                        }
                    }
                }
            }
        }
        .settingsWorkspaceModals(
            controller: workspace,
            modelContext: modelContext,
            onProviderCreated: { created in
                selection = .provider(created.id)
            },
            onProviderDeleted: { deletedID in
                if selection == .provider(deletedID) {
                    selection = .overview
                }
            }
        )
    }

    @ToolbarContentBuilder
    private var settingsToolbarItems: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            if !providers.isEmpty {
                EditButton()
            }
            if directory.accounts.contains(where: \.isReadyForChat) {
                Button {
                    Task { await workspace.probeAllReadyProviders(directory.accounts) }
                } label: {
                    if workspace.isBatchProbing {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("一键测速", systemImage: "bolt.horizontal.circle")
                    }
                }
                .disabled(workspace.isBatchProbing)
            }

            Button {
                workspace.showAddSheet = true
            } label: {
                Label("手动添加服务商", systemImage: "plus")
            }
        }
    }

    private var leftDirectory: some View {
        List {
            if directory.trimmedSearch.isEmpty {
                Section {
                    Button {
                        workspace.connectionDraft = ProviderSetupDraft()
                    } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("连接模型").font(.subheadline.weight(.semibold))
                                Text("OpenAI 官方、OpenRouter 或其他服务商")
                                    .font(.caption)
                                    .foregroundStyle(DS.Surface.inkSecondary)
                            }
                        } icon: {
                            Image(systemName: "plus.circle.fill")
                                .foregroundStyle(theme.readableText)
                        }
                        .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .accessibilityIdentifier("settings.connectModel")
                }
            }

            if !directory.trimmedSearch.isEmpty && !directory.hasAnyDirectorySearchMatches {
                ContentUnavailableView.search(text: directory.trimmedSearch)
                    .listRowBackground(Color.clear)
            }

            if !directory.filteredAccounts.isEmpty {
                Section("已保存的服务商") {
                    providerRows(directory.filteredAccounts)
                }
            }

            if !directory.filteredPendingProviders.isEmpty {
                Section("待配置的服务商（\(directory.filteredPendingProviders.count)）") {
                    providerRows(directory.filteredPendingProviders)
                }
            }

            if !directory.chatAndDisplayItems.isEmpty || directory.matchesLanguageButton {
                directorySection("对话与显示", items: directory.chatAndDisplayItems) {
                    if directory.matchesLanguageButton {
                        AppLanguageSettingsButton(font: .subheadline)
                            .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
                            .hoverEffect(.highlight)
                            .listRowInsets(EdgeInsets(top: 7, leading: 14, bottom: 7, trailing: 14))
                            .listRowBackground(directoryRowBackground(selected: false))
                    }
                }
            }

            directorySectionIfNonEmpty("用量与联网", items: directory.usageAndNetworkItems)

            if !directory.labItems.isEmpty {
                Section {
                    ForEach(directory.labItems) { mode in
                        navRowVerbatim(.lab(mode), title: mode.title, symbol: "wrench.and.screwdriver")
                    }
                } header: {
                    Text("模型工具").foregroundStyle(DS.Surface.inkSecondary)
                }
            }

            directorySectionIfNonEmpty("高级功能", items: directory.advancedItems)
            directorySectionIfNonEmpty("数据与隐私安全", items: directory.securityItems)
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .accessibilityIdentifier("settings.providerList")
    }

    @ViewBuilder
    private func directorySectionIfNonEmpty(_ header: LocalizedStringKey, items: [SettingsDirectory.Item]) -> some View {
        if !items.isEmpty {
            directorySection(header, items: items) { EmptyView() }
        }
    }

    private func directorySection<Extra: View>(
        _ header: LocalizedStringKey,
        items: [SettingsDirectory.Item],
        @ViewBuilder extra: () -> Extra
    ) -> some View {
        Section {
            ForEach(items) { item in
                navRowVerbatim(item.destination, title: item.title, symbol: item.symbol)
            }
            extra()
        } header: {
            Text(header).foregroundStyle(DS.Surface.inkSecondary)
        }
    }

    private func directoryRowBackground(selected: Bool) -> some View {
        RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous)
            .fill(selected ? theme.softFill : DS.Surface.card)
            .padding(.vertical, 1)
    }

    private func providerRows(_ displayed: [ProviderConfig]) -> some View {
        SettingsProviderRows(workspace: workspace, providers: providers, displayed: displayed, onCloned: { selection = .provider($0.id) }) { provider in
            let isSelected = selection == .provider(provider.id)
            Button { selection = .provider(provider.id) } label: {
                SettingsProviderLabel(provider: provider, workspace: workspace)
                    .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverEffect(.highlight)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .listRowBackground(directoryRowBackground(selected: isSelected))
        }
    }

    private func navRowVerbatim(_ dest: Destination, title: String, symbol: String) -> some View {
        let isSelected = selection == dest
        return Button {
            selection = dest
        } label: {
            HStack(spacing: DS.Spacing.xs) {
                Label { Text(verbatim: title) } icon: { Image(systemName: symbol) }
                    .font(.subheadline.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? theme.readableText : .primary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let badge = workspace.badge(for: dest) {
                    Text(badge.text)
                        .font(.caption2)
                        .foregroundStyle(badge.color)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
            .contentShape(Rectangle())
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("settings.\(dest.storageKey)")
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .listRowInsets(EdgeInsets(top: 7, leading: 14, bottom: 7, trailing: 14))
        .listRowBackground(directoryRowBackground(selected: isSelected))
    }

    private var activeNavigationTitle: String {
        switch selection {
        case .overview:
            return String(localized: "服务商与设置")
        case .provider(let id):
            return providers.first(where: { $0.id == id })?.name ?? String(localized: "服务商与设置")
        case .lab(let mode):
            return mode.title
        case .usageLedger:
            return String(localized: "用量与测速")
        default:
            return directory.allDirectoryNavItems.first(where: { $0.destination == selection })?.title ?? String(localized: "服务商与设置")
        }
    }

    @ViewBuilder
    private var constrainedRightDetail: some View {
        if case .overview = selection {
            rightDetail
        } else {
            rightDetail
                .frame(maxWidth: 920)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(DS.Surface.grouped.ignoresSafeArea())
        }
    }

    @ViewBuilder
    private var rightDetail: some View {
        switch selection {
        case .overview:
            providersOverviewPanel
        case .provider(let id):
            if let provider = providers.first(where: { $0.id == id }) {
                ProviderDetailView(provider: provider, correctKey: { workspace.connectionDraft = $0 })
                    .id(provider.credentialID)
            } else {
                providersOverviewPanel
            }
        default:
            SettingsDetailPanel(selection: selection, workspace: workspace, onClose: onClose)
        }
    }

    private var providersOverviewPanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DS.Spacing.xl) {
                HStack(alignment: .top, spacing: DS.Spacing.md) {
                    DSIconTile(systemImage: "lock.shield.fill", tint: DS.StatusText.success, size: 44, cornerRadius: DS.Radius.md)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("纯客户端本地直连")
                            .font(.headline)
                        Text("API Key 加密存储于 iOS 系统 Keychain，所有请求由本机直接发往你配置的 API 地址。")
                            .font(.subheadline)
                            .foregroundStyle(DS.Surface.inkSecondary)
                    }
                    Spacer()
                    Button {
                        workspace.connectionDraft = ProviderSetupDraft()
                    } label: {
                        Text("连接模型")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(theme.solidForeground)
                            .padding(.horizontal, DS.Spacing.lg)
                            .frame(minHeight: DS.TouchTarget.minimum)
                            .background(theme.solidFill, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.lift)
                }
                .dsCard(cornerRadius: DS.Radius.lg, fill: DS.Surface.card, padding: DS.Spacing.lg)

                if directory.accounts.isEmpty {
                    ContentUnavailableView {
                        Label("尚未配置服务商账号", systemImage: "bolt.horizontal.circle")
                    } description: {
                        Text("点击「连接模型」选择服务商并验证密钥，或从左侧进入阅读偏好、用量与加密同步设置。")
                    }
                    .padding(.vertical, 32)
                } else {
                    VStack(alignment: .leading, spacing: DS.Spacing.md) {
                        Text("已保存的服务商")
                            .font(.headline)

                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: 220, maximum: 320), spacing: DS.Spacing.md)],
                            spacing: DS.Spacing.md
                        ) {
                            ForEach(directory.accounts) { provider in
                                Button {
                                    selection = .provider(provider.id)
                                } label: {
                                    VStack(alignment: .leading, spacing: DS.Spacing.sm) {
                                        HStack {
                                            DSIconTile(
                                                systemImage: provider.iconSymbol,
                                                tint: provider.isEnabled ? Color(hex: provider.accentHex) : .secondary,
                                                size: 36,
                                                cornerRadius: DS.Radius.sm
                                            )
                                            Spacer()
                                            if let ms = workspace.probeTimeMs(for: provider.id) {
                                                Text("\(ms) ms")
                                                    .font(.caption.monospacedDigit().weight(.semibold))
                                                    .foregroundStyle(DS.StatusText.success)
                                            }
                                        }
                                        Text(verbatim: provider.name)
                                            .font(.headline)
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Text("已启用 \(provider.enabledModels.count) 个模型")
                                            .font(.caption)
                                            .foregroundStyle(DS.Surface.inkSecondary)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .dsCard(cornerRadius: DS.Radius.lg, fill: DS.Surface.card, padding: DS.Spacing.md)
                                }
                                .buttonStyle(.plain)
                                .hoverEffect(.highlight)
                            }
                        }
                    }
                }

                VStack(alignment: .leading, spacing: DS.Spacing.md) {
                    Text("数据与隐私安全")
                        .font(.headline)

                    LazyVGrid(
                        columns: [
                            GridItem(.flexible(minimum: 220), spacing: DS.Spacing.md),
                            GridItem(.flexible(minimum: 220), spacing: DS.Spacing.md)
                        ],
                        spacing: DS.Spacing.md
                    ) {
                        overviewShortcutCard(
                            dest: .backupAndPrivacy,
                            title: "导出与恢复备份",
                            symbol: "externaldrive.badge.timemachine",
                            tint: .teal
                        )
                        overviewShortcutCard(
                            dest: .webDAV,
                            title: "WebDAV 加密云同步",
                            symbol: "icloud.and.arrow.up",
                            tint: .blue
                        )
                        overviewShortcutCard(
                            dest: .s3Sync,
                            title: "S3 / R2 加密对象存储同步",
                            symbol: "externaldrive.badge.icloud",
                            tint: .indigo
                        )
                        overviewShortcutCard(
                            dest: .privacyLock,
                            title: "隐私锁与防窥遮罩",
                            symbol: AppLockController.shared.biometryKind.systemImage,
                            tint: theme.readableText
                        )
                        overviewShortcutCard(
                            dest: .about,
                            title: "关于与隐私声明",
                            symbol: "info.circle",
                            tint: .orange
                        )
                    }
                }
            }
            .frame(maxWidth: 880, alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(DS.Spacing.xl)
        }
        .background(DS.Surface.canvas)
    }

    private func overviewShortcutCard(
        dest: Destination,
        title: LocalizedStringKey,
        symbol: String,
        tint: Color
    ) -> some View {
        Button {
            selection = dest
        } label: {
            HStack(spacing: DS.Spacing.md) {
                DSIconTile(systemImage: symbol, tint: tint, size: 36, cornerRadius: DS.Radius.sm)
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
            .dsCard(cornerRadius: DS.Radius.lg, fill: DS.Surface.card, padding: DS.Spacing.md)
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
    }

}
