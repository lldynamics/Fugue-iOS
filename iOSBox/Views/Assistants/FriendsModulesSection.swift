import SwiftData
import SwiftUI

enum FriendsModule: Hashable, Identifiable {
    case coach(UUID?), roundtables
    var id: Self { self }
}

struct FriendsModulesSection: View {
    @Binding var destination: FriendsModule?
    @State private var coach = CoachRuntime.shared
    private var preferences: AppPreferences { .shared }

    var body: some View {
        Section {
            if preferences.showsEnglishCoach {
                Button { destination = .coach(nil) } label: {
                    DSRowLabel(title: "语习私教", systemImage: "waveform.and.mic")
                }
                .badge(coach.dueReviewCards(limit: 99).count)
                .accessibilityIdentifier("friends.coach")
                if let paused = coach.resumableFreeSession {
                    Button { destination = .coach(paused.id) } label: {
                        VStack(alignment: .leading, spacing: 0) {
                            DSRowLabel(title: "继续上次练习", systemImage: "play.circle")
                            Text(verbatim: paused.displayTitle).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("friends.resumePractice")
                }
            }
            OptionalModuleControls()
        }
    }
}

struct FriendsModulePresentation: ViewModifier {
    @Binding var destination: FriendsModule?
    let providers: [ProviderConfig]
    let profiles: [PersonaProfile]
    let onOpenConversation: (Conversation) -> Void
    @Environment(\.modelContext) private var context
    @State private var createdChat: Conversation?

    func body(content: Content) -> some View {
        content
            .onAppear { CoachRuntime.shared.absorbLegacyVoicePracticeIfNeeded(in: context) }
            .sheet(item: $destination, onDismiss: {
                if let chat = createdChat {
                    createdChat = nil
                    onOpenConversation(chat)
                }
            }) { route in
                switch route {
                case .coach(let sessionID):
                    ContinueLearningHub(
                        openEnglish: true,
                        sessionID: sessionID,
                        onClose: { destination = nil },
                        onOpenConversation: openChat
                    )
                    .presentationSizing(.page)
                case .roundtables:
                    FriendsRoundtablesSheet(providers: providers, profiles: profiles, onOpenConversation: openChat)
                }
            }
    }

    private func openChat(_ chat: Conversation) {
        createdChat = chat
        destination = nil
    }
}

private struct FriendsRoundtablesSheet: View {
    let providers: [ProviderConfig]
    let profiles: [PersonaProfile]
    let onOpenConversation: (Conversation) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var width
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var creating = false
    @State private var createdChat: Conversation?

    var body: some View {
        NavigationStack {
            Group {
                if width == .regular && !typeSize.isAccessibilitySize {
                    ScrollView {
                        VStack(alignment: .leading, spacing: DS.Spacing.xl) {
                            WorkshopRoundtablesPadStage(providers: providers, profiles: profiles, preferences: .shared,
                                onNeedGroupSetup: { creating = true }, onOpenConversation: onOpenConversation)
                        }
                        .padding()
                    }
                } else {
                    List {
                        WorkshopRoundtablesListSection(providers: providers, profiles: profiles, preferences: .shared,
                            onNeedGroupSetup: { creating = true }, onOpenConversation: onOpenConversation)
                    }
                }
            }
            .navigationTitle("圆桌沙龙")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("完成") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button { creating = true } label: { Label("发起自定义圆桌", systemImage: "plus") }
                }
            }
            .sheet(isPresented: $creating, onDismiss: {
                if let chat = createdChat { onOpenConversation(chat) }
            }) {
                GroupCreationFlow(providers: providers) { chat in
                    createdChat = chat
                    creating = false
                }
            }
        }
    }
}
