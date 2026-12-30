import Foundation

/// Single authoritative lifecycle guard layer shared across Studio, Single-Cue, Batch,
/// Translation, Editorial Polish, Delta Review, Gap Rescue, Delete/Trash, and Export paths.
///
/// Design invariants (`v0.2.4` Round 4):
/// 1. Every read-confirm-execute-write cycle binds a consistent `ManuscriptSnapshot`
///    (project ID, media path, cues, exact CAS revision, and unprotected target IDs).
/// 2. Any concurrency wait, confirmation sheet delay, or retry re-checks the live snapshot
///    against the bound revision and protection state; stale content is NEVER stamped with a newer revision.
/// 3. Cost authorizations bind chunking parameters, paid vs. cached cue sets, project, and revision;
///    a cue advertised as free ($0 cached) can NEVER silently become a paid network call.
/// 4. Export readiness is computed once and enforced identically by Primary Export, Save As, and Batch.
public enum TaskLifecycleGuards {

    /// One approved file, one manuscript revision. Gap fills advance the revision
    /// after each successful splice while retaining the original file stamp.
    public struct TranscriptionInput: Sendable {
        public let projectId: UUID
        public let revision: Double
        public let url: URL
        public let stamp: MediaStamp
        private let store: SQLiteStore

        public init(projectId: UUID, revision: Double?, url: URL, stamp: MediaStamp, store: SQLiteStore) throws {
            guard let revision else { throw SQLiteStore.ProjectWriteError.conflict }
            self.projectId = projectId
            self.revision = revision
            self.url = url
            self.stamp = stamp
            self.store = store
            try verify()
        }

        public func verify() throws {
            try Task.checkCancellation()
            try TaskLifecycleGuards.verifyPreBurnOrPublishSnapshot(
                projectId: projectId, expectedRevision: revision,
                expectedSourceURL: url, expectedSourceStamp: stamp, store: store
            )
        }

        func matches(project: BilineProject?, store: SQLiteStore?, source: URL) -> Bool {
            project?.id == projectId && self.store === store && source == url
        }
    }

    // MARK: - 1. Consistent Manuscript Snapshot Guard (P0-A & P0-B)

    public struct ManuscriptSnapshot: Sendable {
        public let project: BilineProject
        public let cues: [SubtitleCue]
        public let revision: Double
        public let mediaPath: String?

        public var projectId: UUID { project.id }

        public init(project: BilineProject, cues: [SubtitleCue], revision: Double) {
            self.project = project
            self.cues = cues
            self.revision = revision
            self.mediaPath = project.videoPath
        }

        public static func load(projectId: UUID, from store: SQLiteStore) throws -> ManuscriptSnapshot {
            let snap = try store.projectSnapshot(id: projectId)
            return ManuscriptSnapshot(project: snap.project, cues: snap.cues, revision: snap.revision)
        }

        /// Verifies that the live database still matches this snapshot's revision and that
        /// none of the authorized target cues have become locked or human-confirmed.
        public func verifyUnchanged(
            in store: SQLiteStore,
            targetCueIds: [UUID],
            alternateOnly: Bool = false
        ) throws {
            let live = try store.projectSnapshot(id: project.id)
            guard abs(live.revision - revision) < 1e-6 else {
                throw SQLiteStore.ProjectWriteError.conflict
            }
            if !alternateOnly && !targetCueIds.isEmpty {
                let byId = Dictionary(uniqueKeysWithValues: live.cues.map { ($0.id, $0) })
                for id in targetCueIds {
                    guard let liveCue = byId[id] else {
                        throw SQLiteStore.ProjectWriteError.conflict
                    }
                    if liveCue.isProtectedFromAutomatedOverwrite {
                        throw SQLiteStore.ProjectWriteError.conflict
                    }
                }
            }
        }
    }

    /// Re-verifies before any network attempt, retry, or bisect sub-chunk that the project still
    /// exists at `expectedRevision` and that none of `cueIds` were locked or human-confirmed by another window.
    public static func verifyTargetCuesStillWritable(
        in store: SQLiteStore,
        projectId: UUID,
        expectedRevision: Double?,
        cueIds: [UUID],
        alternateOnly: Bool = false
    ) throws {
        guard let expectedRevision else { return }
        let live = try store.projectSnapshot(id: projectId)
        guard abs(live.revision - expectedRevision) < 1e-6 else {
            throw SQLiteStore.ProjectWriteError.conflict
        }
        guard !alternateOnly && !cueIds.isEmpty else { return }
        let byId = Dictionary(uniqueKeysWithValues: live.cues.map { ($0.id, $0) })
        for id in cueIds {
            guard let liveCue = byId[id], !liveCue.isProtectedFromAutomatedOverwrite else {
                throw SQLiteStore.ProjectWriteError.conflict
            }
        }
    }

    // MARK: - 2. Authoritative Chinese Source Detection (Shared by Batch Quote & Execution)

