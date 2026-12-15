import SwiftData
import SwiftUI

enum FriendsModule: Hashable, Identifiable {
    case coach(UUID?)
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
                }
            }
    }

    private func openChat(_ chat: Conversation) {
        createdChat = chat
        destination = nil
    }
}
