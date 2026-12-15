import SwiftUI

struct PhoneLibrarySearchButton: View {
    let onOpenSearch: () -> Void

    var body: some View {
        Button(action: onOpenSearch) {
            HStack(spacing: DS.Spacing.xs) {
                Image(systemName: "magnifyingglass")
                    .accessibilityHidden(true)
                Text("搜索对话与书架")
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .font(.body)
            .foregroundStyle(DS.Surface.inkSecondary)
            .padding(.horizontal, DS.Spacing.md)
            .frame(maxWidth: .infinity, minHeight: DS.TouchTarget.minimum, alignment: .leading)
            .background(DS.Surface.neutralChipFill, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("搜索对话与书架")
        .accessibilityIdentifier("library.search")
    }
}
