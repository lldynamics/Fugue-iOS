import Foundation
import SwiftData
import SwiftUI
import UniformTypeIdentifiers
import FuguePersistence

struct BookshelfReadingSession {
    let book: BookVolume
    let chat: Conversation
    let chapterTitle: String?
    let chapterIndex: Int?
}

/// Shared O(N) reading-state, cover rendering, and modal infrastructure used across iPhone and iPad
/// bookshelf, library, and workshop surfaces.
enum BookshelfReadingMetrics {
    private static let coverAccents: [DS.AccentTheme] = [.vermilion, .teal, .cobalt, .amber, .indigo, .graphite]

    static func savedChapterMap(from readingStates: [ShelfReadingState]) -> [UUID: Int] {
        Dictionary(readingStates.map { ($0.bookID, $0.chapter) }, uniquingKeysWith: { first, _ in first })
    }

    static func lastReadDateMap(
        readingStates: [ShelfReadingState],
        conversations: [Conversation]
    ) -> [UUID: Date] {
        var map: [UUID: Date] = [:]
        map.reserveCapacity(readingStates.count)
        for state in readingStates {
            if let ts = state.updatedTimestamp, ts > 0 {
                let candidate = Date(timeIntervalSince1970: ts)
                map[state.bookID] = max(candidate, map[state.bookID] ?? .distantPast)
            }
        }
        for chat in conversations {
            guard let id = chat.readingVolumeID else { continue }
            map[id] = max(chat.updatedAt, map[id] ?? .distantPast)
        }
        return map
    }

    static func activeReadingSession(
        books: [BookVolume],
        conversations: [Conversation],
        chapterMap: [UUID: Int],
        readDates: [UUID: Date]
    ) -> BookshelfReadingSession? {
        guard !books.isEmpty else { return nil }
        let byID = Dictionary(books.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let candidates = conversations.lazy.compactMap { chat -> (BookVolume, Conversation, Date)? in
            guard let id = chat.readingVolumeID,
                  let book = byID[id],
                  chat.isCompanion(for: id) else { return nil }
            let stamp = max(chat.updatedAt, readDates[id] ?? .distantPast)
            return (book, chat, stamp)
        }
        guard let best = candidates.max(by: { $0.2 < $1.2 }) else { return nil }
        let (book, chat, _) = best
        let index = BookshelfChapterPosition(savedIndex: chapterMap[book.id], count: book.chapterTitles.count)?.index
        let chapter = index.map { book.chapterTitles[$0] }
        return BookshelfReadingSession(book: book, chat: chat, chapterTitle: chapter, chapterIndex: index)
    }

    static func coverColor(for book: BookVolume) -> Color {
        let hash = book.id.uuidString.unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) }
        return coverAccents[abs(hash % coverAccents.count)].solidFill
    }

    @MainActor
    static func openConversationInCurrentWindow(
        _ id: UUID,
        openOriginal: Bool = false,
        navigation: WorkspaceNavigation?
    ) {
        if let navigation {
            navigation.openConversation(id: id, openOriginal: openOriginal)
        } else {
            if openOriginal { SystemEntryRouter.shared.openOriginalForChatID = id }
            SystemEntryRouter.shared.conversationID = id
        }
    }

    @MainActor
    static func openCitation(
        _ citation: ReadingCitation,
        providers: [ProviderConfig],
        preferences: AppPreferences,
        in context: ModelContext
    ) throws -> Conversation {
        guard let book = try BookLibrary.find(citation.volumeID, in: context) else {
            throw BookImportError.unavailable
        }
        let target = preferences.initialTarget(from: ProviderConfig.readyTargets(in: providers))
        let chat = try BookLibrary.companion(for: book, newDiscussion: false, target: target, in: context)
        try ChatDraftStore.shared.state(for: chat.id).addReadingCitation(citation)
        return chat
    }
}

struct BookshelfBookCover: View {
    let title: String?
    let color: Color
    var width: CGFloat? = nil
    let height: CGFloat
    var cornerRadius: CGFloat = DS.Radius.sm
    var spineWidth: CGFloat = 6
    var titleFont: Font = .system(.caption2, design: .serif).weight(.bold)
    var titlePadding: EdgeInsets = EdgeInsets(top: 0, leading: 6, bottom: 6, trailing: 6)

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(color)
                .frame(width: width, height: height)
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(Color.black.opacity(0.16))
                        .frame(width: spineWidth)
                        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                }
            if let title {
                // Decorative: cap the type size so the title always stays inside the cover.
                Text(verbatim: title)
                    .font(titleFont)
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .minimumScaleFactor(0.7)
                    .dynamicTypeSize(...DynamicTypeSize.large)
                    .padding(titlePadding)
                    .frame(maxWidth: width, alignment: .leading)
            }
        }
        .frame(width: width, height: height, alignment: .bottomLeading)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .accessibilityHidden(true)
    }
}

