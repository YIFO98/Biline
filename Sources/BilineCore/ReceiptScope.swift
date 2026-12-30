import Foundation

/// Coverage of a single billable request. UUIDs follow edits in an open project.
/// Content spans survive a parse that replaces all the UUIDs in that project.
struct ReceiptScope {
    let ids: Set<String>
    let spans: Set<String>

    init(ids: [UUID], spans: [String]) {
        self.ids = Set(ids.map(\.uuidString))
        self.spans = Set(spans.filter { !$0.isEmpty })
    }

    init(cues: some Collection<SubtitleCue>) {
        self.init(ids: cues.flatMap(\.lineageCueIds), spans: cues.flatMap(\.receiptSpanKeys))
    }

    init(key: String) {
        func values(after marker: String) -> Set<String> {
            guard let start = key.range(of: marker)?.upperBound else { return [] }
            let list = key[start...].prefix { $0 != "|" }
            return Set(list.split(separator: ",").map(String.init))
        }
        ids = values(after: "|cues:")
        spans = values(after: "|spans:")
    }

    var isEmpty: Bool { ids.isEmpty && spans.isEmpty }

    func overlaps(_ other: Self, compareSpans: Bool) -> Bool {
        !ids.isDisjoint(with: other.ids) || (compareSpans && !spans.isDisjoint(with: other.spans))
    }

    /// Preserve the existing storage format, including the legacy unscoped key.
    func batchKey(hash: String, part: String) -> String {
        var key = "batch|\(hash)|\(part)"
        if !ids.isEmpty { key += "|cues:\(ids.sorted().joined(separator: ","))" }
        if !spans.isEmpty { key += "|spans:\(spans.sorted().joined(separator: ","))" }
        return key
    }
}
