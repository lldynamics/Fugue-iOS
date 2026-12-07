import Foundation
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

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
                if let existing = map[state.bookID] {
                    if candidate > existing { map[state.bookID] = candidate }
                } else {
                    map[state.bookID] = candidate
                }
            }
        }
        for chat in conversations {
            guard let id = chat.readingVolumeID else { continue }
            if let existing = map[id] {
                if chat.updatedAt > existing { map[id] = chat.updatedAt }
            } else {
                map[id] = chat.updatedAt
            }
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
        let index = chapterMap[book.id].map { min(max(0, $0), max(0, book.chapterTitles.count - 1)) }
        let chapter = index.flatMap { book.chapterTitles.indices.contains($0) ? book.chapterTitles[$0] : nil }
        return BookshelfReadingSession(book: book, chat: chat, chapterTitle: chapter, chapterIndex: index)
    }

    static func chapterProgress(
        for book: BookVolume,
        savedChapter: Int?
    ) -> (total: Int, currentIndex: Int?, progress: Double) {
        let total = max(book.chapterTitles.count, 1)
        let currentIndex = savedChapter.map { min(max(0, $0), total - 1) }
        let progress = currentIndex.map { Double($0 + 1) / Double(total) } ?? 0
        return (total, currentIndex, progress)
    }

    static func coverColor(for book: BookVolume) -> Color {
        let hash = book.id.uuidString.unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) }
        return coverAccents[abs(hash) % coverAccents.count].solidFill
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

    @MainActor
    static func startKnowledgeChat(
        with book: BookVolume,
        newDiscussion: Bool = false,
        providers: [ProviderConfig],
        preferences: AppPreferences,
        in context: ModelContext
    ) throws -> Conversation {
        let target = preferences.initialTarget(from: ProviderConfig.readyTargets(in: providers))
        return try BookLibrary.companion(for: book, newDiscussion: newDiscussion, target: target, in: context)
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
                Text(verbatim: title)
                    .font(titleFont)
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .padding(titlePadding)
            }
        }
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

struct BookshelfSharedModalsModifier: ViewModifier {
    @Binding var showingReadingNotes: Bool
    @Binding var startingLibraryDiscussion: Bool
    @Binding var pickingBookFile: Bool
    @Binding var bookToRemove: BookVolume?
    @Binding var bookError: String?
    let providers: [ProviderConfig]
    let preferences: AppPreferences
    let modelContext: ModelContext
    let onCreatedChat: (Conversation) -> Void
    let onDismissCreatedChat: () -> Void
    let onImportBookURL: (URL) -> Void

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $showingReadingNotes, onDismiss: onDismissCreatedChat) {
                ShelfReadingNotesSheet { citation in
                    do {
                        let chat = try BookshelfReadingMetrics.openCitation(
                            citation,
                            providers: providers,
                            preferences: preferences,
                            in: modelContext
                        )
                        onCreatedChat(chat)
                        showingReadingNotes = false
                    } catch {
                        bookError = error.localizedDescription
                    }
                }
            }
            .sheet(isPresented: $startingLibraryDiscussion, onDismiss: onDismissCreatedChat) {
                LibraryDiscussionSheet { chat in
                    onCreatedChat(chat)
                    startingLibraryDiscussion = false
                }
            }
            .confirmationDialog(
                "从书架移除这本书？",
                isPresented: Binding(get: { bookToRemove != nil }, set: { if !$0 { bookToRemove = nil } }),
                presenting: bookToRemove
            ) { volume in
                Button("从书架移除", role: .destructive) {
                    do {
                        try BookLibrary.remove(volume, in: modelContext)
                    } catch {
                        bookError = error.localizedDescription
                    }
                    bookToRemove = nil
                }
                Button("取消", role: .cancel) { bookToRemove = nil }
            } message: { _ in
                Text("已有聊天记录和引用会保留。继续与这本书的好友聊天时，需要重新导入同一版本。")
            }
            .fileImporter(
                isPresented: $pickingBookFile,
                allowedContentTypes: BookImporter.sourceContentTypes
            ) { result in
                switch result {
                case .success(let url):
                    onImportBookURL(url)
                case .failure(let failure):
                    if (failure as NSError).code != NSUserCancelledError {
                        bookError = failure.localizedDescription
                    }
                }
            }
            .alert("书籍提示", isPresented: Binding(get: { bookError != nil }, set: { if !$0 { bookError = nil } })) {
                Button("好", role: .cancel) { bookError = nil }
            } message: {
                Text(verbatim: bookError ?? "")
            }
    }
}

extension View {
    func bookshelfSharedModals(
        showingReadingNotes: Binding<Bool>,
        startingLibraryDiscussion: Binding<Bool>,
        pickingBookFile: Binding<Bool>,
        bookToRemove: Binding<BookVolume?> = .constant(nil),
        bookError: Binding<String?>,
        providers: [ProviderConfig],
        preferences: AppPreferences,
        modelContext: ModelContext,
        onCreatedChat: @escaping (Conversation) -> Void,
        onDismissCreatedChat: @escaping () -> Void,
        onImportBookURL: @escaping (URL) -> Void
    ) -> some View {
        modifier(BookshelfSharedModalsModifier(
            showingReadingNotes: showingReadingNotes,
            startingLibraryDiscussion: startingLibraryDiscussion,
            pickingBookFile: pickingBookFile,
            bookToRemove: bookToRemove,
            bookError: bookError,
            providers: providers,
            preferences: preferences,
            modelContext: modelContext,
            onCreatedChat: onCreatedChat,
            onDismissCreatedChat: onDismissCreatedChat,
            onImportBookURL: onImportBookURL
        ))
    }
}
