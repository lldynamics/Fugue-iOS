/// A saved section is a location, not a measurement of text read. No percentage can be
/// inferred from it, even for the last (or only) section of a book.
struct BookshelfChapterPosition: Equatable {
    let index: Int
    var number: Int { index + 1 }

    init?(savedIndex: Int?, count: Int) {
        guard let savedIndex, savedIndex >= 0, savedIndex < count else { return nil }
        self.index = savedIndex
    }
}
