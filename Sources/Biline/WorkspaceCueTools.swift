import BilineCore
import SwiftUI

/// Buttons that change the source are kept separate from the optional repair suggestions.
struct WorkspaceCueTools: View {
    @EnvironmentObject private var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            search
            if !state.cues.isEmpty {
                filters
                suggestions
            } else if state.canUndoCueBatchOperation {
                undoButton
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(BilineTheme.panelBg)
    }

    private var search: some View {
        HStack(spacing: 5) {
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass")
                TextField("搜索字幕", text: $state.searchText)
                    .textFieldStyle(.plain)
                    .foregroundColor(BilineTheme.paperWhite)
                    .accessibilityLabel("搜索原文或中文…")
                    .accessibilityIdentifier("studio.search")
                if !state.searchText.isEmpty {
                    Button { state.searchText = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .accessibilityLabel("清空搜索")
                }
            }
            .font(.system(size: 12))
            .foregroundColor(BilineTheme.textMuted)
            .padding(.horizontal, 6)
            .frame(minWidth: 64, maxWidth: .infinity, minHeight: 24)
            .background(BilineTheme.cardBg, in: RoundedRectangle(cornerRadius: 6))
            if state.activeProject != nil {
                Button { state.insertBlankCueAtPlayhead() } label: {
                    Label("新建", systemImage: "plus")
                }
                .accessibilityLabel("新建字幕")
                .accessibilityIdentifier("studio.cue.insert")
                .disabled(state.isBusy || state.saveProblem != nil)
                .help("在播放头所在的空隙新建字幕")
            }
            Button {
                if state.isMultiSelectMode { state.clearMultiSelection() }
                else {
                    state.commitInlineCueEdit(clearPins: true)
                    state.isMultiSelectMode = true
                }
            } label: {
                Label(state.isMultiSelectMode ? "完成" : "多选",
                      systemImage: state.isMultiSelectMode ? "checkmark.circle.fill" : "checklist")
            }
            .disabled(state.cues.isEmpty)
            .accessibilityLabel(state.isMultiSelectMode ? "多选开" : "多选")
            .help("勾选多句后可一起翻译或删除")
            Button {
                state.autoFollowPlayhead.toggle()
                if state.autoFollowPlayhead { state.syncSelectionToPlayheadIfNeeded() }
            } label: {
                Label("跟随", systemImage: state.autoFollowPlayhead ? "location.fill" : "location")
                    .foregroundColor(state.autoFollowPlayhead ? BilineTheme.warmGold : BilineTheme.textSecondary)
            }
            .accessibilityLabel("跟随")
            .help("字幕列表跟随播放位置")
        }
        .font(.system(size: 11.5, weight: .medium))
        .foregroundColor(BilineTheme.textSecondary)
        .buttonStyle(.plain)
        .lineLimit(1)
    }

    private func select(_ filter: CueFilter, issue: CueIssueCategory = .all) {
        if let window = state.workspaceHost?.window { state.studioFocus.resign(in: window) }
        state.cueFilter = filter
        state.selectedIssueCategory = issue
        if issue == .suspectedHallucination, let first = state.filteredCues.first {
            state.selectedCueId = first.id
            state.scrollRequestCueId = first.id
            state.seek(toMs: first.startMs, fromCueSelection: true)
        }
    }

    private func chip(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
                .foregroundColor(selected ? BilineTheme.paperWhite : BilineTheme.textSecondary)
                .padding(.horizontal, 7)
                .frame(height: 22)
                .background(selected ? BilineTheme.cardSelectedBg : Color.clear, in: RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private var filters: some View {
        let selected = state.cueFilter
        let suspected = state.suspectedHallucinationCount
        let issues = state.issueCount(for: .all)
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) {
                chip("全部 \(state.cues.count)", selected: selected == .all) { select(.all) }
                if suspected > 0 {
                    chip("疑似幻觉 \(suspected)", selected: selected == .issues && state.selectedIssueCategory == .suspectedHallucination) {
                        select(.issues, issue: .suspectedHallucination)
                    }
                    .accessibilityIdentifier("studio.cue.suspected")
                }
                if issues > suspected || (issues > 0 && selected == .issues && state.selectedIssueCategory != .suspectedHallucination) {
                    chip("待处理 \(issues)", selected: selected == .issues && state.selectedIssueCategory != .suspectedHallucination) {
                        select(.issues)
                    }
                }
                if !state.isChineseDirectMode || selected == .untranslated {
                    chip("未译", selected: selected == .untranslated) { select(.untranslated) }
                }
                if state.overlongCueCount > 0 || selected == .overlong {
                    chip("超单行 \(state.overlongCueCount)", selected: selected == .overlong) { select(.overlong) }
                }
                if state.polishedCueCount > 0 || selected == .polished {
                    chip("已审校 \(state.polishedCueCount)", selected: selected == .polished) { select(.polished) }
                }
                chip("术语", selected: selected == .glossary) { select(.glossary) }
            }
        }
    }

