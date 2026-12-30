import SwiftUI
import AppKit
import BilineCore

// MARK: - P0-1 Full-Timeline Suspected Gap Detection, Local Audition & Batch API Rescue Sheet

struct GapRescueSheet: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss

    struct CustomIntervalDraft: Identifiable, Hashable {
        let id: String
        var startMs: Int
        var endMs: Int
        var recognitionPreRollMs: Int = 0
    }

    @State private var selectedEngine: TranscriptionEngine = .geminiAPI
    @State private var selectedModelId: String = ""
    @State private var selectedLanguage: String = "auto"
    @State private var autoChainPolish: Bool = true
    @State private var showAmbientGaps: Bool = false
    @State private var selectedIds: Set<String> = []
    @State private var rangeOverrides: [String: (startText: String, endText: String)] = [:]
    @State private var subWindowLangOverrides: [String: String] = [:]
    @State private var customIntervals: [CustomIntervalDraft] = []
    @State private var manualStartText: String = ""
    @State private var manualEndText: String = ""
    @State private var auditioningId: String? = nil

    private let languageOptions: [(code: String, label: String)] = [
        ("auto", "自动原语识别（英 / 韩 / 日 / 中混剪推荐）"),
        ("en", "英文（English）"),
        ("ko", "韩语（한국어）"),
        ("ja", "日语（日本語）"),
        ("zh", "简体中文"),
    ]

    private var visibleGaps: [SuspectedSpeechGap] {
        if showAmbientGaps { return state.suspectedGaps }
        return state.suspectedGaps.filter { $0.classification == .suspectedDialogue }
    }

    private var ambientCount: Int {
        state.suspectedGaps.filter { $0.classification == .ambientOrBGM }.count
    }

    private var assetMaxMs: Int {
        max(1_000, state.mediaDurationMs, Int(((state.activeProject?.durationSeconds ?? 0) * 1000.0).rounded()))
    }

    private func validatedRange(startText: String, endText: String) -> (range: (startMs: Int, endMs: Int)?, error: String?) {
        guard let s = PacificTime.parseTimecodeMs(startText),
              let e = PacificTime.parseTimecodeMs(endText) else {
            return (nil, "时间格式无效")
        }
        guard s >= 0, e > s else {
            return (nil, "终点须大于起点")
        }
        guard (e - s) >= 200 else {
            return (nil, "区间至少 200ms")
        }
        guard s < assetMaxMs - 50 else {
            return (nil, "起点超出片长")
        }
        let clampedE = min(assetMaxMs, e)
        guard clampedE - s >= 200 else {
            return (nil, "有效长度不足 200ms")
        }
        return ((s, clampedE), nil)
    }

    private func effectiveRange(for gap: SuspectedSpeechGap) -> (startMs: Int, endMs: Int) {
        if let draft = rangeOverrides[gap.id],
           let valid = validatedRange(startText: draft.startText, endText: draft.endText).range {
            return valid
        }
        return (gap.suggestedStartMs, gap.suggestedEndMs)
    }

    private func rangeValidationError(for id: String, defaultStartMs: Int, defaultEndMs: Int) -> String? {
        let draft = rangeOverrides[id] ?? (PacificTime.formatTimecode(ms: defaultStartMs), PacificTime.formatTimecode(ms: defaultEndMs))
        return validatedRange(startText: draft.startText, endText: draft.endText).error
    }

    private func childWindowRanges() -> [(startMs: Int, endMs: Int)] {
        var ranges: [(startMs: Int, endMs: Int)] = []
        for sub in state.pendingResidualSubWindows {
            let draft = rangeOverrides[sub.id] ?? (PacificTime.formatTimecode(ms: sub.startMs), PacificTime.formatTimecode(ms: sub.endMs))
            let r = validatedRange(startText: draft.startText, endText: draft.endText).range ?? (sub.startMs, sub.endMs)
            ranges.append(r)
        }
        for custom in customIntervals {
            let draft = rangeOverrides[custom.id] ?? (PacificTime.formatTimecode(ms: custom.startMs), PacificTime.formatTimecode(ms: custom.endMs))
            let r = validatedRange(startText: draft.startText, endText: draft.endText).range ?? (custom.startMs, custom.endMs)
            ranges.append(r)
        }
        return ranges
    }

    private func overlapsAnyChildWindow(_ parentRange: (startMs: Int, endMs: Int)) -> Bool {
        childWindowRanges().contains { child in
            min(parentRange.endMs, child.endMs) - max(parentRange.startMs, child.startMs) >= 80
        }
    }

    private func deselectOverlappingParents(for childRange: (startMs: Int, endMs: Int)) {
        for gap in state.suspectedGaps {
            let gr = effectiveRange(for: gap)
            if min(gr.endMs, childRange.endMs) - max(gr.startMs, childRange.startMs) >= 80 {
                selectedIds.remove(gap.id)
            }
        }
    }

    private func deselectOverlappingChildren(for parentRange: (startMs: Int, endMs: Int)) {
        for sub in state.pendingResidualSubWindows {
            let draft = rangeOverrides[sub.id] ?? (PacificTime.formatTimecode(ms: sub.startMs), PacificTime.formatTimecode(ms: sub.endMs))
            let sr = validatedRange(startText: draft.startText, endText: draft.endText).range ?? (sub.startMs, sub.endMs)
            if min(parentRange.endMs, sr.endMs) - max(parentRange.startMs, sr.startMs) >= 80 {
                selectedIds.remove(sub.id)
            }
        }
        for custom in customIntervals {
            let draft = rangeOverrides[custom.id] ?? (PacificTime.formatTimecode(ms: custom.startMs), PacificTime.formatTimecode(ms: custom.endMs))
            let cr = validatedRange(startText: draft.startText, endText: draft.endText).range ?? (custom.startMs, custom.endMs)
            if min(parentRange.endMs, cr.endMs) - max(parentRange.startMs, cr.startMs) >= 80 {
                selectedIds.remove(custom.id)
            }
        }
    }

    private func syncInitialSelection() {
        if manualStartText.isEmpty && manualEndText.isEmpty {
            let baseStart = max(0, min(max(0, assetMaxMs - 2_000), state.currentTimeMs))
            let baseEnd = min(assetMaxMs, max(baseStart + 200, baseStart + 2_000))
            manualStartText = PacificTime.formatTimecode(ms: baseStart)
            manualEndText = PacificTime.formatTimecode(ms: baseEnd)
        }
        var nextSelected = Set<String>()
        for sub in state.pendingResidualSubWindows {
            if rangeOverrides[sub.id] == nil {
                rangeOverrides[sub.id] = (
                    PacificTime.formatTimecode(ms: sub.startMs),
                    PacificTime.formatTimecode(ms: sub.endMs)
                )
            }
            if subWindowLangOverrides[sub.id] == nil {
                subWindowLangOverrides[sub.id] = sub.suggestedLanguage
            }
            nextSelected.insert(sub.id)
        }
        for custom in customIntervals {
            let done = state.isGapIntervalAlreadyCompleted(
                engine: selectedEngine,
                modelOverride: selectedModelId,
                language: subWindowLangOverrides[custom.id] ?? selectedLanguage,
                startMs: custom.startMs,
                endMs: custom.endMs
            )
            if !done { nextSelected.insert(custom.id) }
        }
        for gap in state.suspectedGaps {
            if rangeOverrides[gap.id] == nil {
                rangeOverrides[gap.id] = (
                    PacificTime.formatTimecode(ms: gap.suggestedStartMs),
                    PacificTime.formatTimecode(ms: gap.suggestedEndMs)
                )
            }
            let r = effectiveRange(for: gap)
            let done = state.isGapIntervalAlreadyCompleted(
                engine: selectedEngine,
                modelOverride: selectedModelId,
                language: selectedLanguage,
                startMs: r.startMs,
                endMs: r.endMs
            )
            // Never auto-check a parent gap when split child sub-windows or custom sub-ranges already cover it (`P0-01`)!
            if gap.classification == .suspectedDialogue && !done && !overlapsAnyChildWindow(r) {
                nextSelected.insert(gap.id)
            }
        }
        selectedIds = nextSelected
    }

    private struct ApprovedItemPreview {
        let id: String
        let startMs: Int
        let endMs: Int
        let recognitionPreRollMs: Int
        let language: String
        let parentRangeMs: (Int, Int)?
        let isParentGap: Bool
        let duplicate: Bool
        let costUSD: Double
    }

    private func resolvedApprovedIntervals() -> (items: [ApprovedItemPreview], invalidSelectedCount: Int) {
        var effectiveSettings = state.settings
        effectiveSettings.transcriptionEngine = selectedEngine
        if !selectedModelId.isEmpty {
            if selectedEngine == .geminiAPI { effectiveSettings.geminiASRModel = selectedModelId }
            else if selectedEngine == .openAIWhisper { effectiveSettings.openAIASRModel = selectedModelId }
        }

        var items: [ApprovedItemPreview] = []
        var invalidCount = 0

        // 1. Residual uncovered sub-windows from partial parent rescues (`P1-01`)
        for sub in state.pendingResidualSubWindows where selectedIds.contains(sub.id) {
            let draft = rangeOverrides[sub.id] ?? (PacificTime.formatTimecode(ms: sub.startMs), PacificTime.formatTimecode(ms: sub.endMs))
            guard let valid = validatedRange(startText: draft.startText, endText: draft.endText).range else {
                invalidCount += 1
                continue
            }
            let lang = subWindowLangOverrides[sub.id] ?? selectedLanguage
            let dup = state.isGapIntervalAlreadyCompleted(
                engine: selectedEngine,
                modelOverride: selectedModelId,
                language: lang,
                startMs: valid.startMs,
                endMs: valid.endMs
            )
            let preRoll = (valid.startMs == sub.startMs) ? sub.recognitionPreRollMs : 0
            let durSec = Double(valid.endMs - valid.startMs + preRoll) / 1000.0
            let est = TranscriptionService.estimateCost(durationSeconds: durSec, engine: selectedEngine, settings: effectiveSettings)
            items.append(ApprovedItemPreview(
                id: sub.id,
                startMs: valid.startMs,
                endMs: valid.endMs,
                recognitionPreRollMs: preRoll,
                language: lang,
                parentRangeMs: (sub.parentStartMs, sub.parentEndMs),
                isParentGap: false,
                duplicate: dup,
                costUSD: dup ? 0 : est.estimatedCostUSD
            ))
        }

        // 2. Explicit custom sub-ranges (supports per-row language override for mixed-language clips)
        for custom in customIntervals where selectedIds.contains(custom.id) {
            let draft = rangeOverrides[custom.id] ?? (PacificTime.formatTimecode(ms: custom.startMs), PacificTime.formatTimecode(ms: custom.endMs))
            guard let valid = validatedRange(startText: draft.startText, endText: draft.endText).range else {
                invalidCount += 1
                continue
            }
            let lang = subWindowLangOverrides[custom.id] ?? selectedLanguage
            let dup = state.isGapIntervalAlreadyCompleted(
                engine: selectedEngine,
                modelOverride: selectedModelId,
                language: lang,
                startMs: valid.startMs,
                endMs: valid.endMs
            )
            let durSec = Double(valid.endMs - valid.startMs) / 1000.0
            let preRoll = (valid.startMs == custom.startMs) ? custom.recognitionPreRollMs : 0
            let est = TranscriptionService.estimateCost(durationSeconds: durSec, engine: selectedEngine, settings: effectiveSettings)
            items.append(ApprovedItemPreview(
                id: custom.id,
                startMs: valid.startMs,
                endMs: valid.endMs,
                recognitionPreRollMs: preRoll,
                language: lang,
                parentRangeMs: nil,
                isParentGap: false,
                duplicate: dup,
                costUSD: dup ? 0 : est.estimatedCostUSD
            ))
        }

        // 3. Visible suspected gaps ONLY (hidden ambient rows NEVER silently bill, and parent gaps overlapping a selected child are skipped!)
        let selectedChildren = items
        for gap in visibleGaps where selectedIds.contains(gap.id) {
            let draft = rangeOverrides[gap.id] ?? (PacificTime.formatTimecode(ms: gap.suggestedStartMs), PacificTime.formatTimecode(ms: gap.suggestedEndMs))
            guard let valid = validatedRange(startText: draft.startText, endText: draft.endText).range else {
                invalidCount += 1
                continue
            }
            let overlapsSelectedChild = selectedChildren.contains { child in
                min(valid.endMs, child.endMs) - max(valid.startMs, child.startMs) >= 80
            }
            guard !overlapsSelectedChild else { continue }
            let dup = state.isGapIntervalAlreadyCompleted(
                engine: selectedEngine,
                modelOverride: selectedModelId,
                language: selectedLanguage,
                startMs: valid.startMs,
                endMs: valid.endMs
            )
            let durSec = Double(valid.endMs - valid.startMs) / 1000.0
            let est = TranscriptionService.estimateCost(durationSeconds: durSec, engine: selectedEngine, settings: effectiveSettings)
            items.append(ApprovedItemPreview(
                id: gap.id,
                startMs: valid.startMs,
                endMs: valid.endMs,
                recognitionPreRollMs: 0,
                language: selectedLanguage,
                parentRangeMs: nil,
                isParentGap: true,
                duplicate: dup,
                costUSD: dup ? 0 : est.estimatedCostUSD
            ))
        }
        return (items.sorted { $0.startMs < $1.startMs }, invalidCount)
    }

    var body: some View {
        let models = state.availableASRModels(for: selectedEngine)
        let hasCloudKey: Bool = {
            guard let reqProv = selectedEngine.requiredProvider else { return true }
            return state.keyStore.hasKey(for: reqProv)
        }()
        let resolved = resolvedApprovedIntervals()
        let approved = resolved.items
        let invalidSelectedCount = resolved.invalidSelectedCount
        let runnable = approved.filter { !$0.duplicate }
        let duplicateSelectedCount = approved.filter(\.duplicate).count
        let totalEstUSD = runnable.reduce(0.0) { $0 + $1.costUSD }
        let totalDurSec = runnable.reduce(0.0) { $0 + Double($1.endMs - $1.startMs) / 1000.0 }

        VStack(alignment: .leading, spacing: 11) {
            // Header
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text("全片漏句检测与局部 API 补转")
                            .font(.system(size: 16.5, weight: .bold))
                            .foregroundColor(BilineTheme.paperWhite)
                        PillBadge(text: "保留原语种 · 锁区间外字幕", color: BilineTheme.teal)
                    }
                    Text("按人声共振峰与音节调制识别片头及片中混剪漏句（支持韩语 / 日语 / 英文），自动过滤喷雾、界面音效与洗盘噪声。")
                        .font(.system(size: 11.5))
                        .foregroundColor(BilineTheme.textSecondary)
                }
                Spacer()
                Button {
                    state.stopGapAudition()
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(BilineTheme.textSecondary)
                        .frame(width: 25, height: 25)
                        .background(BilineTheme.cardBg)
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
            }

            // Engine, Model & Original Language Configuration Card
            VStack(spacing: 9) {
                HStack(spacing: 10) {
                    Text("补转引擎")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(BilineTheme.paperWhite)
                        .frame(width: 60, alignment: .leading)

                    Picker("", selection: $selectedEngine) {
                        ForEach(TranscriptionEngine.allCases, id: \.self) { eng in
                            Text(eng.shortLabel).tag(eng)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 340)
                    .onChange(of: selectedEngine) { _, eng in
                        let list = state.availableASRModels(for: eng)
                        selectedModelId = state.activeASRModelId(for: eng, modelOverride: list.first?.id)
                    }

                    if !models.isEmpty {
                        Picker("", selection: $selectedModelId) {
                            ForEach(models) { m in
                                Text(m.displayName).tag(m.id)
                            }
                        }
                        .labelsHidden()
                        .frame(maxWidth: .infinity)
                    } else {
                        Text("本机离线引擎（$0.00）")
                            .font(.system(size: 11.5))
                            .foregroundColor(BilineTheme.teal)
                        Spacer()
                    }
                }

                HStack(spacing: 10) {
                    Text("语种策略")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(BilineTheme.paperWhite)
                        .frame(width: 60, alignment: .leading)

                    Picker("", selection: $selectedLanguage) {
                        ForEach(languageOptions, id: \.code) { opt in
                            Text(opt.label).tag(opt.code)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 280)

                    if !state.isChineseDirectMode {
                        Toggle("补转后衔接局部补译审校（仅译新增句）", isOn: $autoChainPolish)
                            .toggleStyle(.checkbox)
                            .font(.system(size: 11.5))
                            .foregroundColor(BilineTheme.paperWhite)
                    }

                    Spacer()
                }

                if selectedEngine.isCloudAPI && !hasCloudKey {
                    let keyName = selectedEngine.shortLabel.hasSuffix("API") ? "\(selectedEngine.shortLabel) Key" : "\(selectedEngine.shortLabel) API Key"
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 11))
                            .foregroundColor(BilineTheme.red)
                        Text("尚未配置 \(keyName)（严格遵循不暗中切到离线转录规则，请先配置 Key 或显式切换引擎）。")
                            .font(.system(size: 11))
                            .foregroundColor(BilineTheme.red)
                        Spacer()
                    }
                }
            }
            .padding(12)
            .background(BilineTheme.panelBg)
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(BilineTheme.border, lineWidth: 0.8))
            .clipShape(RoundedRectangle(cornerRadius: 10))

            // Filter & Manual Sub-Range Toolbar
            HStack(spacing: 8) {
                let dialogueCount = state.suspectedDialogueGapCount
                PillBadge(
                    text: state.isScanningGaps ? "正在扫描全片声纹…" : "高疑似漏句 \(dialogueCount) 处",
                    color: dialogueCount > 0 ? BilineTheme.warmGold : BilineTheme.green
                )

                if ambientCount > 0 {
                    Toggle("显示已过滤的环境音 / BGM 空档（\(ambientCount) 处）", isOn: $showAmbientGaps)
                        .toggleStyle(.checkbox)
                        .font(.system(size: 11.5))
                        .foregroundColor(BilineTheme.textSecondary)
                }

                Spacer()

                HStack(spacing: 5) {
                    Text("自定义区间")
                        .font(.system(size: 11))
                        .foregroundColor(BilineTheme.textMuted)
                    TextField("00:00.00", text: $manualStartText)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11, design: .monospaced))
                        .frame(width: 74)
                    Text("→").foregroundColor(BilineTheme.textMuted)
                    TextField("00:02.00", text: $manualEndText)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11, design: .monospaced))
                        .frame(width: 74)
                    Button("+ 加入候选") {
                        let check = validatedRange(startText: manualStartText, endText: manualEndText)
                        guard let valid = check.range else {
                            state.showToast("区间无效（\(check.error ?? "请核对起止时间与片长")）")
                            return
                        }
                        deselectOverlappingParents(for: valid)
                        let cid = "custom-\(valid.startMs)-\(valid.endMs)-\(customIntervals.count)"
                        customIntervals.append(CustomIntervalDraft(id: cid, startMs: valid.startMs, endMs: valid.endMs))
                        rangeOverrides[cid] = (PacificTime.formatTimecode(ms: valid.startMs), PacificTime.formatTimecode(ms: valid.endMs))
                        selectedIds.insert(cid)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
                }

                Button {
                    Task {
                        await state.scanTimelineSpeechGaps(forceRescanAudio: true)
                        syncInitialSelection()
                    }
                } label: {
                    Label("重扫", systemImage: "waveform.badge.magnifyingglass")
                        .font(.system(size: 11.5))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()
                .disabled(state.isScanningGaps)
            }

            // Candidate Interval List
            if state.isScanningGaps {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("正在以 8kHz 单声道快速提取全片人声共振峰与调制包络…")
                        .font(.system(size: 12))
                        .foregroundColor(BilineTheme.textSecondary)
                }
                .frame(maxWidth: .infinity, minHeight: 210)
                .background(BilineTheme.panelBg)
                .clipShape(RoundedRectangle(cornerRadius: 10))
            } else if visibleGaps.isEmpty && customIntervals.isEmpty && state.pendingResidualSubWindows.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.system(size: 26))
                        .foregroundColor(BilineTheme.green)
                    Text("全片未检测到疑似漏转的人声空档")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(BilineTheme.paperWhite)
                    Text(ambientCount > 0
                         ? "已自动排除 \(ambientCount) 处纯环境动作音/背景音乐空档（可勾选上方开关查看对照，或手动输入任意缩短区间单独补转）。"
                         : "如需针对特定混剪句重听补转，可在上方输入自定义起止时间。")
                        .font(.system(size: 11.5))
                        .foregroundColor(BilineTheme.textMuted)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 480)
                }
                .frame(maxWidth: .infinity, minHeight: 210)
                .background(BilineTheme.panelBg)
                .clipShape(RoundedRectangle(cornerRadius: 10))
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(state.pendingResidualSubWindows) { sub in
                            residualSubWindowCard(sub)
                        }
                        ForEach(customIntervals) { custom in
                            customIntervalCard(custom)
                        }
                        ForEach(visibleGaps) { gap in
                            suspectedGapCard(gap)
                        }
                    }
                    .padding(4)
                }
                .frame(minHeight: 190, maxHeight: 270)
            }

            Divider().opacity(0.6)

            // Footer with Transparent Per-Segment Cost Summary
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2.5) {
                    HStack(spacing: 6) {
                        Text(String(format: "待补转 %d 段（共 %.1f 秒）· 预估 ~$%.4f", runnable.count, totalDurSec, totalEstUSD))
                            .font(.system(size: 13.5, weight: .bold, design: .monospaced))
                            .foregroundColor(totalEstUSD > 0 ? BilineTheme.warmGold : BilineTheme.green)
                        if duplicateSelectedCount > 0 {
                            PillBadge(text: "已自动跳过重复已完成 \(duplicateSelectedCount) 段", color: BilineTheme.teal)
                        }
                        if invalidSelectedCount > 0 {
                            PillBadge(text: "\(invalidSelectedCount) 段起止无效（已拦截）", color: BilineTheme.red)
                        }
                    }
                    Text("相同的已完整贴回区间绝不重发；未覆盖子窗支持指定原语种精准补救；区间外已改字幕、译文与时间码 100% 不动。")
                        .font(.system(size: 10.5))
                        .foregroundColor(BilineTheme.textMuted)
                }

                Spacer()

                Button("关闭") {
                    state.stopGapAudition()
                    dismiss()
                }
                .buttonStyle(.bordered)

                Button("批量补转所选 \(runnable.count) 段") {
                    state.stopGapAudition()
                    guard let proj = state.activeProject, let vPath = proj.videoPath else { return }
                    let reqs = runnable.map {
                        AppState.GapRescueRequestItem(
                            startMs: $0.startMs,
                            endMs: $0.endMs,
                            recognitionPreRollMs: $0.recognitionPreRollMs,
                            language: $0.language,
                            parentRangeMs: $0.parentRangeMs
                        )
                    }
                    let eng = selectedEngine
                    let mod = selectedModelId
                    let lang = selectedLanguage
                    let chain = autoChainPolish
                    let boundId = proj.id
                    let boundRev = state.cueRevision
                    dismiss()
                    state.startApprovedGapRetranscription(
                        approvedProjectId: boundId,
                        approvedMediaPath: vPath,
                        approvedRevision: boundRev,
                        requests: reqs,
                        engine: eng,
                        modelOverride: mod,
                        defaultLanguage: lang,
                        autoChainLocalPolish: chain
                    )
                }
                .buttonStyle(.borderedProminent)
                .tint(BilineTheme.warmGoldDim)
                .disabled(runnable.isEmpty || invalidSelectedCount > 0 || (selectedEngine.isCloudAPI && !hasCloudKey) || state.isBusy)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 24)
        .padding(.bottom, 18)
        .frame(width: 760)
        .background(BilineTheme.canvasBg)
        .onAppear {
            selectedEngine = state.settings.transcriptionEngine
            selectedModelId = state.activeASRModelId(for: selectedEngine)
            syncInitialSelection()
        }
        .onChange(of: state.suspectedGaps) { _, _ in
            syncInitialSelection()
        }
    }

    private func residualSubWindowCard(_ sub: ResidualSubWindowProposal) -> some View {
        let isChecked = selectedIds.contains(sub.id)
        let sText = rangeOverrides[sub.id]?.startText ?? PacificTime.formatTimecode(ms: sub.startMs)
        let eText = rangeOverrides[sub.id]?.endText ?? PacificTime.formatTimecode(ms: sub.endMs)
        let validCheck = validatedRange(startText: sText, endText: eText)
        let s = validCheck.range?.startMs ?? sub.startMs
        let e = validCheck.range?.endMs ?? sub.endMs
        let rowLang = subWindowLangOverrides[sub.id] ?? sub.suggestedLanguage
        let alreadyDone = validCheck.range != nil && state.isGapIntervalAlreadyCompleted(
            engine: selectedEngine,
            modelOverride: selectedModelId,
            language: rowLang,
            startMs: s,
            endMs: e
        )
        let durSec = Double(max(200, e - s)) / 1000.0
        var effSettings = state.settings
        effSettings.transcriptionEngine = selectedEngine
        if !selectedModelId.isEmpty {
            if selectedEngine == .geminiAPI { effSettings.geminiASRModel = selectedModelId }
            else if selectedEngine == .openAIWhisper { effSettings.openAIASRModel = selectedModelId }
        }
        let est = TranscriptionService.estimateCost(durationSeconds: durSec, engine: selectedEngine, settings: effSettings)
        let isAuditioning = auditioningId == sub.id && state.gapAuditionEndMs != nil

        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Button {
                    if isChecked {
                        selectedIds.remove(sub.id)
                    } else {
                        deselectOverlappingParents(for: (s, e))
                        selectedIds.insert(sub.id)
                    }
                } label: {
                    Image(systemName: isChecked ? "checkmark.square.fill" : "square")
                        .font(.system(size: 14))
                        .foregroundColor(isChecked ? BilineTheme.warmGold : BilineTheme.textMuted)
                }
                .buttonStyle(.plain)

                PillBadge(text: sub.kind.label, color: BilineTheme.red)

                Text("父窗 \(PacificTime.formatTimecode(ms: sub.parentStartMs)) → \(PacificTime.formatTimecode(ms: sub.parentEndMs))")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(BilineTheme.textSecondary)

                if let err = validCheck.error {
                    PillBadge(text: err, color: BilineTheme.red)
                } else if alreadyDone {
                    PillBadge(text: "子窗已完成（免重发）", color: BilineTheme.teal)
                }

                Spacer()

                Text(alreadyDone ? "$0.00（跳过）" : String(format: "预估 $%.5f", est.estimatedCostUSD))
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundColor(alreadyDone ? BilineTheme.teal : BilineTheme.warmGold)

                Button {
                    auditioningId = sub.id
                    state.previewGapInterval(startMs: max(0, s - 1_500), endMs: e + 1_500)
                } label: {
                    Text("带前后文预听")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("连同前后 1.5s 上下文语境核听，方便辨别短句或首词同音歧义")

                Button {
                    if isAuditioning {
                        auditioningId = nil
                        state.stopGapAudition()
                    } else {
                        auditioningId = sub.id
                        state.previewGapInterval(startMs: s, endMs: e)
                    }
                } label: {
                    Label(
                        isAuditioning ? "停止预听" : (state.isMuted ? "静音预听" : "预听子窗"),
                        systemImage: isAuditioning ? "stop.fill" : "headphones"
                    )
                    .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            HStack(spacing: 8) {
                Text("子窗范围")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(BilineTheme.textSecondary)

                TextField("起点", text: Binding(
                    get: { sText },
                    set: { nextStart in
                        rangeOverrides[sub.id] = (nextStart, eText)
                        if isChecked, let r = validatedRange(startText: nextStart, endText: eText).range {
                            deselectOverlappingParents(for: r)
                        }
                    }
                ))
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11.5, design: .monospaced))
                .frame(width: 82)

                Text("→").foregroundColor(BilineTheme.textMuted)

                TextField("终点", text: Binding(
                    get: { eText },
                    set: { nextEnd in
                        rangeOverrides[sub.id] = (sText, nextEnd)
                        if isChecked, let r = validatedRange(startText: sText, endText: nextEnd).range {
                            deselectOverlappingParents(for: r)
                        }
                    }
                ))
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11.5, design: .monospaced))
                .frame(width: 82)

                Text("指定语种")
                    .font(.system(size: 11))
                    .foregroundColor(BilineTheme.textSecondary)

                Picker("", selection: Binding(
                    get: { rowLang },
                    set: { subWindowLangOverrides[sub.id] = $0 }
                )) {
                    Text("自动 (auto)").tag("auto")
                    Text("韩语 (ko)").tag("ko")
                    Text("日语 (ja)").tag("ja")
                    Text("英文 (en)").tag("en")
                    Text("中文 (zh)").tag("zh")
                }
                .labelsHidden()
                .frame(width: 118)

                Spacer()

                Text(sub.diagnosticNote)
                    .font(.system(size: 10.5))
                    .foregroundColor(BilineTheme.textMuted)
                    .lineLimit(1)
            }
        }
        .padding(11)
        .background(isChecked ? BilineTheme.cardSelectedBg : BilineTheme.panelBg)
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .stroke(isChecked ? BilineTheme.red.opacity(0.65) : BilineTheme.borderSubtle, lineWidth: isChecked ? 1.3 : 0.8)
        )
        .clipShape(RoundedRectangle(cornerRadius: 9))
    }

    private func suspectedGapCard(_ gap: SuspectedSpeechGap) -> some View {
        let isChecked = selectedIds.contains(gap.id)
        let range = effectiveRange(for: gap)
        let validationErr = rangeValidationError(for: gap.id, defaultStartMs: gap.suggestedStartMs, defaultEndMs: gap.suggestedEndMs)
        let alreadyDone = validationErr == nil && state.isGapIntervalAlreadyCompleted(
            engine: selectedEngine,
            modelOverride: selectedModelId,
            language: selectedLanguage,
            startMs: range.startMs,
            endMs: range.endMs
        )
        let durSec = Double(max(200, range.endMs - range.startMs)) / 1000.0
        var effSettings = state.settings
        effSettings.transcriptionEngine = selectedEngine
        if !selectedModelId.isEmpty {
            if selectedEngine == .geminiAPI { effSettings.geminiASRModel = selectedModelId }
            else if selectedEngine == .openAIWhisper { effSettings.openAIASRModel = selectedModelId }
        }
        let est = TranscriptionService.estimateCost(durationSeconds: durSec, engine: selectedEngine, settings: effSettings)
        let isDialogue = gap.classification == .suspectedDialogue
        let isAuditioning = auditioningId == gap.id && state.gapAuditionEndMs != nil

        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Button {
                    if isChecked {
                        selectedIds.remove(gap.id)
                    } else {
                        deselectOverlappingChildren(for: range)
                        selectedIds.insert(gap.id)
                    }
                } label: {
                    Image(systemName: isChecked ? "checkmark.square.fill" : "square")
                        .font(.system(size: 14))
                        .foregroundColor(isChecked ? BilineTheme.warmGold : BilineTheme.textMuted)
                }
                .buttonStyle(.plain)

                PillBadge(
                    text: gap.classification.label,
                    color: isDialogue ? BilineTheme.warmGold : BilineTheme.textMuted
                )

                Text("原空档 \(PacificTime.formatTimecode(ms: gap.gapStartMs)) → \(PacificTime.formatTimecode(ms: gap.gapEndMs))（\(String(format: "%.1fs", Double(gap.gapDurationMs) / 1000.0))）")
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundColor(BilineTheme.paperWhite)

                if let err = validationErr {
                    PillBadge(text: err, color: BilineTheme.red)
                } else if alreadyDone {
                    PillBadge(text: "同区间已完成（免重发 · 缩短区间可单跑）", color: BilineTheme.teal)
                }

                Spacer()

                Text(alreadyDone ? "$0.00（跳过）" : String(format: "预估 $%.5f", est.estimatedCostUSD))
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundColor(alreadyDone ? BilineTheme.teal : BilineTheme.warmGold)

                Button {
                    auditioningId = gap.id
                    state.previewGapInterval(startMs: max(0, range.startMs - 1_500), endMs: range.endMs + 1_500)
                } label: {
                    Text("带前后文预听")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("连同前后 1.5s 上下文语境试听，便于人工复核同音首词或无语境短句")

                Button {
                    if isAuditioning {
                        auditioningId = nil
                        state.stopGapAudition()
                    } else {
                        auditioningId = gap.id
                        state.previewGapInterval(startMs: range.startMs, endMs: range.endMs)
                    }
                } label: {
                    Label(
                        isAuditioning ? "停止预听" : (state.isMuted ? "静音预听" : "预听区间"),
                        systemImage: isAuditioning ? "stop.fill" : "headphones"
                    )
                    .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            HStack(spacing: 8) {
                Text("补转范围")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(BilineTheme.textSecondary)

                TextField("起点", text: Binding(
                    get: { rangeOverrides[gap.id]?.startText ?? PacificTime.formatTimecode(ms: gap.suggestedStartMs) },
                    set: { val in
                        let curEnd = rangeOverrides[gap.id]?.endText ?? PacificTime.formatTimecode(ms: gap.suggestedEndMs)
                        rangeOverrides[gap.id] = (val, curEnd)
                        if isChecked, let r = validatedRange(startText: val, endText: curEnd).range {
                            deselectOverlappingChildren(for: r)
                        }
                    }
                ))
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11.5, design: .monospaced))
                .frame(width: 82)

                Text("→").foregroundColor(BilineTheme.textMuted)

                TextField("终点", text: Binding(
                    get: { rangeOverrides[gap.id]?.endText ?? PacificTime.formatTimecode(ms: gap.suggestedEndMs) },
                    set: { val in
                        let curStart = rangeOverrides[gap.id]?.startText ?? PacificTime.formatTimecode(ms: gap.suggestedStartMs)
                        rangeOverrides[gap.id] = (curStart, val)
                        if isChecked, let r = validatedRange(startText: curStart, endText: val).range {
                            deselectOverlappingChildren(for: r)
                        }
                    }
                ))
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11.5, design: .monospaced))
                .frame(width: 82)

                Button("前收 0.5s") {
                    let nextS = min(range.endMs - 300, range.startMs + 500)
                    rangeOverrides[gap.id] = (PacificTime.formatTimecode(ms: nextS), PacificTime.formatTimecode(ms: range.endMs))
                }
                .buttonStyle(.bordered).controlSize(.mini)

                Button("后收 0.5s") {
                    let nextE = max(range.startMs + 300, range.endMs - 500)
                    rangeOverrides[gap.id] = (PacificTime.formatTimecode(ms: range.startMs), PacificTime.formatTimecode(ms: nextE))
                }
                .buttonStyle(.bordered).controlSize(.mini)

                Button("复位建议") {
                    rangeOverrides[gap.id] = (
                        PacificTime.formatTimecode(ms: gap.suggestedStartMs),
                        PacificTime.formatTimecode(ms: gap.suggestedEndMs)
                    )
                }
                .buttonStyle(.plain)
                .font(.system(size: 11))
                .foregroundColor(BilineTheme.textSecondary)

                if (range.endMs - range.startMs) >= 4_000 {
                    Button("按停顿拆子窗") {
                        Task {
                            let islands = await state.proposeVoiceIslandSubWindowsAsync(startMs: range.startMs, endMs: range.endMs)
                            guard islands.count >= 2 else {
                                state.showToast("当前区间人声连贯，无需拆分（可手动改起止时间）")
                                return
                            }
                            selectedIds.remove(gap.id)
                            for isl in islands {
                                let cid = "custom-\(isl.startMs)-\(isl.endMs)-\(customIntervals.count)"
                                customIntervals.append(CustomIntervalDraft(
                                    id: cid,
                                    startMs: isl.startMs,
                                    endMs: isl.endMs,
                                    recognitionPreRollMs: isl.recognitionPreRollMs
                                ))
                                rangeOverrides[cid] = (PacificTime.formatTimecode(ms: isl.startMs), PacificTime.formatTimecode(ms: isl.endMs))
                                subWindowLangOverrides[cid] = isl.suggestedLanguage == "auto" ? selectedLanguage : isl.suggestedLanguage
                                selectedIds.insert(cid)
                            }
                            state.showToast("已按镜头切换与人声停顿拆为 \(islands.count) 个独立子窗，可逐段指定原语种")
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .help("将长混剪区间按停顿拆成多个短子窗，可为韩语/日语/英文镜头分别指定语种")
                }

                Spacer()

                Text(gap.reason)
                    .font(.system(size: 10.5))
                    .foregroundColor(BilineTheme.textMuted)
                    .lineLimit(1)
            }
        }
        .padding(11)
        .background(isChecked ? BilineTheme.cardSelectedBg : BilineTheme.panelBg)
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .stroke(isChecked ? BilineTheme.warmGold.opacity(0.65) : BilineTheme.borderSubtle, lineWidth: isChecked ? 1.3 : 0.8)
        )
        .clipShape(RoundedRectangle(cornerRadius: 9))
    }

    private func customIntervalCard(_ custom: CustomIntervalDraft) -> some View {
        let isChecked = selectedIds.contains(custom.id)
        let sText = rangeOverrides[custom.id]?.startText ?? PacificTime.formatTimecode(ms: custom.startMs)
        let eText = rangeOverrides[custom.id]?.endText ?? PacificTime.formatTimecode(ms: custom.endMs)
        let validCheck = validatedRange(startText: sText, endText: eText)
        let s = validCheck.range?.startMs ?? custom.startMs
        let e = validCheck.range?.endMs ?? custom.endMs
        let rowLang = subWindowLangOverrides[custom.id] ?? selectedLanguage
        let alreadyDone = validCheck.range != nil && state.isGapIntervalAlreadyCompleted(
            engine: selectedEngine,
            modelOverride: selectedModelId,
            language: rowLang,
            startMs: s,
            endMs: e
        )
        let durSec = Double(max(200, e - s)) / 1000.0
        var effSettings = state.settings
        effSettings.transcriptionEngine = selectedEngine
        if !selectedModelId.isEmpty {
            if selectedEngine == .geminiAPI { effSettings.geminiASRModel = selectedModelId }
            else if selectedEngine == .openAIWhisper { effSettings.openAIASRModel = selectedModelId }
        }
        let est = TranscriptionService.estimateCost(durationSeconds: durSec, engine: selectedEngine, settings: effSettings)

        return HStack(spacing: 8) {
            Button {
                if isChecked {
                    selectedIds.remove(custom.id)
                } else {
                    deselectOverlappingParents(for: (s, e))
                    selectedIds.insert(custom.id)
                }
            } label: {
                Image(systemName: isChecked ? "checkmark.square.fill" : "square")
                    .font(.system(size: 14))
                    .foregroundColor(isChecked ? BilineTheme.warmGold : BilineTheme.textMuted)
            }
            .buttonStyle(.plain)

            PillBadge(text: "手动指定区间", color: BilineTheme.teal)

            TextField("起点", text: Binding(
                get: { sText },
                set: { nextStart in
                    rangeOverrides[custom.id] = (nextStart, eText)
                    if isChecked, let r = validatedRange(startText: nextStart, endText: eText).range {
                        deselectOverlappingParents(for: r)
                    }
                }
            ))
            .textFieldStyle(.roundedBorder)
            .font(.system(size: 11.5, design: .monospaced))
            .frame(width: 82)

            Text("→").foregroundColor(BilineTheme.textMuted)

            TextField("终点", text: Binding(
                get: { eText },
                set: { nextEnd in
                    rangeOverrides[custom.id] = (sText, nextEnd)
                    if isChecked, let r = validatedRange(startText: sText, endText: nextEnd).range {
                        deselectOverlappingParents(for: r)
                    }
                }
            ))
            .textFieldStyle(.roundedBorder)
            .font(.system(size: 11.5, design: .monospaced))
            .frame(width: 82)

            Picker("", selection: Binding(
                get: { rowLang },
                set: { subWindowLangOverrides[custom.id] = $0 }
            )) {
                Text("自动 (auto)").tag("auto")
                Text("韩语 (ko)").tag("ko")
                Text("日语 (ja)").tag("ja")
                Text("英文 (en)").tag("en")
                Text("中文 (zh)").tag("zh")
            }
            .labelsHidden()
            .frame(width: 110)

            if let err = validCheck.error {
                PillBadge(text: err, color: BilineTheme.red)
            } else if alreadyDone {
                PillBadge(text: "已完成（免重发）", color: BilineTheme.teal)
            }

            Spacer()

            Text(alreadyDone ? "$0.00" : String(format: "预估 $%.5f", est.estimatedCostUSD))
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .foregroundColor(BilineTheme.warmGold)

            Button("带前后文") {
                auditioningId = custom.id
                state.previewGapInterval(startMs: max(0, s - 1_500), endMs: e + 1_500)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("连同前后 1.5s 上下文语境预听，辅助人工确认同音词与短句")

            Button("预听") {
                auditioningId = custom.id
                state.previewGapInterval(startMs: s, endMs: e)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button {
                selectedIds.remove(custom.id)
                customIntervals.removeAll { $0.id == custom.id }
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 11))
                    .foregroundColor(BilineTheme.textMuted)
            }
            .buttonStyle(.plain)
        }
        .padding(10)
        .background(BilineTheme.cardSelectedBg)
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(BilineTheme.teal.opacity(0.55), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 9))
    }
}

