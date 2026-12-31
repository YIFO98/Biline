import AppKit
import AVFoundation
import BilineCore

@MainActor
extension AppState {
    var suspectedHallucinationCount: Int { issueCount(for: .suspectedHallucination) }

    /// A search/filter change can hide checked rows. A destructive shortcut must
    /// never operate on a hidden selection or a fallback first row.
    var visibleDeletionIDs: Set<UUID> {
        guard !isMultiSelectMode || editLayout.indexVisible else { return [] }
        let selected = isMultiSelectMode ? selectedCueIds : Set([selectedCueId].compactMap { $0 })
        guard !selected.isEmpty else { return [] }
        return Set(filteredCues.lazy.filter { selected.contains($0.id) && !$0.isLocked }.map(\.id))
    }

    @discardableResult
    func deleteCue(id: UUID) -> Bool { deleteCues(ids: [id]) == 1 }

    @discardableResult
    func deleteCues(ids: Set<UUID>) -> Int {
        guard !ids.isEmpty, !isBusy, saveProblem == nil, refreshStudioProject() else { return 0 }
        commitInlineCueEdit(clearPins: true)
        guard saveProblem == nil, var project = activeProject else { return 0 }
        let removed = cues.filter { ids.contains($0.id) && !$0.isLocked }
        guard let first = removed.first else {
            showToast("未删除字幕，锁定句会保留。")
            return 0
        }
        let removedIDs = Set(removed.map(\.id))
        let remaining = cues.filter { !removedIDs.contains($0.id) }
        let deletion = CueDeletion(removed: removed, remaining: remaining)
        project.batchUndoHistory.append(CueBatchUndoSnapshot(label: "删除 \(removed.count) 句", deletion: deletion))
        project.batchUndoHistory = Array(project.batchUndoHistory.suffix(8))
        // Keep the exact approved IDs. Resume intersects them with the live track,
        // and a later undo can restore those same IDs without expanding the scope.
        let deletingSelection = selectedCueId.map(removedIDs.contains) == true
        let deletingPlaying = activeCueAtPlayhead.map { removedIDs.contains($0.id) } == true
        guard saveCueStructure(remaining, project: project) else { return 0 }
        if deletingSelection || deletingPlaying {
            loopActiveCue = false
            stopGapAudition()
        }
        clearMultiSelection()
        if cues.isEmpty {
            searchText = ""
            selectedIssueCategory = .all
            cueFilter = .all
        }
        let visible = filteredCues
        if deletingSelection || !visible.contains(where: { $0.id == selectedCueId }) {
            selectedCueId = (visible.first { $0.startMs >= first.startMs } ?? visible.last)?.id
        }
        scrollRequestCueId = selectedCueId
        let retained = ids.count > removedIDs.count ? "，其余已保留" : ""
        showToast("已删除 \(removed.count) 句\(retained) · ⌘Z 撤销")
        return removed.count
    }

    @discardableResult
    func insertBlankCueAtPlayhead() -> UUID? {
        guard !isBusy, saveProblem == nil, refreshStudioProject() else { return nil }
        let start = max(0, currentTimeMs)
        guard start < mediaDurationMs, activeCueAtPlayhead == nil else {
            showToast("请把播放头移到字幕空隙。")
            return nil
        }
        let next = cues.lazy.map(\.startMs).filter { $0 > start }.min() ?? mediaDurationMs
        let available = min(next, mediaDurationMs) - start
        guard available >= 200 else {
            showToast("空隙不足 0.2 秒，请换个位置。")
            return nil
        }
        commitInlineCueEdit(clearPins: true)
        guard saveProblem == nil, var project = activeProject else { return nil }
        let blank = SubtitleCue(index: 1, startMs: start, endMs: start + min(1_500, available), sourceText: "")
        var rows = cues
        rows.insert(blank, at: rows.firstIndex(where: { $0.startMs > start }) ?? rows.endIndex)
        if !isChineseDirectMode { project.plan[.translate] = .pending }
        guard saveCueStructure(rows, project: project) else { return nil }
        loopActiveCue = false
        stopGapAudition()
        clearMultiSelection()
        searchText = ""
        selectedIssueCategory = .all
        cueFilter = .all
        editLayout.indexVisible = true
        selectedCueId = blank.id
        scrollRequestCueId = blank.id
        newCueFocusId = blank.id
        return blank.id
    }

    /// The revision, rows and undo stack must advance together. On a conflict the
    /// editor keeps the prior draft and can still be saved as a copy.
    func saveCueStructure(_ rows: [SubtitleCue], project: BilineProject) -> Bool {
        let prior = (activeProject, cues, qcSummary)
        var updated = project
        updated.plan[.exportBurn] = .pending
        activeProject = updated
        cues = rows
        guard persistActiveProject(checkingTextInputs: true) else {
            (activeProject, cues, qcSummary) = prior
            showToast("字幕未保存，本窗原稿已保留。")
            return false
        }
        styleImages.reset()
        invalidateCueActions()
        return true
    }

    func clearHallucinationWarning(id: UUID) {
        guard !isBusy, saveProblem == nil, refreshStudioProject() else { return }
        commitInlineCueEdit(clearPins: true)
        guard saveProblem == nil, let index = cues.firstIndex(where: { $0.id == id }),
              cues[index].flags.contains(.suspectedHallucination) else { return }
        cues[index].flags.remove(.suspectedHallucination)
        guard persistActiveProject(checkingTextInputs: true) else {
            cues[index].flags.insert(.suspectedHallucination)
            return
        }
        if selectedIssueCategory == .suspectedHallucination {
            loopActiveCue = false
            stopGapAudition()
            let next = filteredCues.first
            selectedCueId = next?.id
            scrollRequestCueId = selectedCueId
            if let next { seek(toMs: next.startMs, fromCueSelection: true) }
        }
    }
}
