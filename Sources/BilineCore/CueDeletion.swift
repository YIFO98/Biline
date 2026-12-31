import Foundation

/// A deletion has no output UUID to match. Keep just the deleted rows and the timing of
/// original neighbours that already overlapped them, never roll back the entire track.
public struct CueDeletion: Codable, Hashable, Sendable {
    public let rows: [SubtitleCue]
    private let originalOverlaps: [Slot: Int]

    private struct Slot: Codable, Hashable, Sendable {
        let id: UUID
        let startMs: Int
        let endMs: Int
        init(_ cue: SubtitleCue) {
            id = cue.id
            startMs = cue.startMs
            endMs = cue.endMs
        }
    }

    public init(removed: [SubtitleCue], remaining: [SubtitleCue]) {
        rows = removed.sorted { $0.startMs < $1.startMs }
        originalOverlaps = Self.intersections(rows, remaining)
    }

    private static func intersections(_ removed: [SubtitleCue], _ remaining: [SubtitleCue]) -> [Slot: Int] {
        var i = 0
        var slots: [Slot: Int] = [:]
        for neighbor in remaining.sorted(by: { $0.startMs < $1.startMs }) {
            while i < removed.count, removed[i].endMs <= neighbor.startMs { i += 1 }
            if i == removed.count { break }
            if removed[i].startMs < neighbor.endMs { slots[Slot(neighbor)] = neighbor.index }
        }
        return slots
    }

    public func restored(into current: [SubtitleCue]) -> [SubtitleCue]? {
        let ids = Set(rows.map(\.id))
        guard !rows.isEmpty, ids.count == rows.count, ids.isDisjoint(with: current.map(\.id)),
              Self.intersections(rows, current).keys.allSatisfy({ originalOverlaps[$0] != nil }) else { return nil }
        // Remaining rows were renumbered on deletion. Use the original order for ties.
        func rank(_ cue: SubtitleCue) -> Int { originalOverlaps[Slot(cue)] ?? cue.index }
        var restored = (current + rows).sorted {
            $0.startMs != $1.startMs ? $0.startMs < $1.startMs : rank($0) < rank($1)
        }
        for i in restored.indices { restored[i].index = i + 1 }
        return restored
    }
}