struct BookshelfOCRJobsSection: View {
    let queue: BackgroundPDFOCRQueue
    let theme: DS.AccentTheme

    var body: some View {
        if !queue.orderedJobs.isEmpty {
            VStack(alignment: .leading, spacing: DS.Spacing.sm) {
                ForEach(queue.orderedJobs) { job in
                    PDFOCRJobRow(job: job, queue: queue, theme: theme)
                        .dsCard(cornerRadius: DS.Radius.md, fill: DS.Surface.card)
                }
            }
        }
    }
}

/// Each bookshelf owns its presentation state. A created chat opens only after
/// the sheet dismisses, in the window that started the action.
@MainActor @Observable
final class BookshelfPresentation {
    var showingReadingNotes = false
    var startingLibraryDiscussion = false
    var pickingBookFile = false
    var importingBook = false
    var showBookFriends = false
    var preselectedBookID: UUID?
    var bookToRemove: BookVolume?
    var bookError: String?
    var createdChat: Conversation?

    func finish(_ open: (Conversation) -> Void) {
        guard let chat = createdChat else { return }
        createdChat = nil
        if !chat.isDeleted { open(chat) }
    }

    func start(_ book: BookVolume, newDiscussion: Bool, providers: [ProviderConfig], in context: ModelContext,
               navigation: WorkspaceNavigation?, close: () -> Void = {}) {
        do {
            let target = AppPreferences.shared.initialTarget(from: ProviderConfig.readyTargets(in: providers))
            let chat = try BookLibrary.companion(for: book, newDiscussion: newDiscussion, target: target, in: context)
            close()
            BookshelfReadingMetrics.openConversationInCurrentWindow(chat.id, openOriginal: !newDiscussion, navigation: navigation)
        } catch { bookError = error.localizedDescription }
    }

    func importBook(_ url: URL, in context: ModelContext) {
        guard !importingBook else { return }
        importingBook = true
        Task {
            defer { importingBook = false }
            do { preselectedBookID = try await BookImporter.importToShelf(url, in: context).id }
            catch { bookError = error.localizedDescription }
        }
    }
}

struct BookshelfSharedModalsModifier: ViewModifier {
    @Environment(\.modelContext) private var modelContext
    @Bindable var shelf: BookshelfPresentation
    let providers: [ProviderConfig]
    let open: (Conversation) -> Void

    private func onDismissCreatedChat() { shelf.finish(open) }

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $shelf.showBookFriends, onDismiss: onDismissCreatedChat) {
                BookFriendSetupSheet(initialBookID: shelf.preselectedBookID) { chat in
                    shelf.createdChat = chat
                    shelf.showBookFriends = false
                }
            }
            .sheet(isPresented: $shelf.showingReadingNotes, onDismiss: onDismissCreatedChat) {
                ShelfReadingNotesSheet { citation in
                    do {
                        let chat = try BookshelfReadingMetrics.openCitation(
                            citation,
                            providers: providers,
                            preferences: .shared,
                            in: modelContext
                        )
                        shelf.createdChat = chat
                        shelf.showingReadingNotes = false
                    } catch {
                        shelf.bookError = error.localizedDescription
                    }
                }
            }
            .sheet(isPresented: $shelf.startingLibraryDiscussion, onDismiss: onDismissCreatedChat) {
                LibraryDiscussionSheet { chat in
                    shelf.createdChat = chat
                    shelf.startingLibraryDiscussion = false
                }
            }
            .confirmationDialog(
                "从书架移除这本书？",
                isPresented: Binding(get: { shelf.bookToRemove != nil }, set: { if !$0 { shelf.bookToRemove = nil } }),
                presenting: shelf.bookToRemove
            ) { volume in
                Button("从书架移除", role: .destructive) {
                    do {
                        try BookLibrary.remove(volume, in: modelContext)
                    } catch {
                        shelf.bookError = error.localizedDescription
                    }
                    shelf.bookToRemove = nil
                }
                Button("取消", role: .cancel) { shelf.bookToRemove = nil }
            } message: { _ in
                Text("已有聊天记录和引用会保留。继续与这本书的好友聊天时，需要重新导入同一版本。")
            }
            .fileImporter(
                isPresented: $shelf.pickingBookFile,
                allowedContentTypes: BookImporter.sourceContentTypes
            ) { result in
                switch result {
                case .success(let url):
                    shelf.importBook(url, in: modelContext)
                case .failure(let failure):
                    if (failure as NSError).code != NSUserCancelledError {
                        shelf.bookError = failure.localizedDescription
                    }
                }
            }
            .alert("书籍提示", isPresented: Binding(get: { shelf.bookError != nil }, set: { if !$0 { shelf.bookError = nil } })) {
                Button("好", role: .cancel) { shelf.bookError = nil }
            } message: {
                Text(verbatim: shelf.bookError ?? "")
            }
    }
}
