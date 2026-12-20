import SwiftData
import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import FuguePersistence

extension ComposerBarView {
    var mentionPopover: some View {
        let query = (activeMentionQuery ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let matchingTargets = availableTargets.filter { target in
            guard !query.isEmpty else { return true }
            return target.modelDisplayName.lowercased().contains(query)
                || target.modelID.lowercased().contains(query)
                || target.providerName.lowercased().contains(query)
        }
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: DS.Spacing.sm) {
                ForEach(matchingTargets) { target in
                    mentionPillButton {
                        temporaryTarget = target
                        if let atIndex = draft.text.lastIndex(of: "@") {
                            draft.text = String(draft.text[..<atIndex])
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(Color(hex: target.accentHex))
                                .frame(width: 7, height: 7)
                            Text(target.modelDisplayName)
                                .font(.caption.weight(.medium))
                        }
                    }
                }
            }
            .padding(.horizontal, DS.Spacing.md)
        }
    }

    private func mentionPillButton<Label: View>(
        action: @escaping () -> Void,
        @ViewBuilder label: () -> Label
    ) -> some View {
        Button(action: action) {
            label()
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.regularMaterial, in: Capsule())
                .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
