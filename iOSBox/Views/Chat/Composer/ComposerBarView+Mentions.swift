import SwiftData
import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import FugueCore
import FuguePersistence

extension ComposerBarView {
    func selectMentionTarget(_ target: ResolvedModelTarget) {
        temporaryTarget = target
        if let atIndex = draft.text.lastIndex(of: "@") {
            draft.text = String(draft.text[..<atIndex])
        }
        mentionSelectionIndex = 0
        dismissedMentionText = nil
        preferences.triggerSelectionHaptic()
    }

    var mentionPopover: some View {
        let targets = matchingMentionTargets
        let activeIndex = ComposerPopoverNavigation.clamped(mentionSelectionIndex, count: targets.count)
        let activeID = targets.indices.contains(activeIndex) ? targets[activeIndex].id : nil
        return ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: DS.Spacing.sm) {
                    ForEach(targets) { target in
                        let isHighlighted = target.id == activeID
                        mentionPillButton(isHighlighted: isHighlighted) {
                            selectMentionTarget(target)
                        } label: {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(Color(hex: target.accentHex))
                                    .frame(width: 7, height: 7)
                                Text(target.modelDisplayName)
                                    .font(.caption.weight(isHighlighted ? .semibold : .medium))
                            }
                        }
                        .id(target.id)
                    }
                }
                .padding(.horizontal, DS.Spacing.md)
            }
            .onChange(of: activeID) { _, id in
                guard let id else { return }
                DS.Motion.withAccessibleAnimation(.snappy(duration: 0.14)) {
                    proxy.scrollTo(id)
                }
            }
        }
    }

    private func mentionPillButton<Label: View>(
        isHighlighted: Bool,
        action: @escaping () -> Void,
        @ViewBuilder label: () -> Label
    ) -> some View {
        Button(action: action) {
            label()
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background {
                    if isHighlighted {
                        Capsule()
                            .fill(DS.Surface.card)
                            .overlay(Capsule().fill(theme.softFill))
                            .overlay(Capsule().strokeBorder(theme.tintColor.opacity(0.45), lineWidth: 1))
                    } else {
                        Capsule().fill(.regularMaterial)
                    }
                }
                .frame(minWidth: DS.TouchTarget.minimum, minHeight: DS.TouchTarget.minimum)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
    }
}
