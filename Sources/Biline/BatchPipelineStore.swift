import Foundation
import SwiftUI
import AppKit
import BilineCore

/// Cross-window singleton batch processing coordinator.
/// - Enforces 2-way Cloud ASR/Translation concurrency + 1-way serial VideoToolbox hardware burn.
/// - Applies one unified recipe across all queued videos while honoring per-item `单条精修` style overrides.
/// - Single-item failures never abort sibling clips; retries reuse SQLite chunk caches ($0).
enum BatchDeliveryCheckpoint: String, Sendable {
    case afterBurnDequeue
    case duringBurnBeforePrePublish
    case afterPublishBeforeSourceCleanup
    case afterSourceCleanupBeforeDBWrite
}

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

    // Only closed files waiting between encoding and disk verification may be retired
    // synchronously on pause. Active writers and readers retain their own cleanup.
    private struct StageDirectory: Hashable {
        let url: URL
        let device: UInt64
        let inode: UInt64

        init(_ url: URL) throws {
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attrs[.type] as? FileAttributeType == .typeDirectory,
                  let device = attrs[.systemNumber] as? NSNumber,
                  let inode = attrs[.systemFileNumber] as? NSNumber else {
                throw CocoaError(.fileReadUnknown)
            }
            self.url = url
            self.device = device.uint64Value
            self.inode = inode.uint64Value
        }

        func retire() {
            guard (try? Self(url)) == self else { return }
            try? FileManager.default.trashItem(at: url, resultingItemURL: nil)
        }
    }

    private var idleStages: [StageDirectory: UUID] = [:]
    private var activeRunId: UUID? = nil
    // The same shared queue can have confirmation sheets open in two windows.
    // Once one starts, a stale sheet must never be reused after cancellation.
    private var confirmationEpoch = UUID()
    private var batchTask: Task<Void, Never>? = nil
    private var pendingDeliveryByItemId: [UUID: BatchDeliveryRecord] = [:]
    private var recoveryWithoutMove = Set<UUID>()
    @Published private(set) var deliveryReviewRevision = 0
    private var pendingReceiptCountByItemId: [UUID: Int] = [:]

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
        BatchCostSummary.estimate(items: items, recipe: recipe, settings: settings,
                                  cloudConcurrency: 2, burnConcurrency: 1,
                                  recoveryItemIds: Set(pendingDeliveryByItemId.keys))
    }

    // MARK: - Queue Management

    @discardableResult
    func enqueue(projects: [BilineProject], store: SQLiteStore) -> Int {
        var added = 0
        for requested in projects {
            guard let live = try? store.projectSnapshot(id: requested.id) else {
                lastSummaryBanner = "工程已移除或无法读取，请刷新历史记录。"
                continue
            }
            let p = live.project
            if let existing = items.first(where: { $0.projectId == p.id }) {
                // Replace only a stale, idle recovery row. Never drop an independent
                // render or resolve a receipt merely because a new job was requested.
                guard !isRunning, let prior = pendingDeliveryByItemId[existing.id] else { continue }
                do {
                    let review = try store.reviewBatchDelivery(id: prior.id)
                    guard review.action == .archive else { continue }
                } catch BatchDeliveryReview.ReviewError.closed {
                    // A peer already resolved this receipt. Drop only our obsolete pointer.
                } catch {
                    lastSummaryBanner = "无法核对队列中的交付记录，请先刷新。"
                    continue
                }
                removeItem(id: existing.id)
                confirmationEpoch = UUID()
            }
            let existingCues = live.cues
            let isCN = TaskLifecycleGuards.isPredominantlyChineseProject(p, cues: existingCues)
            var item = BatchQueueItem(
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
            do {
                if let orphan = try store.orphanedBatchDelivery(for: p) {
                    bindRecovery(orphan, to: &item, allowSourceMove: false)
                }
            } catch {
                lastSummaryBanner = "请从待核对的交付记录中选择恢复任务：\(error.localizedDescription)"
                continue
            }
            items.append(item)
            added += 1
        }
        return added
    }

    func pendingDelivery(for itemId: UUID) -> BatchDeliveryRecord? {
        pendingDeliveryByItemId[itemId]
    }

    func recoveryWillMoveSource(for itemId: UUID) -> Bool {
        pendingDeliveryByItemId[itemId]?.canRequestSourceMove == true &&
            !recoveryWithoutMove.contains(itemId) && recipe.willBurnVideo &&
            recipe.sourceVideoAction == .trashOriginalAndKeepName
    }

    func pendingRecoveries(store: SQLiteStore) throws -> [BatchDeliveryRecord] {
        try store.pendingBatchDeliveries().filter { record in
            !pendingDeliveryByItemId.values.contains { $0.id == record.id }
        }
    }

    func deliveryReviews(store: SQLiteStore) throws -> [BatchDeliveryReview] {
        let bound = Set(pendingDeliveryByItemId.values.map(\.id))
        return try store.pendingDeliveryReviews().filter { !bound.contains($0.id) || $0.action != .resume }
    }

    /// Acknowledgment closes a specific older publication. It does not complete
    /// the project or remove a later queue entry for the same project.
    func archiveSupersededDelivery(_ review: BatchDeliveryReview, store: SQLiteStore) throws {
        guard !isRunning else { throw BatchDeliveryReview.ReviewError.changed }
        try store.archiveSupersededDelivery(review)
        let staleIDs = pendingDeliveryByItemId.compactMap { $0.value.id == review.id ? $0.key : nil }
        for id in staleIDs { removeItem(id: id) }
        confirmationEpoch = UUID()
        deliveryReviewRevision &+= 1
    }

    func repairDeliveredVideoLink(_ review: BatchDeliveryReview, store: SQLiteStore) throws {
        guard !isRunning else { throw BatchDeliveryReview.ReviewError.changed }
        try store.repairDeliveredVideoLink(review)
        confirmationEpoch = UUID()
        deliveryReviewRevision &+= 1
        NotificationCenter.default.post(name: .bilineProjectsChanged, object: nil)
    }

    /// Explicitly recover one publication. This never inherits an old move authorization.
    func enqueueRecovery(
        _ record: BatchDeliveryRecord, store: SQLiteStore, allowSourceMove: Bool = false,
        confirmedReview: BatchDeliveryReview? = nil
    ) throws {
        guard !isRunning, !items.contains(where: { $0.projectId == record.projectId }) else {
            throw NSError(domain: "Biline.Batch", code: 10, userInfo: [
                NSLocalizedDescriptionKey: "工程已在队列，请先处理已有任务。"
            ])
        }
        let review = try store.reviewBatchDelivery(id: record.id)
        guard review.record == record, review.action == .resume,
              confirmedReview == nil || confirmedReview == review else {
            throw BatchDeliveryReview.ReviewError.changed
        }
        let live = try store.batchDelivery(id: record.id)
        guard !live.isClosed, live == record else { throw BatchDeliveryReview.ReviewError.changed }
        let project = try store.projectSnapshot(id: live.projectId).project
        var item = BatchQueueItem(
            projectId: project.id, title: project.title, videoPath: project.videoPath,
            width: project.width, height: project.height, fps: project.fps,
            durationSeconds: project.durationSeconds
        )
        bindRecovery(live, to: &item, allowSourceMove: allowSourceMove)
        items.append(item)
    }

    private func bindRecovery(_ record: BatchDeliveryRecord, to item: inout BatchQueueItem, allowSourceMove: Bool) {
        pendingDeliveryByItemId[item.id] = record
        if !allowSourceMove { recoveryWithoutMove.insert(item.id) }
        item.progress = 0.95
        item.outputPaths = record.outputPaths
        item.actualCostUSD = record.itemCostUSD
        item.statusDetail = record.movedOriginal
            ? "原片已移走，只核对工程与成品"
            : (allowSourceMove && record.canRequestSourceMove ? "待确认原片清理，复用已交付文件" : "仅核对已交付文件，保留原片")
    }

    private func forgetDelivery(_ itemId: UUID) {
        pendingDeliveryByItemId.removeValue(forKey: itemId)
        recoveryWithoutMove.remove(itemId)
    }

    func removeItem(id: UUID) {
        guard !isRunning else { return }
        items.removeAll { $0.id == id }
        forgetDelivery(id)
        pendingReceiptCountByItemId.removeValue(forKey: id)
        if activePolishingItemId == id { activePolishingItemId = nil }
    }

    func removeProjects(ids: Set<UUID>) {
        guard !isRunning, !ids.isEmpty else { return }
        let removedItemIds = Set(items.filter { ids.contains($0.projectId) }.map(\.id))
        items.removeAll { ids.contains($0.projectId) }
        for rid in removedItemIds {
            forgetDelivery(rid)
            pendingReceiptCountByItemId.removeValue(forKey: rid)
        }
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
        let completedIds = Set(items.filter { $0.phase == .completed }.map(\.id))
        items.removeAll { $0.phase == .completed }
        for cid in completedIds {
            forgetDelivery(cid)
            pendingReceiptCountByItemId.removeValue(forKey: cid)
        }
    }

    func clearAll() {
        guard !isRunning else { return }
        activeRunId = nil
        items.removeAll()
        pendingDeliveryByItemId.removeAll()
        recoveryWithoutMove.removeAll()
        pendingReceiptCountByItemId.removeAll()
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
                if let pending = pendingDeliveryByItemId[items[idx].id] {
                    items[idx].progress = 0.95
                    items[idx].outputPaths = pending.outputPaths
                    items[idx].actualCostUSD = pending.itemCostUSD
                    items[idx].statusDetail = pending.movedOriginal
                        ? "原片已移入回收站，待核对工程记录" : "待核对已交付成品"
                } else {
                    items[idx].progress = 0
                    items[idx].statusDetail = "待重试（自动复用缓存）"
                }
            }
        }
    }

    func requeueItemForReburn(id: UUID) {
        guard !isRunning, let idx = items.firstIndex(where: { $0.id == id }) else { return }
        forgetDelivery(id)
        pendingReceiptCountByItemId.removeValue(forKey: id)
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
        let cancelledRun = activeRunId
        activeRunId = nil
        batchTask?.cancel()
        batchTask = nil
        if let cancelledRun {
            for (stage, owner) in idleStages where owner == cancelledRun {
                idleStages.removeValue(forKey: stage)
                stage.retire()
            }
        }
        isRunning = false
        for idx in items.indices where items[idx].phase.isRunning {
            items[idx].phase = .queued
            items[idx].statusDetail = "已暂停，可随时续跑"
        }
        lastSummaryBanner = "批量流水线已暂停，已完成项目已安全保存。"
    }

    // The sheet, the confirmation boundary and the worker all derive their inputs the same way.
    // A missing scope is deliberately different from a valid quote with zero billable targets.
    struct BatchApproval: Sendable {
        struct Selection: Equatable, Sendable {
            let projectId: UUID
            let style: SubtitleStylePreset?
            let deliveryId: UUID?
            let portrait: Bool
            let moving: Bool
            let moved: Bool
        }

        let summary: BatchCostSummary
        let recipe: BatchWorkflowRecipe
        let epoch: UUID
        let storeID: ObjectIdentifier
        let selection: [UUID: Selection]
        let scopes: [UUID: TaskLifecycleGuards.BatchPaidScopeSnapshot]

        var itemIds: Set<UUID> { Set(selection.keys) }

        var recoverySummary: String? {
            let entries = selection.values.filter { $0.deliveryId != nil }
            guard !entries.isEmpty else { return nil }
            let moved = entries.filter(\.moved).count
            let move = entries.filter(\.moving).count
            let keep = entries.count - moved - move
            var notes: [String] = []
            if keep > 0 { notes.append("保留原片 \(keep) 条") }
            if moved > 0 { notes.append("仅同步记录 \(moved) 条") }
            if move > 0 { notes.append("核验后移原片 \(move) 条") }
            return notes.joined(separator: " · ")
        }
    }

    private func approvalSelection(_ rows: [BatchQueueItem]) -> [UUID: BatchApproval.Selection] {
        var result: [UUID: BatchApproval.Selection] = [:]
        for row in rows {
            let existing = pendingDelivery(for: row.id)
            result[row.id] = .init(
                projectId: row.projectId, style: row.customStyleOverride,
                deliveryId: existing?.id, portrait: row.orientationClass.usesPortraitPreset,
                moving: recoveryWillMoveSource(for: row.id),
                moved: existing?.movedOriginal == true
            )
        }
        return result
    }

    private struct TextPlan {
        let project: BilineProject
        let cues: [SubtitleCue]
        let indices: [Int]
        let isChinese: Bool
        let skipTranslation: Bool
        let polishStyle: EditorialPolishStyle
        let terms: [GlossaryEntry]
        let proofreadScope: String?
        let estimate: CostEstimate
        let scope: TaskLifecycleGuards.BatchPaidScopeSnapshot
    }

    private static func textPlan(
        snapshot: TaskLifecycleGuards.ManuscriptSnapshot,
        store: SQLiteStore,
        itemId: UUID,
        recipe: BatchWorkflowRecipe,
        styleOverride: SubtitleStylePreset?,
        availablePresets: [SubtitleStylePreset],
        settings: AppSettings,
        glossary inputTerms: [GlossaryEntry],
        translator: TranslationPipeline,
        editorial: EditorialPolishPipeline
    ) -> TextPlan {
        var project = snapshot.project
        let pack = project.selectedGlossaryPackId
        let packs = pack.hasPrefix(GlossaryPack.multiPrefix) ? store.loadGlossaryPacks().map(\.id) : []
        let glossary = TaskLifecycleGuards.selectedTerms(inputTerms, pack: pack, projectId: project.id, availablePacks: packs)
        var cues = snapshot.cues
        let chinese = TaskLifecycleGuards.isPredominantlyChineseProject(project, cues: cues)
        let skip = !recipe.targetLanguage.isTranslationEnabled ||
            (recipe.targetLanguage == .zhHans && recipe.autoSkipTranslationForChinese && chinese)
        let stage: TaskLifecycleGuards.BatchTextPaidStage = skip
            ? (recipe.enableChineseTypoProofread ? .chineseTypo : .none)
            : (recipe.enableEditorialPolish ? .editorial : .direct)
        let portrait = VideoOrientationClass.classify(width: project.width, height: project.height).usesPortraitPreset
        var style = styleOverride ?? recipe.resolvedStylePreset(
            forWidth: project.width, height: project.height, availablePresets: availablePresets)
        if styleOverride == nil {
            if skip || !recipe.mergeBilingualSubtitles {
                style = SimplifiedChineseConverter.singleTrackChineseStyle(from: style, isVertical: portrait)
                if !skip { style.swapTrackOrder = false }
            } else {
                style = SimplifiedChineseConverter.bilingualChineseEnglishStyle(from: style)
                style.swapTrackOrder = recipe.swapTrackOrder
            }
        }
        project.customStyle = style
        project.stylePresetId = style.id
        if chinese && settings.autoConvertTraditionalToSimplified {
            cues = SimplifiedChineseConverter.convertASRCuesToSimplified(cues).cues
        }
        if skip {
            let direct = SimplifiedChineseConverter.prepareCuesForChineseDirect(
                cues, convertTraditionalToSimplified: settings.autoConvertTraditionalToSimplified)
            cues = zip(cues, direct.cues).map { $0.isProtectedFromAutomatedOverwrite ? $0 : $1 }
            project.workflowMode = .monolingualDirect
            project.plan[.translate] = .skipped(reason: "仅原语单字幕，已跳过翻译")
        } else {
            if project.workflowMode == .monolingualDirect {
                for i in cues.indices where !cues[i].isProtectedFromAutomatedOverwrite {
                    let source = cues[i].sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !source.isEmpty && source == cues[i].targetText.trimmingCharacters(in: .whitespacesAndNewlines) {
                        cues[i].targetText = ""
                    }
                }
            }
            project.workflowMode = .bilingual
            project.targetLanguage = recipe.effectiveTargetLanguageCode
        }
        // A typo correction replaces its own cache input. Keep its completed rows out of
        // this item's retry quote, including after cache cleanup. A new queue item is independent.
        let proofreadScope: String?
        if stage == .chineseTypo {
            let model = settings.editorialProvider == .openAI ? settings.editorialOpenAIModel : settings.editorialGeminiModel
            let key = [itemId.uuidString, project.id.uuidString, settings.editorialProvider.rawValue, model,
                       String(style.maxChineseCharsPerLine), project.videoSummary.isEmpty ? project.title : project.videoSummary,
                       TranslationPipeline.glossaryFingerprint(glossary)]
            proofreadScope = TranslationPipeline.sha256Hex(key.map { "\($0.utf8.count):\($0)" }.joined())
        } else {
            proofreadScope = nil
        }
        let eligible = cues.indices.filter { i in
            if let proofreadScope, let stamp = cues[i].batchProofreadStamp,
               stamp == TaskLifecycleGuards.proofreadStamp(scope: proofreadScope, cue: cues[i]) { return false }
            return stage != .none && !cues[i].isProtectedFromAutomatedOverwrite &&
                !cues[i].sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                (stage == .chineseTypo || cues[i].targetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        let target = skip ? "zh-Hans" : project.targetLanguage
        let limit = TranslationTargetLanguage.isCJKCompact(forCode: target)
            ? style.maxChineseCharsPerLine : style.maxSourceCharsPerLine
        let polish: EditorialPolishStyle = skip ? .chineseTypoFix :
            (settings.editorialPolishStyle == .chineseTypoFix ? .cinemaFlow : settings.editorialPolishStyle)
        let estimate: CostEstimate
        let summary: String
        if stage == .direct {
            let provider = settings.defaultProvider
            summary = TranslationPipeline.effectiveSummary(project.videoSummary, title: project.title)
            estimate = translator.estimateCost(
                cues: cues, indicesToTranslate: eligible, videoSummary: summary, glossary: glossary,
                provider: provider, modelId: provider == .openAI ? settings.defaultOpenAIModel : settings.defaultGeminiModel,
                targetLanguage: target, maxZhChars: limit, maxSourceChars: style.maxSourceCharsPerLine,
                chunkSize: settings.chunkSizeCues)
        } else {
            let provider = settings.editorialProvider
            summary = project.videoSummary.isEmpty ? project.title : project.videoSummary
            estimate = editorial.estimateCost(
                cues: cues, indicesToPolish: eligible, videoSummary: summary, glossary: glossary,
                provider: provider, modelId: provider == .openAI ? settings.editorialOpenAIModel : settings.editorialGeminiModel,
                style: polish, fixObviousASRTypos: true, targetLanguage: target,
                maxZhChars: limit, maxSourceChars: style.maxSourceCharsPerLine, windowSize: 32)
        }
        let byID = Dictionary(uniqueKeysWithValues: cues.map { ($0.id, $0) })
        func fingerprints(_ ids: [UUID]) -> [UUID: String] {
            var values: [UUID: String] = [:]
            for id in ids {
                if let row = byID[id] {
                    values[id] = TaskLifecycleGuards.BatchPaidScopeSnapshot.cueContentFingerprint(row)
                }
            }
            return values
        }
        // Bind the source timeline, including read-only neighbors. Lock-only edits do not
        // change the prompt's underlying manuscript and may safely shrink the target list.
        var context = [summary, target, String(limit), TaskLifecycleGuards.glossarySignature(glossary),
                       stage == .direct ? String(settings.chunkSizeCues) : polish.rawValue]
        if snapshot.cues.isEmpty {
            context += [recipe.activeASRModelLabel(settings: settings), recipe.sourceLanguage.rawValue,
                        project.title, String(project.durationSeconds)]
        }
        for cue in snapshot.cues {
            context.append("\(cue.startMs)-\(cue.endMs)")
            context.append(cue.sourceText)
            if stage != .direct { context.append(cue.targetText) }
        }
        let signature = TranslationPipeline.sha256Hex(context.map { "\($0.utf8.count):\($0)" }.joined())
        let needsSourceIdentity = snapshot.cues.isEmpty || recipe.willBurnVideo
        let sources = needsSourceIdentity ? project.videoPath.flatMap { try? MediaStamp(URL(fileURLWithPath: $0)) } : nil
        let scope = TaskLifecycleGuards.BatchPaidScopeSnapshot(
            projectId: project.id, hadInitialCues: !snapshot.cues.isEmpty, initialRevision: snapshot.revision,
            stage: stage, provider: estimate.provider, modelId: estimate.modelId, confirmedEligibleCount: eligible.count,
            confirmedPaidCueFingerprints: fingerprints(estimate.quotedPaidCueIds),
            confirmedCachedCueFingerprints: fingerprints(estimate.quotedCachedCueIds),
            confirmedCostCeilingUSD: snapshot.cues.isEmpty
                ? BatchCostSummary.provisionalTextCost(duration: project.durationSeconds, stage: stage,
                    provider: estimate.provider, model: estimate.modelId)
                : estimate.estimatedCostUSD,
            requestContext: signature,
            storedGlossarySignature: TaskLifecycleGuards.storedGlossarySignature(
                store: store, pack: pack, projectId: project.id),
            sourcePath: project.videoPath, sourceStamp: sources)
        return TextPlan(project: project, cues: cues, indices: eligible, isChinese: chinese,
                        skipTranslation: skip, polishStyle: polish, terms: glossary, proofreadScope: proofreadScope, estimate: estimate, scope: scope)
    }

    func batchApproval(
        settings: AppSettings, stylePresets: [SubtitleStylePreset], glossary: [GlossaryEntry],
        store: SQLiteStore, translator: TranslationPipeline, editorial: EditorialPolishPipeline
    ) -> BatchApproval {
        var quotedItems = items.filter { $0.isIncluded && $0.phase != .completed }
        var scopes: [UUID: TaskLifecycleGuards.BatchPaidScopeSnapshot] = [:]
        var recovering = Set<UUID>()
        for i in quotedItems.indices {
            let item = quotedItems[i]
            if pendingDeliveryByItemId[item.id] != nil {
                recovering.insert(item.id)
                continue
            }
            guard let snap = try? TaskLifecycleGuards.ManuscriptSnapshot.load(projectId: item.projectId, from: store) else {
                continue
            }
            let terms = glossary.filter { $0.scope == .global || $0.projectId == item.projectId }
            let plan = Self.textPlan(snapshot: snap, store: store, itemId: item.id, recipe: recipe, styleOverride: item.customStyleOverride,
                                     availablePresets: stylePresets, settings: settings, glossary: terms,
                                     translator: translator, editorial: editorial)
            quotedItems[i].detectedChinese = plan.isChinese
            quotedItems[i].durationSeconds = snap.project.durationSeconds
            scopes[item.id] = plan.scope
        }
        let summary = BatchCostSummary.estimate(items: quotedItems, recipe: recipe, settings: settings,
                                                confirmedScopes: scopes, recoveryItemIds: recovering)
        return BatchApproval(
            summary: summary, recipe: recipe, epoch: confirmationEpoch, storeID: ObjectIdentifier(store),
            selection: approvalSelection(quotedItems), scopes: scopes
        )
    }

    // MARK: - Unified Concurrent Execution (2-Way Cloud + 1-Way Serial Hardware Burn)

    func startBatch(
        settings: AppSettings,
        stylePresets: [SubtitleStylePreset],
        glossary: [GlossaryEntry],
        store: SQLiteStore,
        keyStore: APIKeyStore,
        transport: HTTPTransport,
        approval: BatchApproval? = nil,
        workRootResolver: @escaping @Sendable (BilineProject) -> URL,
        bilineTrashDir: URL? = nil,
        onOriginalVideoTrashed: (@MainActor @Sendable (_ title: String, _ originalPath: String, _ trashedPath: String, _ byteSize: Int64) -> Void)? = nil,
        lifecycleCheckpointHook: (@Sendable (UUID, BatchDeliveryCheckpoint) async -> Void)? = nil,
        onProjectsUpdated: @escaping @MainActor () -> Void
    ) {
        guard !isRunning else { return }
        let runnable = items.filter { $0.isIncluded && $0.phase != .completed }
        guard !runnable.isEmpty else { return }

        let confirmed = approval ?? batchApproval(
            settings: settings, stylePresets: stylePresets, glossary: glossary, store: store,
            translator: TranslationPipeline(store: store, keyStore: keyStore, transport: transport),
            editorial: EditorialPolishPipeline(store: store, keyStore: keyStore, transport: transport))
        guard confirmed.epoch == confirmationEpoch, confirmed.storeID == ObjectIdentifier(store),
              confirmed.recipe == recipe, confirmed.selection == approvalSelection(runnable) else {
            lastSummaryBanner = "批量配方或所选工程已变化，请重新确认。"
            return
        }

        confirmationEpoch = UUID()
        let runId = UUID()
        activeRunId = runId
        isRunning = true
        lastSummaryBanner = nil

        let snapshotRecipe = recipe
        let presetsSnap = stylePresets

        for idx in items.indices where items[idx].isIncluded && items[idx].phase != .completed {
            let itemId = items[idx].id
            pendingReceiptCountByItemId.removeValue(forKey: itemId)
            items[idx].phase = .queued
            if let pending = pendingDeliveryByItemId[itemId] {
                items[idx].progress = 0.95
                items[idx].statusDetail = pending.movedOriginal
                    ? "已入列，准备核对已移片工程记录…" : "已入列，准备复核已有交付物…"
                items[idx].outputPaths = pending.outputPaths
                items[idx].actualCostUSD = pending.itemCostUSD
            } else {
                items[idx].progress = 0.02
                items[idx].statusDetail = "已入列，等待调度…"
                items[idx].outputPaths = []
            }
        }
        let frozenScopes = confirmed.scopes

        batchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let cloudLimiter = AsyncConcurrencyLimiter(limit: 2)
            let burnLimiter = AsyncConcurrencyLimiter(limit: 1)

            await withTaskGroup(of: Void.self) { group in
                for item in runnable {
                    let itemScope = frozenScopes[item.id]
                    group.addTask { [weak self] in
                        await self?.processSingleItem(
                            runId: runId,
                            itemId: item.id,
                            projectId: item.projectId,
                            confirmedPaidScope: itemScope,
                            itemOverride: item.customStyleOverride,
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
                            onOriginalVideoTrashed: onOriginalVideoTrashed,
                            lifecycleCheckpointHook: lifecycleCheckpointHook
                        )
                    }
                }
            }

            guard !Task.isCancelled, self.activeRunId == runId else { return }
            self.activeRunId = nil
            self.isRunning = false
            self.batchTask = nil
            let ok = self.items.filter { $0.phase == .completed }.count
            let fail = self.failedCount
            let totalCost = self.items.reduce(0.0) { $0 + $1.actualCostUSD }
            let pendingTotal = self.pendingReceiptCountByItemId.values.reduce(0, +)
            if fail == 0 {
                if pendingTotal > 0 {
                    self.lastSummaryBanner = String(
                        format: "完成 %d 条 · 待核 %d 笔 · 已结算 $%.4f，不含预留",
                        ok, pendingTotal, totalCost
                    )
                } else {
                    self.lastSummaryBanner = String(format: "批量完成：%d 条全部成功 · 实花 $%.4f", ok, totalCost)
                }
            } else {
                if pendingTotal > 0 {
                    self.lastSummaryBanner = String(
                        format: "成功 %d，失败 %d · 待核 %d 笔 · 已结算 $%.4f",
                        ok, fail, pendingTotal, totalCost
                    )
                } else {
                    self.lastSummaryBanner = String(format: "批量结束：成功 %d 条，失败 %d 条（可一键重试）· 实花 $%.4f", ok, fail, totalCost)
                }
            }
            onProjectsUpdated()
        }
    }

    private func updateItemForRun(_ itemId: UUID, runId: UUID, _ mutate: (inout BatchQueueItem) -> Void) {
        guard activeRunId == runId, let idx = items.firstIndex(where: { $0.id == itemId }) else { return }
        mutate(&items[idx])
    }

    /// First execution and retry share the same state transitions. Never derive permission
    /// from a path found on disk, and never use a pending row to enter the paid pipeline.
    private func finalizeDelivery(
        _ record: BatchDeliveryRecord, itemId: UUID, runId: UUID,
        recipe: BatchWorkflowRecipe, store: SQLiteStore, bin: URL?,
        onTrashed: (@MainActor @Sendable (String, String, String, Int64) -> Void)?,
        checkpoint: (@Sendable (UUID, BatchDeliveryCheckpoint) async -> Void)?
    ) async throws -> BatchDeliveryRecord {
        func checkOwner() throws {
            try Task.checkCancellation()
            guard activeRunId == runId else { throw CancellationError() }
        }
        func remember(_ receipt: BatchDeliveryRecord) {
            guard activeRunId == runId else { return }
            pendingDeliveryByItemId[itemId] = receipt
            updateItemForRun(itemId, runId: runId) {
                $0.outputPaths = receipt.outputPaths
                $0.actualCostUSD = receipt.itemCostUSD
                if receipt.movedOriginal { $0.videoPath = receipt.deliveredVideoURL?.path }
            }
        }
        // Keep the just-committed receipt before even the first fallible reread. A temporary
        // store error must not turn the next retry into a fresh render.
        remember(record)
        try checkOwner()
        var live = try store.batchDelivery(id: record.id)
        guard !live.isSuperseded else { throw BatchDeliveryReview.ReviewError.closed }
        guard live.projectId == record.projectId else { throw SQLiteStore.ProjectWriteError.conflict }
        if live.outputPaths != record.outputPaths || live.movedOriginal != record.movedOriginal {
            remember(live)
        }
        if live.canRequestSourceMove && recipe.willBurnVideo && recipe.sourceVideoAction == .trashOriginalAndKeepName
            && !recoveryWithoutMove.contains(itemId) {
            if let checkpoint { await checkpoint(live.projectId, .afterPublishBeforeSourceCleanup) }
            try checkOwner()
            guard let bin else {
                throw NSError(domain: "Biline.Batch", code: 11, userInfo: [
                    NSLocalizedDescriptionKey: "尚未指定可恢复的原片回收站，已保留原片。"
                ])
            }
            live = try store.moveBatchOriginal(id: live.id, bin: bin)
            remember(live)
            if let backup = live.originalInBin, let source = live.sourceURL {
                let size = (try? FileManager.default.attributesOfItem(atPath: backup.path)[.size] as? NSNumber)?.int64Value ?? 0
                onTrashed?(live.title, source.path, backup.path, size)
            }
            if let checkpoint { await checkpoint(live.projectId, .afterSourceCleanupBeforeDBWrite) }
        }
        try checkOwner()
        let finished = try store.finishBatchDelivery(id: live.id)
        guard activeRunId == runId else { throw CancellationError() }
        forgetDelivery(itemId)
        return finished
    }

    private func processSingleItem(
        runId: UUID,
        itemId: UUID,
        projectId: UUID,
        confirmedPaidScope: TaskLifecycleGuards.BatchPaidScopeSnapshot?,
        itemOverride: SubtitleStylePreset?,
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
        onOriginalVideoTrashed: (@MainActor @Sendable (_ title: String, _ originalPath: String, _ trashedPath: String, _ byteSize: Int64) -> Void)?,
        lifecycleCheckpointHook: (@Sendable (UUID, BatchDeliveryCheckpoint) async -> Void)? = nil
    ) async {
        // Per-request billing tracker attributed ONLY to calls executed by THIS item (`F29` / `F30`).
        let billingTracker = TaskLifecycleGuards.TextBillingTracker()

        func verifyRunStillActive() throws {
            try Task.checkCancellation()
            guard activeRunId == runId else { throw CancellationError() }
        }

        // The source for a burn is the file that was approved, even if a
        // replacement appears before the first worker reads its project.
        func verifyApprovedSource(_ project: BilineProject) throws {
            guard recipe.willBurnVideo else { return }
            guard let scope = confirmedPaidScope, scope.projectId == project.id,
                  let path = project.videoPath, scope.sourcePath == path,
                  let stamp = scope.sourceStamp, (try? MediaStamp(URL(fileURLWithPath: path))) == stamp else {
                throw MediaPreflightError.sourceChanged
            }
        }

        if let recovery = pendingDeliveryByItemId[itemId] {
            do {
                let completed = try await finalizeDelivery(
                    recovery, itemId: itemId, runId: runId, recipe: recipe, store: store,
                    bin: bilineTrashDir, onTrashed: onOriginalVideoTrashed, checkpoint: lifecycleCheckpointHook
                )
                updateItemForRun(itemId, runId: runId) {
                    $0.outputPaths = completed.outputPaths
                    $0.actualCostUSD = completed.itemCostUSD
                    $0.progress = 1
                    $0.phase = .completed
                    let note = completed.movedOriginal ? "原片已入回收站" : "原片已保留"
                    $0.statusDetail = "已核对 \(completed.outputPaths.count) 个交付文件 · \(note)"
                }
            } catch is CancellationError {
                updateItemForRun(itemId, runId: runId) {
                    $0.phase = .queued
                    $0.statusDetail = "已暂停，保留已交付文件"
                }
            } catch {
                updateItemForRun(itemId, runId: runId) {
                    $0.phase = .failed(error.localizedDescription)
                    $0.statusDetail = "已交付文件待核对，未重新烧录：\(error.localizedDescription)"
                }
            }
            return
        }

        do {
            try verifyRunStillActive()
            let initialSnap: TaskLifecycleGuards.ManuscriptSnapshot
            do {
                initialSnap = try TaskLifecycleGuards.ManuscriptSnapshot.load(projectId: projectId, from: store)
            } catch SQLiteStore.ProjectWriteError.deleted {
                updateItemForRun(itemId, runId: runId) {
                    $0.phase = .failed("找不到工程记录")
                    $0.statusDetail = "工程已被移除"
                }
                return
            }
            try verifyApprovedSource(initialSnap.project)
            var project = initialSnap.project
            var cues = initialSnap.cues
            var currentRevision = initialSnap.revision
            var screeningNote = ""

            var effectiveStyle = itemOverride ?? recipe.resolvedStylePreset(
                forWidth: project.width,
                height: project.height,
                availablePresets: availablePresets
            )
            let applicableGlossary = glossary.filter { $0.scope == .global || $0.projectId == projectId }
            let translator = TranslationPipeline(store: store, keyStore: keyStore, transport: transport)
            let editorial = EditorialPolishPipeline(store: store, keyStore: keyStore, transport: transport)
            var textAuthorization = confirmedPaidScope
            let itemWorkDir = workRootResolver(project)

            func reloadFreshSnapshot() throws {
                let fresh = try TaskLifecycleGuards.ManuscriptSnapshot.load(projectId: projectId, from: store)
                project = fresh.project
                cues = fresh.cues
                currentRevision = fresh.revision
            }

            if recipe.willBurnVideo {
                guard let vPath = project.videoPath, !vPath.isEmpty, FileManager.default.fileExists(atPath: vPath) else {
                    throw NSError(domain: "Biline.Batch", code: 2, userInfo: [NSLocalizedDescriptionKey: "需要烧录视频但原视频文件不存在，已中止整组导出"])
                }
            }

            // 1. Cloud / Local ASR (Bounded by 2-way concurrency; re-reads live snapshot after acquiring permit)
            if cues.isEmpty {
                guard let vPath = project.videoPath, FileManager.default.fileExists(atPath: vPath) else {
                    throw NSError(domain: "Biline.Batch", code: 1, userInfo: [NSLocalizedDescriptionKey: "原视频文件不存在"])
                }
                let videoURL = URL(fileURLWithPath: vPath)
                let workDir = itemWorkDir
                let langHint = recipe.sourceLanguage.rawValue
                try await cloudLimiter.acquire()
                let asrResult: TranscriptionResult?
                do {
                    try verifyRunStillActive()
                    try reloadFreshSnapshot()
                    if cues.isEmpty {
                        let current = Self.textPlan(
                            snapshot: .init(project: project, cues: cues, revision: currentRevision), store: store, itemId: itemId,
                            recipe: recipe, styleOverride: itemOverride, availablePresets: availablePresets,
                            settings: settings, glossary: applicableGlossary, translator: translator, editorial: editorial)
                        guard let approved = confirmedPaidScope, !approved.hadInitialCues,
                              approved == current.scope, approved.sourcePath == vPath, let stamp = approved.sourceStamp else {
                            throw TaskLifecycleGuards.missingBatchApproval()
                        }
                        let input = try TaskLifecycleGuards.TranscriptionInput(
                            projectId: projectId, revision: currentRevision, url: videoURL, stamp: stamp, store: store)
                        let projectSnap = project
                        let styleSnap = current.project.customStyle
                        updateItemForRun(itemId, runId: runId) {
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
                            input: input,
                            onUsageSettled: { billingTracker.addSettled($0) },
                            onPendingReceiptMarked: { billingTracker.markPending() },
                            onProgress: { [weak self] pct, msg in
                                Task { @MainActor [weak self] in
                                    self?.updateItemForRun(itemId, runId: runId) {
                                        $0.progress = 0.10 + pct * 0.30
                                        $0.statusDetail = msg
                                    }
                                }
                            }
                        )
                    } else {
                        asrResult = nil
                    }
                    await cloudLimiter.release()
                } catch {
                    await cloudLimiter.release()
                    throw error
                }

                if let asrResult {
                    cues = asrResult.cues
                    if asrResult.hasPendingReceipt && billingTracker.pendingCount == 0 {
                        // A cached answer can still have an unresolved provider receipt.
                        billingTracker.markPending()
                    }
                    try verifyRunStillActive()
                    guard let approved = confirmedPaidScope, let stamp = approved.sourceStamp,
                          (try? MediaStamp(videoURL)) == stamp,
                          try store.projectSnapshot(id: projectId).project.videoPath == approved.sourcePath else {
                        throw TaskLifecycleGuards.missingBatchApproval()
                    }
                    if asrResult.rejectedNonSpeechCount > 0 {
                        screeningNote = " · 已拦截 \(asrResult.rejectedNonSpeechCount) 条无人声幻觉"
                    }
                    guard !cues.isEmpty else {
                        throw NSError(domain: "Biline.Batch", code: 16, userInfo: [
                            NSLocalizedDescriptionKey: "未识别到可用对白，已停止后续处理" + screeningNote
                        ])
                    }
                    project.resetTrackHistory()
                    project.plan[.transcribe] = .completed(summary: "\(recipe.asrEngine.shortLabel) · \(cues.count) 句")
                    project.plan[.alignSegment] = .completed(summary: "单行智能断句")
                    currentRevision = try store.saveProjectSnapshot(
                        project,
                        cues: cues,
                        creating: false,
                        expectedCueRevision: currentRevision, checkingMediaAgainst: project,
                        expectedMediaStamp: stamp
                    )
                    // Only the rows returned by this run's authorized ASR may inherit its
                    // provisional quote. Never give the next database read a blanket grant.
                    let resultPlan = Self.textPlan(
                        snapshot: .init(project: project, cues: cues, revision: currentRevision), store: store, itemId: itemId,
                        recipe: recipe, styleOverride: itemOverride, availablePresets: availablePresets,
                        settings: settings, glossary: applicableGlossary, translator: translator, editorial: editorial)
                    let generated = resultPlan.scope
                    if !generated.confirmedPaidCueFingerprints.isEmpty {
                        guard generated.stage == approved.stage, generated.provider == approved.provider,
                              generated.modelId == approved.modelId,
                              generated.confirmedCostCeilingUSD <= approved.confirmedCostCeilingUSD + 1e-9 else {
                            throw TaskLifecycleGuards.missingBatchApproval()
                        }
                    }
                    textAuthorization = generated
                }
            }

            try verifyRunStillActive()

            // Rebuild the working manuscript only after the queue wait. Even a cache-only
            // quote passes an explicit empty authorization into the engine.
            let needsSlot = recipe.targetLanguage.isTranslationEnabled || recipe.enableChineseTypoProofread
            if needsSlot { try await cloudLimiter.acquire() }
            let skipTranslation: Bool
            do {
                try verifyRunStillActive()
                let live = try TaskLifecycleGuards.ManuscriptSnapshot.load(projectId: projectId, from: store)
                try verifyApprovedSource(live.project)
                let plan = Self.textPlan(
                    snapshot: live, store: store, itemId: itemId, recipe: recipe, styleOverride: itemOverride, availablePresets: availablePresets,
                    settings: settings, glossary: applicableGlossary, translator: translator, editorial: editorial)
                currentRevision = live.revision
                project = plan.project
                cues = plan.cues
                effectiveStyle = project.customStyle
                skipTranslation = plan.skipTranslation
                updateItemForRun(itemId, runId: runId) { $0.detectedChinese = plan.isChinese }

                if !plan.indices.isEmpty {
                    if store.hasUnresolvedBudgetReceipt(projectId: projectId, cues: plan.indices.map { cues[$0] }) {
                        throw TranslationError.pendingReceiptRequiresReconciliation(scopeKey: projectId.uuidString)
                    }
                    let paid = Set(plan.estimate.quotedPaidCueIds)
                    if !paid.isEmpty {
                        guard let approved = textAuthorization, approved.projectId == projectId,
                              approved.sourcePath == live.mediaPath else {
                            throw TaskLifecycleGuards.missingBatchApproval()
                        }
                        try TaskLifecycleGuards.verifyBatchPaidScope(
                            confirmed: approved, liveStage: plan.scope.stage, liveProvider: plan.estimate.provider,
                            liveModelId: plan.estimate.modelId, liveCues: plan.cues, liveEligibleIndices: plan.indices,
                            liveEstimate: plan.estimate, liveContext: plan.scope.requestContext)
                    }
                    if !paid.isEmpty && textAuthorization?.storedGlossarySignature != plan.scope.storedGlossarySignature {
                        throw TranslationError.cacheInvalidatedRequiresApproval(chunkIndex: 0)
                    }
                    let ceiling = textAuthorization?.confirmedCostCeilingUSD ?? 0
                    let priorStages = billingTracker.settledUSD
                    let verifyCost: @Sendable (Int, Double?, Double) async throws -> Void = { chunk, revision, amount in
                        // This runs after reservation, immediately before sending each provider request.
                        guard let revision, let now = try? store.projectSnapshot(id: projectId),
                              now.revision == revision, now.project.videoPath == live.mediaPath,
                              TaskLifecycleGuards.sameTextProject(now.project, live.project),
                              TaskLifecycleGuards.storedGlossarySignature(store: store, pack: live.project.selectedGlossaryPackId,
                                                                         projectId: projectId) == plan.scope.storedGlossarySignature else {
                            throw TranslationError.cacheInvalidatedRequiresApproval(chunkIndex: chunk)
                        }
                        try billingTracker.authorize(amount, chunk: chunk, ceiling: ceiling, priorStages: priorStages)
                    }
                    let title: String
                    switch plan.scope.stage {
                    case .direct: title = "快速直译"
                    case .editorial: title = "边译边审"
                    case .chineseTypo: title = "中文错别字轻校"
                    case .none: throw TaskLifecycleGuards.missingBatchApproval()
                    }
                    updateItemForRun(itemId, runId: runId) {
                        $0.phase = .translating
                        $0.progress = 0.45
                        $0.statusDetail = "\(title)中…"
                    }
                    let report: @Sendable (Int, Int, Double) -> Void = { [weak self] done, total, cost in
                        Task { @MainActor [weak self] in
                            self?.updateItemForRun(itemId, runId: runId) {
                                guard $0.phase == .translating else { return }
                                $0.progress = 0.45 + Double(done) / Double(max(1, total)) * 0.22
                                $0.actualCostUSD = max($0.actualCostUSD, cost)
                                $0.statusDetail = "\(title) \(done)/\(total) 句"
                            }
                        }
                    }
                    if plan.scope.stage == .direct {
                        let outcome = try await translator.translateCues(
                            project: plan.project, cues: plan.cues, indicesToTranslate: plan.indices,
                            glossary: plan.terms, provider: plan.estimate.provider, modelId: plan.estimate.modelId,
                            settings: settings, allowPaidNetworkCalls: !paid.isEmpty, authorizedPaidCueIds: paid,
                            verifyAttemptCost: verifyCost, expectedCueRevision: live.revision,
                            onUsageSettled: { billingTracker.addSettled($0) },
                            onPendingReceiptMarked: { billingTracker.markPending() },
                            onProgress: { report($0.completedCues, $0.totalCues, $0.actualCostUSD) })
                        cues = outcome.cues
                        currentRevision = outcome.summary.cueRevision ?? live.revision
                    } else {
                        let (updated, summary) = try await editorial.polishCues(
                            project: plan.project, cues: plan.cues, indicesToPolish: plan.indices,
                            glossary: plan.terms, provider: plan.estimate.provider, modelId: plan.estimate.modelId,
                            style: plan.polishStyle, fixObviousASRTypos: true, settings: settings,
                            allowPaidNetworkCalls: !paid.isEmpty, authorizedPaidCueIds: paid,
                            batchProofreadScope: plan.proofreadScope,
                            verifyAttemptCost: verifyCost, expectedCueRevision: live.revision,
                            onUsageSettled: { billingTracker.addSettled($0) },
                            onPendingReceiptMarked: { billingTracker.markPending() },
                            onProgress: { report($0.completedCues, $0.totalCues, $0.actualCostUSD) })
                        guard !summary.stoppedByBudgetGuard else {
                            throw NSError(domain: "Biline.Batch", code: 3, userInfo: [
                                NSLocalizedDescriptionKey: summary.budgetWarningMessage ?? "预算不足，已暂停\(title)。"
                            ])
                        }
                        cues = updated
                        currentRevision = summary.cueRevision ?? live.revision
                    }
                    if !skipTranslation {
                        project.plan[.translate] = .completed(summary: "\(title) → \(recipe.effectiveTargetLanguageDisplayName) · \(cues.count) 句")
                    }
                }
                if let scope = plan.proofreadScope {
                    for i in cues.indices where !cues[i].isProtectedFromAutomatedOverwrite {
                        if cues[i].batchProofreadStamp == TaskLifecycleGuards.proofreadStamp(scope: scope, cue: cues[i]) {
                            cues[i].batchProofreadStamp = nil
                        }
                    }
                }
                if needsSlot { await cloudLimiter.release() }
            } catch {
                if needsSlot { await cloudLimiter.release() }
                throw error
            }

            // Persist updated project & cues atomically with strict CAS revision check (`P0-A`)
            try verifyRunStillActive()
            try verifyApprovedSource(project)
            let committed = try store.projectSnapshot(id: projectId)
            guard committed.revision == currentRevision, committed.project.videoPath == project.videoPath else {
                throw SQLiteStore.ProjectWriteError.conflict
            }
            project.pendingResumeCheckpoint = committed.project.pendingResumeCheckpoint
            project.updatedAt = Date()
            currentRevision = try store.saveProjectSnapshot(
                project,
                cues: cues,
                creating: false,
                expectedCueRevision: currentRevision, checkingMediaAgainst: committed.project,
                expectedMediaStamp: confirmedPaidScope?.sourceStamp
            )
            NotificationCenter.default.post(name: .bilineProjectsChanged, object: nil)

            try verifyRunStillActive()

            // 3. Atomic Whole-Group Delivery with Three Final Checkpoints + On-Disk Verification (`R6`)
            var producedPaths: [String] = []
            if recipe.willExportFiles {
                if !skipTranslation {
                    let missingUnprotectedCount = cues.filter {
                        !$0.isProtectedFromAutomatedOverwrite
                            && !$0.sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            && $0.targetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    }.count
                    if missingUnprotectedCount > 0 {
                        throw NSError(
                            domain: "Biline.Batch",
                            code: 4,
                            userInfo: [NSLocalizedDescriptionKey: "仍有 \(missingUnprotectedCount) 句译文未完成，已停止导出不完整交付物"]
                        )
                    }
                }
                let expectedDeliverableCount: Int = {
                    switch recipe.deliveryMode {
                    case .studioOnly: return 0
                    case .plainTextTranscript: return 1
                    case .burnVideo: return 1
                    case .subtitlesOnly: return 1 + (recipe.includeASSFile ? 1 : 0)
                    case .subtitlesAndVideo: return 2 + (recipe.includeASSFile ? 1 : 0)
                    }
                }()
                let exportMode: SubtitleExportMode = (skipTranslation || !recipe.mergeBilingualSubtitles) ? .chineseOnly : .bilingual
                var subExtensions: [String] = []
                if recipe.deliveryMode == .plainTextTranscript {
                    subExtensions.append("_逐字稿.txt")
                }
                if recipe.deliveryMode == .subtitlesOnly || recipe.deliveryMode == .subtitlesAndVideo {
                    subExtensions.append("srt")
                    if recipe.includeASSFile {
                        subExtensions.append("ass")
                    }
                }

                // Shared export readiness authority with Studio Workbench (`R5 #23` / `#24`)
                let hasLocalVideo = project.videoPath.map { !$0.isEmpty && FileManager.default.fileExists(atPath: $0) } ?? false
                let deliveryMedia: MediaInspection?
                if recipe.willBurnVideo, hasLocalVideo, let path = project.videoPath {
                    let url = URL(fileURLWithPath: path)
                    let checked = try await MediaPreflight.inspect(url)
                    try verifyRunStillActive()
                    _ = try TaskLifecycleGuards.verifyPreBurnOrPublishSnapshot(
                        projectId: projectId, expectedRevision: currentRevision,
                        expectedSourceURL: url, expectedSourceStamp: confirmedPaidScope?.sourceStamp, store: store
                    )
                    deliveryMedia = checked
                } else {
                    deliveryMedia = nil
                }
                let prePlan = TaskLifecycleGuards.validateExportPlan(
                    includesVideo: recipe.willBurnVideo,
                    includesSubtitles: !subExtensions.isEmpty,
                    selectedSubtitleExtensions: subExtensions,
                    hasVideo: hasLocalVideo,
                    sourceAllowsBurn: true,
                    hasSaveProblem: false,
                    isBusy: false,
                    hasDelivery: true,
                    cues: cues,
                    preset: effectiveStyle,
                    mode: exportMode,
                    mediaDurationSeconds: project.durationSeconds > 0 ? project.durationSeconds : nil,
                    mediaFPS: project.fps, media: deliveryMedia
                )
                guard prePlan.canExecute else {
                    throw NSError(
                        domain: "Biline.Batch",
                        code: 23,
                        userInfo: [NSLocalizedDescriptionKey: prePlan.blockingReason ?? "当前字幕内容为空或轨道不可见，已阻止空白交付"]
                    )
                }

                let outputDir = resolveOutputDirectory(for: project, recipe: recipe)
                try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
                let rawStem = project.title
                    .replacingOccurrences(of: "/", with: "_")
                    .replacingOccurrences(of: ":", with: "-")
                let protectedSources = [project.videoPath, project.sourceSubtitlePath]
                    .compactMap { $0 }.map { URL(fileURLWithPath: $0) }
                let safeStem = subExtensions.isEmpty
                    ? rawStem
                    : HiggsfieldExportPreset.safeSubtitleBaseName(
                        stem: rawStem,
                        subtitleExtensions: subExtensions,
                        outputDir: outputDir,
                        protectedSources: protectedSources
                    ).baseName

                var plannedTxtDest: ExportDestination? = nil
                var plannedSrtDest: ExportDestination? = nil
                var plannedAssDest: ExportDestination? = nil
                if recipe.deliveryMode == .plainTextTranscript {
                    let txtURL = outputDir.appendingPathComponent("\(safeStem)_逐字稿.txt")
                    let dest = try ExportDestination(url: txtURL, protecting: protectedSources)
                    if dest.hasExistingFile {
                        throw ExportDestination.ExportError.existingFileCollision(txtURL.lastPathComponent)
                    }
                    plannedTxtDest = dest
                }
                if recipe.deliveryMode == .subtitlesOnly || recipe.deliveryMode == .subtitlesAndVideo {
                    let srtURL = outputDir.appendingPathComponent("\(safeStem).srt")
                    let srtDest = try ExportDestination(url: srtURL, protecting: protectedSources)
                    if srtDest.hasExistingFile {
                        throw ExportDestination.ExportError.existingFileCollision(srtURL.lastPathComponent)
                    }
                    plannedSrtDest = srtDest
                    if recipe.includeASSFile {
                        let assURL = outputDir.appendingPathComponent("\(safeStem).ass")
                        let assDest = try ExportDestination(url: assURL, protecting: protectedSources)
                        if assDest.hasExistingFile {
                            throw ExportDestination.ExportError.existingFileCollision(assURL.lastPathComponent)
                        }
                        plannedAssDest = assDest
                    }
                }

                let batchStageDir = outputDir.appendingPathComponent(".biline-batch-stage-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: batchStageDir, withIntermediateDirectories: true)
                let stageDirectory = try StageDirectory(batchStageDir)
                defer {
                    idleStages.removeValue(forKey: stageDirectory)
                    stageDirectory.retire()
                }

                var groupStagedItems: [ExportDestination.StagedItem] = []
                var stagedSubtitlePayloads: [(ext: String, text: String)] = []

                func stageVerifiedSubtitles() throws {
                    groupStagedItems.removeAll()
                    stagedSubtitlePayloads.removeAll()
                    let delivery = TaskLifecycleGuards.resolveDelivery(
                        cues: cues, preset: effectiveStyle, mode: exportMode,
                        includesVideo: recipe.willBurnVideo, includeASS: plannedAssDest != nil,
                        mediaDurationSeconds: project.durationSeconds, mediaFPS: project.fps, media: deliveryMedia
                    )
                    if let txtDest = plannedTxtDest {
                        try txtDest.validateReadyForPublish(allowOverwrite: false)
                        let txt = SubtitleCodec.serialize(.txt, delivery: delivery, project: project, media: deliveryMedia)
                        stagedSubtitlePayloads.append(("txt", txt))
                        let tmpTxt = batchStageDir.appendingPathComponent("staged_txt.txt")
                        try Data(txt.utf8).write(to: tmpTxt, options: .atomic)
                        let txtStamp = try MediaStamp(tmpTxt)
                        groupStagedItems.append(ExportDestination.StagedItem(
                            destination: txtDest,
                            stagedURL: tmpTxt,
                            allowOverwrite: false,
                            expectedStagedStamp: txtStamp, expectedSubtitleText: txt
                        ))
                    }
                    if let srtDest = plannedSrtDest {
                        try srtDest.validateReadyForPublish(allowOverwrite: false)
                        let srt = SubtitleCodec.serialize(.srt, delivery: delivery, project: project, media: deliveryMedia)
                        stagedSubtitlePayloads.append(("srt", srt))
                        let tmpSrt = batchStageDir.appendingPathComponent("staged.srt")
                        try Data(srt.utf8).write(to: tmpSrt, options: .atomic)
                        let srtStamp = try MediaStamp(tmpSrt)
                        groupStagedItems.append(ExportDestination.StagedItem(
                            destination: srtDest,
                            stagedURL: tmpSrt,
                            allowOverwrite: false,
                            expectedStagedStamp: srtStamp, expectedSubtitleText: srt
                        ))
                    }
                    if let assDest = plannedAssDest {
                        try assDest.validateReadyForPublish(allowOverwrite: false)
                        let ass = SubtitleCodec.serialize(.ass, delivery: delivery, project: project, media: deliveryMedia)
                        stagedSubtitlePayloads.append(("ass", ass))
                        let tmpAss = batchStageDir.appendingPathComponent("staged.ass")
                        try Data(ass.utf8).write(to: tmpAss, options: .atomic)
                        let assStamp = try MediaStamp(tmpAss)
                        groupStagedItems.append(ExportDestination.StagedItem(
                            destination: assDest,
                            stagedURL: tmpAss,
                            allowOverwrite: false,
                            expectedStagedStamp: assStamp, expectedSubtitleText: ass
                        ))
                    }
                    try TaskLifecycleGuards.verifyStagedSubtitleDeliverables(stagedSubtitlePayloads)
                }

                var pendingBurnSourceURL: URL? = nil
                var pendingBurnSourceStamp: MediaStamp? = nil
                var encodedMovie: BurnResult?
                if recipe.willBurnVideo {
                    guard let vPath = project.videoPath, !vPath.isEmpty, FileManager.default.fileExists(atPath: vPath) else {
                        throw NSError(domain: "Biline.Batch", code: 2, userInfo: [NSLocalizedDescriptionKey: "需要烧录视频但原视频文件不存在，已取消整组交付"])
                    }
                    let srcURL = URL(fileURLWithPath: vPath)
                    guard let expectedSourceStamp = confirmedPaidScope?.sourceStamp,
                          deliveryMedia?.stamp == expectedSourceStamp else {
                        throw MediaPreflightError.sourceChanged
                    }
                    let ext = recipe.burnPreset.fileExtension
                    let safeVideoName = HiggsfieldExportPreset.safeVideoFileName(
                        stem: rawStem,
                        fileExtension: ext,
                        outputDir: outputDir,
                        protectedSourceVideoPath: vPath,
                        preferredCollisionSuffix: "_硬字幕"
                    ).fileName
                    let finalBurnURL = outputDir.appendingPathComponent(safeVideoName)
                    let videoDest = try ExportDestination(url: finalBurnURL, protecting: protectedSources)
                    if videoDest.hasExistingFile {
                        throw ExportDestination.ExportError.existingFileCollision(finalBurnURL.lastPathComponent)
                    }
                    let stagedVideoURL = batchStageDir.appendingPathComponent("staged_video.\(ext)")

                    updateItemForRun(itemId, runId: runId) {
                        $0.phase = .waitingForBurn
                        $0.progress = 0.75
                        $0.statusDetail = "排队等待硬件烧录…"
                    }

                    try await burnLimiter.acquire()
                    if let lifecycleCheckpointHook {
                        await lifecycleCheckpointHook(projectId, .afterBurnDequeue)
                    }
                    let burnResult: BurnResult
                    let stagedVideoStamp: MediaStamp
                    do {
                        // CHECKPOINT ① (烧录出队): re-verify run ownership, project existence, exact revision,
                        // persisted media binding (`F18`), unchanged source, and destination identities!
                        try verifyRunStillActive()
                        _ = try TaskLifecycleGuards.verifyPreBurnOrPublishSnapshot(
                            projectId: projectId,
                            expectedRevision: currentRevision,
                            expectedSourceURL: srcURL,
                            expectedSourceStamp: expectedSourceStamp,
                            store: store
                        )
                        try videoDest.validateReadyForPublish(allowOverwrite: false)
                        try stageVerifiedSubtitles()

                        let cuesSnap = cues
                        let styleSnap = effectiveStyle
                        updateItemForRun(itemId, runId: runId) {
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
                            expectedSourceStamp: expectedSourceStamp,
                            allowOverwrite: false,
                            preparedDestination: videoDest,
                            deferPublishToStagingURL: stagedVideoURL,
                            requireVisibleCues: true,
                            encodingSession: BurnEncodingSession(),
                            onWaiting: { [weak self] in
                                Task { @MainActor [weak self] in
                                    self?.updateItemForRun(itemId, runId: runId) {
                                        guard $0.phase == .burning else { return }
                                        $0.statusDetail = BurnEncodingSession.waitNotice
                                    }
                                }
                            },
                            onProgress: { [weak self] pct in
                                Task { @MainActor [weak self] in
                                    self?.updateItemForRun(itemId, runId: runId) {
                                        $0.progress = 0.78 + pct * 0.20
                                        $0.statusDetail = String(format: "硬件烧录 %.0f%%", pct * 100)
                                    }
                                }
                            }
                        )
                        try verifyRunStillActive()
                        guard let seal = burnResult.stagedStamp else {
                            throw ExportDestination.ExportError.stagedArtifactChanged(finalBurnURL.lastPathComponent)
                        }
                        stagedVideoStamp = seal
                        encodedMovie = burnResult
                        idleStages[stageDirectory] = runId
                        await burnLimiter.release()
                    } catch {
                        await burnLimiter.release()
                        throw error
                    }
                    groupStagedItems.insert(
                        ExportDestination.StagedItem(
                            destination: videoDest,
                            stagedURL: stagedVideoURL,
                            allowOverwrite: false,
                            expectedStagedStamp: stagedVideoStamp
                        ),
                        at: 0
                    )
                    pendingBurnSourceURL = srcURL
                    pendingBurnSourceStamp = expectedSourceStamp
                } else {
                    updateItemForRun(itemId, runId: runId) {
                        $0.phase = .exporting
                        $0.progress = 0.80
                        $0.statusDetail = "正在校验并准备字幕交付物…"
                    }
                    try stageVerifiedSubtitles()
                    idleStages[stageDirectory] = runId
                }

                // CHECKPOINT ② (成品发布前): re-verify run ownership, project existence, exact revision, media binding,
                // AND actual on-disk staged video & subtitle contents/stamps (`F14` / `F15` / `F18` / `F19`)!
                try verifyRunStillActive()
                if let lifecycleCheckpointHook {
                    await lifecycleCheckpointHook(projectId, .duringBurnBeforePrePublish)
                }
                idleStages.removeValue(forKey: stageDirectory)
                try verifyRunStillActive()
                _ = try TaskLifecycleGuards.verifyPreBurnOrPublishSnapshot(
                    projectId: projectId,
                    expectedRevision: currentRevision,
                    expectedSourceURL: pendingBurnSourceURL,
                    expectedSourceStamp: pendingBurnSourceStamp,
                    store: store
                )
                guard groupStagedItems.count == expectedDeliverableCount else {
                    throw NSError(
                        domain: "Biline.Batch",
                        code: 5,
                        userInfo: [NSLocalizedDescriptionKey: "交付物数量不完整（\(groupStagedItems.count)/\(expectedDeliverableCount)），已中止整组提交"]
                    )
                }
                try await TaskLifecycleGuards.verifyStagedDeliverablesOnDisk(
                    groupStagedItems, encodedVideo: encodedMovie
                )
                try verifyRunStillActive()
                let title = project.title
                let revision = currentRevision
                let requestedCleanup = recipe.willBurnVideo && recipe.sourceVideoAction == .trashOriginalAndKeepName
                let settledCost = billingTracker.settledUSD
                var savedReceipt: BatchDeliveryRecord?
                _ = try TaskLifecycleGuards.publishVerifiedGroup(
                    groupStagedItems,
                    rollbackBackupDir: batchStageDir.appendingPathComponent("rollback", isDirectory: true),
                    projectId: projectId,
                    expectedRevision: revision,
                    expectedSourceURL: pendingBurnSourceURL,
                    expectedSourceStamp: pendingBurnSourceStamp,
                    store: store
                ) { deliveries in
                    let receipt = BatchDeliveryRecord(
                        projectId: projectId, title: title, expectedRevision: revision,
                        sourceURL: pendingBurnSourceURL, sourceStamp: pendingBurnSourceStamp,
                        requestsCleanup: requestedCleanup, costUSD: settledCost, deliveries: deliveries
                    )
                    try store.registerBatchDelivery(receipt)
                    savedReceipt = receipt
                }
                guard let savedReceipt else { throw CocoaError(.fileWriteUnknown) }
                let completed = try await finalizeDelivery(
                    savedReceipt, itemId: itemId, runId: runId, recipe: recipe, store: store,
                    bin: bilineTrashDir, onTrashed: onOriginalVideoTrashed, checkpoint: lifecycleCheckpointHook
                )
                producedPaths = completed.outputPaths
            }

            // Clean up temporary audio chunks under Biline_Work/<projectId> so the user's folder stays tidy (SQLite cache stays intact)
            if recipe.autoCleanTempCache {
                Self.cleanupItemTempWorkDirectory(itemWorkDir)
            }

            let finalCost = billingTracker.settledUSD
            let itemPending = billingTracker.pendingCount
            if activeRunId == runId && itemPending > 0 {
                pendingReceiptCountByItemId[itemId] = itemPending
            }
            updateItemForRun(itemId, runId: runId) {
                $0.phase = .completed
                $0.progress = 1.0
                $0.actualCostUSD = finalCost
                $0.outputPaths = producedPaths
                let replacedHint = (recipe.willBurnVideo && recipe.sourceVideoAction == .trashOriginalAndKeepName) ? " · 原片已入回收站" : ""
                let pendingHint = itemPending > 0 ? " · 费用待核（\(itemPending) 笔待核回执）" : ""
                let status = !recipe.willExportFiles
                    ? "字幕已就绪（\(cues.count) 句）"
                    : (producedPaths.isEmpty ? "已完成" : "已完成 · \(producedPaths.count) 个输出\(replacedHint)")
                $0.statusDetail = status + pendingHint + screeningNote
            }
        } catch is CancellationError {
            let partialCost = billingTracker.settledUSD
            let itemPending = billingTracker.pendingCount
            if activeRunId == runId && itemPending > 0 {
                pendingReceiptCountByItemId[itemId] = itemPending
            }
            updateItemForRun(itemId, runId: runId) {
                $0.phase = .queued
                $0.actualCostUSD = partialCost
                $0.statusDetail = itemPending > 0 ? "已取消 · 含 \(itemPending) 笔费用待核" : "已取消"
            }
        } catch {
            let partialCost = billingTracker.settledUSD
            let itemPending = billingTracker.pendingCount
            if activeRunId == runId && itemPending > 0 {
                pendingReceiptCountByItemId[itemId] = itemPending
            }
            let pendingCount = max(itemPending, store.loadPendingBudgetReceipts().filter { $0.projectId == projectId }.count)
            let pendingNote = pendingCount > 0 ? "（另有 \(pendingCount) 笔待核回执）" : ""
            updateItemForRun(itemId, runId: runId) {
                $0.phase = .failed(error.localizedDescription + pendingNote)
                $0.actualCostUSD = partialCost
                $0.statusDetail = error.localizedDescription + pendingNote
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
