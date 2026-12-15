import SwiftData
import SwiftUI
import FuguePersistence

struct BookshelfSheet: View {
    let onClose: () -> Void
    @Environment(\.modelContext) private var modelContext
    @Environment(WorkspaceNavigation.self) private var workspaceNavigation: WorkspaceNavigation?
    @Query(sort: \ProviderConfig.sortOrder) private var providers: [ProviderConfig]
    @Query(sort: \BookVolume.importedAt, order: .reverse) private var books: [BookVolume]
    @Query private var readingStates: [ShelfReadingState]

    @State private var shelf = BookshelfPresentation()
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
                    importingBook: shelf.importingBook,
                    theme: theme,
                    onStartLibraryDiscussion: { shelf.startingLibraryDiscussion = true },
                    onPickBookFile: { shelf.pickingBookFile = true },
                    onShowReadingNotes: { shelf.showingReadingNotes = true },
                    onStartKnowledgeChat: { book, newDiscussion in
                        shelf.start(book, newDiscussion: newDiscussion, providers: providers, in: modelContext,
                                    navigation: workspaceNavigation, close: onClose)
                    },
                    onCreateBookFriend: { book in
                        shelf.preselectedBookID = book.id
                        shelf.showBookFriends = true
                    },
                    onRemoveBook: { shelf.bookToRemove = $0 }
                )
            }
            .scrollContentBackground(.hidden)
            .background(DS.Surface.grouped)
            .navigationTitle("书架")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("完成", action: onClose) }
            }
            .modifier(BookshelfSharedModalsModifier(shelf: shelf, providers: providers) { chat in
                onClose()
                BookshelfReadingMetrics.openConversationInCurrentWindow(chat.id, navigation: workspaceNavigation)
            })
        }
    }
}