// MARK: - P0-2 Multi-Factor Smart Fragment Merge Preview, Per-Item Accept & Batch Undo Sheet

struct SmartMergeReviewSheet: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss

    private enum ProposalFilter: String, CaseIterable, Identifiable {
        case all = "全部候选"
        case recommended = "推荐合并"
        case manualOptional = "长停顿可手选"
        case competing = "相邻互斥备选"

        var id: String { rawValue }
    }

    @State private var filter: ProposalFilter = .all
    @State private var acceptedIds: Set<String> = []
    @State private var customTargets: [String: String] = [:]

    private var proposals: [SmartMergeProposal] { state.smartMergeProposals }
    private var recommendedCount: Int { proposals.filter { $0.tier == .recommended }.count }
    private var optionalCount: Int { proposals.filter { $0.tier == .manualOptional }.count }
    private var competingCount: Int { proposals.filter { $0.tier == .competingAlternative }.count }

    private var visibleProposals: [SmartMergeProposal] {
        switch filter {
        case .all: return proposals
        case .recommended: return proposals.filter { $0.tier == .recommended }
        case .manualOptional: return proposals.filter { $0.tier == .manualOptional }
        case .competing: return proposals.filter { $0.tier == .competingAlternative }
        }
    }

    private func toggleProposal(_ target: SmartMergeProposal) {
        if acceptedIds.contains(target.id) {
            acceptedIds.remove(target.id)
        } else {
            // Prevent chain-merging competing adjacent pairs that share either cue UUID!
            for other in proposals where other.id != target.id && acceptedIds.contains(other.id) {
                let sharesCue = other.leftCueId == target.leftCueId
                    || other.leftCueId == target.rightCueId
                    || other.rightCueId == target.leftCueId
                    || other.rightCueId == target.rightCueId
                if sharesCue {
                    acceptedIds.remove(other.id)
                }
            }
            acceptedIds.insert(target.id)
        }
    }

    private func resetToRecommendedSelection() {
        acceptedIds = Set(proposals.filter(\.isPreselectedByDefault).map(\.id))
    }

    private func selectAllNonOverlappingRecommendedAndOptional() {
        var next = Set<String>()
        var usedCueIds = Set<UUID>()
        for p in proposals where p.tier == .recommended || p.tier == .manualOptional {
            guard !usedCueIds.contains(p.leftCueId), !usedCueIds.contains(p.rightCueId) else { continue }
            next.insert(p.id)
            usedCueIds.insert(p.leftCueId)
            usedCueIds.insert(p.rightCueId)
        }
        acceptedIds = next
    }

    var body: some View {
        let projectedTotal = max(0, state.cues.count - acceptedIds.count)

        VStack(alignment: .leading, spacing: 11) {
            // Header
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text("智能断句与碎句批量合并")
                            .font(.system(size: 16.5, weight: .bold))
                            .foregroundColor(BilineTheme.paperWhite)
                        PillBadge(text: "CoreText 实测安全宽 · 防双逗号 · 可重开撤销", color: BilineTheme.warmGold)
                    }
                    Text("结合语法未完结词、停顿毫秒、专名连写（如 Ad Multiplier）、说话人/语种切换与画幅宽度综合评分；相邻抢句绝不自动连并。")
                        .font(.system(size: 11.5))
                        .foregroundColor(BilineTheme.textSecondary)
                }
                Spacer()
                Button {
                    state.stopGapAudition()
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(BilineTheme.textSecondary)
                        .frame(width: 25, height: 25)
                        .background(BilineTheme.cardBg)
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
            }

            // Summary & Quick Selection Bar
            HStack(spacing: 8) {
                ForEach(ProposalFilter.allCases) { f in
                    let cnt: Int = {
                        switch f {
                        case .all: return proposals.count
                        case .recommended: return recommendedCount
                        case .manualOptional: return optionalCount
                        case .competing: return competingCount
                        }
                    }()
                    let active = filter == f
                    Button {
                        filter = f
                    } label: {
                        Text("\(f.rawValue) \(cnt)")
                            .font(.system(size: 12, weight: active ? .semibold : .medium))
                            .foregroundColor(active ? BilineTheme.warmGold : BilineTheme.textSecondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4.5)
                            .background(active ? BilineTheme.warmGold.opacity(0.14) : BilineTheme.cardBg)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }

                Spacer()

                Button("仅勾选推荐 (\(recommendedCount))") {
                    resetToRecommendedSelection()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                if optionalCount > 0 {
                    Button("含长停顿可手选 (\(recommendedCount + optionalCount))") {
                        selectAllNonOverlappingRecommendedAndOptional()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Button("清空勾选") {
                    acceptedIds.removeAll()
                }
                .buttonStyle(.plain)
                .font(.system(size: 11.5))
                .foregroundColor(BilineTheme.textSecondary)
            }

            if visibleProposals.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 26))
                        .foregroundColor(BilineTheme.green)
                    Text("当前筛选下没有可合并的碎句候选")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(BilineTheme.paperWhite)
                    Text("全片断句时长与安全宽度已处于舒适区间。若刚执行过批量合并，可随时点击下方「撤销上次合并」恢复原状。")
                        .font(.system(size: 11.5))
                        .foregroundColor(BilineTheme.textMuted)
                }
                .frame(maxWidth: .infinity, minHeight: 240)
                .background(BilineTheme.panelBg)
                .clipShape(RoundedRectangle(cornerRadius: 10))
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(visibleProposals) { item in
                            proposalCard(item)
                        }
                    }
                    .padding(4)
                }
                .frame(minHeight: 250, maxHeight: 380)
            }

            Divider().opacity(0.6)

            // Footer Actions
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2.5) {
                    Text("已选 \(acceptedIds.count) 组 · 预计总句数 \(state.cues.count) → \(projectedTotal) 句")
                        .font(.system(size: 13.5, weight: .bold, design: .monospaced))
                        .foregroundColor(BilineTheme.warmGold)
                    Text("未合并句 100% 保留「已审校」标记；合并句若直接在上方手改译文则标为「人工已确认 ($0)」，否则标为「已改待复审」。")
                        .font(.system(size: 10.5))
                        .foregroundColor(BilineTheme.textMuted)
                }

                Spacer()

                if state.canUndoCueBatchOperation {
                    Button {
                        if state.undoLastCueBatchOperation() {
                            resetToRecommendedSelection()
                        }
                    } label: {
                        Label("撤销上次合并", systemImage: "arrow.uturn.backward")
                    }
                    .buttonStyle(.bordered)
                }

                Button("取消") {
                    state.stopGapAudition()
                    dismiss()
                }
                .buttonStyle(.bordered)

                if !state.isChineseDirectMode {
                    Button("应用并局部复审合并句") {
                        state.stopGapAudition()
                        let ids = acceptedIds
                        let edits = customTargets
                        let merged = state.applySmartMergeBatch(acceptedPairIds: ids, customTargetsByPairId: edits)
                        dismiss()
                        if merged > 0 && state.pendingDeltaReviewCount > 0 {
                            state.openPendingDeltaPolishSheet()
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(acceptedIds.isEmpty || state.isBusy)
                }

                Button("一键应用合并 (\(acceptedIds.count) 组)") {
                    state.stopGapAudition()
                    _ = state.applySmartMergeBatch(acceptedPairIds: acceptedIds, customTargetsByPairId: customTargets)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .tint(BilineTheme.warmGoldDim)
                .disabled(acceptedIds.isEmpty || state.isBusy)
            }
        }
        .padding(20)
        .frame(width: 780)
        .background(BilineTheme.canvasBg)
        .onAppear {
            resetToRecommendedSelection()
        }
    }

    private func proposalCard(_ item: SmartMergeProposal) -> some View {
        let isChecked = acceptedIds.contains(item.id)
        let tierColor: Color = {
            switch item.tier {
            case .recommended: return BilineTheme.warmGold
            case .manualOptional: return BilineTheme.teal
            case .competingAlternative: return BilineTheme.textMuted
            }
        }()
        let widthPct = Int((item.maxTrackWidthRatio * 100.0).rounded())

        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 7) {
                Button {
                    toggleProposal(item)
                } label: {
                    Image(systemName: isChecked ? "checkmark.square.fill" : "square")
                        .font(.system(size: 14))
                        .foregroundColor(isChecked ? BilineTheme.warmGold : BilineTheme.textMuted)
                }
                .buttonStyle(.plain)

                Text("#\(item.leftIndex + 1) + #\(item.rightIndex + 1)")
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .foregroundColor(BilineTheme.warmGold)

                Text("\(PacificTime.formatTimecode(ms: item.startMs)) → \(PacificTime.formatTimecode(ms: item.endMs))")
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundColor(BilineTheme.textSecondary)

                PillBadge(text: item.tier.label, color: tierColor)

                Text(String(format: "停顿 %dms · 宽 %d%% · %.1f字/s", item.gapMs, widthPct, item.mergedCPS))
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundColor(BilineTheme.textMuted)

                if item.recommendsLocalPolish {
                    PillBadge(text: "建议局部顺语序", color: BilineTheme.purple)
                }

                Spacer()

                Button("预听") {
                    state.previewGapInterval(startMs: item.startMs, endMs: item.endMs)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }

            // Before -> After comparison
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("合并前（\(String(format: "%.2fs + %.2fs", Double(item.leftDurationMs) / 1000.0, Double(item.rightDurationMs) / 1000.0))）")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(BilineTheme.textMuted)
                    Text("① \(item.leftTarget.isEmpty ? "（未译）" : item.leftTarget)  |  \(item.leftSource)")
                        .font(.system(size: 11))
                        .foregroundColor(BilineTheme.textSecondary)
                        .lineLimit(1)
                    Text("② \(item.rightTarget.isEmpty ? "（未译）" : item.rightTarget)  |  \(item.rightSource)")
                        .font(.system(size: 11))
                        .foregroundColor(BilineTheme.textSecondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Image(systemName: "arrow.right")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(BilineTheme.warmGold)
                    .padding(.top, 16)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text("合并后预览（可直接手改定稿）")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(BilineTheme.warmGold)
                        Spacer()
                        Text(item.reasons.first ?? "")
                            .font(.system(size: 10))
                            .foregroundColor(BilineTheme.textMuted)
                            .lineLimit(1)
                    }
                    TextField("合并后译文（未译句可留空交局部补译）…", text: Binding(
                        get: { customTargets[item.id] ?? item.mergedTarget },
                        set: { customTargets[item.id] = $0 }
                    ))
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(BilineTheme.warmGold)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3.5)
                    .background(BilineTheme.canvasBg)
                    .clipShape(RoundedRectangle(cornerRadius: 5))

                    Text(item.mergedSource)
                        .font(.system(size: 11.5))
                        .foregroundColor(BilineTheme.paperWhite.opacity(0.92))
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(11)
        .background(isChecked ? BilineTheme.cardSelectedBg : BilineTheme.panelBg)
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .stroke(isChecked ? BilineTheme.warmGold.opacity(0.65) : BilineTheme.borderSubtle, lineWidth: isChecked ? 1.3 : 0.8)
        )
        .clipShape(RoundedRectangle(cornerRadius: 9))
    }
}
