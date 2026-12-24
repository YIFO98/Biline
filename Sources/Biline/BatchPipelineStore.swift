import Foundation
import SwiftUI
import AppKit
import BilineCore

/// Cross-window singleton batch processing coordinator.
/// - Enforces 2-way Cloud ASR/Translation concurrency + 1-way serial VideoToolbox hardware burn.
/// - Applies one unified recipe across all queued videos while honoring per-item `单条精修` style overrides.
/// - Single-item failures never abort sibling clips; retries reuse SQLite chunk caches ($0).
@MainActor
final class BatchPipelineStore: ObservableObject {
    static let shared = BatchPipelineStore()

    @Published var recipe: BatchWorkflowRecipe = BatchWorkflowRecipe()
    @Published var items: [BatchQueueItem] = []
    @Published var isRunning: Bool = false
    @Published var activePolishingItemId: UUID? = nil
    @Published var lastSummaryBanner: String? = nil
    @Published var activeBatchGroupId: UUID? = nil
    @Published var activeBatchGroupName: String? = nil

    private var batchTask: Task<Void, Never>? = nil

    init() {}

    var selectedItems: [BatchQueueItem] {
        items.filter(\.isIncluded)
    }

    var activeCount: Int {
        items.filter { $0.isIncluded && !$0.phase.isTerminal }.count
    }

    var completedCount: Int {
        items.filter { $0.phase == .completed }.count
    }

    var failedCount: Int {
        items.filter {
            if case .failed = $0.phase { return true }
            return false
        }.count
    }

    var overallProgress: Double {
        let included = selectedItems
        guard !included.isEmpty else { return 0 }
        let sum = included.reduce(0.0) { acc, item in
            switch item.phase {
            case .completed, .skipped: return acc + 1.0
            default: return acc + max(0, min(1, item.progress))
            }
        }
        return sum / Double(included.count)
    }

    func costSummary(settings: AppSettings) -> BatchCostSummary {
        BatchCostSummary.estimate(items: items, recipe: recipe, settings: settings, cloudConcurrency: 2, burnConcurrency: 1)
    }

    // MARK: - Queue Management

    @discardableResult
    func enqueue(projects: [BilineProject], store: SQLiteStore) -> Int {
        var added = 0
        for p in projects {
            if items.contains(where: { $0.projectId == p.id }) { continue }
            let existingCues = store.loadCues(for: p.id)
            let isCN = p.workflowMode == .monolingualDirect || SimplifiedChineseConverter.isPredominantlyChinese(existingCues)
            let item = BatchQueueItem(
                projectId: p.id,
                title: p.title,
                videoPath: p.videoPath,
                width: p.width,
                height: p.height,
                fps: p.fps,
                durationSeconds: p.durationSeconds,
                isIncluded: true,
                detectedChinese: isCN,
                phase: .queued,
                progress: 0,
                statusDetail: existingCues.isEmpty ? "待排队" : "已有 \(existingCues.count) 句字幕 · 待排队"
            )
            items.append(item)
            added += 1
        }
        return added
    }

    func removeItem(id: UUID) {
        guard !isRunning else { return }
        items.removeAll { $0.id == id }
        if activePolishingItemId == id { activePolishingItemId = nil }
    }

    func removeProjects(ids: Set<UUID>) {
        guard !isRunning, !ids.isEmpty else { return }
        items.removeAll { ids.contains($0.projectId) }
        if let activeId = activePolishingItemId, !items.contains(where: { $0.id == activeId }) {
            activePolishingItemId = nil
        }
        if items.isEmpty {
            activeBatchGroupId = nil
            activeBatchGroupName = nil
            lastSummaryBanner = nil
        }
    }

    func clearCompleted() {
        items.removeAll { $0.phase == .completed }
    }

    func clearAll() {
        guard !isRunning else { return }
        items.removeAll()
        activePolishingItemId = nil
        activeBatchGroupId = nil
        activeBatchGroupName = nil
        lastSummaryBanner = nil
    }

    func toggleIncluded(id: UUID) {
        guard !isRunning, let idx = items.firstIndex(where: { $0.id == id }) else { return }
        items[idx].isIncluded.toggle()
    }

    func setAllIncluded(_ included: Bool) {
        guard !isRunning else { return }
        for idx in items.indices {
            items[idx].isIncluded = included
        }
    }

