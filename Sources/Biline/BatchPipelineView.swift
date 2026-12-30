import SwiftUI
import AppKit
import UniformTypeIdentifiers
import BilineCore

// MARK: - Unified 2-Column Batch Pipeline Workbench (Left: Spacious Video Queue, Right: Calm Structured Recipe Inspector)

struct BatchPipelineView: View {
    @EnvironmentObject var state: AppState
    @ObservedObject private var batch = BatchPipelineStore.shared

    @State private var isDropTargeted = false
    @State private var showConfirmSheet = false
    @State private var displayedApproval: BatchPipelineStore.BatchApproval?
    @State private var showCustomAspectPresets = false
    @State private var showClearQueuePopover = false
    @State private var lastAnchorItemId: UUID? = nil
    @State private var lastTapQueueItemId: UUID? = nil
    @State private var lastTapQueueDate: Date = .distantPast

    private var summary: BatchCostSummary {
        batch.costSummary(settings: state.settings)
    }

    private var orientationBreakdown: (portrait: Int, landscapeOrSquare: Int) {
        let included = batch.selectedItems
        let portrait = included.filter { $0.orientationClass.usesPortraitPreset }.count
        return (portrait, included.count - portrait)
    }

    var body: some View {
        HStack(spacing: 0) {
            // LEFT PANE: Spacious Video Queue (Zero Top Toolbar Clutter!)
            leftQueuePane
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider().background(BilineTheme.border)

            // RIGHT PANE: Calm Structured Batch Recipe Sidebar + Sticky Primary CTA
            rightRecipeSidebar
                .frame(width: 344)
                .frame(maxHeight: .infinity)
                .background(BilineTheme.panelBg)
        }
        .background(BilineTheme.canvasBg)
        .onAppear { syncDefaultRecipeFromSettings() }
        .sheet(isPresented: $showConfirmSheet) {
            if let displayedApproval { batchConfirmSheet(displayedApproval) }
        }
    }

    // MARK: - Left Pane: Spacious Video Queue