    private var undoButton: some View {
        Button { state.undoLastCueBatchOperation() } label: { Label("撤销", systemImage: "arrow.uturn.backward") }
            .font(.system(size: 11.5))
            .buttonStyle(.plain)
            .help("撤销上次字幕操作 · ⌘Z")
            .disabled(state.isBusy || state.saveProblem != nil)
            .accessibilityIdentifier("studio.cue.undo")
    }

    @ViewBuilder private var suggestions: some View {
        let merge = state.smartMergeProposalCount
        let gaps = state.suspectedDialogueGapCount
        let overlap = state.qcSummary.overlapCount
        let delta = state.isChineseDirectMode ? 0 : state.pendingDeltaReviewCount
        let quiet = merge + gaps + overlap + delta == 0 && state.issueCount(for: .all) == 0
            && state.cues.allSatisfy { $0.hasSourceText || !$0.targetText.isEmpty }
        if quiet || state.canUndoCueBatchOperation || merge + gaps + overlap + delta > 0 {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    if state.canUndoCueBatchOperation { undoButton }
                    if quiet {
                        if state.completedWorkspaceCheck != state.workspaceCheckID || state.isScanningGaps {
                            Text("正在本机检查…").foregroundColor(BilineTheme.textMuted)
                        } else if state.activeProject?.videoPath != nil && state.audioProfile.samples == nil {
                            Text("字幕格式正常，未能检查声音").foregroundColor(BilineTheme.textMuted)
                        } else {
                            Label("字幕检查正常", systemImage: "checkmark.circle")
                                .foregroundColor(BilineTheme.textMuted)
                                .help("未发现字幕问题，无需逐项校准")
                        }
                    }
                    if overlap > 0 {
                        Button("重叠 \(overlap)") { select(.issues, issue: .overlap) }
                    }
                    if merge > 0 {
                        Button("可合并 \(merge) 组") { state.openSmartMergeSheet() }
                            .help("先预览，再决定是否合并")
                    }
                    if gaps > 0 {
                        Button("疑似漏句 \(gaps)") { state.openGapRescueSheet() }
                            .help("本机试听免费，云端补转需确认费用")
                    }
                    if delta > 0 {
                        Button("局部复审 \(delta)") { state.openPendingDeltaPolishSheet() }
                            .help("只处理未译或改过的句子，先看预计费用")
                    }
                }
                .padding(.horizontal, 5)
                .frame(height: 19)
                .font(.system(size: 11.5))
                .buttonStyle(.plain)
                .foregroundColor(BilineTheme.textSecondary)
            }
        }
    }
}

struct CueMultiSelectionTools: View {
    @EnvironmentObject private var state: AppState

    var body: some View {
        let deletable = state.visibleDeletionIDs
        HStack(spacing: 6) {
            Button("全选当前") { state.selectAllFilteredCues() }
            Button(role: .destructive) {
                state.deleteCues(ids: state.visibleDeletionIDs)
            } label: {
                Text("批量删除（\(deletable.count) 句）")
                    .foregroundColor(deletable.isEmpty ? BilineTheme.textMuted : BilineTheme.red)
            }
            .disabled(deletable.isEmpty || state.isBusy || state.saveProblem != nil)
            .accessibilityIdentifier("studio.cue.deleteSelection")
            .help("仅删筛选内已勾选的未锁定句 · ⌘Z 撤销")
            Spacer(minLength: 0)
            Menu {
                if !state.untranslatedCueIndices.isEmpty {
                    Button("选全部未译") { state.selectAllUntranslatedCues() }
                }
                Divider()
                Group {
                    Button("边译边审已选") {
                        state.openTranslateSheet(mode: .translateAndPolish, scope: .selectedCues, forceRetranslate: false)
                    }
                    Button("快速重译") {
                        state.openTranslateSheet(mode: .fastTranslate, scope: .selectedCues, forceRetranslate: true)
                    }
                    Button("仅审校") { state.openEditorialSheet(scope: .selectedCues) }
                }
                .disabled(state.selectedCueIds.isEmpty)
                Divider()
                Button("取消") { state.clearMultiSelection() }
            } label: {
                Text("已选 \(state.selectedCueIds.count)")
            }
            .fixedSize()
        }
        .font(.system(size: 11))
        .controlSize(.small)
        .lineLimit(1)
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(BilineTheme.panelBg)
    }
}
