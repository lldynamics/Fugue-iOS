import Foundation

struct DraftRevision {
    private static let byteLimit = 120_000
    private static let lineLimit = 1_000

    struct Change: Identifiable {
        let id: Int
        let before: [String]
        let after: [String]
        var changed: Bool { before != after }
    }
    let changes: [Change]
    init(original: String, revision: String) {
        guard original.utf8.count <= Self.byteLimit, revision.utf8.count <= Self.byteLimit else {
            changes = [Change(id: 0, before: [original], after: [revision])]
            return
        }
        let before = original.components(separatedBy: "\n")
        let after = revision.components(separatedBy: "\n")
        guard before.count <= Self.lineLimit, after.count <= Self.lineLimit else {
            changes = [Change(id: 0, before: [original], after: [revision])]
            return
        }
        let difference = after.difference(from: before)
        var removed = Set<Int>(), added = Set<Int>()
        for change in difference {
            switch change {
            case .remove(let i, _, _): removed.insert(i)
            case .insert(let j, _, _): added.insert(j)
            }
        }
        var parts: [Change] = [], i = 0, j = 0
        while i < before.count || j < after.count {
            let start = i, next = j
            if removed.contains(i) || added.contains(j) {
                while removed.contains(i) { i += 1 }
                while added.contains(j) { j += 1 }
            } else {
                while i < before.count && j < after.count && !removed.contains(i) && !added.contains(j) { i += 1; j += 1 }
            }
            parts.append(Change(id: parts.count, before: Array(before[start..<i]), after: Array(after[next..<j])))
        }
        changes = parts
    }
    func text(accepting ids: Set<Int>) -> String {
        changes.flatMap { ids.contains($0.id) ? $0.after : $0.before }.joined(separator: "\n")
    }

    /// Applies one toggle to the editable result. A nil result leaves conflicting edits in the editor.
    func applying(_ change: Change, accept: Bool, accepted: Set<Int>, to editedText: String) -> String? {
        guard accepted.contains(change.id) != accept else { return editedText }
        let baseline = text(accepting: accepted)
        var selection = accepted
        if accept { selection.insert(change.id) } else { selection.remove(change.id) }
        let proposed = text(accepting: selection)
        if editedText == baseline || editedText == proposed { return proposed }

        // Whole-document fallbacks have no reliable line anchors after a manual edit.
        guard !baseline.isEmpty, !editedText.isEmpty,
              baseline.utf8.count <= Self.byteLimit, editedText.utf8.count <= Self.byteLimit else { return nil }
        var editedLines = editedText.components(separatedBy: "\n")
        guard editedLines.count <= Self.lineLimit,
              baseline.components(separatedBy: "\n").count <= Self.lineLimit else { return nil }

        let start = changes.prefix { $0.id != change.id }.reduce(0) {
            $0 + (accepted.contains($1.id) ? $1.after.count : $1.before.count)
        }
        let oldLines = accept ? change.before : change.after
        let target = start..<(start + oldLines.count)
        var offset = 0
        var baselineIndex = 0
        for manual in DraftRevision(original: baseline, revision: editedText).changes {
            let range = baselineIndex..<(baselineIndex + manual.before.count)
            baselineIndex = range.upperBound
            guard manual.changed else { continue }
            if target.isEmpty && range.isEmpty && range.lowerBound == start { return nil }
            if range.upperBound <= start {
                offset += manual.after.count - manual.before.count
            } else if range.lowerBound < target.upperBound {
                return nil
            }
        }
        let resultRange = (start + offset)..<(target.upperBound + offset)
        guard resultRange.lowerBound >= 0, resultRange.upperBound <= editedLines.count,
              editedLines[resultRange].elementsEqual(oldLines) else { return nil }
        editedLines.replaceSubrange(resultRange, with: accept ? change.after : change.before)
        return editedLines.joined(separator: "\n")
    }
}