    private var leftQueuePane: some View {
        let breakdown = orientationBreakdown
        let hasMixed = breakdown.portrait > 0 && breakdown.landscapeOrSquare > 0

        return VStack(spacing: 0) {
            // Clean 1-Row Queue Header
            HStack(spacing: 10) {
                Text("批量队列")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundColor(BilineTheme.paperWhite)

                if !batch.items.isEmpty {
                    PillBadge(text: "已选 \(summary.itemCount)/\(batch.items.count) 条", color: BilineTheme.warmGold)
                }

                if hasMixed && batch.recipe.styleRoutingMode == .autoByAspectRatio {
                    PillBadge(
                        text: "\(breakdown.portrait) 竖 + \(breakdown.landscapeOrSquare) 横/方 · 自动分幅",
                        color: BilineTheme.green
                    )
                } else if hasMixed && batch.recipe.styleRoutingMode == .singleUnified {
                    PillBadge(text: "混有横竖屏 · 建议右侧切智能分幅", color: BilineTheme.warmGold)
                }

                if batch.recipe.willBurnVideo && batch.recipe.sourceVideoAction == .trashOriginalAndKeepName {
                    PillBadge(text: "烧完移原片进废纸篓", color: BilineTheme.red)
                }

                Spacer()

                if batch.failedCount > 0 && !batch.isRunning {
                    Button("重试失败 (\(batch.failedCount))") {
                        batch.resetFailedToQueued()
                        triggerBatchStart()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                }

                if !batch.items.isEmpty && !batch.isRunning {
                    let allSelected = batch.items.allSatisfy(\.isIncluded)
                    Button(allSelected ? "全不选" : "全选") {
                        batch.setAllIncluded(!allSelected)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)

                    Button {
                        showClearQueuePopover.toggle()
                    } label: {
                        Label("清空", systemImage: "trash")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundColor(BilineTheme.red)
                    }
                    .buttonStyle(.bordered)
                    .tint(BilineTheme.red)
                    .controlSize(.regular)
                    .help("清空批量队列，或一步同步将对应历史记录移入回收站")
                    .popover(isPresented: $showClearQueuePopover, arrowEdge: .bottom) {
                        VStack(alignment: .leading, spacing: 2) {
                            clearPopoverRow(
                                "清空并同步移入回收站（推荐 · 免清两遍）",
                                subtitle: "同时清空当前队列与对应历史记录（可还原，原片与成片不动）",
                                icon: "arrow.uturn.backward.circle.fill",
                                tint: BilineTheme.green
                            ) {
                                showClearQueuePopover = false
                                let ids = batch.items.map(\.projectId)
                                let gname = batch.activeBatchGroupName
                                batch.clearAll()
                                lastAnchorItemId = nil
                                state.trashBatchQueueProjects(projectIds: ids, groupName: gname)
                            }
                            if batch.completedCount > 0 {
                                Divider().padding(.vertical, 4)
                                clearPopoverRow(
                                    "仅移除已完成条目（\(batch.completedCount) 条）",
                                    subtitle: "保留排队中条目和历史记录",
                                    icon: "checkmark.circle",
                                    tint: BilineTheme.paperWhite
                                ) {
                                    showClearQueuePopover = false
                                    batch.clearCompleted()
                                }
                            }
                            Divider().padding(.vertical, 4)
                            clearPopoverRow(
                                "仅清空排队列表（保留历史记录）",
                                subtitle: "下次仍可在「历史记录」里找回本批工程",
                                icon: "list.bullet.rectangle",
                                tint: BilineTheme.textSecondary
                            ) {
                                showClearQueuePopover = false
                                batch.clearAll()
                                lastAnchorItemId = nil
                                state.showToast("已清空当前排队列表（历史记录已保留）")
                            }
                        }
                        .padding(10)
                        .frame(width: 310)
                        .background(BilineTheme.panelBg)
                    }
                }

                Menu {
                    Button {
                        pickVideosToBatch()
                    } label: {
                        Label("选择多条本地视频…", systemImage: "film.stack")
                    }
                    if !state.projects.isEmpty {
                        Divider()
                        Section("从历史记录快速加入") {
                            ForEach(state.projects.filter { $0.videoPath != nil }.prefix(8)) { p in
                                Button(p.title) {
                                    _ = batch.enqueue(projects: [p], store: state.store)
                                }
                            }
                        }
                    }
                } label: {
                    Label("添加视频", systemImage: "plus")
                        .font(.system(size: 13, weight: .semibold))
                }
                .menuStyle(.borderedButton)
                .controlSize(.regular)
                .fixedSize()
                .disabled(batch.isRunning)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background(BilineTheme.canvasBg)

            Divider().background(BilineTheme.borderSubtle)

            // Queue Body
            ScrollView {
                VStack(alignment: .leading, spacing: 11) {
                    if let banner = batch.lastSummaryBanner {
                        HStack(spacing: 10) {
                            Image(systemName: batch.failedCount == 0 ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .font(.system(size: 15))
                                .foregroundColor(batch.failedCount == 0 ? BilineTheme.green : BilineTheme.warmGold)
                            Text(banner)
                                .font(.system(size: 13.5, weight: .medium))
                                .foregroundColor(BilineTheme.paperWhite)
                            Spacer()
                            Button { batch.lastSummaryBanner = nil } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundColor(BilineTheme.textMuted)
                            }
                            .buttonStyle(.plain)
                            .focusEffectDisabled()
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(BilineTheme.panelBg)
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(BilineTheme.border, lineWidth: 0.8))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    }

                    BatchDeliveryRecoveryView(batch: batch)
                    if batch.items.isEmpty {
                        emptyDropZone
                    } else {
                        VStack(spacing: 10) {
                            ForEach(batch.items) { item in
                                queueItemRow(item)
                            }
                        }

                        // Calm bottom drop hint
                        HStack(spacing: 8) {
                            Image(systemName: "plus.circle.dashed")
                                .font(.system(size: 14))
                                .foregroundColor(isDropTargeted ? BilineTheme.warmGold : BilineTheme.textMuted)
                            Text("继续拖入视频即可追加 · 点第 1 条后按住 ⇧ Shift 点末条快速连续多选 · 双击任意一条进工作台精修")
                                .font(.system(size: 12.5))
                                .foregroundColor(isDropTargeted ? BilineTheme.warmGold : BilineTheme.textMuted)
                            Spacer()
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .background(isDropTargeted ? BilineTheme.warmGold.opacity(0.08) : BilineTheme.panelBg.opacity(0.45))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10)
                                .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
                                .foregroundColor(isDropTargeted ? BilineTheme.warmGold : BilineTheme.borderSubtle)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                }
                .padding(20)
            }
            .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                handleDropToBatch(providers)
            }
        }
    }

    // MARK: - Right Pane: Calm 3-Card Structured Batch Recipe Sidebar

    private var rightRecipeSidebar: some View {
        let isTrashOrig = batch.recipe.willBurnVideo && batch.recipe.sourceVideoAction == .trashOriginalAndKeepName

        return VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    // Card 1: Universal Language, Merge Bilingual, Track Order, Aspect-Ratio Style & Punctuation
                    sidebarCard(step: "①", title: "语言与样式") {
                        VStack(alignment: .leading, spacing: 11) {
                            HStack(spacing: 10) {
                                sidebarField("原片语言", tip: "默认「自动识别」视频里的口播语言；指定具体语种可进一步提升识别准确率。") {
                                    Picker("", selection: $batch.recipe.sourceLanguage) {
                                        ForEach(BatchSourceLanguage.allCases) { lang in
                                            Text(lang.label).tag(lang)
                                        }
                                    }
                                    .labelsHidden()
                                    .frame(maxWidth: .infinity)
                                    .disabled(batch.isRunning)
                                }

                                sidebarField("翻译成", tip: "选择要翻译成的目标语言（支持 15 种常用语言及任意自定义语言）；选「不翻译」则只出原语单字幕。") {
                                    Picker("", selection: $batch.recipe.targetLanguage) {
                                        ForEach(TranslationTargetLanguage.allCases) { target in
                                            Text(target.displayName).tag(target)
                                        }
                                    }
                                    .labelsHidden()
                                    .frame(maxWidth: .infinity)
                                    .disabled(batch.isRunning)
                                }
                            }

                            if batch.recipe.targetLanguage == .custom {
                                TextField("输入任意目标语言（如：粤语、荷兰语、Hindi）", text: $batch.recipe.customTargetLanguage)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: 13))
                                    .disabled(batch.isRunning)
                            }

                            if batch.recipe.targetLanguage.isTranslationEnabled {
                                let srcName = batch.recipe.sourceLanguage == .auto ? "原片语言" : batch.recipe.sourceLanguage.label
                                let tgtName = batch.recipe.effectiveTargetLanguageDisplayName
                                VStack(alignment: .leading, spacing: 8) {
                                    HStack(spacing: 6) {
                                        Toggle("合并「\(srcName)」与「\(tgtName)」为双语", isOn: $batch.recipe.mergeBilingualSubtitles)
                                            .toggleStyle(.checkbox)
                                            .font(.system(size: 13, weight: .medium))
                                            .disabled(batch.isRunning)
                                        BilineInfoTip(text: "勾选：将「\(srcName)（原文）」与「\(tgtName)（译文）」合并为上下双语字幕；取消勾选：仅输出「\(tgtName)」单语字幕。")
                                        Spacer()
                                    }

                                    if batch.recipe.mergeBilingualSubtitles {
                                        sidebarField("双语上下顺序", tip: "支持点击飞滑或按住左右拖动切换「译文在上 · 原文在下」与「原文在上 · 译文在下」，主轨大字样式自动随上方那一行。") {
                                            VStack(alignment: .leading, spacing: 6) {
                                                BilineOpticalSegmentedControl(
                                                    options: BilingualTrackOrderOption.allCases,
                                                    selection: Binding(
                                                        get: { BilingualTrackOrderOption.from(swapTrackOrder: batch.recipe.swapTrackOrder) },
                                                        set: { batch.recipe.swapTrackOrder = $0.swapTrackOrder }
                                                    ),
                                                    title: \.label,
                                                    height: 34,
                                                    fontSize: 13
                                                )
                                                .disabled(batch.isRunning)
                                                .opacity(batch.isRunning ? 0.6 : 1.0)

                                                Text(batch.recipe.swapTrackOrder
                                                     ? "当前：上轨「\(srcName)」· 下轨「\(tgtName)」"
                                                     : "当前：上轨「\(tgtName)」· 下轨「\(srcName)」")
                                                    .font(.system(size: 11.5))
                                                    .foregroundColor(BilineTheme.textSecondary)
                                            }
                                        }
                                    } else {
                                        Text("仅输出「\(tgtName)」单语字幕（不保留「\(srcName)」轨，工作台仍保留原稿）")
                                            .font(.system(size: 12))
                                            .foregroundColor(BilineTheme.green)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                            }

                            Divider().opacity(0.45)

                            sidebarField("画幅匹配", tip: "「智能分幅」自动识别每条视频的横/竖屏宽高并套用默认预设，无需逐条设置；想换默认预设点右侧「修改」即可。") {
                                Picker("", selection: $batch.recipe.styleRoutingMode) {
                                    ForEach(BatchStyleRoutingMode.allCases) { mode in
                                        Text(mode.label).tag(mode)
                                    }
                                }
                                .labelsHidden()
                                .frame(maxWidth: .infinity)
                                .disabled(batch.isRunning)
                            }

                            if batch.recipe.styleRoutingMode == .autoByAspectRatio {
                                VStack(alignment: .leading, spacing: 8) {
                                    HStack(alignment: .center, spacing: 8) {
                                        VStack(alignment: .leading, spacing: 3) {
                                            HStack(spacing: 5) {
                                                Text("横/方")
                                                    .font(.system(size: 11, weight: .semibold))
                                                    .foregroundColor(BilineTheme.teal)
                                                Text(presetName(for: batch.recipe.landscapeStylePresetId))
                                                    .font(.system(size: 11.5))
                                                    .foregroundColor(BilineTheme.textSecondary)
                                                    .lineLimit(1)
                                            }
                                            HStack(spacing: 5) {
                                                Text("竖屏")
                                                    .font(.system(size: 11, weight: .semibold))
                                                    .foregroundColor(BilineTheme.warmGold)
                                                Text(presetName(for: batch.recipe.portraitStylePresetId))
                                                    .font(.system(size: 11.5))
                                                    .foregroundColor(BilineTheme.textSecondary)
                                                    .lineLimit(1)
                                            }
                                        }
                                        Spacer(minLength: 4)
                                        Button(showCustomAspectPresets ? "收起" : "修改") {
                                            withAnimation(.easeInOut(duration: 0.16)) {
                                                showCustomAspectPresets.toggle()
                                            }
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                        .disabled(batch.isRunning)
                                    }

                                    if showCustomAspectPresets {
                                        Divider().opacity(0.45)

                                        VStack(alignment: .leading, spacing: 4) {
                                            Text("横屏 / 方屏默认预设")
                                                .font(.system(size: 11.5, weight: .semibold))
                                                .foregroundColor(BilineTheme.teal)
                                            Picker("", selection: $batch.recipe.landscapeStylePresetId) {
                                                ForEach(state.stylePresets) { preset in
                                                    Text(preset.name).tag(preset.id)
                                                }
                                            }
                                            .labelsHidden()
                                            .frame(maxWidth: .infinity)
                                            .disabled(batch.isRunning)
                                        }

                                        VStack(alignment: .leading, spacing: 4) {
                                            Text("竖屏 9:16 默认预设")
                                                .font(.system(size: 11.5, weight: .semibold))
                                                .foregroundColor(BilineTheme.warmGold)
                                            Picker("", selection: $batch.recipe.portraitStylePresetId) {
                                                ForEach(state.stylePresets) { preset in
                                                    Text(preset.name).tag(preset.id)
                                                }
                                            }
                                            .labelsHidden()
                                            .frame(maxWidth: .infinity)
                                            .disabled(batch.isRunning)
                                        }
                                    }
                                }
                                .padding(10)
                                .background(BilineTheme.canvasBg.opacity(0.65))
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                            } else {
                                Picker("", selection: $batch.recipe.stylePresetId) {
                                    ForEach(state.stylePresets) { preset in
                                        Text(preset.name).tag(preset.id)
                                    }
                                }
                                .labelsHidden()
                                .frame(maxWidth: .infinity)
                                .disabled(batch.isRunning)
                            }

                            Divider().opacity(0.45)

                            sidebarField("字幕标点", tip: "非破坏性作用于预览、导出与烧录。「去句号逗号」去掉句末句号和逗号、句中逗号改空格，保留？！和小数缩写。") {
                                Picker("", selection: $batch.recipe.punctuationStyle) {
                                    ForEach(SubtitlePunctuationStyle.allCases) { p in
                                        Text(p.label).tag(p)
                                    }
                                }
                                .labelsHidden()
                                .frame(maxWidth: .infinity)
                                .disabled(batch.isRunning)
                            }
                        }
                    }

                    // Card 2: ASR Engine, AI Options & Explicit Billing Markers
                    sidebarCard(step: "②", title: "引擎与计费") {
                        VStack(alignment: .leading, spacing: 11) {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text("转写引擎")
                                        .font(.system(size: 12.5, weight: .semibold))
                                        .foregroundColor(BilineTheme.textSecondary)
                                    Spacer()
                                    PillBadge(
                                        text: batch.recipe.asrEngine.isCloudAPI ? "API 付费" : "本机免费 $0",
                                        color: batch.recipe.asrEngine.isCloudAPI ? BilineTheme.warmGold : BilineTheme.green
                                    )
                                }
                                Picker("", selection: $batch.recipe.asrEngine) {
                                    ForEach(TranscriptionEngine.allCases, id: \.self) { eng in
                                        Text(eng.shortLabel).tag(eng)
                                    }
                                }
                                .labelsHidden()
                                .frame(maxWidth: .infinity)
                                .disabled(batch.isRunning)

                                Text("模型：\(batch.recipe.activeASRModelLabel(settings: state.settings))")
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundColor(BilineTheme.textMuted)
                                    .lineLimit(1)
                            }

                            Divider().opacity(0.45)

                            if batch.recipe.targetLanguage.isTranslationEnabled {
                                VStack(alignment: .leading, spacing: 5) {
                                    HStack(spacing: 5) {
                                        Toggle("边译边审（同步修听写错字）", isOn: $batch.recipe.enableEditorialPolish)
                                            .toggleStyle(.checkbox)
                                            .font(.system(size: 13, weight: batch.recipe.enableEditorialPolish ? .semibold : .regular))
                                            .disabled(batch.isRunning)
                                        Spacer()
                                        PillBadge(text: "付费", color: BilineTheme.warmGold)
                                        BilineInfoTip(text: "与工作台「边译边审」一致：一次 AI 调用同时修正原文听写错字并译成自然单行\(batch.recipe.effectiveTargetLanguageDisplayName)，不重复扣两遍费；取消勾选则走快速直译。")
                                    }
                                    Text("调用：\(batch.recipe.enableEditorialPolish ? batch.recipe.activeEditorialModelLabel(settings: state.settings) : batch.recipe.activeTranslationModelLabel(settings: state.settings))")
                                        .font(.system(size: 11.5, design: .monospaced))
                                        .foregroundColor(BilineTheme.textMuted)
                                        .padding(.leading, 20)
                                        .lineLimit(1)
                                }
                            } else {
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 5) {
                                        Toggle("AI 错别字轻校", isOn: $batch.recipe.enableChineseTypoProofread)
                                            .toggleStyle(.checkbox)
                                            .font(.system(size: 13, weight: batch.recipe.enableChineseTypoProofread ? .semibold : .regular))
                                            .disabled(batch.isRunning)
                                        Spacer()
                                        PillBadge(
                                            text: "付费",
                                            color: batch.recipe.enableChineseTypoProofread ? BilineTheme.warmGold : BilineTheme.textMuted
                                        )
                                        BilineInfoTip(text: "对照标题与词库修正同音错字（如偷偷加→抖加、智商税），不改时间轴。")
                                    }
                                    Text("调用：\(batch.recipe.activeEditorialModelLabel(settings: state.settings))")
                                        .font(.system(size: 11.5, design: .monospaced))
                                        .foregroundColor(BilineTheme.textMuted)
                                        .padding(.leading, 20)
                                        .lineLimit(1)
                                }
                            }
                        }
                    }

