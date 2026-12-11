import SwiftData
import SwiftUI

struct BookshelfSheet: View {
    let onClose: () -> Void
    @Environment(\.modelContext) private var modelContext
    @Environment(WorkspaceNavigation.self) private var workspaceNavigation: WorkspaceNavigation?
    @Query(sort: \ProviderConfig.sortOrder) private var providers: [ProviderConfig]
    @Query(sort: \BookVolume.importedAt, order: .reverse) private var books: [BookVolume]
    @Query private var readingStates: [ShelfReadingState]

    @State private var showBookFriends = false
    @State private var preselectedBookID: UUID?
    @State private var pickingBookFile = false
    @State private var importingBook = false
    @State private var startingLibraryDiscussion = false
    @State private var createdLibraryChatID: UUID?
    @State private var showingReadingNotes = false
    @State private var bookToRemove: BookVolume?
    @State private var bookError: String?
    @State private var preferences = AppPreferences.shared
    @State private var ocrQueue = BackgroundPDFOCRQueue.shared

    private var theme: DS.AccentTheme { preferences.accentTheme }

    var body: some View {
        NavigationStack {
            List {
                WorkshopBookshelfSection(
                    books: books,
                    readingStates: readingStates,
                    ocrQueue: ocrQueue,
                    importingBook: importingBook,
                    theme: theme,
                    onStartLibraryDiscussion: { startingLibraryDiscussion = true },
                    onPickBookFile: { pickingBookFile = true },
                    onShowReadingNotes: { showingReadingNotes = true },
                    onStartKnowledgeChat: { book, newDiscussion in
                        startKnowledgeChat(with: book, newDiscussion: newDiscussion)
                    },
                    onCreateBookFriend: { book in
                        preselectedBookID = book.id
                        showBookFriends = true
                    },
                    onRemoveBook: { bookToRemove = $0 }
                )
            }
            .scrollContentBackground(.hidden)
            .background(DS.Surface.grouped)
            .navigationTitle("书架")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("完成", action: onClose) }
            }
            .bookshelfSharedModals(
                showingReadingNotes: $showingReadingNotes,
                startingLibraryDiscussion: $startingLibraryDiscussion,
                pickingBookFile: $pickingBookFile,
                bookToRemove: $bookToRemove,
                bookError: $bookError,
                providers: providers,
                preferences: preferences,
                modelContext: modelContext,
                onCreatedChat: { createdLibraryChatID = $0.id },
                onDismissCreatedChat: routeCreatedLibraryChatIfNeeded,
                onImportBookURL: importBookToShelf
            )
            .sheet(isPresented: $showBookFriends, onDismiss: routeCreatedLibraryChatIfNeeded) {
                BookFriendSetupSheet(initialBookID: preselectedBookID) { chat in
                    createdLibraryChatID = chat.id
                    showBookFriends = false
                }
            }
        }
    }

    private func openConversationInCurrentWindow(_ id: UUID, openOriginal: Bool = false) {
        BookshelfReadingMetrics.openConversationInCurrentWindow(id, openOriginal: openOriginal, navigation: workspaceNavigation)
    }

    private func routeCreatedLibraryChatIfNeeded() {
        guard let id = createdLibraryChatID else { return }
        createdLibraryChatID = nil
        onClose()
        openConversationInCurrentWindow(id)
    }

    private func startKnowledgeChat(with book: BookVolume, newDiscussion: Bool = false) {
        do {
            let chat = try BookshelfReadingMetrics.startKnowledgeChat(
                with: book,
                newDiscussion: newDiscussion,
                providers: providers,
                preferences: preferences,
                in: modelContext
            )
            onClose()
            openConversationInCurrentWindow(chat.id, openOriginal: !newDiscussion)
        } catch {
            bookError = error.localizedDescription
        }
    }

    private func importBookToShelf(_ url: URL) {
        importingBook = true
        Task { @MainActor in
            defer { importingBook = false }
            do {
                preselectedBookID = try await BookImporter.importToShelf(url, in: modelContext).id
            } catch {
                bookError = error.localizedDescription
            }
        }
    }
}
