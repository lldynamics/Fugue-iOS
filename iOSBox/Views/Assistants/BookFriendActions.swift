import SwiftData
import SwiftUI
import FuguePersistence

struct BookChapterPicker: View {
    let book: BookVolume
    var minimum = 0
    @Binding var selection: Int?

    var body: some View {
        Picker("阅读进度", selection: $selection) {
            Text("全书").tag(nil as Int?)
            ForEach(book.chapterTitles.indices.dropFirst(max(0, minimum)), id: \.self) { i in
                Text(verbatim: book.chapterTitles[i]).tag(Optional(i))
            }
        }
        .pickerStyle(.navigationLink)
        .accessibilityIdentifier("book.chapterPicker")
    }
}

struct BookChatHeading: View {
    let friend: BookFriend
    let title: String
    let action: () -> Void
    @Query private var books: [BookVolume]

    init(friend: BookFriend, title: String, action: @escaping () -> Void) {
        self.friend = friend
        self.title = title
        self.action = action
        let id = friend.bookID
        _books = Query(filter: #Predicate<BookVolume> { $0.id == id })
    }

    var body: some View {
        Button(action: action) {
            VStack(spacing: 1) {
                Text(verbatim: title).font(.headline)
                HStack(spacing: 3) {
                    Text(verbatim: "《\(friend.bookTitle)》 · \(friend.progressLabel(in: books.first))")
                    Image(systemName: "chevron.down")
                }.font(.caption).foregroundStyle(.secondary)
            }.lineLimit(1)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("bookChat.progress")
        .accessibilityHint("调整阅读进度")
    }
}

struct BookReadingProgressSheet: View {
    let chat: Conversation
    let onOpen: (Conversation) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @State private var selected: Int?
    @State private var error: String?
    @Query private var books: [BookVolume]

    init(chat: Conversation, friend: BookFriend, onOpen: @escaping (Conversation) -> Void) {
        self.chat = chat
        self.onOpen = onOpen
        _selected = State(initialValue: friend.throughChapter)
        let id = friend.bookID
        _books = Query(filter: #Predicate<BookVolume> { $0.id == id })
    }

    var body: some View {
        NavigationStack {
            Form {
                if let book = books.first, let friend = chat.activeBookFriend {
                    let last = book.chapterTitles.count - 1
                    let rewind = (selected ?? last) < (friend.throughChapter ?? last)
                    Section {
                        BookChapterPicker(book: book, selection: $selected)
                    } header: { Text(verbatim: book.title) } footer: {
                        if rewind { Text("较晚章节可能已出现在原聊天。新对话将从空白记录开始，原聊天会保留。") }
                    }
                    Button(rewind ? String(localized: "从该章另开对话") : String(localized: "更新阅读进度")) {
                        do {
                            let result = try BookLibrary.changeProgress(in: chat, through: selected, context: context)
                            dismiss()
                            if result.id != chat.id { onOpen(result) }
                        } catch { self.error = error.localizedDescription }
                    }.disabled(selected == friend.throughChapter)
                } else { Text(verbatim: BookImportError.unavailable.localizedDescription) }
                if let error { Text(verbatim: error).foregroundStyle(DS.StatusText.error) }
            }
            .navigationTitle("阅读进度")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
        }
    }
}