                    // Card 3: Delivery, Output & Source Video Handling
                    sidebarCard(step: "③", title: "交付与原片") {
                        VStack(alignment: .leading, spacing: 11) {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text("交付方式")
                                        .font(.system(size: 12.5, weight: .semibold))
                                        .foregroundColor(BilineTheme.textSecondary)
                                    Spacer()
                                    PillBadge(text: "本机免费 $0", color: BilineTheme.green)
                                }
                                Picker("", selection: $batch.recipe.deliveryMode) {
                                    ForEach(BatchDeliveryMode.allCases) { d in
                                        Text(d.label).tag(d)
                                    }
                                }
                                .labelsHidden()
                                .frame(maxWidth: .infinity)
                                .disabled(batch.isRunning)
                            }

                            if batch.recipe.willBurnVideo {
                                sidebarField("成片规格") {
                                    Picker("", selection: $batch.recipe.burnPreset) {
                                        ForEach(BurnDeliveryPreset.allCases) { p in
                                            Text(p.title).tag(p)
                                        }
                                    }
                                    .labelsHidden()
                                    .frame(maxWidth: .infinity)
                                    .disabled(batch.isRunning)
                                }
                            }

                            if batch.recipe.willExportFiles {
                                sidebarField("保存位置") {
                                    HStack(spacing: 6) {
                                        Picker("", selection: $batch.recipe.outputDestination) {
                                            ForEach(BatchOutputDestination.allCases) { dest in
                                                Text(dest.label).tag(dest)
                                            }
                                        }
                                        .labelsHidden()
                                        .frame(maxWidth: .infinity)
                                        .disabled(batch.isRunning)

                                        if batch.recipe.outputDestination == .unifiedFolder {
                                            Button(batch.recipe.unifiedOutputDirPath.isEmpty ? "选目录…" : URL(fileURLWithPath: batch.recipe.unifiedOutputDirPath).lastPathComponent) {
                                                pickUnifiedOutputFolder()
                                            }
                                            .buttonStyle(.bordered)
                                            .controlSize(.small)
                                            .disabled(batch.isRunning)
                                        }
                                    }
                                }
                            }