    func setIncludedRange(from anchorId: UUID, to targetId: UUID, included: Bool) {
        guard !isRunning,
              let a = items.firstIndex(where: { $0.id == anchorId }),
              let b = items.firstIndex(where: { $0.id == targetId }) else { return }
        let lo = min(a, b)
        let hi = max(a, b)
        for idx in lo...hi {
            items[idx].isIncluded = included
        }
    }

    func setCustomStyleOverride(for itemId: UUID, preset: SubtitleStylePreset) {
        guard let idx = items.firstIndex(where: { $0.id == itemId }) else { return }
        items[idx].hasCustomStyleOverride = true
        items[idx].customStyleOverride = preset
    }

    func clearCustomStyleOverride(for itemId: UUID) {
        guard let idx = items.firstIndex(where: { $0.id == itemId }) else { return }
        items[idx].hasCustomStyleOverride = false
        items[idx].customStyleOverride = nil
    }

    func resetFailedToQueued() {
        guard !isRunning else { return }
        for idx in items.indices {
            if case .failed = items[idx].phase {
                items[idx].phase = .queued
                items[idx].progress = 0
                items[idx].statusDetail = "待重试（自动复用缓存）"
            }
        }
    }

    func requeueItemForReburn(id: UUID) {
        guard !isRunning, let idx = items.firstIndex(where: { $0.id == id }) else { return }
        items[idx].phase = .queued
        items[idx].progress = 0
        items[idx].isIncluded = true
        items[idx].statusDetail = "待重跑（复用已有字幕）"
    }

