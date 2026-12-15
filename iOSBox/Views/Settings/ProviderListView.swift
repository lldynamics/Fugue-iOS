import SwiftUI
import SwiftData
import UniformTypeIdentifiers
import FugueCore
import FuguePersistence

struct ProviderListView: View {
    var onClose: (() -> Void)? = nil

    @Environment(\.modelContext) private var modelContext
    @Query(sort: \ProviderConfig.sortOrder) private var providers: [ProviderConfig]

    @State private var workspace = SettingsWorkspaceController()
    @State private var searchText = ""
    @State private var navigationPath = NavigationPath()

    var body: some View {
        NavigationStack(path: $navigationPath) {
            List {
                let directory = SettingsDirectory(providers: providers, searchText: searchText)
                if directory.trimmedSearch.isEmpty {
                    connectModelSection
                }
                if !directory.trimmedSearch.isEmpty && !directory.hasAnyDirectorySearchMatches {
                    ContentUnavailableView.search(text: directory.trimmedSearch)
                }
                let accounts = directory.filteredAccounts
                let pending = directory.filteredPendingProviders
                if !accounts.isEmpty {
                    Section {
                        providerRows(accounts)
                    } header: {
                        Text("已保存的服务商")
                    }
                }
                if !pending.isEmpty {
                    Section {
                        if directory.trimmedSearch.isEmpty {
                            DisclosureGroup {
                                providerRows(pending)
                            } label: {
                                Label("待配置的服务商（\(pending.count)）", systemImage: "hourglass")
                            }
                        } else {
                            providerRows(pending)
                        }
                    }
                }

                if !directory.chatAndDisplayItems.isEmpty || directory.matchesLanguageButton {
                    Section("对话与显示") {
                        settingLinks(directory.chatAndDisplayItems)
                        if directory.matchesLanguageButton { AppLanguageSettingsButton() }
                    }
                }
                if !directory.usageAndBudgetItems.isEmpty {
                    Section { settingLinks(directory.usageAndBudgetItems) } header: { Text("费用与预算", tableName: "AdvancedSettings") }
                }
                if !directory.advancedItems.isEmpty || directory.trimmedSearch.isEmpty {
                    Section("高级功能") {
                        settingLinks(directory.advancedItems)
                        if directory.trimmedSearch.isEmpty { protocolGuide }
                    }
                }
                if !directory.securityItems.isEmpty {
                    Section {
                        if directory.trimmedSearch.isEmpty {
                            backupActions
                            settingLinks(directory.securityItems.filter { $0.destination != .backupAndPrivacy })
                        } else {
                            settingLinks(directory.securityItems)
                        }
                    } header: {
                        Text("数据与隐私安全")
                    } footer: {
                        if directory.trimmedSearch.isEmpty {
                            Text("导入会补回缺失的对话、附件与分支，并保留本机已有配置。普通备份会省略密钥、敏感请求头及自定义路径地址；使用「加密导出完整备份」时才会以密码加密包含 API Key 与完整连接地址。")
                        }
                    }
                }
            }
            .accessibilityIdentifier("settings.providerList")
            .scrollContentBackground(.hidden)
            .background(DS.Surface.grouped)
            .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: Text("搜索设置或服务商"))
            .navigationTitle("服务商与设置")
            .navigationDestination(for: SettingsDirectory.Destination.self) { destination in
                SettingsDetailPanel(selection: destination, workspace: workspace, onClose: onClose)
            }
            .toolbar {
                ToolbarItem(placement: onClose != nil ? .cancellationAction : .topBarLeading) {
                    if let onClose {
                        Button("完成", action: onClose)
                            .tint(.primary)
                    } else if !providers.isEmpty {
                        EditButton()
                    }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if onClose != nil && !providers.isEmpty {
                        EditButton()
                    }
                    Button {
                        workspace.showAddSheet = true
                    } label: {
                        Label("手动添加服务商", systemImage: "plus")
                    }
                }
            }
            .navigationDestination(for: ProviderConfig.self) { provider in
                ProviderDetailView(provider: provider, correctKey: { workspace.connectionDraft = $0 })
                    .id(provider.credentialID)
            }
        }
        .settingsWorkspaceModals(
            controller: workspace,
            modelContext: modelContext,
            onProviderCreated: { created in
                navigationPath.append(created)
            },
            onQuickSetupCompleted: { provider in
                navigationPath = NavigationPath([provider])
            }
        )
    }

    private var connectModelSection: some View {
        Section {
            Button {
                workspace.connectionDraft = ProviderSetupDraft()
            } label: {
                Label {
                    VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                        Text("连接模型").font(.headline)
                        Text("选择提供 API Key 的服务商")
                            .font(.subheadline).foregroundStyle(Color(uiColor: .label))
                    }
                } icon: {
                    Image(systemName: "plus.circle")
                }
                .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("settings.connectModel")
        }
    }

    private var protocolGuide: some View {
        DisclosureGroup {
            ForEach(APIProtocolType.allCases) { proto in
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: proto.symbolName)
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 22)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(proto.displayName)
                            .font(.footnote.weight(.semibold))
                        Text(proto.subtitle)
                            .font(.caption)
                    }
                }
                .padding(.vertical, 2)
                .foregroundStyle(.primary)
            }
        } label: {
            Label("查看支持的 API 协议说明", systemImage: "doc.text.magnifyingglass")
        }
    }

    private var backupActions: some View {
        SettingsBackupActionRows(
            workspace: workspace,
            modelContext: modelContext,
            directConnectSubtitle: "API Key 加密存储于 iOS 系统 Keychain，所有请求由手机直接发往你配置的 API 地址。",
            shareTint: .accentColor,
            rowFont: .subheadline
        )
    }

    private func settingLinks(_ items: [SettingsDirectory.Item]) -> some View {
        ForEach(items) { item in
            NavigationLink(value: item.destination) {
                HStack {
                    Label(item.title, systemImage: item.symbol)
                    if let badge = workspace.badge(for: item.destination) {
                        Spacer()
                        Text(badge.text)
                            .font(.caption)
                            .foregroundStyle(badge.color)
                    }
                }
            }
            .accessibilityIdentifier("settings.\(item.destination.storageKey)")
        }
    }

    private func providerRows(_ displayed: [ProviderConfig]) -> some View {
        SettingsProviderRows(workspace: workspace, providers: providers, displayed: displayed, onCloned: { navigationPath.append($0) }) { provider in
            NavigationLink(value: provider) {
                SettingsProviderLabel(provider: provider, workspace: workspace)
            }
        }
    }
}