                            if batch.recipe.willBurnVideo {
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack(spacing: 5) {
                                        if isTrashOrig {
                                            Image(systemName: "trash.fill")
                                                .font(.system(size: 11.5))
                                                .foregroundColor(BilineTheme.red)
                                        }
                                        Text("原片处理")
                                            .font(.system(size: 12.5, weight: .semibold))
                                            .foregroundColor(isTrashOrig ? BilineTheme.red : BilineTheme.textSecondary)
                                        BilineInfoTip(text: "选「烧完移原片进废纸篓」会在校验新成片完整无误后，把原视频安全移入废纸篓（可还原），成片直接沿用原名。")
                                        Spacer()
                                    }
                                    Picker("", selection: $batch.recipe.sourceVideoAction) {
                                        ForEach(BatchSourceVideoAction.allCases) { act in
                                            Text(act.label).tag(act)
                                        }
                                    }
                                    .labelsHidden()
                                    .frame(maxWidth: .infinity)
                                    .disabled(batch.isRunning)
                                }
                                .padding(isTrashOrig ? 9 : 0)
                                .background(isTrashOrig ? BilineTheme.red.opacity(0.09) : Color.clear)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8)
                                        .stroke(isTrashOrig ? BilineTheme.red.opacity(0.6) : Color.clear, lineWidth: 1)
                                )
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                            }

                            Divider().opacity(0.45)

                            Toggle("跑完自动清理临时缓存", isOn: $batch.recipe.autoCleanTempCache)
                                .toggleStyle(.checkbox)
                                .font(.system(size: 12.5))
                                .disabled(batch.isRunning)

                            if batch.recipe.deliveryMode == .subtitlesOnly || batch.recipe.deliveryMode == .subtitlesAndVideo {
                                Toggle("同时导出 .ass 样式字幕", isOn: $batch.recipe.includeASSFile)
                                    .toggleStyle(.checkbox)
                                    .font(.system(size: 12.5))
                                    .disabled(batch.isRunning)
                            }
                        }
                    }
                }
                .padding(16)
            }

            Divider().background(BilineTheme.border)

            // Sticky Bottom Primary CTA Dock
            stickySidebarFooter
        }
    }

    private var stickySidebarFooter: some View {
        let s = summary
        return VStack(alignment: .leading, spacing: 10) {
            if batch.isRunning {
                let runningItems = batch.selectedItems.filter { $0.phase.isRunning }
                let overallPct = Int((batch.overallProgress * 100).rounded())
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline) {
                        Text("总进度 \(overallPct)%")
                            .font(.system(size: 14.5, weight: .bold, design: .monospaced))
                            .foregroundColor(BilineTheme.paperWhite)
                        Spacer()
                        Text("已完成 \(batch.completedCount)/\(batch.selectedItems.count) 条")
                            .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                            .foregroundColor(BilineTheme.warmGold)
                    }
                    ProgressView(value: batch.overallProgress)
                        .tint(BilineTheme.warmGold)
                    if let lead = runningItems.first {
                        HStack(spacing: 5) {
                            PillBadge(text: lead.phase.compactStepLabel, color: BilineTheme.warmGold)
                            Text(lead.statusDetail)
                                .font(.system(size: 11.5))
                                .foregroundColor(BilineTheme.textSecondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                }

                Button(role: .destructive) {
                    batch.cancelBatch()
                } label: {
                    Label("暂停批量", systemImage: "pause.fill")
                        .font(.system(size: 13.5, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 3)
                }
                .buttonStyle(.borderedProminent)
                .tint(BilineTheme.red)
                .controlSize(.large)
            } else {
                if s.itemCount > 0 {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("按时长粗估")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(BilineTheme.textSecondary)
                            Spacer()
                            Text("\(BatchCostSummary.formattedEstimate(s.totalEstimatedCostUSD)) · \(s.formattedETA)")
                                .font(.system(size: 14, weight: .bold, design: .monospaced))
                                .foregroundColor(s.totalEstimatedCostUSD > 0 ? BilineTheme.warmGold : BilineTheme.green)
                        }
                        Text(compactMiniBreakdown(s))
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundColor(BilineTheme.textMuted)
                            .lineLimit(1)
                    }
                } else {
                    Text("请先在左侧添加或勾选至少 1 条视频")
                        .font(.system(size: 12.5))
                        .foregroundColor(BilineTheme.textMuted)
                }

                Button {
                    triggerBatchStart()
                } label: {
                    Label("查看明细并开始批量", systemImage: "play.fill")
                        .font(.system(size: 14, weight: .bold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 3)
                }
                .buttonStyle(.borderedProminent)
                .tint(BilineTheme.warmGoldDim)
                .controlSize(.large)
                .disabled(s.itemCount == 0)
            }
        }
        .padding(16)
        .background(BilineTheme.panelBg)
    }

    private func sidebarCard<Content: View>(step: String, title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 6) {
                Text(step)
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundColor(BilineTheme.warmGold)
                Text(title)
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(BilineTheme.paperWhite)
            }
            content()
        }
        .padding(13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(BilineTheme.cardBg.opacity(0.65))
        .overlay(RoundedRectangle(cornerRadius: 11).stroke(BilineTheme.borderSubtle, lineWidth: 0.8))
        .clipShape(RoundedRectangle(cornerRadius: 11))
    }

    private func sidebarField<Content: View>(_ title: String, tip: String? = nil, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(BilineTheme.textSecondary)
                if let tip {
                    BilineInfoTip(text: tip)
                }
                Spacer()
            }
            content()
        }
    }

    private func compactMiniBreakdown(_ s: BatchCostSummary) -> String {
        var parts: [String] = []
        parts.append("转写 \(BatchCostSummary.formattedEstimate(s.estimatedASRCostUSD))")
        if s.estimatedTranslationCostUSD > 0 {
            parts.append("翻译 \(BatchCostSummary.formattedEstimate(s.estimatedTranslationCostUSD))")
        }
        if s.estimatedProofreadCostUSD > 0 {
            parts.append("轻校 \(BatchCostSummary.formattedEstimate(s.estimatedProofreadCostUSD))")
        }
        if batch.recipe.willBurnVideo {
            parts.append("烧录 $0")
        }
        return parts.joined(separator: " + ")
    }

    // MARK: - Empty Drop Zone

    private var emptyDropZone: some View {
        VStack(spacing: 12) {
            Image(systemName: "square.stack.3d.up.fill")
                .font(.system(size: 32))
                .foregroundColor(isDropTargeted ? BilineTheme.warmGold : BilineTheme.textSecondary)
            Text("把一批视频直接拖到这里，一条龙自动跑完")
                .font(.system(size: 16, weight: .bold))
                .foregroundColor(BilineTheme.paperWhite)
            Text("默认按宽高自动分套横/竖屏样式；任何一条都可随时点「进工作台」单独微调字幕、对轴或重译。")
                .font(.system(size: 13))
                .foregroundColor(BilineTheme.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)
            HStack(spacing: 12) {
                Button {
                    pickVideosToBatch()
                } label: {
                    Label("选择多条视频…", systemImage: "plus.circle.fill")
                        .font(.system(size: 13.5, weight: .semibold))
                }
                .buttonStyle(.borderedProminent)
                .tint(BilineTheme.warmGoldDim)
                .controlSize(.large)

                if let active = state.activeProject, active.videoPath != nil {
                    Button("加入当前工作台视频") {
                        _ = batch.enqueue(projects: [active], store: state.store)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                }
            }
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 54)
        .padding(.horizontal, 24)
        .background(isDropTargeted ? BilineTheme.warmGold.opacity(0.09) : BilineTheme.panelBg)
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(style: StrokeStyle(lineWidth: 1.4, dash: [6, 5]))
                .foregroundColor(isDropTargeted ? BilineTheme.warmGold : BilineTheme.border)
        )
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    // MARK: - Queue Row

    private func queueItemRow(_ item: BatchQueueItem) -> some View {
        let orient = item.orientationClass
        let matchedPreset = item.customStyleOverride ?? batch.recipe.resolvedStylePreset(
            forWidth: item.width,
            height: item.height,
            availablePresets: state.stylePresets
        )

        return HStack(spacing: 12) {
            Button {
                handleQueueSelectionClick(item: item, fromRowBody: false)
            } label: {
                Image(systemName: item.isIncluded ? "checkmark.square.fill" : "square")
                    .font(.system(size: 16))
                    .foregroundColor(item.isIncluded ? BilineTheme.warmGold : BilineTheme.textMuted)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .disabled(batch.isRunning)

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 7) {
                    Text(item.title)
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundColor(BilineTheme.paperWhite)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if item.detectedChinese {
                        PillBadge(text: "中文原语", color: BilineTheme.teal)
                    }
                }
                HStack(spacing: 7) {
                    PillBadge(
                        text: orient.badgeLabel,
                        color: orient.usesPortraitPreset ? BilineTheme.warmGold : BilineTheme.teal
                    )
                    Text("\(item.width)×\(item.height) · \(formatShortDuration(item.durationSeconds))")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundColor(BilineTheme.textSecondary)
                    Text("→ \(item.hasCustomStyleOverride ? "独立：" : "")\(matchedPreset.name)")
                        .font(.system(size: 12, weight: item.hasCustomStyleOverride ? .semibold : .regular))
                        .foregroundColor(item.hasCustomStyleOverride ? BilineTheme.warmGold : BilineTheme.textMuted)
                        .lineLimit(1)
                }
            }
            .frame(minWidth: 180, maxWidth: .infinity, alignment: .leading)

            // Rich Progress, Live Percentage & Stage Stepper Column
            batchItemProgressColumn(item)

            // Per-Item Actions (Direct Finder Reveal on .mp4 + Direct Jump to Full Studio Workbench!)
            HStack(spacing: 6) {
                if item.phase == .completed, let revealPath = item.preferredRevealPath {
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: revealPath)])
                    } label: {
                        Label("访达", systemImage: "folder")
                            .font(.system(size: 12, weight: .medium))
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .help("在访达中直接定位成片视频：\(URL(fileURLWithPath: revealPath).lastPathComponent)")
                }

                Button {
                    openItemInStudio(item)
                } label: {
                    Label("进工作台", systemImage: "arrow.up.right.square")
                        .font(.system(size: 12, weight: .semibold))
                        .fixedSize(horizontal: true, vertical: false)
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .disabled(batch.isRunning && item.phase.isRunning)
                .help("进入完整工作台单独微调字幕、对轴、换样式或重新烧录导出")

                if item.hasCustomStyleOverride && !batch.isRunning {
                    Button {
                        batch.clearCustomStyleOverride(for: item.id)
                    } label: {
                        Image(systemName: "arrow.uturn.backward")
                            .font(.system(size: 11.5))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .help("取消独立样式，恢复按画幅自动匹配")
                }

                if !batch.isRunning {
                    Button {
                        batch.removeItem(id: item.id)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundColor(BilineTheme.textMuted)
                            .frame(width: 24, height: 24)
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    .help("从本次批量队列移出（不删历史记录和原视频）")
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(item.isIncluded ? BilineTheme.panelBg : BilineTheme.panelBg.opacity(0.45))
        .overlay(
            RoundedRectangle(cornerRadius: 11)
                .stroke(item.hasCustomStyleOverride ? BilineTheme.warmGold.opacity(0.55) : BilineTheme.border, lineWidth: 0.9)
        )
        .clipShape(RoundedRectangle(cornerRadius: 11))
        .opacity(item.isIncluded ? 1.0 : 0.6)
        .contentShape(Rectangle())
        .onTapGesture {
            let now = Date()
            let clickCount = NSApp.currentEvent?.clickCount ?? 1
            let isDouble = clickCount >= 2
                || (lastTapQueueItemId == item.id && now.timeIntervalSince(lastTapQueueDate) <= NSEvent.doubleClickInterval)
            if isDouble {
                lastTapQueueItemId = nil
                lastTapQueueDate = .distantPast
                if !(batch.isRunning && item.phase.isRunning) {
                    openItemInStudio(item)
                }
                return
            }
            lastTapQueueItemId = item.id
            lastTapQueueDate = now
            guard !batch.isRunning else { return }
            handleQueueSelectionClick(item: item, fromRowBody: true)
        }
    }

    private func batchItemProgressColumn(_ item: BatchQueueItem) -> some View {
        let pct = Int((max(0, min(1, item.progress)) * 100).rounded())
        let col = phaseColor(item.phase)
        let showTranslateStep = batch.recipe.targetLanguage.isTranslationEnabled || batch.recipe.enableChineseTypoProofread
        let showOutputStep = batch.recipe.willExportFiles
        let outputStepName = batch.recipe.willBurnVideo ? "烧录" : "导出"
        let stages: [(idx: Int, label: String)] = {
            var arr: [(Int, String)] = [(1, "转写")]
            if showTranslateStep { arr.append((2, batch.recipe.targetLanguage.isTranslationEnabled ? "译审" : "轻校")) }
            if showOutputStep { arr.append((3, outputStepName)) }
            return arr
        }()
        let activeIdx = item.phase.stageStepIndex

        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                HStack(spacing: 4) {
                    Circle()
                        .fill(col)
                        .frame(width: 7, height: 7)
                    Text(item.phase.compactStepLabel)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(col)
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(col.opacity(0.13))
                .clipShape(Capsule())

                // Mini stage trail (转写 › 译审 › 烧录)
                if item.phase.isRunning || item.phase == .completed {
                    HStack(spacing: 3) {
                        ForEach(Array(stages.enumerated()), id: \.element.idx) { pos, st in
                            if pos > 0 {
                                Text("›")
                                    .font(.system(size: 10))
                                    .foregroundColor(BilineTheme.textMuted.opacity(0.65))
                            }
                            let isDone = activeIdx > st.idx
                            let isNow = activeIdx == st.idx
                            HStack(spacing: 2) {
                                if isDone {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 8, weight: .bold))
                                }
                                Text(st.label)
                                    .font(.system(size: 10.5, weight: isNow ? .bold : (isDone ? .semibold : .regular)))
                            }
                            .foregroundColor(isDone ? BilineTheme.green : (isNow ? BilineTheme.warmGold : BilineTheme.textMuted.opacity(0.75)))
                        }
                    }
                }

                Spacer(minLength: 4)

                Text(item.phase == .queued && pct <= 2 ? "0%" : "\(pct)%")
                    .font(.system(size: 12.5, weight: .bold, design: .monospaced))
                    .foregroundColor(item.phase == .completed ? BilineTheme.green : (item.phase.isRunning ? BilineTheme.warmGold : BilineTheme.textMuted))
                    .fixedSize(horizontal: true, vertical: false)
            }

            ProgressView(value: item.progress)
                .tint(col)

            Text(item.statusDetail)
                .font(.system(size: 11.5))
                .foregroundColor(BilineTheme.textSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(item.statusDetail)
        }
        .frame(width: 248, alignment: .leading)
    }

    private func clearPopoverRow(
        _ title: String,
        subtitle: String,
        icon: String,
        tint: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 9) {
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(tint)
                    .frame(width: 18, alignment: .center)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(tint)
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundColor(BilineTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Itemized Receipt-Style Confirmation Sheet ("商场购物小票")

    private func batchConfirmSheet(_ approval: BatchPipelineStore.BatchApproval) -> some View {
        let s = approval.summary
        let rendering = approval.selection.values.filter { $0.deliveryId == nil }
        let portrait = rendering.filter(\.portrait).count
        let breakdown = (portrait: portrait, landscapeOrSquare: rendering.count - portrait)
        return VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundColor(BilineTheme.warmGold)
                VStack(alignment: .leading, spacing: 2) {
                    Text("批量启动确认 · 费用明细")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundColor(BilineTheme.paperWhite)
                    Text("共 \(s.itemCount) 条视频（总时长 \(PacificTime.formatTimecode(ms: Int(s.totalDurationSeconds * 1000)))）· 预计 \(s.formattedETA)")
                        .font(.system(size: 13))
                        .foregroundColor(BilineTheme.textSecondary)
                }
                Spacer()
            }

            // Itemized Receipt Breakdown
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("执行环节与所调模型")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(BilineTheme.textSecondary)
                    Spacer()
                    Text("预估费用")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(BilineTheme.textSecondary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(BilineTheme.cardBg.opacity(0.75))

                ForEach(Array(s.lineItems.enumerated()), id: \.element.id) { idx, line in
                    if idx > 0 { Divider().opacity(0.45) }
                    HStack(alignment: .top, spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 7) {
                                Text("\(line.stepNumber) \(line.title)")
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .foregroundColor(line.isSkipped ? BilineTheme.textMuted : BilineTheme.paperWhite)
                                PillBadge(
                                    text: line.isSkipped ? "已跳过" : (line.isPaid ? "API 付费" : "本机免费"),
                                    color: line.isSkipped ? BilineTheme.textMuted : (line.isPaid ? BilineTheme.warmGold : BilineTheme.green)
                                )
                            }
                            Text(line.roleDescription)
                                .font(.system(size: 12.5))
                                .foregroundColor(BilineTheme.textSecondary)
                            Text("调用：\(line.engineAndModel)\(line.detailNote.isEmpty ? "" : " · \(line.detailNote)")")
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundColor(BilineTheme.textMuted)
                        }
                        Spacer(minLength: 8)
                        Text(line.isPaid
                             ? BatchCostSummary.formattedEstimate(line.estimatedCostUSD)
                             : "$0.0000")
                            .font(.system(size: 14, weight: .bold, design: .monospaced))
                            .foregroundColor(line.isPaid ? BilineTheme.warmGold : BilineTheme.green)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 11)
                }

                Divider()

                // Grand Total Row
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("合计预估 API 花费")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundColor(BilineTheme.paperWhite)
                        Text("已命中缓存的字幕免费复用。若需新增付费，会暂停并请你重新确认。")
                            .font(.system(size: 12))
                            .foregroundColor(BilineTheme.textSecondary)
                    }
                    Spacer()
                    Text(s.totalEstimatedCostUSD > 0
                         ? BatchCostSummary.formattedEstimate(s.totalEstimatedCostUSD)
                         : "$0.0000（免费）")
                        .font(.system(size: 16.5, weight: .bold, design: .monospaced))
                        .foregroundColor(s.totalEstimatedCostUSD > 0 ? BilineTheme.warmGold : BilineTheme.green)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .background(BilineTheme.warmGold.opacity(0.08))
            }
            .background(BilineTheme.panelBg)
            .overlay(RoundedRectangle(cornerRadius: 11).stroke(BilineTheme.border, lineWidth: 0.9))
            .clipShape(RoundedRectangle(cornerRadius: 11))

            // Execution & Output Policy Summary
            VStack(alignment: .leading, spacing: 7) {
                if let note = approval.recoverySummary {
                    receiptMetaRow(
                        "已交付核对", value: note,
                        accentColor: approval.selection.values.contains(where: { $0.moving }) ? BilineTheme.red : nil
                    )
                }
                if approval.selection.values.contains(where: { $0.deliveryId == nil }) {
                    receiptMetaRow(
                        "语言与字幕",
                        value: approval.recipe.targetLanguage.isTranslationEnabled
                            ? (approval.recipe.mergeBilingualSubtitles
                                ? "\(approval.recipe.sourceLanguage.label) → \(approval.recipe.effectiveTargetLanguageDisplayName) · 合并双语（\(approval.recipe.swapTrackOrder ? "原文在上 · 译文在下" : "译文在上 · 原文在下")）"
                                : "\(approval.recipe.sourceLanguage.label) → \(approval.recipe.effectiveTargetLanguageDisplayName) · 仅译文单字幕")
                            : "\(approval.recipe.sourceLanguage.label) · 不翻译（仅原语单字幕）"
                    )
                    receiptMetaRow("画幅与样式", value: approval.recipe.styleRoutingMode == .autoByAspectRatio
                        ? "智能分幅（\(breakdown.portrait) 条竖屏 · \(breakdown.landscapeOrSquare) 条横/方屏）"
                        : "全部强制统一套用同一套预设")
                    receiptMetaRow("字幕标点", value: approval.recipe.punctuationStyle.label)
                    receiptMetaRow("交付方式", value: approval.recipe.willExportFiles
                        ? "\(approval.recipe.deliveryMode.label) · \(approval.recipe.outputDestination.label)"
                        : approval.recipe.deliveryMode.label)
                    if approval.recipe.willBurnVideo {
                        receiptMetaRow(
                            "原片处理",
                            value: approval.recipe.sourceVideoAction == .trashOriginalAndKeepName
                                ? "烧录校验完整后移原片进废纸篓（成片沿用原名）"
                                : "保留原视频（同目录成片加 _硬字幕）",
                            accentColor: approval.recipe.sourceVideoAction == .trashOriginalAndKeepName ? BilineTheme.red : nil
                        )
                    }
                }
            }
            .padding(13)
            .background(BilineTheme.panelBg)
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(BilineTheme.borderSubtle, lineWidth: 0.8))
            .clipShape(RoundedRectangle(cornerRadius: 10))

            HStack {
                Text(approval.recoverySummary == nil
                    ? "单条出错不影响其余视频，完成后可进工作台精修。"
                    : "已有成品只核对记录及本次允许的清理操作，不会重新收费或烧录。")
                    .font(.system(size: 12))
                    .foregroundColor(BilineTheme.textMuted)
                Spacer()
                Button("取消") { showConfirmSheet = false }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                Button("确认开跑") {
                    showConfirmSheet = false
                    state.startBatchPipelineRun(on: batch, approval: approval)
                }
                .buttonStyle(.borderedProminent)
                .tint(BilineTheme.warmGoldDim)
                .controlSize(.large)
            }
        }
        .padding(22)
        .frame(width: 580)
        .background(BilineTheme.canvasBg)
        .preferredColorScheme(state.preferredSwiftUIScheme)
    }

    private func receiptMetaRow(_ label: String, value: String, accentColor: Color? = nil) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 13))
                .foregroundColor(BilineTheme.textSecondary)
            Spacer()
            Text(value)
                .font(.system(size: 13, weight: accentColor != nil ? .bold : .medium))
                .foregroundColor(accentColor ?? BilineTheme.paperWhite)
        }
    }

    // MARK: - Helpers

    private func formatShortDuration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let m = total / 60
        let s = total % 60
        return String(format: "%02d:%02d", m, s)
    }

    private func phaseColor(_ phase: BatchItemPhase) -> Color {
        switch phase {
        case .completed: return BilineTheme.green
        case .failed: return BilineTheme.red
        case .transcribing, .translating, .burning, .exporting, .waitingForBurn: return BilineTheme.warmGold
        case .skipped: return BilineTheme.teal
        case .queued: return BilineTheme.textMuted
        }
    }

    private func syncDefaultRecipeFromSettings() {
        if batch.items.isEmpty {
            batch.recipe.asrEngine = state.settings.transcriptionEngine
        }
    }

    private func triggerBatchStart() {
        guard !batch.isRunning else { return }
        let approval = batch.batchApproval(settings: state.settings, stylePresets: state.stylePresets,
                                           glossary: state.glossary, store: state.store,
                                           translator: state.translationPipeline, editorial: state.editorialPipeline)
        guard approval.summary.itemCount > 0 else { return }
        displayedApproval = approval
        showConfirmSheet = true
    }

    private func presetName(for id: String) -> String {
        state.stylePresets.first(where: { $0.id == id })?.name
            ?? SubtitleStylePreset.builtInPresets.first(where: { $0.id == id })?.name
            ?? "默认样式"
    }

    private func handleQueueSelectionClick(item: BatchQueueItem, fromRowBody: Bool) {
        let shiftHeld = NSEvent.modifierFlags.contains(.shift)
        if shiftHeld, let anchor = lastAnchorItemId {
            let targetState = fromRowBody ? true : !item.isIncluded
            batch.setIncludedRange(from: anchor, to: item.id, included: targetState)
            lastAnchorItemId = item.id
            return
        }
        if !fromRowBody {
            batch.toggleIncluded(id: item.id)
        }
        lastAnchorItemId = item.id
    }

    private func openItemInStudio(_ item: BatchQueueItem) {
        guard let proj = state.store.loadProjects().first(where: { $0.id == item.projectId }) else {
            state.showToast("未找到该工程记录")
            return
        }
        if state.openProject(proj) {
            // Preserve already-processed project styles & subtitles; only seed batch preset for untouched items
            if let override = item.customStyleOverride {
                state.applyStylePreset(override)
            } else if state.cues.isEmpty && proj.plan[.transcribe] == .pending {
                let seed = batch.recipe.resolvedStylePreset(
                    forWidth: item.width,
                    height: item.height,
                    availablePresets: state.stylePresets
                )
                state.applyStylePreset(seed)
            }
            batch.activePolishingItemId = item.id
            state.selectedSection = .studio
        }
    }

    private func pickVideosToBatch() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie, .mpeg4Movie, .quickTimeMovie]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.prompt = "加入批量流水线"
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        let urls = panel.urls
        Task {
            let groupId: UUID? = (urls.count >= 2 || !batch.items.isEmpty) ? (batch.activeBatchGroupId ?? UUID()) : nil
            let groupName: String? = (urls.count >= 2 || !batch.items.isEmpty) ? (batch.activeBatchGroupName ?? BilineProject.deriveBatchGroupName(from: urls)) : nil
            if let gid = groupId, let gname = groupName {
                batch.activeBatchGroupId = gid
                batch.activeBatchGroupName = gname
            }
            var added: [BilineProject] = []
            for u in urls {
                if let p = await state.createProjectSilently(videoURL: u, batchGroupId: groupId, batchGroupName: groupName) {
                    added.append(p)
                }
            }
            if !added.isEmpty {
                let count = batch.enqueue(projects: added, store: state.store)
                state.showToast("已将 \(count) 条视频加入批量流水线")
            }
        }
    }

    private func pickUnifiedOutputFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "设为批量输出目录"
        if panel.runModal() == .OK, let dir = panel.url {
            batch.recipe.unifiedOutputDirPath = dir.path
        }
    }

    private func handleDropToBatch(_ providers: [NSItemProvider]) -> Bool {
        let matching = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !matching.isEmpty else { return false }
        Task {
            var collected: [URL] = []
            for provider in matching {
                if let url: URL = await withCheckedContinuation({ cont in
                    provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                        if let data = item as? Data, let u = URL(dataRepresentation: data, relativeTo: nil) {
                            cont.resume(returning: u)
                        } else if let u = item as? URL {
                            cont.resume(returning: u)
                        } else {
                            cont.resume(returning: nil)
                        }
                    }
                }) {
                    collected.append(url)
                }
            }
            let videos = collected.filter { AppState.supportedVideoExtensions.contains($0.pathExtension.lowercased()) }
            let groupId: UUID? = (videos.count >= 2 || !batch.items.isEmpty) ? (batch.activeBatchGroupId ?? UUID()) : nil
            let groupName: String? = (videos.count >= 2 || !batch.items.isEmpty) ? (batch.activeBatchGroupName ?? BilineProject.deriveBatchGroupName(from: videos)) : nil
            if let gid = groupId, let gname = groupName {
                batch.activeBatchGroupId = gid
                batch.activeBatchGroupName = gname
            }
            var created: [BilineProject] = []
            for u in videos {
                if let p = await state.createProjectSilently(videoURL: u, batchGroupId: groupId, batchGroupName: groupName) {
                    created.append(p)
                }
            }
            if !created.isEmpty {
                let n = batch.enqueue(projects: created, store: state.store)
                state.showToast("已追加 \(n) 条视频到批量队列")
            }
        }
        return true
    }
}