    func markPolishedInStudio(id: UUID, store: SQLiteStore) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        let cueCount = store.loadCues(for: items[idx].projectId).count
        if items[idx].phase == .completed {
            items[idx].statusDetail = "已在工作台微调（\(cueCount) 句）"
        } else if cueCount > 0 {
            items[idx].statusDetail = "已有 \(cueCount) 句字幕 · 待排队"
        }
    }

    func cancelBatch() {
        batchTask?.cancel()
        batchTask = nil
        isRunning = false
        for idx in items.indices where items[idx].phase.isRunning {
            items[idx].phase = .queued
            items[idx].statusDetail = "已暂停，可随时续跑"
        }
        lastSummaryBanner = "批量流水线已暂停，已完成项目已安全保存。"
    }

    // MARK: - Unified Concurrent Execution (2-Way Cloud + 1-Way Serial Hardware Burn)

    func startBatch(
        settings: AppSettings,
        stylePresets: [SubtitleStylePreset],
        glossary: [GlossaryEntry],
        store: SQLiteStore,
        keyStore: APIKeyStore,
        transport: HTTPTransport,
        workRootResolver: @escaping @Sendable (BilineProject) -> URL,
        bilineTrashDir: URL? = nil,
        onOriginalVideoTrashed: (@MainActor @Sendable (_ title: String, _ originalPath: String, _ trashedPath: String, _ byteSize: Int64) -> Void)? = nil,
        onProjectsUpdated: @escaping @MainActor () -> Void
    ) {
        guard !isRunning else { return }
        let runnable = items.filter { $0.isIncluded && $0.phase != .completed }
        guard !runnable.isEmpty else { return }

        isRunning = true
        lastSummaryBanner = nil

        for idx in items.indices where items[idx].isIncluded && items[idx].phase != .completed {
            items[idx].phase = .queued
            items[idx].progress = 0.02
            items[idx].statusDetail = "已入列，等待调度…"
            items[idx].outputPaths = []
        }

        let snapshotRecipe = recipe
        let presetsSnap = stylePresets

        batchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let cloudLimiter = AsyncConcurrencyLimiter(limit: 2)
            let burnLimiter = AsyncConcurrencyLimiter(limit: 1)

            await withTaskGroup(of: Void.self) { group in
                for item in runnable {
                    group.addTask { [weak self] in
                        await self?.processSingleItem(
                            itemId: item.id,
                            projectId: item.projectId,
                            recipe: snapshotRecipe,
                            availablePresets: presetsSnap,
                            settings: settings,
                            glossary: glossary,
                            store: store,
                            keyStore: keyStore,
                            transport: transport,
                            cloudLimiter: cloudLimiter,
                            burnLimiter: burnLimiter,
                            workRootResolver: workRootResolver,
                            bilineTrashDir: bilineTrashDir,
                            onOriginalVideoTrashed: onOriginalVideoTrashed
                        )
                    }
                }
            }

            guard !Task.isCancelled else { return }
            self.isRunning = false
            self.batchTask = nil
            let ok = self.items.filter { $0.phase == .completed }.count
            let fail = self.failedCount
            let totalCost = self.items.reduce(0.0) { $0 + $1.actualCostUSD }
            if fail == 0 {
                self.lastSummaryBanner = String(format: "批量完成：%d 条全部成功 · 实花 $%.4f", ok, totalCost)
            } else {
                self.lastSummaryBanner = String(format: "批量结束：成功 %d 条，失败 %d 条（可一键重试）· 实花 $%.4f", ok, fail, totalCost)
            }
            onProjectsUpdated()
        }
    }

    private func updateItem(_ itemId: UUID, _ mutate: (inout BatchQueueItem) -> Void) {
        guard let idx = items.firstIndex(where: { $0.id == itemId }) else { return }
        mutate(&items[idx])
    }

    private func processSingleItem(
        itemId: UUID,
        projectId: UUID,
        recipe: BatchWorkflowRecipe,
        availablePresets: [SubtitleStylePreset],
        settings: AppSettings,
        glossary: [GlossaryEntry],
        store: SQLiteStore,
        keyStore: APIKeyStore,
        transport: HTTPTransport,
        cloudLimiter: AsyncConcurrencyLimiter,
        burnLimiter: AsyncConcurrencyLimiter,
        workRootResolver: @escaping @Sendable (BilineProject) -> URL,
        bilineTrashDir: URL?,
        onOriginalVideoTrashed: (@MainActor @Sendable (_ title: String, _ originalPath: String, _ trashedPath: String, _ byteSize: Int64) -> Void)?
    ) async {
        do {
            try Task.checkCancellation()
            guard var project = store.loadProjects().first(where: { $0.id == projectId }) else {
                updateItem(itemId) {
                    $0.phase = .failed("找不到工程记录")
                    $0.statusDetail = "工程已被移除"
                }
                return
            }

            let itemOverride = items.first(where: { $0.id == itemId })?.customStyleOverride
            var effectiveStyle = itemOverride ?? recipe.resolvedStylePreset(
                forWidth: project.width,
                height: project.height,
                availablePresets: availablePresets
            )
            var cues = store.loadCues(for: projectId)
            var itemCost = 0.0
            let isPortrait = VideoOrientationClass.classify(width: project.width, height: project.height).usesPortraitPreset
            let itemWorkDir = workRootResolver(project)

            // 1. Cloud / Local ASR (Bounded by 2-way concurrency)
            if cues.isEmpty {
                guard let vPath = project.videoPath, FileManager.default.fileExists(atPath: vPath) else {
                    throw NSError(domain: "Biline.Batch", code: 1, userInfo: [NSLocalizedDescriptionKey: "原视频文件不存在"])
                }
                let videoURL = URL(fileURLWithPath: vPath)
                let workDir = itemWorkDir
                let langHint = recipe.sourceLanguage.rawValue
                let applicableGlossary = glossary.filter { $0.scope == .global || $0.projectId == projectId }

                let projectSnap = project
                let styleSnap = effectiveStyle
                try await cloudLimiter.acquire()
                let asrResult: TranscriptionResult
                do {
                    updateItem(itemId) {
                        $0.phase = .transcribing
                        $0.progress = 0.10
                        $0.statusDetail = "\(recipe.asrEngine.shortLabel) 转写中…"
                    }
                    asrResult = try await TranscriptionService.transcribe(
                        videoURL: videoURL,
                        engine: recipe.asrEngine,
                        language: langHint,
                        videoTitle: projectSnap.title,
                        glossary: applicableGlossary,
                        settings: settings,
                        preset: styleSnap,
                        workingDir: workDir,
                        store: store,
                        keyStore: keyStore,
                        transport: transport,
                        usageProject: projectSnap,
                        onProgress: { [weak self] pct, msg in
                            Task { @MainActor [weak self] in
                                self?.updateItem(itemId) {
                                    $0.progress = 0.10 + pct * 0.30
                                    $0.statusDetail = msg
                                }
                            }
                        }
                    )
                    await cloudLimiter.release()
                } catch {
                    await cloudLimiter.release()
                    throw error
                }

                cues = asrResult.cues
                itemCost += asrResult.actualCostUSD
                project.plan[.transcribe] = .completed(summary: "\(recipe.asrEngine.shortLabel) · \(cues.count) 句")
                project.plan[.alignSegment] = .completed(summary: "单行智能断句")
            }

            try Task.checkCancellation()

            // 2. Unified Language & Translation Pipeline (Matches Studio Workbench 1:1!)
            let isChineseSource = SimplifiedChineseConverter.isPredominantlyChinese(cues)
            if isChineseSource && settings.autoConvertTraditionalToSimplified {
                cues = SimplifiedChineseConverter.convertASRCuesToSimplified(cues).cues
            }

            let skipTranslation = !recipe.targetLanguage.isTranslationEnabled
                || (recipe.targetLanguage == .zhHans && recipe.autoSkipTranslationForChinese && isChineseSource)

            if skipTranslation {
                let norm = SimplifiedChineseConverter.prepareCuesForChineseDirect(
                    cues,
                    convertTraditionalToSimplified: settings.autoConvertTraditionalToSimplified
                )
                cues = norm.cues
                project.workflowMode = .monolingualDirect
                if itemOverride == nil {
                    effectiveStyle = SimplifiedChineseConverter.singleTrackChineseStyle(from: effectiveStyle, isVertical: isPortrait)
                }
                project.plan[.translate] = .skipped(reason: "仅原语单字幕，已跳过翻译")
                updateItem(itemId) {
                    $0.detectedChinese = isChineseSource
                    $0.progress = 0.56
                    $0.statusDetail = "原语单字幕 · 跳过翻译"
                }

                // Optional standalone typo fix when NOT translating
                if recipe.enableChineseTypoProofread && !cues.isEmpty {
                    let editorial = EditorialPolishPipeline(store: store, keyStore: keyStore, transport: transport)
                    let prov = settings.editorialProvider
                    let model = prov == .openAI ? settings.editorialOpenAIModel : settings.editorialGeminiModel
                    let applicableGlossary = glossary.filter { $0.scope == .global || $0.projectId == projectId }
                    let projectSnap = project
                    let cuesSnap = cues
                    try await cloudLimiter.acquire()
                    let (polished, summary): ([SubtitleCue], EditorialPolishSummary)
                    do {
                        updateItem(itemId) {
                            $0.phase = .translating
                            $0.progress = 0.58
                            $0.statusDetail = "AI 错别字轻校中…"
                        }
                        (polished, summary) = try await editorial.polishCues(
                            project: projectSnap,
                            cues: cuesSnap,
                            glossary: applicableGlossary,
                            provider: prov,
                            modelId: model,
                            style: .chineseTypoFix,
                            fixObviousASRTypos: true,
                            settings: settings
                        )
                        await cloudLimiter.release()
                    } catch {
                        await cloudLimiter.release()
                        throw error
                    }
                    cues = polished.map { cue in
                        var c = cue
                        let cleaned = c.targetText.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !cleaned.isEmpty {
                            c.sourceText = cleaned
                        }
                        return c
                    }
                    itemCost += summary.actualCostUSD
                }
            } else {
                // Unified Translation into ANY target language (15 built-in or custom language)
                // Always: sourceText = 原文, targetText = 译文; mergeBilingualSubtitles & swapTrackOrder control delivery layout.
                let targetCode = recipe.effectiveTargetLanguageCode
                let targetDisplay = recipe.effectiveTargetLanguageDisplayName
                project.workflowMode = .bilingual
                project.targetLanguage = targetCode
                if itemOverride == nil {
                    if recipe.mergeBilingualSubtitles {
                        effectiveStyle = SimplifiedChineseConverter.bilingualChineseEnglishStyle(from: effectiveStyle)
                        effectiveStyle.swapTrackOrder = recipe.swapTrackOrder
                    } else {
                        effectiveStyle = SimplifiedChineseConverter.singleTrackChineseStyle(from: effectiveStyle, isVertical: isPortrait)
                        effectiveStyle.swapTrackOrder = false
                    }
                }

                // Clear mirrored single-track copy if user switched a previously monolingual project to bilingual
                for idx in cues.indices {
                    let src = cues[idx].sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
                    let tgt = cues[idx].targetText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !src.isEmpty && src == tgt {
                        cues[idx].targetText = ""
                    }
                }

                let untranslatedIndices = cues.indices.filter {
                    cues[$0].targetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                }
                if !untranslatedIndices.isEmpty {
                    let applicableGlossary = glossary.filter { $0.scope == .global || $0.projectId == projectId }
                    let projectSnap = project
                    let cuesSnap = cues

                    if recipe.enableEditorialPolish {
                        // Single-pass combined Translate + Typo Fix (identical to Studio Workbench 边译边审!)
                        let editorial = EditorialPolishPipeline(store: store, keyStore: keyStore, transport: transport)
                        let prov = settings.editorialProvider
                        let model = prov == .openAI ? settings.editorialOpenAIModel : settings.editorialGeminiModel
                        let style = settings.editorialPolishStyle == .chineseTypoFix ? .cinemaFlow : settings.editorialPolishStyle
                        try await cloudLimiter.acquire()
                        let (polished, summary): ([SubtitleCue], EditorialPolishSummary)
                        do {
                            updateItem(itemId) {
                                $0.phase = .translating
                                $0.progress = 0.45
                                $0.statusDetail = "边译边审 → \(targetDisplay)（同步修错字）…"
                            }
                            (polished, summary) = try await editorial.polishCues(
                                project: projectSnap,
                                cues: cuesSnap,
                                indicesToPolish: untranslatedIndices,
                                glossary: applicableGlossary,
                                provider: prov,
                                modelId: model,
                                style: style,
                                fixObviousASRTypos: true,
                                settings: settings,
                                onProgress: { [weak self] upd in
                                    Task { @MainActor [weak self] in
                                        let p = upd.totalChunks > 0 ? Double(upd.completedChunks) / Double(upd.totalChunks) : 0.5
                                        self?.updateItem(itemId) {
                                            $0.progress = 0.45 + p * 0.22
                                            $0.statusDetail = "边译边审 \(upd.completedCues)/\(max(1, upd.totalCues)) 句"
                                        }
                                    }
                                }
                            )
                            await cloudLimiter.release()
                        } catch {
                            await cloudLimiter.release()
                            throw error
                        }
                        cues = polished
                        itemCost += summary.actualCostUSD
                        project.plan[.translate] = .completed(summary: "边译边审 → \(targetDisplay) · \(cues.count) 句")
                    } else {
                        // Fast Direct Translation
                        let translator = TranslationPipeline(store: store, keyStore: keyStore, transport: transport)
                        let prov = settings.defaultProvider
                        let model = prov == .openAI ? settings.defaultOpenAIModel : settings.defaultGeminiModel
                        try await cloudLimiter.acquire()
                        let (translated, summary): ([SubtitleCue], TranslationRunSummary)
                        do {
                            updateItem(itemId) {
                                $0.phase = .translating
                                $0.progress = 0.45
                                $0.statusDetail = "快速直译 → \(targetDisplay)…"
                            }
                            (translated, summary) = try await translator.translateCues(
                                project: projectSnap,
                                cues: cuesSnap,
                                indicesToTranslate: untranslatedIndices,
                                glossary: applicableGlossary,
                                provider: prov,
                                modelId: model,
                                settings: settings,
                                onProgress: { [weak self] upd in
                                    Task { @MainActor [weak self] in
                                        let p = upd.totalChunks > 0 ? Double(upd.completedChunks) / Double(upd.totalChunks) : 0.5
                                        self?.updateItem(itemId) {
                                            $0.progress = 0.45 + p * 0.22
                                            $0.statusDetail = "直译 \(upd.completedCues)/\(max(1, upd.totalCues)) 句"
                                        }
                                    }
                                }
                            )
                            await cloudLimiter.release()
                        } catch {
                            await cloudLimiter.release()
                            throw error
                        }
                        cues = translated
                        itemCost += summary.actualCostUSD
                        project.plan[.translate] = .completed(summary: "直译 → \(targetDisplay) · \(cues.count) 句")
                    }
                } else {
                    updateItem(itemId) {
                        $0.progress = 0.68
                        $0.statusDetail = "复用已有双语字幕（$0）"
                    }
                }
            }

            // Persist updated project & cues atomically
            project.customStyle = effectiveStyle
            project.stylePresetId = effectiveStyle.id
            project.updatedAt = Date()
            try store.saveProjectSnapshot(project, cues: cues, creating: false)
            NotificationCenter.default.post(name: .bilineProjectsChanged, object: nil)

            try Task.checkCancellation()

            // 3. Delivery (Subtitles / Plain-Text / Serial 1-Way Hardware Burn)
            var producedPaths: [String] = []
            if recipe.willExportFiles {
                let outputDir = resolveOutputDirectory(for: project, recipe: recipe)
                try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
                let exportMode: SubtitleExportMode = (skipTranslation || !recipe.mergeBilingualSubtitles) ? .chineseOnly : .bilingual
                let safeStem = project.title
                    .replacingOccurrences(of: "/", with: "_")
                    .replacingOccurrences(of: ":", with: "-")
                let protectedSources = [project.videoPath, project.sourceSubtitlePath]
                    .compactMap { $0 }.map { URL(fileURLWithPath: $0) }

                if recipe.deliveryMode == .plainTextTranscript {
                    updateItem(itemId) {
                        $0.phase = .exporting
                        $0.progress = 0.85
                        $0.statusDetail = "正在导出纯文本逐字稿…"
                    }
                    let txt = SubtitleCodec.exportPlainTextTranscript(
                        cues: cues,
                        mode: exportMode,
                        includeTimestamps: false,
                        punctuation: effectiveStyle.punctuationStyle,
                        swapTrackOrder: effectiveStyle.swapTrackOrder
                    )
                    let txtURL = outputDir.appendingPathComponent("\(safeStem)_逐字稿.txt")
                    let dest = try ExportDestination(url: txtURL, protecting: protectedSources)
                    try dest.writeSubtitle(txt)
                    producedPaths.append(dest.url.path)
                }

                if recipe.deliveryMode == .subtitlesOnly || recipe.deliveryMode == .subtitlesAndVideo {
                    updateItem(itemId) {
                        $0.phase = .exporting
                        $0.progress = 0.72
                        $0.statusDetail = recipe.includeASSFile ? "正在导出 SRT / ASS 字幕…" : "正在导出 SRT 字幕…"
                    }
                    let srt = SubtitleCodec.exportSRT(
                        cues: cues,
                        mode: exportMode,
                        punctuation: effectiveStyle.punctuationStyle,
                        swapTrackOrder: effectiveStyle.swapTrackOrder
                    )
                    let srtDest = try ExportDestination(url: outputDir.appendingPathComponent("\(safeStem).srt"), protecting: protectedSources)
                    try srtDest.writeSubtitle(srt)
                    producedPaths.append(srtDest.url.path)

                    if recipe.includeASSFile {
                        let ass = SubtitleCodec.exportASS(
                            cues: cues,
                            preset: effectiveStyle,
                            videoWidth: max(2, project.width),
                            videoHeight: max(2, project.height),
                            mode: exportMode,
                            title: project.title
                        )
                        let assDest = try ExportDestination(url: outputDir.appendingPathComponent("\(safeStem).ass"), protecting: protectedSources)
                        try assDest.writeSubtitle(ass)
                        producedPaths.append(assDest.url.path)
                    }
                }

                if recipe.willBurnVideo, let vPath = project.videoPath, FileManager.default.fileExists(atPath: vPath) {
                    let srcURL = URL(fileURLWithPath: vPath)
                    let ext = recipe.burnPreset.fileExtension
                    var candidateURL = outputDir.appendingPathComponent("\(safeStem).\(ext)")
                    if candidateURL.standardizedFileURL == srcURL.standardizedFileURL {
                        candidateURL = outputDir.appendingPathComponent("\(safeStem)_硬字幕.\(ext)")
                    }
                    let finalBurnURL = candidateURL

                    updateItem(itemId) {
                        $0.phase = .waitingForBurn
                        $0.progress = 0.75
                        $0.statusDetail = "排队等待硬件烧录…"
                    }

                    let cuesSnap = cues
                    let styleSnap = effectiveStyle
                    try await burnLimiter.acquire()
                    let burnResult: BurnResult
                    do {
                        updateItem(itemId) {
                            $0.phase = .burning
                            $0.progress = 0.78
                            $0.statusDetail = "Apple Silicon 硬件烧录中…"
                        }
                        burnResult = try await SubtitleBurner.burnHardSubtitlesNative(
                            sourceVideoURL: srcURL,
                            outputVideoURL: finalBurnURL,
                            cues: cuesSnap,
                            preset: styleSnap,
                            mode: exportMode,
                            codec: recipe.burnPreset.codec,
                            onProgress: { [weak self] pct in
                                Task { @MainActor [weak self] in
                                    self?.updateItem(itemId) {
                                        $0.progress = 0.78 + pct * 0.20
                                        $0.statusDetail = String(format: "硬件烧录 %.0f%%", pct * 100)
                                    }
                                }
                            }
                        )
                        await burnLimiter.release()
                    } catch {
                        await burnLimiter.release()
                        throw error
                    }

                    var deliveredVideoURL = burnResult.outputURL
                    if recipe.sourceVideoAction == .trashOriginalAndKeepName {
                        let replaced = try SubtitleBurner.replaceOriginalMovingToBilineTrash(
                            originalURL: srcURL,
                            burnedURL: burnResult.outputURL,
                            bilineTrashDir: bilineTrashDir
                        )
                        deliveredVideoURL = replaced.outputURL
                        if let trashedURL = replaced.trashedOriginalURL {
                            onOriginalVideoTrashed?(project.title, srcURL.path, trashedURL.path, replaced.originalByteSize)
                        }
                        project.videoPath = deliveredVideoURL.path
                        updateItem(itemId) {
                            $0.videoPath = deliveredVideoURL.path
                        }
                    }
                    producedPaths.insert(deliveredVideoURL.path, at: 0)
                }

                project.plan[.exportBurn] = .completed(summary: "批量交付完成")
                project.updatedAt = Date()
                _ = try? store.saveProjectSnapshot(project, cues: cues, creating: false)
            }

            // Clean up temporary audio chunks under Biline_Work/<projectId> so the user's folder stays tidy (SQLite cache stays intact)
            if recipe.autoCleanTempCache {
                Self.cleanupItemTempWorkDirectory(itemWorkDir)
            }

            updateItem(itemId) {
                $0.phase = .completed
                $0.progress = 1.0
                $0.actualCostUSD = itemCost
                $0.outputPaths = producedPaths
                let replacedHint = (recipe.willBurnVideo && recipe.sourceVideoAction == .trashOriginalAndKeepName) ? " · 原片已入废纸篓" : ""
                $0.statusDetail = !recipe.willExportFiles
                    ? "字幕已就绪（\(cues.count) 句）· 可进工作台抽查"
                    : (producedPaths.isEmpty ? "已完成" : "已完成 · \(producedPaths.count) 个输出\(replacedHint)")
            }
        } catch is CancellationError {
            updateItem(itemId) {
                $0.phase = .queued
                $0.statusDetail = "已取消"
            }
        } catch {
            updateItem(itemId) {
                $0.phase = .failed(error.localizedDescription)
                $0.statusDetail = error.localizedDescription
            }
        }
    }

    private static func cleanupItemTempWorkDirectory(_ workDir: URL) {
        let fm = FileManager.default
        if fm.fileExists(atPath: workDir.path) {
            try? fm.trashItem(at: workDir, resultingItemURL: nil)
        }
        let parent = workDir.deletingLastPathComponent()
        if parent.lastPathComponent == "Biline_Work",
           let entries = try? fm.contentsOfDirectory(atPath: parent.path) {
            let visible = entries.filter { $0 != ".DS_Store" }
            if visible.isEmpty {
                try? fm.trashItem(at: parent, resultingItemURL: nil)
            }
        }
    }

    private func resolveOutputDirectory(for project: BilineProject, recipe: BatchWorkflowRecipe) -> URL {
        if recipe.outputDestination == .unifiedFolder {
            let trimmed = recipe.unifiedOutputDirPath.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath, isDirectory: true)
            }
        }
        if let vPath = project.videoPath, !vPath.isEmpty {
            let parent = URL(fileURLWithPath: vPath).deletingLastPathComponent()
            if FileManager.default.fileExists(atPath: parent.path) {
                return parent
            }
        }
        return FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first!
    }
}