    /// Single definition of whether a project's source cues are predominantly Chinese.
    /// When cues already exist on disk, ALWAYS inspect actual cue text rather than trusting
    /// `workflowMode == .monolingualDirect` (which can hold English text).
    public static func isPredominantlyChineseProject(_ project: BilineProject, cues: [SubtitleCue]) -> Bool {
        if !cues.isEmpty {
            return SimplifiedChineseConverter.isPredominantlyChinese(cues)
        }
        return project.workflowMode == .monolingualDirect
            || project.sourceLanguage.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("zh")
    }

    // MARK: Shared quote identity and per-operation accounting

    public static func textFingerprint(_ fields: [String]) -> String {
        TranslationPipeline.sha256Hex(fields.map { "\($0.utf8.count):\($0)" }.joined())
    }

    /// Check metadata separately from cueRevision. Updating just a project record does
    /// not update the row version, and our own checkpoint advances are not prompt edits.
    public static func sameTextProject(_ lhs: BilineProject, _ rhs: BilineProject) -> Bool {
        lhs.id == rhs.id && lhs.videoPath == rhs.videoPath && lhs.title == rhs.title &&
            lhs.videoSummary == rhs.videoSummary && lhs.targetLanguage == rhs.targetLanguage &&
            lhs.selectedGlossaryPackId == rhs.selectedGlossaryPackId &&
            lhs.activeProvider == rhs.activeProvider && lhs.activeModelId == rhs.activeModelId &&
            lhs.customStyle == rhs.customStyle && lhs.width == rhs.width && lhs.height == rhs.height
    }

    public static func selectedTerms(_ entries: [GlossaryEntry], pack: String, projectId: UUID?,
                                     availablePacks: [String]) -> [GlossaryEntry] {
        if pack == GlossaryPack.noPackId { return [] }
        let ids = pack.hasPrefix(GlossaryPack.multiPrefix)
            ? GlossaryPack.selectedPackIds(from: pack, allPackIds: availablePacks)
            : [pack]
        return entries.filter { entry in
            (pack == GlossaryPack.allPacksId || ids.contains(entry.packId)) &&
            (projectId == nil || entry.scope == .global || entry.projectId == projectId)
        }
    }

    public static func glossarySignature(_ entries: [GlossaryEntry]) -> String {
        textFingerprint(entries.flatMap { [$0.sourceTerm, $0.targetTerm, $0.policy.rawValue] })
    }

    public static func storedGlossarySignature(store: SQLiteStore, pack: String, projectId: UUID) -> String {
        if pack == GlossaryPack.noPackId { return glossarySignature([]) }
        let packs = pack.hasPrefix(GlossaryPack.multiPrefix) ? store.loadGlossaryPacks().map(\.id) : []
        return glossarySignature(selectedTerms(store.loadGlossaryEntries(), pack: pack,
                                               projectId: projectId, availablePacks: packs))
    }

    public final class TextBillingTracker: @unchecked Sendable {
        public init() {}
        private let lock = NSLock()
        private var _settledUSD: Double = 0
        private var _pendingCount: Int = 0
        private var pendingUSD = 0.0
        private var currentHold = 0.0

        // Attempts are sequential within an item. Unknown receipts keep their entire
        // reservation, whereas settled requests consume only their actual charge.
        public func authorize(_ estimate: Double, chunk: Int, ceiling: Double, priorStages: Double = 0) throws {
            lock.lock()
            defer { lock.unlock() }
            let committed = max(0, _settledUSD - priorStages) + pendingUSD
            guard estimate.isFinite, estimate >= 0, ceiling > 0, committed + estimate <= ceiling + 1e-9 else {
                throw TranslationError.cacheInvalidatedRequiresApproval(chunkIndex: chunk)
            }
            currentHold = estimate
        }

        public func addSettled(_ usd: Double) {
            guard usd.isFinite, usd > 0 else { return }
            lock.lock()
            _settledUSD += usd
            lock.unlock()
        }

        public func markPending() {
            lock.lock()
            _pendingCount += 1
            pendingUSD += currentHold
            lock.unlock()
        }

        public var settledUSD: Double {
            lock.lock()
            defer { lock.unlock() }
            return _settledUSD
        }

        public var pendingCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return _pendingCount
        }
    }


    // MARK: - 2B. Synchronous Pre-Confirmation Batch Paid Scope Authority (`#15` Option B + Free/No-Pending Exception)

    public enum BatchTextPaidStage: String, Equatable, Sendable {
        case none
        case direct
        case editorial
        case chineseTypo
    }

    public struct BatchPaidScopeSnapshot: Equatable, Sendable {
        public let projectId: UUID
        public let hadInitialCues: Bool
        public let initialRevision: Double
        public let stage: BatchTextPaidStage
        public let provider: TranslationProvider?
        public let modelId: String?
        public let confirmedEligibleCount: Int
        public let confirmedPaidCueFingerprints: [UUID: String]
        public let confirmedCachedCueFingerprints: [UUID: String]
        public let confirmedCostCeilingUSD: Double
        public let requestContext: String
        public let storedGlossarySignature: String
        public let sourcePath: String?
        public let sourceStamp: MediaStamp?

        public init(
            projectId: UUID,
            hadInitialCues: Bool,
            initialRevision: Double,
            stage: BatchTextPaidStage,
            provider: TranslationProvider?,
            modelId: String?,
            confirmedEligibleCount: Int,
            confirmedPaidCueFingerprints: [UUID: String],
            confirmedCachedCueFingerprints: [UUID: String],
            confirmedCostCeilingUSD: Double,
            requestContext: String = "",
            storedGlossarySignature: String = "",
            sourcePath: String? = nil,
            sourceStamp: MediaStamp? = nil
        ) {
            self.projectId = projectId
            self.hadInitialCues = hadInitialCues
            self.initialRevision = initialRevision
            self.stage = stage
            self.provider = provider
            self.modelId = modelId
            self.confirmedEligibleCount = confirmedEligibleCount
            self.confirmedPaidCueFingerprints = confirmedPaidCueFingerprints
            self.confirmedCachedCueFingerprints = confirmedCachedCueFingerprints
            self.confirmedCostCeilingUSD = confirmedCostCeilingUSD
            self.requestContext = requestContext
            self.storedGlossarySignature = storedGlossarySignature
            self.sourcePath = sourcePath
            self.sourceStamp = sourceStamp
        }

        public static func cueContentFingerprint(_ cue: SubtitleCue) -> String {
            TaskLifecycleGuards.cueContent(cue)
        }
    }

    /// Authoritative `#15` (Option B + Free/No-Pending Exception) enforcement shared by Direct Translation,
    /// Editorial Polish, and Chinese Typo Proofread in Batch execution.
    ///
    /// - Pure cache hits, all-locked cues, or zero-new-paid work with no pending-receipt conflict proceed freely ($0).
    /// - Whenever ANY live cue will trigger a paid API call (`!liveEstimate.quotedPaidCueIds.isEmpty`):
    ///   1. Stage, provider, and model must match confirmation.
    ///   2. Every live billable cue must have been explicitly authorized as PAID at confirmation time with identical content
    ///      (blocks equal-scale 1→1 / 2→2 replacement, shrinkage replacement, partial growth, locked-ID reuse, rewrite, and cache eviction).
    ///   3. Estimated paid cost ceiling must not exceed the confirmed ceiling.
    public static func verifyBatchPaidScope(
        confirmed: BatchPaidScopeSnapshot,
        liveStage: BatchTextPaidStage,
        liveProvider: TranslationProvider,
        liveModelId: String,
        liveCues: [SubtitleCue],
        liveEligibleIndices: [Int],
        liveEstimate: CostEstimate,
        liveContext: String = ""
    ) throws {
        // Free / zero-new-spend exception: all locked, all translated, or 100% cache hit -> proceed without re-prompt.
        guard !liveEligibleIndices.isEmpty, !liveEstimate.quotedPaidCueIds.isEmpty else { return }

        guard confirmed.hadInitialCues else {
            throw missingBatchApproval()
        }
        let oldCount = confirmed.confirmedEligibleCount
        let newCount = liveEligibleIndices.count
        let liveCueById = Dictionary(uniqueKeysWithValues: liveCues.map { ($0.id, $0) })

        if confirmed.stage != liveStage || confirmed.provider != liveProvider || confirmed.modelId != liveModelId {
            throw NSError(
                domain: "Biline.Batch",
                code: 15,
                userInfo: [NSLocalizedDescriptionKey: "排队期间计费阶段或模型已变化（原 \(oldCount) 句 → 现 \(newCount) 句），需重新确认报价后继续。"]
            )
        }

        var newlyUncachedCount = 0
        var unauthorizedNewCueCount = 0
        var rewrittenCueCount = 0
        for cid in liveEstimate.quotedPaidCueIds {
            guard let liveCue = liveCueById[cid] else {
                unauthorizedNewCueCount += 1
                continue
            }
            let liveFP = BatchPaidScopeSnapshot.cueContentFingerprint(liveCue)
            if let approvedFP = confirmed.confirmedPaidCueFingerprints[cid] {
                if approvedFP != liveFP {
                    rewrittenCueCount += 1
                }
            } else if confirmed.confirmedCachedCueFingerprints[cid] != nil {
                newlyUncachedCount += 1
            } else {
                unauthorizedNewCueCount += 1
            }
        }

        if newlyUncachedCount > 0 && unauthorizedNewCueCount == 0 && rewrittenCueCount == 0 {
            throw NSError(
                domain: "Biline.Batch",
                code: 15,
                userInfo: [NSLocalizedDescriptionKey: "排队期间原命中的免费缓存已失效（\(newlyUncachedCount) 句转为新增付费，原 \(oldCount) 句 → 现 \(newCount) 句），已暂停发送，请重新确认报价。"]
            )
        }
        if unauthorizedNewCueCount > 0 {
            throw NSError(
                domain: "Biline.Batch",
                code: 15,
                userInfo: [NSLocalizedDescriptionKey: "排队期间字幕轨或待付费范围已变更（原 \(oldCount) 句 → 现 \(newCount) 句，含 \(unauthorizedNewCueCount) 句未获准新付费目标），已暂停发送，请重新确认。"]
            )
        }
        if rewrittenCueCount > 0 {
            throw NSError(
                domain: "Biline.Batch",
                code: 15,
                userInfo: [NSLocalizedDescriptionKey: "排队期间已有 \(rewrittenCueCount) 句正文改写形成新的付费请求（原 \(oldCount) 句 → 现 \(newCount) 句），已暂停发送，请重新确认。"]
            )
        }
        if liveEstimate.estimatedCostUSD > confirmed.confirmedCostCeilingUSD + 1e-9 {
            throw NSError(
                domain: "Biline.Batch",
                code: 15,
                userInfo: [NSLocalizedDescriptionKey: String(
                    format: "排队期间预计费用上界升高（原 $%.4f → 现 $%.4f，原 %d 句 → 现 %d 句），已暂停发送，请重新确认。",
                    confirmed.confirmedCostCeilingUSD,
                    liveEstimate.estimatedCostUSD,
                    oldCount,
                    newCount
                )]
            )
        }
        if confirmed.requestContext != liveContext {
            throw NSError(domain: "Biline.Batch", code: 15, userInfo: [
                NSLocalizedDescriptionKey: "字幕上下文、样式或计费配置已变更，请重新确认报价。"
            ])
        }
    }

    /// Key a completed typo correction by the *result*, not by the pre-edit cache key.
    public static func proofreadStamp(scope: String, cue: SubtitleCue) -> String {
        TranslationPipeline.sha256Hex("\(scope)|\(cue.id)|\(cue.startMs)|\(cue.endMs)|\(cueContent(cue))")
    }

    private static func cueContent(_ cue: SubtitleCue) -> String {
        "\(cue.sourceText.utf8.count):\(cue.sourceText)\(cue.targetText.utf8.count):\(cue.targetText)"
    }

    public static func missingBatchApproval() -> NSError {
        NSError(domain: "Biline.Batch", code: 15, userInfo: [
            NSLocalizedDescriptionKey: "没有当前稿件的付费授权，请检查工程并重新确认报价。"
        ])
    }

    /// Authorizes a pre-approved `CostEstimate` against the current freshly computed `estimate`.
    /// Requires not only matching project, revision, model, chunking, and total cost cap,
    /// but ALSO that every newly billable cue (`current.quotedPaidCueIds`) was explicitly authorized
    /// as a paid cue in `approved.quotedPaidCueIds` — even if total estimated cost decreased (`R5 #09`).
    public static func authorizesPaidPreApproval(
        approved: CostEstimate,
        current: CostEstimate,
        projectId: UUID,
        cueRevision: Double?,
        preSplitEligibleIds: [UUID],
        postSplitEligibleIds: [UUID],
        expectedChunkSize: Int? = nil
    ) -> Bool {
        guard let fingerprint = approved.requestFingerprint, fingerprint == current.requestFingerprint else {
            return false
        }
        let projectMatches = approved.approvedProjectId == nil || approved.approvedProjectId == projectId
        let revisionMatches = approved.approvedCueRevision == nil || approved.approvedCueRevision == cueRevision
        let chunkSizeMatches: Bool = {
            guard let expectedChunkSize, let approvedChunk = approved.approvedChunkSize else { return true }
            return approvedChunk == expectedChunkSize
        }()
        let cueSetMatches: Bool = {
            if let srcIds = approved.approvedSourceCueIds {
                return srcIds == preSplitEligibleIds
            }
            if !approved.targetCueIds.isEmpty {
                return approved.targetCueIds == postSplitEligibleIds
            }
            return true
        }()
        let paidSubsetMatches: Bool = {
            let hasExplicitPaidOrCachedBinding = !approved.quotedPaidCueIds.isEmpty || !approved.quotedCachedCueIds.isEmpty
            guard hasExplicitPaidOrCachedBinding else { return true }
            let approvedPaidSet = Set(approved.quotedPaidCueIds)
            if Set(current.quotedPaidCueIds).isSubset(of: approvedPaidSet) {
                return true
            }
            // Split previews regenerate child IDs. Map paid slots by position only for
            // the identical ordered prompt and identical approved source selection.
            guard approved.approvedSourceCueIds == preSplitEligibleIds,
                  preSplitEligibleIds != postSplitEligibleIds,
                  approved.targetCueIds.count == current.targetCueIds.count else { return false }
            let currentPaid = Set(current.quotedPaidCueIds)
            return zip(approved.targetCueIds, current.targetCueIds).allSatisfy { old, live in
                !currentPaid.contains(live) || approvedPaidSet.contains(old)
            }
        }()
        return approved.estimatedCostUSD > 0
            && approved.provider == current.provider
            && approved.modelId == current.modelId
            && current.totalCues == approved.totalCues
            && current.estimatedCostUSD <= approved.estimatedCostUSD + 1e-9
            && projectMatches
            && revisionMatches
            && chunkSizeMatches
            && cueSetMatches
            && paidSubsetMatches
    }

    // MARK: - 3. Three Final Delivery Checkpoints & Export Readiness Authority (P0-D / R5)

    /// Checkpoint ① (Burn dequeue) & Checkpoint ② (Pre-publish):
    /// Verifies project existence (not deleted/trashed), exact cue revision, live persisted media binding,
    /// and unchanged source media identity (`F02` / `F11` / `F18`).
    @discardableResult
    public static func verifyPreBurnOrPublishSnapshot(
        projectId: UUID,
        expectedRevision: Double,
        expectedSourceURL: URL?,
        expectedSourceStamp: MediaStamp?,
        store: SQLiteStore
    ) throws -> ManuscriptSnapshot {
        let live = try ManuscriptSnapshot.load(projectId: projectId, from: store)
        guard live.revision == expectedRevision else {
            throw SQLiteStore.ProjectWriteError.conflict
        }
        if let expectedSourceURL {
            guard let livePath = live.project.videoPath, !livePath.isEmpty else {
                throw MediaPreflightError.sourceChanged
            }
            let liveCanon = URL(fileURLWithPath: livePath).resolvingSymlinksInPath().standardizedFileURL.path
            let expectedCanon = expectedSourceURL.resolvingSymlinksInPath().standardizedFileURL.path
            guard liveCanon == expectedCanon else {
                throw MediaPreflightError.sourceChanged
            }
            if let expectedSourceStamp {
                guard FileManager.default.fileExists(atPath: expectedSourceURL.path),
                      let liveStamp = try? MediaStamp(expectedSourceURL),
                      liveStamp == expectedSourceStamp else {
                    throw MediaPreflightError.sourceChanged
                }
            }
        }
        return live
    }

    /// No suspension between the post-inspection snapshot check and grouped publication.
    /// A second SQLite connection cannot replace the manuscript or its binding mid-commit.
    public static func publishVerifiedGroup(
        _ items: [ExportDestination.StagedItem],
        rollbackBackupDir: URL, projectId: UUID, expectedRevision: Double,
        expectedSourceURL: URL?, expectedSourceStamp: MediaStamp?, store: SQLiteStore,
        record: ([(url: URL, stamp: MediaStamp)]) throws -> Void = { _ in }
    ) throws -> [(url: URL, stamp: MediaStamp)] {
        try Task.checkCancellation()
        guard !items.isEmpty, items.allSatisfy({ $0.expectedStagedStamp != nil }) else {
            throw ExportDestination.ExportError.destinationChanged
        }
        guard expectedSourceURL == nil || expectedSourceStamp != nil else {
            throw MediaPreflightError.sourceChanged
        }
        return try ExportDestination.publishChecked(
            items, rollbackBackupDir: rollbackBackupDir, store: store,
            verify: {
                try Task.checkCancellation()
                try verifyPreBurnOrPublishSnapshot(
                    projectId: projectId, expectedRevision: expectedRevision,
                    expectedSourceURL: expectedSourceURL, expectedSourceStamp: expectedSourceStamp,
                    store: store
                )
            }, record: record
        )
    }

    /// Re-reads EVERY staged artifact from disk immediately before publication (`F14` / `F15` / `F19`):
    /// - Confirms file existence & unchanged `MediaStamp` vs capture time (catches silent swap with another valid video).
    /// - Re-parses actual on-disk subtitle bytes (catches emptied SRT/VTT/TXT or header-only ASS).
    /// - Inspects staged video via `MediaPreflight.inspect` (catches truncated/zeroed/unplayable video).
    public static func verifyStagedDeliverablesOnDisk(
        _ items: [ExportDestination.StagedItem], encodedVideo: BurnResult? = nil
    ) async throws {
        let fm = FileManager.default
        for item in items {
            try Task.checkCancellation()
            let name = item.destination.url.lastPathComponent
            guard fm.fileExists(atPath: item.stagedURL.path) else {
                throw ExportDestination.ExportError.stagedArtifactChanged(name)
            }
            if let expectedStamp = item.expectedStagedStamp {
                guard let liveStamp = try? MediaStamp(item.stagedURL),
                      liveStamp == expectedStamp else {
                    throw ExportDestination.ExportError.stagedArtifactChanged(name)
                }
            }
            let ext = item.destination.url.pathExtension.lowercased()
            if ext == "mp4" || ext == "mov" {
                let inspected: MediaInspection
                do {
                    inspected = try await MediaPreflight.inspect(item.stagedURL)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    try Task.checkCancellation()
                    throw ExportDestination.ExportError.stagedArtifactChanged(name)
                }
                try Task.checkCancellation()
                guard inspected.canBurn,
                      encodedVideo?.matches(inspected) != false,
                      inspected.videoIssue == nil,
                      inspected.width > 0,
                      inspected.height > 0,
                      inspected.fps > 0 else {
                    throw ExportDestination.ExportError.stagedArtifactChanged(name)
                }
            } else {
                guard let raw = try? Data(contentsOf: item.stagedURL),
                      !raw.isEmpty,
                      let text = String(data: raw, encoding: .utf8) else {
                    throw ExportDestination.ExportError.stagedArtifactChanged(name)
                }
                if let expected = item.expectedSubtitleText, raw != Data(expected.utf8) {
                    throw ExportDestination.ExportError.stagedArtifactChanged(name)
                }
                try verifyStagedSubtitleDeliverables([(ext, text)])
            }
            try Task.checkCancellation()
        }
    }

    // MARK: - 3B. Unified `#28` (Option A) Deliverable Track & Count Plan

    public struct ExportDeliverableDescriptor: Equatable, Sendable {
        public let fileName: String
        /// Physical style slot used by ASS/CoreText, independent of the project order in single-language mode.
        public let trackLabel: String
        /// The language and position selected in the project's style inspector.
        public let displayTrackLabel: String
        public let entryCount: Int

        public var summaryText: String {
            "\(fileName)（\(displayTrackLabel) · \(entryCount) 条）"
        }
    }

    /// A projection of a reviewed manuscript for one delivery. The original cues and
    /// settings are never modified. Backup-only text ignores the visual switches.
    public struct SubtitleDelivery: Sendable {
        public let cues: [SubtitleCue]
        public let trackLabel: String
        public let visibleLineCount: Int
        public let renderingPreset: SubtitleStylePreset
        public let mode: SubtitleExportMode
        public let followsVisibleTracks: Bool

        public var entryCount: Int { cues.count }

        /// A mono export keeps its original rendering style. Its UI still names
        /// the corresponding language track in the project's configured order.
        public var displayTrackLabel: String {
            guard followsVisibleTracks, !cues.isEmpty, mode != .bilingual else { return trackLabel }
            return "仅可见" + TaskLifecycleGuards.projectTrackName(
                source: mode == .sourceOnly, swapped: renderingPreset.swapTrackOrder
            )
        }

        public func descriptors(
            videoFileName: String?, formats: [SubtitleCodec.OutputFormat], subtitleBaseName: String
        ) -> [ExportDeliverableDescriptor] {
            var names = formats.map { $0.fileName(base: subtitleBaseName) }
            if let videoFileName { names.append(videoFileName) }
            return names.map {
                ExportDeliverableDescriptor(fileName: $0, trackLabel: trackLabel,
                                            displayTrackLabel: displayTrackLabel, entryCount: entryCount)
            }
        }
    }

    public static func projectTrackName(source: Bool, swapped: Bool) -> String {
        (source ? "原文" : "译文") + (source == swapped ? "上轨" : "下轨")
    }

    public static func resolveDelivery(
        cues: [SubtitleCue], preset: SubtitleStylePreset, mode: SubtitleExportMode,
        includesVideo: Bool, includeASS: Bool, mediaDurationSeconds: Double? = nil,
        mediaFPS: Double? = nil, media: MediaInspection? = nil
    ) -> SubtitleDelivery {
        let visual = includesVideo || includeASS
        var style = preset
        if !visual {
            style.chineseTop.enabled = true
            style.originalBottom.enabled = true
        }
        let window = SubtitleBurner.FrameWindow(media: media, duration: mediaDurationSeconds, fps: mediaFPS)
        let ordered = includesVideo ? cues.sorted {
            if $0.startMs != $1.startMs { return $0.startMs < $1.startMs }
            return $0.endMs < $1.endMs
        } : cues
        var hasTop = false
        var hasBottom = false
        var visibleLineCount = 0
        var coveredUntil = 0
        let kept = ordered.filter { cue in
            let lines = SubtitleCodec.resolveVisibleTracks(for: cue, preset: style, mode: mode)
            guard lines.isVisible, !visual || cue.endMs > cue.startMs else { return false }
            if includesVideo {
                // The burner draws a single active cue. A later overlapping cue can
                // appear only once earlier visible cues have finished.
                guard window.hasFrame(from: max(coveredUntil, cue.startMs), until: cue.endMs) else { return false }
                coveredUntil = cue.endMs
            }
            visibleLineCount += (lines.hasTop ? 1 : 0) + (lines.hasBottom ? 1 : 0)
            hasTop = hasTop || lines.hasTop
            hasBottom = hasBottom || lines.hasBottom
            return true
        }
        let sourceOnTop = mode == .bilingual && style.swapTrackOrder
        let top = sourceOnTop ? "原文" : "译文"
        let bottom = sourceOnTop ? "译文" : "原文"
        let label: String
        switch (hasTop, hasBottom) {
        case (true, true):
            label = visual ? "可见双轨（\(top)上/\(bottom)下）" : "独立纯文本（\(top)和\(bottom)）"
        case (true, false):
            label = visual ? "仅可见\(top)上轨" : "独立纯文本（仅\(top)）"
        case (false, true):
            label = visual ? "仅可见\(bottom)下轨" : "独立纯文本（仅\(bottom)）"
        case (false, false):
            label = visual ? "无可见轨" : "无有效文字"
        }
        return SubtitleDelivery(cues: kept, trackLabel: label, visibleLineCount: visibleLineCount,
                                renderingPreset: style, mode: mode, followsVisibleTracks: visual)
    }

    /// Computes the exact per-file track & entry plan under `#28` Option A:
    /// - Whenever video OR ASS is actually generated in this run, companion SRT/VTT/TXT strictly follow visible tracks.
    /// - Standalone plain-text export (no video, no ASS) follows explicit `mode` (preserving `#27` text backups).
    public static func describeExportDeliverables(
        includesVideo: Bool,
        videoFileName: String?,
        includeASS: Bool,
        includeSRT: Bool,
        includeVTT: Bool,
        includeTXT: Bool,
        subtitleBaseName: String,
        cues: [SubtitleCue],
        preset: SubtitleStylePreset,
        mode: SubtitleExportMode,
        mediaDurationSeconds: Double? = nil,
        mediaFPS: Double? = nil,
        media: MediaInspection? = nil
    ) -> [ExportDeliverableDescriptor] {
        let delivery = resolveDelivery(
            cues: cues, preset: preset, mode: mode, includesVideo: includesVideo, includeASS: includeASS,
            mediaDurationSeconds: mediaDurationSeconds, mediaFPS: mediaFPS, media: media
        )
        return delivery.descriptors(
            videoFileName: includesVideo ? videoFileName : nil,
            formats: SubtitleCodec.OutputFormat.selected(ass: includeASS, srt: includeSRT, vtt: includeVTT, txt: includeTXT),
            subtitleBaseName: subtitleBaseName
        )
    }

    /// Checkpoint ③ (Pre-source-move):
    /// Immediately before moving/trashing an original source video, re-verifies:
    /// 1. Project still exists and remains at `expectedRevision`.
    /// 2. Source video still exists at `expectedSourceURL` and matches `expectedSourceStamp`.
    /// 3. Every just-published deliverable still exists and matches its freshly captured `MediaStamp`.
    @discardableResult
    public static func verifyPreTrashSourceAndDeliveries(
        projectId: UUID,
        expectedRevision: Double,
        expectedSourceURL: URL,
        expectedSourceStamp: MediaStamp,
        expectedDeliveries: [(url: URL, stamp: MediaStamp)],
        store: SQLiteStore
    ) throws -> ManuscriptSnapshot {
        let live = try verifyPreBurnOrPublishSnapshot(
            projectId: projectId,
            expectedRevision: expectedRevision,
            expectedSourceURL: expectedSourceURL,
            expectedSourceStamp: expectedSourceStamp,
            store: store
        )
        guard !expectedDeliveries.isEmpty else {
            throw ExportDestination.ExportError.destinationChanged
        }
        for (url, expectedStamp) in expectedDeliveries {
            guard FileManager.default.fileExists(atPath: url.path),
                  let liveStamp = try? MediaStamp(url),
                  liveStamp == expectedStamp else {
                throw ExportDestination.ExportError.destinationChanged
            }
        }
        return live
    }

    /// Verifies that every staged subtitle deliverable actually contains renderable/exportable content
    /// (zero empty SRT/VTT/TXT files and zero header-only ASS files with 0 `Dialogue:` events).
    public static func verifyStagedSubtitleDeliverables(
        _ stagedFiles: [(ext: String, text: String)]
    ) throws {
        for (rawExt, text) in stagedFiles {
            let ext = rawExt.lowercased()
            if ext == "ass" || ext == "ssa" {
                let parsed = SubtitleCodec.parseASS(text)
                let dialogueCount = text.split(separator: "\n").filter { $0.hasPrefix("Dialogue:") }.count
                if parsed.cues.isEmpty || dialogueCount == 0 {
                    throw NSError(
                        domain: "Biline.Export",
                        code: 41,
                        userInfo: [NSLocalizedDescriptionKey: "暂存的 ASS 字幕文件不含任何可见 Dialogue 事件，已阻止交付空白字幕。"]
                    )
                }
            } else if ext == "srt" {
                let parsed = SubtitleCodec.parseSRT(text)
                if parsed.cues.isEmpty {
                    throw NSError(
                        domain: "Biline.Export",
                        code: 42,
                        userInfo: [NSLocalizedDescriptionKey: "暂存的 SRT 字幕文件为空，已阻止交付空白字幕。"]
                    )
                }
            } else if ext == "vtt" {
                let parsed = SubtitleCodec.parseVTT(text)
                if parsed.cues.isEmpty {
                    throw NSError(
                        domain: "Biline.Export",
                        code: 43,
                        userInfo: [NSLocalizedDescriptionKey: "暂存的 VTT 字幕文件为空，已阻止交付空白字幕。"]
                    )
                }
            } else {
                if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    throw NSError(
                        domain: "Biline.Export",
                        code: 44,
                        userInfo: [NSLocalizedDescriptionKey: "暂存的逐字稿内容为空，已阻止交付空白文件。"]
                    )
                }
            }
        }
    }

    public struct ExportPlanValidation: Equatable, Sendable {
        public let canExecute: Bool
        public let blockingReason: String?

        public init(canExecute: Bool, blockingReason: String? = nil) {
            self.canExecute = canExecute
            self.blockingReason = blockingReason
        }
    }

    /// Single authoritative readiness check shared by Primary Export, Save As, and Batch execution.
    public static func validateExportPlan(
        includesVideo: Bool,
        includesSubtitles: Bool,
        selectedSubtitleExtensions: [String],
        hasVideo: Bool,
        sourceAllowsBurn: Bool,
        hasSaveProblem: Bool,
        isBusy: Bool,
        hasDelivery: Bool,
        cues: [SubtitleCue],
        preset: SubtitleStylePreset,
        mode: SubtitleExportMode,
        mediaDurationSeconds: Double? = nil,
        mediaFPS: Double? = nil,
        media: MediaInspection? = nil
    ) -> ExportPlanValidation {
        if isBusy {
            return ExportPlanValidation(canExecute: false, blockingReason: "当前有任务正在执行，请稍候。")
        }
        if cues.isEmpty {
            return ExportPlanValidation(canExecute: false, blockingReason: "当前工程没有可导出的字幕。")
        }
        if !hasDelivery {
            return ExportPlanValidation(canExecute: false, blockingReason: "字幕排版预检尚未就绪，请稍候。")
        }
        if includesVideo {
            if hasSaveProblem {
                return ExportPlanValidation(canExecute: false, blockingReason: "当前工程存在未解决的版本冲突，请先另存草稿或重载后再烧录。")
            }
            if !hasVideo {
                return ExportPlanValidation(canExecute: false, blockingReason: "当前工程缺少本地源视频文件，无法烧录硬字幕。")
            }
            if !sourceAllowsBurn {
                return ExportPlanValidation(canExecute: false, blockingReason: "请先完成源片解码预检或确认 SDR 色域转换。")
            }
        }
        if includesSubtitles && selectedSubtitleExtensions.isEmpty {
            return ExportPlanValidation(canExecute: false, blockingReason: "请至少选择一种字幕导出格式（SRT / ASS / VTT / 逐字稿）。")
        }
        let includeASS = includesSubtitles && selectedSubtitleExtensions.contains { $0.lowercased() == "ass" }
        let delivery = resolveDelivery(
            cues: cues, preset: preset, mode: mode, includesVideo: includesVideo, includeASS: includeASS,
            mediaDurationSeconds: mediaDurationSeconds, mediaFPS: mediaFPS, media: media
        )
        guard !delivery.cues.isEmpty else {
            if includesVideo && cues.contains(where: {
                SubtitleCodec.resolveVisibleTracks(for: $0, preset: preset, mode: mode).isVisible
            }) {
                return ExportPlanValidation(canExecute: false, blockingReason: "没有字幕能落到视频输出帧，请检查字幕起止时间。")
            }
            return ExportPlanValidation(canExecute: false, blockingReason: delivery.followsVisibleTracks
                ? "当前轨道和导出模式下没有可见字幕，请检查轨道开关和字幕内容。"
                : "当前语言和标点设置下没有可导出的字幕文字。")
        }
        return ExportPlanValidation(canExecute: true, blockingReason: nil)
    }

    // MARK: - 4. Strict Non-Negative Integer Token Parsing (P0-C)

    /// Parses a strictly valid non-negative integer token count (rejects `NSNull`, booleans,
    /// missing keys, NaN/Inf, negative values, and non-integer floats).
    public static func strictNonNegativeInt(_ raw: Any?) -> Int? {
        guard let num = raw as? NSNumber else { return nil }
        if CFGetTypeID(num) == CFBooleanGetTypeID() { return nil }
        let d = num.doubleValue
        guard d.isFinite, d >= 0, d <= 1_000_000_000, d.rounded() == d else { return nil }
        return Int(d)
    }

    /// Parses a strictly valid finite non-negative Double (rejects `NSNull`, booleans, NaN/Inf, negatives).
    public static func strictNonNegativeDouble(_ raw: Any?) -> Double? {
        guard let num = raw as? NSNumber else { return nil }
        if CFGetTypeID(num) == CFBooleanGetTypeID() { return nil }
        let d = num.doubleValue
        guard d.isFinite, d >= 0 else { return nil }
        return d
    }
}
