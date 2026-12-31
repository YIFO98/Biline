import Foundation
import SwiftUI
import AppKit
import AVFoundation
import Combine
import BilineCore

enum SidebarSection: String, CaseIterable, Identifiable {
    case studio = "studio"
    case records = "records"
    case glossary = "glossary"
    case settings = "settings"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .studio: return "工作台"
        case .records: return "批量与记录"
        case .glossary: return "术语词库"
        case .settings: return "设置"
        }
    }

    var systemImage: String {
        switch self {
        case .studio: return "captions.bubble"
        case .records: return "square.stack.3d.up"
        case .glossary: return "book.closed"
        case .settings: return "gearshape"
        }
    }
}

enum SettingsPageTab: String, CaseIterable, Identifiable {
    case apiAndModels = "api_models"
    case billingAndCache = "billing_cache"
    case appearanceAndTools = "appearance_tools"
    case updatesAndAbout = "updates_about"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .apiAndModels: return "快速开始"
        case .billingAndCache: return "费用与缓存"
        case .appearanceAndTools: return "外观与工具链"
        case .updatesAndAbout: return "更新与关于"
        }
    }

    var systemImage: String {
        switch self {
        case .apiAndModels: return "sparkles.rectangle.stack"
        case .billingAndCache: return "gauge.with.dots.needle.33percent"
        case .appearanceAndTools: return "paintpalette"
        case .updatesAndAbout: return "arrow.triangle.2.circlepath.circle"
        }
    }
}

enum RecordsTab: String, CaseIterable, Identifiable {
    case batch = "批量流水线"
    case library = "历史记录"
    case trash = "回收站"
    case ledger = "费用与日志"

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .batch: return "square.stack.3d.up"
        case .library: return "clock.arrow.circlepath"
        case .trash: return "trash"
        case .ledger: return "receipt"
        }
    }
}

enum CueFilter: String, CaseIterable, Identifiable {
    case all = "全部"
    case untranslated = "未译"
    case polished = "已审校"
    case overlong = "超单行"
    case glossary = "术语"
    case issues = "待处理"

    var id: String { rawValue }
}

enum CueIssueCategory: String, CaseIterable, Identifiable {
    case all = "全部"
    case widthOverflow = "真实越界"
    case needsReview = "待复审"
    case tooShort = "短时长"
    case overlap = "时间重叠"
    case charLength = "字数提醒"
    case highCPS = "阅读过快"
    case suspectedHallucination = "疑似幻觉"

    var id: String { rawValue }
}

enum EditorialScopeMode: String, CaseIterable, Identifiable {
    case translatedOnly = "全部已译句"
    case selectedCues = "当前已选句"
    case customRange = "指定片段"
    case allCues = "全片字幕"

    var id: String { rawValue }
}

enum TranslateScopeMode: String, CaseIterable, Identifiable {
    case untranslatedOnly = "仅译未翻译句"
    case selectedCues = "当前已选句"
    case customRange = "指定片段"
    case allCues = "全片翻译"

    var id: String { rawValue }
}

struct PendingCostGate: Identifiable {
    let id = UUID()
    let title: String
    let estimate: CostEstimate
    let onConfirm: () -> Void
}

enum LiveTaskKind: String {
    case transcribe = "语音转写"
    case translate = "双语翻译"
    case editorial = "智能审校"
    case burn = "硬字幕烧录"

    var systemImage: String {
        switch self {
        case .transcribe: return "waveform.badge.mic"
        case .translate: return "sparkles"
        case .editorial: return "wand.and.stars"
        case .burn: return "film.stack"
        }
    }
}

enum LiveTaskPhase: Equatable {
    case running
    case paused
    case failed
    case completed
}

struct LiveTaskBanner: Equatable {
    var kind: LiveTaskKind
    var phase: LiveTaskPhase
    var title: String
    var subtitle: String
    var errorReason: String? = nil
    var progress: Double = 0
    var completedCount: Int = 0
    var totalCount: Int = 0
    var actualCostUSD: Double = 0
    var savedByCacheUSD: Double = 0
    var startedAt: Date = Date()
    var latestCueId: UUID? = nil
    var latestRangeLabel: String = ""
    var canResume: Bool = false
}

extension Notification.Name {
    static let bilineProjectsChanged = Notification.Name("com.dyifoo.biline.sync.projectsChanged")
    static let bilineGlossaryChanged = Notification.Name("com.dyifoo.biline.sync.glossaryChanged")
    static let bilineSettingsChanged = Notification.Name("com.dyifoo.biline.sync.settingsChanged")
    static let bilineAppearanceChanged = Notification.Name("com.dyifoo.biline.sync.appearanceChanged")
    static let bilineJobsChanged = Notification.Name("com.dyifoo.biline.sync.jobsChanged")
    static let bilineStylePresetsChanged = Notification.Name("com.dyifoo.biline.sync.stylePresetsChanged")
    static let bilineTrashChanged = Notification.Name("com.dyifoo.biline.sync.trashChanged")
}

// Tokens share exactly the lifetime of the window state. The owner is only
// populated on the main actor. No asynchronous callback retains this object.
private final class WorkspaceObservations {
    var notifications: [NSObjectProtocol] = []
    var player: AVPlayer?
    var timeObserver: Any?

    deinit {
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        for token in notifications { NotificationCenter.default.removeObserver(token) }
    }
}

/// Progress updates are synchronous on the worker and UI updates are asynchronous.
/// Record committed IDs before dispatching UI work so an immediate 429 cannot outrun the banner.
private final class RemainingSelection: @unchecked Sendable {
    private let ids: [UUID]
    private let lock = NSLock()
    private var completed = 0
    private var lastRevision: Double?

    init(cues: [SubtitleCue], indices: [Int]?, revision: Double?) {
        lastRevision = revision
        ids = (indices ?? Array(cues.indices)).filter { cues.indices.contains($0) }.map { cues[$0].id }
    }

    func record(completed count: Int, revision: Double?) {
        lock.lock()
        defer { lock.unlock() }
        guard count >= completed, let revision else { return }
        completed = min(count, ids.count)
        lastRevision = revision
    }

    var revision: Double? {
        lock.lock()
        defer { lock.unlock() }
        return lastRevision
    }

    func remaining(in cues: [SubtitleCue]) -> [Int] {
        lock.lock()
        let offset = completed
        lock.unlock()
        let remaining = Set(ids.dropFirst(offset))
        return cues.indices.filter { remaining.contains(cues[$0].id) }
    }

    func remainingIDs() -> [UUID] {
        lock.lock()
        let offset = completed
        lock.unlock()
        return Array(ids.dropFirst(offset))
    }
}

@MainActor
final class AppState: ObservableObject {
    let windowInstanceId = UUID()
    let store: SQLiteStore
    let keyStore: APIKeyStore
    let translationPipeline: TranslationPipeline
    let editorialPipeline: EditorialPolishPipeline
    let introAudition = IntroAudition()
    let styleImages = StyleImageCache()
    let studioFocus = StudioFocus()
    private var adjustingStyle: (project: UUID, initial: SubtitleStylePreset)?
    private let observations = WorkspaceObservations()

    struct NavigationLocation: Equatable {
        var section: SidebarSection
        var recordsTab: RecordsTab?
        var settingsTab: SettingsPageTab?
        var openedBatchGroupKey: String?
    }

    private var navBackStack: [NavigationLocation] = []
    private var navForwardStack: [NavigationLocation] = []
    private var isApplyingNavHistory: Bool = false

    @Published var selectedSection: SidebarSection = .studio {
        willSet { recordNavigationChange { loc in loc.section = newValue } }
    }
    @Published var selectedRecordsTab: RecordsTab = .batch {
        willSet { recordNavigationChange { loc in loc.recordsTab = newValue } }
    }
    @Published var selectedSettingsTab: SettingsPageTab = .apiAndModels {
        willSet { recordNavigationChange { loc in loc.settingsTab = newValue } }
    }
    @Published var openedBatchGroupKey: String? = nil {
        willSet { recordNavigationChange { loc in loc.openedBatchGroupKey = newValue } }
    }

    var canNavigateBack: Bool { !navBackStack.isEmpty }
    var canNavigateForward: Bool { !navForwardStack.isEmpty }

    private func normalizedLocation(
        section: SidebarSection,
        recordsTab: RecordsTab,
        settingsTab: SettingsPageTab,
        openedBatchGroupKey: String?
    ) -> NavigationLocation {
        switch section {
        case .studio, .glossary:
            return NavigationLocation(section: section, recordsTab: nil, settingsTab: nil, openedBatchGroupKey: nil)
        case .records:
            return NavigationLocation(
                section: .records,
                recordsTab: recordsTab,
                settingsTab: nil,
                openedBatchGroupKey: recordsTab == .library ? openedBatchGroupKey : nil
            )
        case .settings:
            return NavigationLocation(section: .settings, recordsTab: nil, settingsTab: settingsTab, openedBatchGroupKey: nil)
        }
    }

    private var currentNavigationLocation: NavigationLocation {
        normalizedLocation(
            section: selectedSection,
            recordsTab: selectedRecordsTab,
            settingsTab: selectedSettingsTab,
            openedBatchGroupKey: openedBatchGroupKey
        )
    }

    private func recordNavigationChange(_ mutateNext: (inout (section: SidebarSection, recordsTab: RecordsTab, settingsTab: SettingsPageTab, openedBatchGroupKey: String?)) -> Void) {
        guard !isApplyingNavHistory else { return }
        let before = currentNavigationLocation
        var raw: (section: SidebarSection, recordsTab: RecordsTab, settingsTab: SettingsPageTab, openedBatchGroupKey: String?) = (
            selectedSection, selectedRecordsTab, selectedSettingsTab, openedBatchGroupKey
        )
        mutateNext(&raw)
        let after = normalizedLocation(
            section: raw.section,
            recordsTab: raw.recordsTab,
            settingsTab: raw.settingsTab,
            openedBatchGroupKey: raw.openedBatchGroupKey
        )
        guard before != after else { return }
        if navBackStack.last != before {
            navBackStack.append(before)
            if navBackStack.count > 40 {
                navBackStack.removeFirst(navBackStack.count - 40)
            }
        }
        navForwardStack.removeAll()
    }

    private func applyNavigationLocation(_ loc: NavigationLocation) {
        isApplyingNavHistory = true
        defer { isApplyingNavHistory = false }
        selectedSection = loc.section
        if let rt = loc.recordsTab { selectedRecordsTab = rt }
        if let st = loc.settingsTab { selectedSettingsTab = st }
        if loc.section == .records && loc.recordsTab == .library {
            openedBatchGroupKey = loc.openedBatchGroupKey
        } else {
            openedBatchGroupKey = nil
        }
    }

    @discardableResult
    func navigateBack() -> Bool {
        if selectedSection == .records && selectedRecordsTab == .library && openedBatchGroupKey != nil {
            let current = currentNavigationLocation
            if navForwardStack.last != current { navForwardStack.append(current) }
            if let last = navBackStack.last, last.section == .records, last.recordsTab == .library, last.openedBatchGroupKey == nil {
                navBackStack.removeLast()
            }
            isApplyingNavHistory = true
            openedBatchGroupKey = nil
            isApplyingNavHistory = false
            return true
        }
        guard let target = navBackStack.popLast() else { return false }
        let current = currentNavigationLocation
        if navForwardStack.last != current {
            navForwardStack.append(current)
            if navForwardStack.count > 40 { navForwardStack.removeFirst(navForwardStack.count - 40) }
        }
        applyNavigationLocation(target)
        return true
    }

    @discardableResult
    func navigateForward() -> Bool {
        guard let target = navForwardStack.popLast() else { return false }
        let current = currentNavigationLocation
        if navBackStack.last != current {
            navBackStack.append(current)
            if navBackStack.count > 40 { navBackStack.removeFirst(navBackStack.count - 40) }
        }
        applyNavigationLocation(target)
        return true
    }
    @Published var settings: AppSettings
    @Published var projects: [BilineProject] = []
    @Published var trashItems: [BilineTrashItem] = []
    @Published var activeProject: BilineProject?
    @Published var cues: [SubtitleCue] = []
    @Published var selectedCueId: UUID? {
        didSet {
            guard oldValue != selectedCueId else { return }
            if let editingId = activeEditingCueId, editingId != selectedCueId {
                commitInlineCueEdit(id: editingId, clearPins: true)
            } else if activeEditingCueId == nil && !pinnedFilterCueIds.isEmpty {
                pinnedFilterCueIds.removeAll()
            }
        }
    }
    @Published var cueFilter: CueFilter = .all {
        didSet {
            guard oldValue != cueFilter else { return }
            commitInlineCueEdit(clearPins: true)
            pinnedFilterCueIds.removeAll()
        }
    }
    @Published var selectedIssueCategory: CueIssueCategory = .all {
        didSet {
            guard oldValue != selectedIssueCategory else { return }
            commitInlineCueEdit(clearPins: true)
            pinnedFilterCueIds.removeAll()
        }
    }
    @Published var searchText: String = "" {
        didSet {
            guard oldValue != searchText else { return }
            commitInlineCueEdit(clearPins: true)
            pinnedFilterCueIds.removeAll()
        }
    }
    @Published var qcSummary = QCSummary()

    // P0-3 Stable-ID Inline Editing Pin & Snapshot State
    @Published var activeEditingCueId: UUID? = nil
    @Published var newCueFocusId: UUID?
    @Published var pinnedFilterCueIds: Set<UUID> = []
    private var inlineEditSnapshots: [UUID: SubtitleCue] = [:]
    private var cancellingInlineCueIds: Set<UUID> = []

    // P0-1 / P0-2 Suspected Speech Gap Detection, Residual Sub-Windows, Audition & Task Safety State
    @Published var showGapRescueSheet: Bool = false
    @Published var suspectedGaps: [SuspectedSpeechGap] = []
    @Published var isScanningGaps: Bool = false
    @Published var completedWorkspaceCheck: WorkspaceCheckID?
    @Published var gapAuditionEndMs: Int? = nil
    private var cancelledJobIds: Set<UUID> = []
    private var pendingProjectSwitchFence: UUID? = nil
    let audioProfile = WorkspaceAudioProfile()
    var gapScanID = UUID()

    // P0-2 Smart Fragment Merge State
    @Published var showSmartMergeSheet: Bool = false
    @Published var smartMergeProposals: [SmartMergeProposal] = []

    @Published var glossaryPacks: [GlossaryPack] = [GlossaryPack.defaultPack]
    @Published var selectedGlossaryPackIdInEditor: String = GlossaryPack.defaultPack.id
    @Published var glossary: [GlossaryEntry] = []
    @Published var stylePresets: [SubtitleStylePreset] = SubtitleStylePreset.builtInPresets
    @Published var styleUndoStack: [SubtitleStylePreset] = []
    @Published var styleRedoStack: [SubtitleStylePreset] = []
    @Published var styleSessionBaseline: SubtitleStylePreset? = nil
    private var styleHistoryProjectId: UUID? = nil
    private var lastColorWheelPushAt: Date? = nil
    @Published var jobs: [TaskJob] = []
    @Published var usageRecords: [UsageRecord] = []
    @Published var logs: [RunLogEntry] = []
    @Published var cacheStats: (translationChunks: Int, asrChunks: Int) = (0, 0)

    // Multi-select cues for segment translation / re-translation
    @Published var isMultiSelectMode: Bool = false
    @Published var selectedCueIds: Set<UUID> = []

    // Media Player & Waveform (Clean AVPlayerLayer + Real Volume & Scrubbing)
    let player = AVPlayer()
    @Published var isPlaying: Bool = false
    #if BILINE_OFFLINE_TESTS
    @Published var isMuted: Bool = true
    #else
    @Published var isMuted: Bool = false
    #endif
    @Published var volume: Float = 0.85
    @Published var autoFollowPlayhead: Bool = true
    @Published var loopActiveCue: Bool = false
    @Published var currentTimeMs: Int = 0
    @Published var mediaDurationMs: Int = 18_000
    @Published var playbackRate: Float = 1.0
    @Published var waveform: WaveformData?
    @Published private(set) var inspection: MediaInspection?
    @Published private(set) var inspectionError: String?
    private var inspectionTask: Task<Void,Never>?

    func inspectSource() {
        inspectionTask?.cancel()
        inspection = nil
        inspectionError = nil
        guard let project = activeProject, let path = project.videoPath else { return }
        let url = URL(fileURLWithPath:path)
        inspectionTask = Task { [weak self] in
            do {
                let report = try await MediaPreflight.inspect(url)
                guard !Task.isCancelled, self?.activeProject?.id == project.id else { return }
                self?.inspection = report
            } catch {
                guard !Task.isCancelled, self?.activeProject?.id == project.id else { return }
                self?.inspectionError = "无法读取源片。可重新预检或仅导出字幕。"
            }
        }
    }
    @Published var showSafeZone: Bool = false
    @Published var showCinemaPreview: Bool = false
    @Published var previewBackdrop: String = "video" // video | dark | bright | golden

    // DaVinci Resolve-style Timeline Sync Signals
    @Published var magneticSnapEnabled: Bool = true
    @Published var timelineZoomStepNonce: Int = 0
    @Published var timelineZoomStepFactor: Double = 1.0
    @Published var timelineZoomFitNonce: Int = 0

    // Unified Workspace Drawers, Modals & Model Discovery
    @Published var showImportSheet: Bool = false
    @Published var showTranscribeSheet: Bool = false
    @Published var showTranslateSheet: Bool = false
    @Published var studioTranslationInitialMode: StudioTranslationMode = .translateAndPolish
    @Published var translateSheetInitialScope: TranslateScopeMode = .untranslatedOnly
    @Published var translateSheetForceRetranslate: Bool = false
    @Published var showExportSheet: Bool = false
    @Published var prefersCaptionExport = false
    func exportWindowCaptions() {
        prefersCaptionExport = true
        showExportSheet = true
    }
    @Published var editLayout = EditLayout()
    @Published var inspectorTab: StyleInspectorTab = .chinese
    @Published var showStyleInspector: Bool = false

    func toggleSubtitleIndex() {
        if let window = workspaceHost?.window { studioFocus.resign(in: window) }
        selectedSection = .studio
        editLayout.indexVisible.toggle()
    }

    @Published var showSettingsSheet: Bool = false

    func openSettings(tab: SettingsPageTab? = nil) {
        if let window = workspaceHost?.window { studioFocus.resign(in: window) }
        if let tab { selectedSettingsTab = tab }
        selectedSection = .settings
        showSettingsSheet = false
    }
    @Published var pendingCostGate: PendingCostGate?
    @Published var toastMessage: String?
    @Published var isBusy: Bool = false
    @Published var busyLabel: String = ""
    @Published var busyProgress: Double = 0
    @Published var liveTask: LiveTaskBanner? = nil
    @Published var autoFollowTaskProgress: Bool = true
    @Published var scrollRequestCueId: UUID? = nil
    @Published var dismissedNoticeForProjectId: UUID?
    @Published var isDiscoveringModels: Bool = false
    @Published var modelDiscoveryStatus: String? = nil

    private var runningTaskHandle: Task<Void, Never>? = nil
    private var lastResumeAction: (() -> Void)? = nil

    // Local environment diagnostics & Whisper model downloader
    @Published var hasWhisperCLI: Bool = false
    @Published var discoveredWhisperModels: [URL] = []
    @Published var downloadingWhisperModelId: String? = nil
    @Published var whisperDownloadProgress: Double = 0
    @Published var whisperDownloadStatus: String? = nil
    private var whisperDownloadTask: Task<Void, Never>? = nil
    @Published var hasYtdlp: Bool = false
    @Published var hasFFmpeg: Bool = false
    @Published var ffmpegHasLibass: Bool = false

    // MARK: Chinese / Monolingual Direct Mode & Whisper Model Management

    var isChineseDirectMode: Bool {
        activeProject?.workflowMode == .monolingualDirect
    }

    func setWorkflowMode(_ mode: ProjectWorkflowMode) {
        guard var project = activeProject, saveProblem == nil else { return }
        guard project.workflowMode != mode else { return }
        project.workflowMode = mode
        if mode == .monolingualDirect {
            if !cues.isEmpty {
                let norm = SimplifiedChineseConverter.prepareCuesForChineseDirect(
                    cues,
                    convertTraditionalToSimplified: settings.autoConvertTraditionalToSimplified
                )
                cues = norm.cues
            }
            project.customStyle = SimplifiedChineseConverter.singleTrackChineseStyle(
                from: project.customStyle,
                isVertical: project.height > project.width
            )
            project.plan[.translate] = .skipped(reason: "中文原语直出，已跳过翻译")
        } else {
            project.customStyle.originalBottom.enabled = true
            if project.plan[.translate].isSkipped {
                project.plan[.translate] = .pending
            }
        }
        activeProject = project
        styleImages.reset()
        _ = persistActiveProject()
        showToast(mode == .monolingualDirect ? "已切至中文直出，跳过翻译" : "已切回双语模式")
    }

    func downloadWhisperModel(_ option: WhisperModelOption) {
        guard downloadingWhisperModelId == nil else { return }
        downloadingWhisperModelId = option.id
        whisperDownloadProgress = 0.01
        whisperDownloadStatus = "正在连接官方模型源下载 \(option.displayName)…"
        whisperDownloadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let destURL = try await WhisperModelManager.downloadModel(option) { [weak self] pct, written, total in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.whisperDownloadProgress = pct
                        let mbDone = Double(written) / 1_048_576.0
                        let mbAll = Double(max(1, total)) / 1_048_576.0
                        self.whisperDownloadStatus = String(format: "正在下载 %@：%.0f / %.0f MB (%.0f%%)", option.fileName, mbDone, mbAll, pct * 100)
                    }
                }
                self.downloadingWhisperModelId = nil
                self.whisperDownloadProgress = 1.0
                self.whisperDownloadStatus = nil
                self.whisperDownloadTask = nil
                await self.refreshDiagnostics()
                self.showToast("已下载本地 Whisper 模型：\(destURL.lastPathComponent)")
                self.log(.success, tag: "MODEL", "已下载本地 Whisper 模型：\(destURL.lastPathComponent)")
            } catch {
                self.downloadingWhisperModelId = nil
                self.whisperDownloadProgress = 0
                self.whisperDownloadStatus = nil
                self.whisperDownloadTask = nil
                if !(error is CancellationError) {
                    self.showToast(error.localizedDescription)
                }
            }
        }
    }

    func cancelWhisperModelDownload() {
        whisperDownloadTask?.cancel()
        whisperDownloadTask = nil
        downloadingWhisperModelId = nil
        whisperDownloadProgress = 0
        whisperDownloadStatus = nil
        showToast("已取消模型下载")
    }

    func trashWhisperModel(at url: URL) {
        do {
            if try WhisperModelManager.trashInstalledModel(at: url) {
                Task { await refreshDiagnostics() }
                showToast("已将模型 \(url.lastPathComponent) 移入废纸篓")
            }
        } catch {
            showToast("移除模型失败：\(error.localizedDescription)")
        }
    }

    func workDirForBatchProject(_ project: BilineProject) -> URL {
        #if BILINE_OFFLINE_TESTS
        return defaultWorkRoot.appendingPathComponent(project.id.uuidString, isDirectory: true)
        #else
        if settings.workspaceStorageMode == .alongsideSourceVideo,
           let alongside = alongsideWorkRoot(for: project) {
            return alongside.appendingPathComponent(project.id.uuidString, isDirectory: true)
        }
        return workRoot.appendingPathComponent(project.id.uuidString, isDirectory: true)
        #endif
    }

    func startBatchPipelineRun(on batchStore: BatchPipelineStore? = nil, approval: BatchPipelineStore.BatchApproval? = nil) {
        let targetBatch = batchStore ?? .shared
        let storeRef = self.store
        let keyStoreRef = self.keyStore
        let transportRef = self.transport
        let settingsSnap = self.settings
        let presetsSnap = self.stylePresets
        let glossarySnap = self.glossary
        let workResolver: @Sendable (BilineProject) -> URL = { project in
            #if BILINE_OFFLINE_TESTS
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("BilineBatchWork-\(project.id.uuidString)", isDirectory: true)
            #else
            if settingsSnap.workspaceStorageMode == .alongsideSourceVideo,
               let rawPath = project.videoPath ?? project.sourceSubtitlePath, !rawPath.isEmpty {
                let parent = URL(fileURLWithPath: rawPath).deletingLastPathComponent()
                if FileManager.default.fileExists(atPath: parent.path) {
                    return parent
                        .appendingPathComponent("Biline_Work", isDirectory: true)
                        .appendingPathComponent(project.id.uuidString, isDirectory: true)
                }
            }
            if settingsSnap.workspaceStorageMode == .customFolder {
                let custom = settingsSnap.workspaceRootPath.trimmingCharacters(in: .whitespacesAndNewlines)
                if !custom.isEmpty {
                    let expanded = (custom as NSString).expandingTildeInPath
                    return URL(fileURLWithPath: expanded, isDirectory: true)
                        .appendingPathComponent("Biline_Work", isDirectory: true)
                        .appendingPathComponent(project.id.uuidString, isDirectory: true)
                }
            }
            let appSup = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            return appSup
                .appendingPathComponent("Biline/Work", isDirectory: true)
                .appendingPathComponent(project.id.uuidString, isDirectory: true)
            #endif
        }
        let trashRootSnap = self.bilineTrashRoot
        targetBatch.startBatch(
            settings: settingsSnap,
            stylePresets: presetsSnap,
            glossary: glossarySnap,
            store: storeRef,
            keyStore: keyStoreRef,
            transport: transportRef,
            approval: approval,
            workRootResolver: workResolver,
            bilineTrashDir: trashRootSnap,
            onOriginalVideoTrashed: { [weak self] title, originalPath, trashedPath, bytes in
                self?.recordReplacedOriginalInTrash(
                    title: title,
                    originalPath: originalPath,
                    trashedPath: trashedPath,
                    byteSize: bytes
                )
            }
        ) { [weak self] in
            guard let self else { return }
            self.projects = self.store.loadProjects()
            self.trashItems = self.store.loadTrashItems()
            self.usageRecords = self.store.loadUsageRecords()
            self.cacheStats = self.store.cacheCounts()
            self.broadcastSync(.bilineProjectsChanged)
            self.broadcastSync(.bilineTrashChanged)
            self.broadcastSync(.bilineJobsChanged)
        }
    }

    private var waveformTask: Task<Void, Never>?
    private(set) var cueRevision: Double?
    private var lastStoredProject: BilineProject?
    private var lastStoredCues: [SubtitleCue] = []
    @Published private(set) var saveProblem: DraftProblem?
    var isTemporarySession: Bool { store.isTemporarySession }
    var hasUnsavedDraft: Bool {
        guard let p = activeProject, let prior = lastStoredProject, prior.id == p.id else { return false }
        var normalized = p
        normalized.updatedAt = prior.updatedAt
        return normalized != prior || cues != lastStoredCues
    }

    private func markStored() {
        completedWorkspaceCheck = nil
        if !showSmartMergeSheet { smartMergeProposals = [] }
        if !showGapRescueSheet { suspectedGaps = [] }
        lastStoredProject = activeProject
        lastStoredCues = cues
        saveProblem = nil
    }

    private func noteSaveProblem(_ error: Error) {
        if let issue = error as? SQLiteStore.ProjectWriteError {
            switch issue {
            case .conflict: saveProblem = .newer
            case .deleted: saveProblem = .deleted
            }
        } else {
            saveProblem = .unavailable
        }
    }

    @discardableResult
    func saveDraftAsCopy(title: String) -> Bool {
        guard let draft = activeProject, !isBusy else { return false }
        do {
            let copy = try store.saveDraftCopy(draft, cues: cues, glossary: glossary, title: title)
            projects = store.loadProjects()
            glossary = store.loadGlossaryEntries()
            guard loadLatestProject(id: copy.id) else { return false }
            broadcastSync(.bilineProjectsChanged)
            broadcastSync(.bilineGlossaryChanged)
            showToast(isTemporarySession ? "副本只在本次会话有效，请导出字幕。" : "已另存副本，原工程未改动。")
            return true
        } catch {
            showToast("另存失败。本窗草稿仍在，请更换名称或先导出字幕。")
            return false
        }
    }

    @discardableResult
    func reloadAfterConflict(discardLocalEdits: Bool = false) -> Bool {
        guard let id = activeProject?.id, !isBusy, !hasUnsavedDraft || discardLocalEdits else { return false }
        return loadLatestProject(id: id)
    }

    private var activeJobId: UUID?
    private(set) var burnEncoder: BurnEncodingSession?
    private var queuedBurn: (owner: UUID, start: @MainActor () -> Void)?
    private var scheduledBurn: UUID?
    private static var runningProjects = Set<UUID>()
    weak var workspaceHost: NSView?

    private func beginJob(_ projectId: UUID, jobId: UUID) -> Bool {
        guard !Task.isCancelled, !isBusy, activeProject?.id == projectId, saveProblem == nil else { return false }
        guard let cueRevision, store.cueRevision(for: projectId) == cueRevision else {
            saveProblem = .newer
            showToast("工程已更新，任务未开始。请保留副本或重载。")
            return false
        }
        guard Self.runningProjects.insert(projectId).inserted else {
            showToast("另一窗口正在处理此工程。请等任务结束再试。")
            return false
        }
        activeJobId = jobId
        return true
    }

    private func endJob(_ projectId: UUID) {
        Self.runningProjects.remove(projectId)
        activeJobId = nil
        setBusy(false)
    }

    private func resetClosedProject() {
        adjustingStyle = nil
        styleImages.reset()
        waveformTask?.cancel()
        player.pause()
        player.replaceCurrentItem(with: nil)
        activeProject = nil
        inspectSource()
        lastStoredProject = nil
        lastStoredCues = []
        saveProblem = nil
        cueRevision = nil
        currentTimeMs = 0
        waveform = nil
        cues = []
        qcSummary = QCSummary()
        selectedCueId = nil
        selectedCueIds.removeAll()
        activeEditingCueId = nil
        pinnedFilterCueIds.removeAll()
        inlineEditSnapshots.removeAll()
        newCueFocusId = nil
        loopActiveCue = false
        suspectedGaps = []
        smartMergeProposals = []
        stopWorkspaceChecks()
        gapAuditionEndMs = nil
        showGapRescueSheet = false
        showSmartMergeSheet = false
        selectedIssueCategory = .all
        liveTask = nil
        lastResumeAction = nil
        pendingCostGate = nil
        showCinemaPreview = false
    }

    private let transport: HTTPTransport
    #if BILINE_OFFLINE_TESTS
    let defaultWorkRoot = FileManager.default.temporaryDirectory.appendingPathComponent("BilineWindow-\(UUID())/Work")
    var workRoot: URL { defaultWorkRoot }
    #else
    let defaultWorkRoot = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        .appendingPathComponent("Biline/Work", isDirectory: true)
    var workRoot: URL {
        switch settings.workspaceStorageMode {
        case .customFolder:
            let custom = settings.workspaceRootPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !custom.isEmpty else { return defaultWorkRoot }
            let expanded = (custom as NSString).expandingTildeInPath
            let base = URL(fileURLWithPath: expanded, isDirectory: true)
            if base.lastPathComponent == "Work" || base.lastPathComponent == "Biline_Work" {
                return base
            }
            return base.appendingPathComponent("Biline_Work", isDirectory: true)
        case .alongsideSourceVideo:
            if let active = activeProject, let alongside = alongsideWorkRoot(for: active) {
                return alongside
            }
            return defaultWorkRoot
        case .systemDefault:
            return defaultWorkRoot
        }
    }
    #endif

    private func alongsideWorkRoot(for project: BilineProject) -> URL? {
        #if BILINE_OFFLINE_TESTS
        return nil
        #else
        guard let rawPath = project.videoPath ?? project.sourceSubtitlePath, !rawPath.isEmpty else { return nil }
        let parent = URL(fileURLWithPath: rawPath).deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: parent.path) else { return nil }
        return parent.appendingPathComponent("Biline_Work", isDirectory: true)
        #endif
    }

    init(initialProjectId: UUID? = nil, store sqlStore: SQLiteStore = .sharedAppStore,
         keyStore: APIKeyStore = KeychainAPIKeyStore.shared, transport: HTTPTransport = URLSessionHTTPTransport()) {
        self.store = sqlStore
        self.keyStore = keyStore
        self.transport = transport
        self.translationPipeline = TranslationPipeline(store: sqlStore, keyStore: keyStore, transport: transport)
        self.editorialPipeline = EditorialPolishPipeline(store: sqlStore, keyStore: keyStore, transport: transport)
        self.settings = sqlStore.loadSettings()
        if let previewMode = ProcessInfo.processInfo.environment["BILINE_PREVIEW_APPEARANCE"]?.lowercased() {
            if previewMode == "dark" { self.settings.appearanceMode = .dark }
            else if previewMode == "light" { self.settings.appearanceMode = .light }
        }

        player.volume = volume
        player.isMuted = isMuted
        Self.applyAppearance(settings.appearanceMode)
        studioFocus.onEscapeExit = { [weak self] in
            self?.cancelActiveInlineCueEdit()
        }

        loadInitialData(preferredProjectId: initialProjectId)
        setupPlayerObserver()
        setupCrossWindowSync()
        if let previewSheet = ProcessInfo.processInfo.environment["BILINE_PREVIEW_SHEET"]?.lowercased() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self else { return }
                switch previewSheet {
                case "translate", "polish":
                    self.studioTranslationInitialMode = (previewSheet == "polish") ? .polishExisting : .translateAndPolish
                    self.showTranslateSheet = true
                case "delta":
                    self.studioTranslationInitialMode = .pendingDeltaReview
                    self.showTranslateSheet = true
                case "gaps":
                    self.openGapRescueSheet()
                case "merge":
                    self.openSmartMergeSheet()
                case "transcribe":
                    self.showTranscribeSheet = true
                case "export":
                    self.showExportSheet = true
                case "style":
                    self.selectedSection = .studio
                    self.showStyleInspector = true
                case "cinema":
                    self.selectedSection = .studio
                    self.showCinemaPreview = true
                case "settings":
                    self.openSettings(tab: .apiAndModels)
                case "settings_billing":
                    self.openSettings(tab: .billingAndCache)
                case "settings_tools":
                    self.openSettings(tab: .appearanceAndTools)
                case "settings_updates":
                    self.openSettings(tab: .updatesAndAbout)
                default:
                    break
                }
            }
        }
        #if !BILINE_OFFLINE_TESTS
        Task { [weak self] in await self?.refreshDiagnostics() }
        Task { [weak self] in await self?.autoDiscoverModelsIfNeeded() }
        #endif
    }

    deinit {
        inspectionTask?.cancel()
        waveformTask?.cancel()
    }

    private func setupCrossWindowSync() {
        let nc = NotificationCenter.default
        let myId = windowInstanceId
        let add: (Notification.Name, @escaping @MainActor @Sendable (AppState) -> Void) -> Void = { [weak self] name, handler in
            guard let self else { return }
            let token = nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                if let sender = note.object as? UUID, sender == myId { return }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    handler(self)
                }
            }
            self.observations.notifications.append(token)
        }
        add(.bilineProjectsChanged) { me in
            me.projects = me.store.loadProjects()
            if let activeId = me.activeProject?.id, !me.projects.contains(where: { $0.id == activeId }) {
                if me.isBusy || me.hasUnsavedDraft {
                    me.saveProblem = .deleted
                    return
                }
                me.resetClosedProject()
                if let next = me.projects.first { me.openProject(next) }
            } else if let activeId = me.activeProject?.id, !me.isBusy {
                let changedBinding = me.lastStoredProject?.id == activeId
                    && me.projects.first(where: { $0.id == activeId })?.videoPath != me.lastStoredProject?.videoPath
                if changedBinding || me.cueRevision != me.store.cueRevision(for: activeId) {
                    me.saveProblem = .newer
                }
            }
        }
        add(.bilineGlossaryChanged) { me in
            me.glossaryPacks = me.store.loadGlossaryPacks()
            me.glossary = me.store.loadGlossaryEntries()
            if !me.glossaryPacks.contains(where: { $0.id == me.selectedGlossaryPackIdInEditor }) {
                me.selectedGlossaryPackIdInEditor = me.glossaryPacks.first?.id ?? GlossaryPack.defaultPack.id
            }
        }
        add(.bilineSettingsChanged) { me in
            let latest = me.store.loadSettings()
            me.settings = latest
            Self.applyAppearance(latest.appearanceMode)
        }
        // Appearance commands are app-wide. Only change the theme in each
        // participating window, leaving its other settings and drafts intact.
        let appearance = nc.addObserver(forName: .bilineAppearanceChanged, object: nil, queue: .main) { [weak self] note in
            guard let source = note.object as? SQLiteStore,
                  let mode = note.userInfo?["mode"] as? AppAppearanceMode else { return }
            MainActor.assumeIsolated {
                guard let self, self.store === source else { return }
                if self.settings.appearanceMode != mode { self.settings.appearanceMode = mode }
            }
        }
        observations.notifications.append(appearance)
        add(.bilineJobsChanged) { me in
            me.jobs = me.store.loadJobs()
            me.usageRecords = me.store.loadUsageRecords()
            me.cacheStats = me.store.cacheCounts()
        }
        add(.bilineStylePresetsChanged) { me in
            me.stylePresets = SubtitleStylePreset.mergingStoredOverrides(me.store.loadCustomStylePresets())
        }
        add(.bilineTrashChanged) { me in
            me.trashItems = me.store.loadTrashItems()
        }
    }

    private func broadcastSync(_ name: Notification.Name) {
        NotificationCenter.default.post(name: name, object: windowInstanceId)
    }

    // MARK: Appearance Switching (System / Light / Dark)

    var preferredSwiftUIScheme: ColorScheme? {
        switch settings.appearanceMode {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    // Menu commands can outlive the focused scene. Read the latest shared
    // settings instead of saving a potentially stale window snapshot.
    static func setApplicationAppearance(_ mode: AppAppearanceMode, in store: SQLiteStore) {
        var latest = store.loadSettings()
        if latest.appearanceMode != mode {
            latest.appearanceMode = mode
            try? store.saveSettings(latest)
        }
        applyAppearance(mode)
        NotificationCenter.default.post(name: .bilineAppearanceChanged, object: store, userInfo: ["mode": mode])
    }

    func setAppearanceMode(_ mode: AppAppearanceMode) {
        Self.setApplicationAppearance(mode, in: store)
    }

    func cycleAppearanceMode() {
        let next: AppAppearanceMode
        switch settings.appearanceMode {
        case .system: next = .light
        case .light: next = .dark
        case .dark: next = .system
        }
        setAppearanceMode(next)
        showToast("外观已切换：\(next.label)")
    }

    static func applyAppearance(_ mode: AppAppearanceMode) {
        switch mode {
        case .system:
            NSApp?.appearance = nil
        case .light:
            NSApp?.appearance = NSAppearance(named: .aqua)
        case .dark:
            NSApp?.appearance = NSAppearance(named: .darkAqua)
        }
    }

    private func loadInitialData(preferredProjectId: UUID? = nil) {
        // Resolve first-launch onboarding BEFORE seeding default glossaries or appending logs,
        // so upgraded existing databases (even with 0 projects) are never mistaken for brand-new installs.
        let bootstrapDecision = store.resolveWelcomeSampleBootstrap()

        let loadedProjects: [BilineProject]
        let projectReadFailed: Bool
        do {
            loadedProjects = try store.loadProjectsChecked()
            projectReadFailed = false
        } catch {
            loadedProjects = []
            projectReadFailed = true
            showToast("读取工程列表失败，已保持空白工作台（未自动新建示例）。")
        }
        projects = loadedProjects
        trashItems = store.loadTrashItems()

        // Claim the one-time initial welcome sample BEFORE seeding starter glossaries/logs so
        // `claimInitialWelcomeSampleSeed`'s atomic prior-footprint check sees a genuinely empty DB.
        var initialSeededSample: (project: BilineProject, secondCueId: UUID)? = nil
        if !projectReadFailed, projects.isEmpty, case .shouldSeedInitialSample = bootstrapDecision {
            let fixture = makeWelcomeSampleFixture()
            do {
                if let created = try store.claimInitialWelcomeSampleSeed(project: fixture.project, cues: fixture.cues) {
                    projects = store.loadProjects()
                    broadcastSync(.bilineProjectsChanged)
                    initialSeededSample = (created, fixture.cues[1].id)
                } else {
                    projects = store.loadProjects()
                }
            } catch {
                showToast(error.localizedDescription)
            }
        }

        var savedPacks = store.loadGlossaryPacks()
        let savedGlossary = store.loadGlossaryEntries()
        if savedGlossary.isEmpty {
            // Fresh install: seed all 3 open-source public starter packs + sanitized entries
            for pack in DefaultGlossaries.publicStarterPacks {
                if !savedPacks.contains(where: { $0.id == pack.id }) {
                    try? store.saveGlossaryPack(pack)
                }
            }
            savedPacks = store.loadGlossaryPacks()
            for entry in DefaultGlossaries.publicStarterEntries {
                try? store.saveGlossaryEntry(entry)
            }
            glossary = store.loadGlossaryEntries()
        } else {
            if !savedPacks.contains(where: { $0.id == GlossaryPack.defaultPack.id }) {
                try? store.saveGlossaryPack(GlossaryPack.defaultPack)
                savedPacks = store.loadGlossaryPacks()
            }
            glossary = savedGlossary
        }
        glossaryPacks = savedPacks.isEmpty ? [GlossaryPack.defaultPack] : savedPacks
        if !glossaryPacks.contains(where: { $0.id == selectedGlossaryPackIdInEditor }) {
            selectedGlossaryPackIdInEditor = glossaryPacks.first?.id ?? GlossaryPack.defaultPack.id
        }

        stylePresets = SubtitleStylePreset.mergingStoredOverrides(store.loadCustomStylePresets())
        jobs = store.loadJobs()
        usageRecords = store.loadUsageRecords()
        logs = store.loadLogs(limit: 150)
        cacheStats = store.cacheCounts()

        if let pid = preferredProjectId, let target = projects.first(where: { $0.id == pid }) {
            openProject(target)
        } else if let seeded = initialSeededSample {
            if openProject(seeded.project) {
                currentTimeMs = 5200
                selectedCueId = seeded.secondCueId
                log(.info, tag: "INIT", "Biline 字轨已就绪，已载入 4 句双语演示工程（$0）。")
            }
        } else if let first = projects.first {
            openProject(first)
        } else {
            resetClosedProject()
        }
    }

    private static let welcomeImport = StageAction.completed(summary: "示例双语工程")
    private static let welcomeDuration = 18

    /// Structural identity for the built-in welcome sample (never matches arbitrary user projects by title).
    static func isBuiltInWelcomeSample(_ project: BilineProject) -> Bool {
        project.videoPath == nil
            && project.sourceSubtitlePath == nil
            && project.plan[.importMedia] == Self.welcomeImport
    }

    private func makeWelcomeSampleFixture() -> (project: BilineProject, cues: [SubtitleCue]) {
        var plan = PipelinePlan()
        plan[.importMedia] = Self.welcomeImport
        plan[.transcribe] = .skipped(reason: "示例工程内置双语字幕，跳过转写")
        plan[.alignSegment] = .completed(summary: "词级对齐")
        plan[.translate] = .completed(summary: "已缓存")
        plan[.exportBurn] = .pending

        let sample = BilineProject(
            title: "示例 · 双语字幕精校体验",
            sourceKind: "local",
            width: 1920,
            height: 1080,
            fps: 24.0,
            durationSeconds: Double(Self.welcomeDuration),
            stylePresetId: SubtitleStylePreset.warmAmberDefault.id,
            customStyle: .warmAmberDefault,
            activeProvider: settings.defaultProvider,
            activeModelId: settings.defaultProvider == .openAI ? settings.defaultOpenAIModel : settings.defaultGeminiModel,
            plan: plan,
            videoSummary: "AI 影视创作者字幕工作流演示片断"
        )
        let demoCues: [SubtitleCue] = [
            SubtitleCue(
                index: 1, startMs: 600, endMs: 3900,
                sourceText: "Lock blocking in Seedance before the push-in.",
                targetText: "先用 Seedance 锁好走位，再推轨。",
                words: [
                    WordTiming(word: "Lock", startMs: 600, endMs: 920),
                    WordTiming(word: "blocking", startMs: 950, endMs: 1450),
                    WordTiming(word: "Seedance", startMs: 1700, endMs: 2250),
                    WordTiming(word: "push-in.", startMs: 3200, endMs: 3900),
                ],
                altTranslations: [
                    "openai:gpt-5.4-mini": "先用 Seedance 锁好走位，再推轨。",
                    "gemini:gemini-3.8-flash": "先在 Seedance 定好调度，再接推轨。",
                ],
                lastEngineUsed: "openai:gpt-5.4-mini"
            ),
            SubtitleCue(
                index: 2, startMs: 4100, endMs: 7600,
                sourceText: "Watch the warm bounce along the shadow edge.",
                targetText: "注意暗部边缘的暖色回光，它最像实拍。",
                words: [
                    WordTiming(word: "Watch", startMs: 4100, endMs: 4450),
                    WordTiming(word: "warm", startMs: 4650, endMs: 4950),
                    WordTiming(word: "bounce", startMs: 5000, endMs: 5450),
                    WordTiming(word: "shadow", startMs: 5800, endMs: 6350),
                    WordTiming(word: "edge.", startMs: 6850, endMs: 7550),
                ],
                altTranslations: [
                    "openai:gpt-5.4-mini": "注意暗部边缘的暖色回光，它最像实拍。",
                    "gemini:gemini-3.8-flash": "留意阴影边那道暖光，实拍感全靠它。",
                ],
                lastEngineUsed: "openai:gpt-5.4-mini"
            ),
            SubtitleCue(
                index: 3, startMs: 7800, endMs: 12100,
                sourceText: "Bring the clip into DaVinci Resolve to anchor shadows without ugly black subtitle boxes.",
                targetText: "把素材导进达芬奇压实暗部，别让厚重黑底字幕破坏整场电影氛围。",
                words: [
                    WordTiming(word: "Bring", startMs: 7800, endMs: 8100),
                    WordTiming(word: "DaVinci", startMs: 8800, endMs: 9350),
                    WordTiming(word: "Resolve", startMs: 9380, endMs: 9900),
                    WordTiming(word: "shadows", startMs: 10300, endMs: 10900),
                ],
                lastEngineUsed: "openai:gpt-5.4-mini"
            ),
            SubtitleCue(
                index: 4, startMs: 12400, endMs: 16200,
                sourceText: "Burn warm-amber captions straight into the master.",
                targetText: "最后将暖黄字幕硬件烧录进成片。",
                words: [
                    WordTiming(word: "Burn", startMs: 12400, endMs: 12850),
                    WordTiming(word: "warm-amber", startMs: 12950, endMs: 13700),
                    WordTiming(word: "captions", startMs: 14100, endMs: 14750),
                    WordTiming(word: "master.", startMs: 15500, endMs: 16200),
                ],
                lastEngineUsed: "openai:gpt-5.4-mini"
            ),
        ]
        return (sample, demoCues)
    }

    /// Explicitly triggered by user from an empty workspace. Idempotent: opens an existing
    /// built-in sample (or restores it from Trash if single-item trashed) instead of duplicating.
    @discardableResult
    func restoreWelcomeSampleProject() -> Bool {
        guard !isBusy else {
            showToast("当前任务未完成，请稍后再恢复示例工程。")
            return false
        }
        let currentProjects: [BilineProject]
        do {
            currentProjects = try store.loadProjectsChecked()
        } catch {
            showToast("读取工程库失败，暂时无法恢复示例工程。")
            return false
        }
        projects = currentProjects

        let onboarding = try? store.loadWelcomeSampleOnboarding()
        if let sid = onboarding?.sampleProjectId,
           let existing = currentProjects.first(where: { $0.id == sid }) {
            selectedSection = .studio
            if activeProject?.id == existing.id {
                showToast("示例工程已在当前工作台打开")
                return true
            }
            guard openProject(existing) else { return false }
            showToast("示例工程已存在，已直接打开")
            return true
        }
        if let existing = currentProjects.first(where: { Self.isBuiltInWelcomeSample($0) }) {
            try? store.saveWelcomeSampleOnboarding(
                SQLiteStore.WelcomeSampleOnboardingState(completed: true, sampleProjectId: existing.id, seededAt: existing.createdAt)
            )
            selectedSection = .studio
            if activeProject?.id == existing.id {
                showToast("示例工程已在当前工作台打开")
                return true
            }
            guard openProject(existing) else { return false }
            showToast("示例工程已存在，已直接打开")
            return true
        }

        // If the built-in sample sits alone in Biline Trash, restore it cleanly instead of leaving a duplicate copy behind.
        let latestTrash = store.loadTrashItems()
        if let trashedSample = latestTrash.first(where: {
            $0.projects.count == 1
                && (onboarding?.sampleProjectId == $0.projects[0].id || Self.isBuiltInWelcomeSample($0.projects[0]))
        }) {
            let restoredProject = trashedSample.projects[0]
            let restoredCues = trashedSample.cuesByProjectId[restoredProject.id.uuidString] ?? []
            do {
                _ = try store.saveProjectSnapshot(restoredProject, cues: restoredCues, creating: true)
                try store.deleteTrashItem(id: trashedSample.id)
                try store.saveWelcomeSampleOnboarding(
                    SQLiteStore.WelcomeSampleOnboardingState(completed: true, sampleProjectId: restoredProject.id, seededAt: restoredProject.createdAt)
                )
            } catch {
                showToast(error.localizedDescription)
                return false
            }
            projects = store.loadProjects()
            trashItems = store.loadTrashItems()
            broadcastSync(.bilineProjectsChanged)
            broadcastSync(.bilineTrashChanged)
            selectedSection = .studio
            guard openProject(restoredProject) else { return false }
            if restoredCues.indices.contains(1) {
                currentTimeMs = 5200
                selectedCueId = restoredCues[1].id
            }
            showToast("已从回收站恢复内置示例工程")
            return true
        }

        let fixture = makeWelcomeSampleFixture()
        do {
            _ = try store.saveProjectSnapshot(fixture.project, cues: fixture.cues, creating: true)
            try store.saveWelcomeSampleOnboarding(
                SQLiteStore.WelcomeSampleOnboardingState(completed: true, sampleProjectId: fixture.project.id, seededAt: Date())
            )
        } catch {
            showToast(error.localizedDescription)
            return false
        }
        projects = store.loadProjects()
        broadcastSync(.bilineProjectsChanged)
        selectedSection = .studio
        guard openProject(fixture.project) else { return false }
        currentTimeMs = 5200
        selectedCueId = fixture.cues[1].id
        showToast("已恢复内置示例工程")
        return true
    }

    // The sample has no audio file. Recreate its preview for each window
    // from the loaded cues, without persisting synthetic audio or peaks.
    private static func welcomeWaveform(cues: [SubtitleCue]) -> WaveformData {
        let rate = 40
        let peaks: [Float] = (0..<(welcomeDuration * rate)).map { i in
            let ms = i * 1000 / rate
            let speaking = cues.contains { $0.startMs <= ms && ms < $0.endMs }
            let t = Double(i)
            return speaking ? Float(0.32 + 0.62 * abs(sin(t * 0.37) * cos(t * 0.13)))
                            : Float(0.05 + 0.04 * abs(sin(t * 0.5)))
        }
        return WaveformData(
            durationSeconds: Double(welcomeDuration), samplesPerSecond: Double(rate),
            peaks: peaks, speechRegionsMs: cues.map { ($0.startMs, $0.endMs) }
        )
    }

    // MARK: Project Lifecycle

    @discardableResult
    func openProject(_ project: BilineProject) -> Bool {
        guard !isBusy else { showToast("当前任务未完成，请用新窗口打开其他工程。"); return false }
        let previousProject = activeProject
        commitInlineCueEdit(clearPins: true)
        finishStyleAdjustment()
        guard saveProblem == nil || !hasUnsavedDraft else {
            showToast("请先另存本窗草稿，或确认重载。")
            return false
        }
        if previousProject?.id != project.id {
            // Cancel any queued Task that was scheduled on the outgoing project before entering `beginJob` (`P0-A`)!
            runningTaskHandle?.cancel()
            runningTaskHandle = nil
        }
        let ok = loadLatestProject(id: project.id)
        if ok,
           let prev = previousProject,
           prev.id != project.id,
           !Self.isBuiltInWelcomeSample(prev) {
            // Fence against unapproved queued MainActor tasks that were scheduled on a real project before this synchronous switch!
            let fence = UUID()
            pendingProjectSwitchFence = fence
            Task { @MainActor [weak self] in
                if self?.pendingProjectSwitchFence == fence {
                    self?.pendingProjectSwitchFence = nil
                }
            }
        }
        return ok
    }

    @discardableResult
    private func loadLatestProject(id: UUID) -> Bool {
        let snapshot: (project: BilineProject, cues: [SubtitleCue], revision: Double)
        do { snapshot = try store.projectSnapshot(id: id) }
        catch {
            if activeProject?.id == id { noteSaveProblem(error) }
            showToast("读取工程失败，已保留本窗内容。")
            return false
        }
        let project = snapshot.project
        adjustingStyle = nil
        styleImages.reset()
        waveformTask?.cancel()
        pendingCostGate = nil
        waveform = nil
        currentTimeMs = 0
        gapAuditionEndMs = nil
        activeEditingCueId = nil
        pinnedFilterCueIds.removeAll()
        inlineEditSnapshots.removeAll()
        newCueFocusId = nil
        loopActiveCue = false
        suspectedGaps = []
        smartMergeProposals = []
        stopWorkspaceChecks()
        player.pause()
        isPlaying = false
        activeProject = project
        resetStyleHistory(for: project)
        inspectSource()
        dismissedNoticeForProjectId = nil
        isMultiSelectMode = false
        selectedCueIds.removeAll()
        cueRevision = snapshot.revision
        let loaded = snapshot.cues
        let evaluated = SegmentationAndQC.evaluateQC(cues: loaded, preset: project.customStyle, videoWidth: project.width, videoHeight: project.height)
        cues = evaluated.cues
        qcSummary = evaluated.summary
        selectedCueId = cues.first?.id
        showSafeZone = project.customStyle.isVerticalSafeZone || project.height > project.width
        mediaDurationMs = max(1000, Int((project.durationSeconds * 1000.0).rounded()))

        // Surface a calm resumable banner if this project was previously paused/interrupted mid-translation or editorial review
        if !isBusy {
            let doneCount = cues.filter { !$0.targetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.count
            let remainingCount = cues.count - doneCount
            let latestTranslateJob = jobs.first(where: { $0.projectId == project.id && ($0.kind == "translate" || $0.kind == "editorial") })
            let checkpoint = project.pendingResumeCheckpoint
            let approvedIdSet: Set<UUID>? = checkpoint.map { Set($0.remainingCueIds) }
            let scopedRemainingIndices: [Int] = {
                if let approved = approvedIdSet {
                    return cues.indices.filter { idx in
                        guard approved.contains(cues[idx].id), cues[idx].hasSourceText else { return false }
                        if checkpoint?.kind == "editorial" {
                            return checkpoint?.isDeltaReviewScope == true
                                ? cues[idx].needsTargetedAIReview
                                : (cues[idx].effectiveReviewState != .humanConfirmed && !cues[idx].isLocked)
                        }
                        if checkpoint?.alternateOnly == true || checkpoint?.forceBypassCache == true {
                            return cues[idx].effectiveReviewState != .humanConfirmed && !cues[idx].isLocked
                        }
                        return cues[idx].targetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            && cues[idx].effectiveReviewState != .humanConfirmed
                            && !cues[idx].isLocked
                    }
                }
                return untranslatedCueIndices.filter {
                    cues[$0].effectiveReviewState != .humanConfirmed && !cues[$0].isLocked
                }
            }()
            let wasInterrupted: Bool = {
                if checkpoint != nil && !scopedRemainingIndices.isEmpty { return true }
                if case .failed = project.plan[.translate] { return true }
                if latestTranslateJob?.status == .pausedResumable { return true }
                return false
            }()
            if wasInterrupted && !scopedRemainingIndices.isEmpty && !cues.isEmpty {
                let nextCue = scopedRemainingIndices.first.map { cues[$0] }
                let nextLabel = nextCue.map { "#\($0.index)" } ?? ""
                let frac = Double(doneCount) / Double(max(1, cues.count))
                let rawErr: String? = {
                    if let msg = latestTranslateJob?.errorMessage, !msg.isEmpty { return msg }
                    if case .failed(let msg, _) = project.plan[.translate], !msg.isEmpty { return msg }
                    return nil
                }()
                let friendlyErr: String? = rawErr.map { err in
                    if err.contains("期望") && err.contains("实际收到") {
                        return "上次返回的句数不符，请核对进度后继续。"
                    }
                    return err
                }
                let isEditorialCheckpoint = checkpoint?.kind == "editorial"
                liveTask = LiveTaskBanner(
                    kind: isEditorialCheckpoint ? .editorial : .translate,
                    phase: .paused,
                    title: "上次\(isEditorialCheckpoint ? "智能审校" : "双语翻译")在 \(nextLabel.isEmpty ? "中途" : nextLabel) 暂停 · 待续 \(scopedRemainingIndices.count) 句",
                    subtitle: "仅续做原范围内 \(scopedRemainingIndices.count) 句，保留人工定稿。",
                    errorReason: friendlyErr,
                    progress: max(0.02, frac),
                    completedCount: doneCount,
                    totalCount: cues.count,
                    latestCueId: nextCue?.id,
                    latestRangeLabel: nextLabel,
                    canResume: true
                )
                let savedCheckpoint = checkpoint
                lastResumeAction = { [weak self] in
                    guard let self, self.activeProject?.id == project.id else { return }
                    let rem: [Int]
                    if let cp = savedCheckpoint {
                        let allowed = Set(cp.remainingCueIds)
                        rem = self.cues.indices.filter { idx in
                            guard allowed.contains(self.cues[idx].id) else { return false }
                            if cp.kind == "editorial" {
                                return cp.isDeltaReviewScope
                                    ? self.cues[idx].needsTargetedAIReview
                                    : (self.cues[idx].effectiveReviewState != .humanConfirmed && !self.cues[idx].isLocked)
                            }
                            if cp.alternateOnly || cp.forceBypassCache {
                                return self.cues[idx].effectiveReviewState != .humanConfirmed && !self.cues[idx].isLocked
                            }
                            return self.cues[idx].targetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                && self.cues[idx].effectiveReviewState != .humanConfirmed
                                && !self.cues[idx].isLocked
                        }
                        guard !rem.isEmpty else {
                            self.showToast("原批准范围内的待处理条目已全部完成或人工确认")
                            return
                        }
                        if cp.kind == "editorial" {
                            self.requestEditorialPolish(
                                indices: rem,
                                providerOverride: cp.provider,
                                modelOverride: cp.modelId,
                                styleOverride: cp.editorialStyle,
                                fixObviousASRTypos: cp.fixObviousASRTypos,
                                glossaryPackIdOverride: cp.glossaryPackId,
                                forceBypassCache: cp.forceBypassCache,
                                skipCostGate: false,
                                onlyExisting: cp.onlyExisting,
                                allowSourceResplit: cp.allowSourceResplit,
                                isDeltaReviewScope: cp.isDeltaReviewScope,
                                title: "从断点继续智能审校剩余 \(rem.count) 句"
                            )
                        } else {
                            self.requestTranslationWithCostGate(
                                indices: rem,
                                providerOverride: cp.provider,
                                modelOverride: cp.modelId,
                                glossaryPackIdOverride: cp.glossaryPackId,
                                alternateOnly: cp.alternateOnly,
                                forceBypassCache: cp.forceBypassCache,
                                skipCostGate: false,
                                allowAutoConfirm: false,
                                title: "从断点继续翻译剩余 \(rem.count) 句"
                            )
                        }
                    } else {
                        guard remainingCount > 0 else { return }
                        rem = self.untranslatedCueIndices.filter {
                            self.cues[$0].effectiveReviewState != .humanConfirmed && !self.cues[$0].isLocked
                        }
                        guard !rem.isEmpty else { return }
                        self.requestTranslationWithCostGate(
                            indices: rem,
                            forceBypassCache: false,
                            skipCostGate: false,
                            allowAutoConfirm: false,
                            title: "从断点继续翻译剩余 \(rem.count) 句"
                        )
                    }
                }
            } else {
                liveTask = nil
                lastResumeAction = nil
            }
        }

        if let path = project.videoPath, FileManager.default.fileExists(atPath: path) {
            let url = URL(fileURLWithPath: path)
            let item = AVPlayerItem(url: url)
            player.replaceCurrentItem(with: item)
            player.volume = volume
            player.isMuted = isMuted
            let projectId = project.id
            waveformTask = Task { [weak self] in
                if let dur = try? await AVURLAsset(url: url).load(.duration),
                   !Task.isCancelled, self?.activeProject?.id == projectId,
                   dur.seconds.isFinite, dur.seconds > 0 {
                    self?.mediaDurationMs = Int((dur.seconds * 1000).rounded())
                }
                guard !Task.isCancelled else { return }
                let wf = try? await WaveformExtractor.extract(from: url, bucketsPerSecond: 25.0)
                guard !Task.isCancelled, self?.activeProject?.id == projectId else { return }
                self?.waveform = wf
            }
        } else {
            player.replaceCurrentItem(with: nil)
            if project.videoPath == nil, project.sourceSubtitlePath == nil,
               project.plan[.importMedia] == Self.welcomeImport {
                waveform = Self.welcomeWaveform(cues: cues)
            }
        }
        markStored()
        return true
    }

    func recomputeQC() {
        guard let project = activeProject else { return }
        let evaluated = SegmentationAndQC.evaluateQC(
            cues: cues,
            preset: project.customStyle,
            videoWidth: project.width,
            videoHeight: project.height
        )
        cues = evaluated.cues
        qcSummary = evaluated.summary
    }

    @discardableResult
    func persistActiveProject(checkingSourceStamp: MediaStamp? = nil, checkingTextInputs: Bool = false) -> Bool {
        guard var project = activeProject else { return false }
        guard let revision = cueRevision else {
            saveProblem = .unavailable
            showToast("当前字幕快照不可用，未覆盖原工程。")
            return false
        }
        if Self.runningProjects.contains(project.id) && activeJobId == nil {
            saveProblem = .busy
            showToast("另一窗口正在处理此工程，本次更改未写入。")
            return false
        }
        let evaluated = SegmentationAndQC.evaluateQC(cues: cues, preset: project.customStyle, videoWidth: project.width, videoHeight: project.height)
        cues = evaluated.cues
        qcSummary = evaluated.summary
        project.updatedAt = Date()
        activeProject = project
        do {
            cueRevision = try store.saveProjectSnapshot(
                project, cues: cues, expectedCueRevision: revision,
                checkingMediaAgainst: lastStoredProject?.id == project.id ? lastStoredProject : nil,
                expectedMediaStamp: checkingSourceStamp, checkingTextInputs: checkingTextInputs
            )
        } catch {
            noteSaveProblem(error)
            return false
        }
        markStored()
        projects = store.loadProjects()
        broadcastSync(.bilineProjectsChanged)
        return true
    }

    func attachExternalSubtitleToActiveProject(url: URL) {
        guard var project = activeProject else { return }
        guard !isBusy, saveProblem == nil, !hasUnsavedDraft else {
            showToast("请先处理本窗修改，再替换字幕。")
            return
        }
        do {
            let parsed = try SubtitleCodec.parse(fileURL: url)
            guard !parsed.cues.isEmpty else {
                showToast("所选字幕文件中未解析出有效条目")
                return
            }
            let imported = try store.linkingImportedCues(parsed.cues, to: project.id)
            commitInlineCueEdit(clearPins: true)
            inlineEditSnapshots.removeAll()
            cues = imported
            selectedCueId = cues.first?.id
            project.sourceSubtitlePath = url.path
            // Clear stale undo snapshots, rescue completion locks, and resume checkpoints from the replaced track
            project.resetTrackHistory()
            project.plan[.transcribe] = .skipped(reason: "已导入外挂字幕（\(parsed.cues.count) 句）")
            project.plan[.translate] = parsed.isFullyBilingual ? .skipped(reason: "检测到已是双语字幕") : .pending
            activeProject = project
            guard persistActiveProject() else { return }
            refreshSmartMergeProposals()
            log(.success, tag: "IMPORT", "已为当前工程导入外挂字幕：\(url.lastPathComponent)（\(parsed.cues.count) 句）。")
            showToast("已导入 \(parsed.cues.count) 句字幕（\(url.lastPathComponent)）")
        } catch {
            showToast("解析字幕失败：\(error.localizedDescription)")
        }
    }

    // MARK: - Biline Two-Step Safe Trash Bin (User-Configurable Location)

    var defaultTrashRoot: URL {
        #if BILINE_OFFLINE_TESTS
        return FileManager.default.temporaryDirectory.appendingPathComponent("BilineOfflineTrash", isDirectory: true)
        #else
        let appSup = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSup.appendingPathComponent("Biline/Trash", isDirectory: true)
        #endif
    }

    var bilineTrashRoot: URL {
        #if BILINE_OFFLINE_TESTS
        return defaultTrashRoot
        #else
        if settings.trashStorageMode == .customFolder {
            let custom = settings.customTrashDirPath.trimmingCharacters(in: .whitespacesAndNewlines)
            if !custom.isEmpty {
                return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true)
            }
        }
        return defaultTrashRoot
        #endif
    }

    var displayTrashRootPath: String {
        (bilineTrashRoot.path as NSString).abbreviatingWithTildeInPath
    }

    func setTrashStorageMode(_ mode: TrashStorageMode) {
        if mode == .customFolder && settings.customTrashDirPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            chooseCustomTrashRoot()
            return
        }
        settings.trashStorageMode = mode
        saveSettings(settings)
        showToast("回收站位置已切换为：\(mode.title)")
    }

    func chooseCustomTrashRoot() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "设为 Biline 回收站"
        panel.message = "暂存工程缓存和原片，彻底清理需再次确认。"
        if FileManager.default.fileExists(atPath: bilineTrashRoot.path) {
            panel.directoryURL = bilineTrashRoot
        }
        guard panel.runModal() == .OK, let dir = panel.url else { return }
        settings.trashStorageMode = .customFolder
        settings.customTrashDirPath = dir.path
        saveSettings(settings)
        showToast("回收站已设为：\((dir.path as NSString).abbreviatingWithTildeInPath)")
    }

    func revealTrashRootInFinder() {
        let dir = bilineTrashRoot
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    /// Moves a project's local work folder into Biline's configurable Trash folder so it can be restored in Step 1.
    private func moveProjectWorkDirToBilineTrash(for project: BilineProject) -> TrashedFileEntry? {
        guard let workDir = projectWorkDirIfExists(for: project.id) else { return nil }
        let fm = FileManager.default
        let bytes = projectLocalFilesBytes(for: project.id)
        let trashDir = bilineTrashRoot
        do {
            try fm.createDirectory(at: trashDir, withIntermediateDirectories: true)
            let stamp = Int(Date().timeIntervalSince1970)
            let safeName = project.title
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: ":", with: "-")
            let dest = trashDir.appendingPathComponent("\(stamp)_Work_\(safeName)_\(project.id.uuidString.prefix(6))", isDirectory: true)
            try fm.moveItem(at: workDir, to: dest)
            // Clean empty Biline_Work parent if alongside source
            let parent = workDir.deletingLastPathComponent()
            if parent.lastPathComponent == "Biline_Work",
               let entries = try? fm.contentsOfDirectory(atPath: parent.path),
               entries.filter({ $0 != ".DS_Store" }).isEmpty {
                try? fm.trashItem(at: parent, resultingItemURL: nil)
            }
            return TrashedFileEntry(originalPath: workDir.path, trashedPath: dest.path, byteSize: bytes)
        } catch {
            return nil
        }
    }

    func recordReplacedOriginalInTrash(title: String, originalPath: String, trashedPath: String, byteSize: Int64) {
        try? store.ensureSourceVideoTrashRecord(
            title: title, originalPath: originalPath, trashedPath: trashedPath, byteSize: byteSize
        )
        trashItems = store.loadTrashItems()
        broadcastSync(.bilineTrashChanged)
    }

    func deleteProject(_ project: BilineProject, trashLocalFiles: Bool = false) {
        guard activeProject?.id != project.id || !hasUnsavedDraft else {
            showToast("请先处理本窗未保存的修改。")
            return
        }
        guard !Self.runningProjects.contains(project.id) else {
            showToast("该工程正在处理，已保留工程与缓存。")
            return
        }
        var expectedRevisions: [UUID: Double] = [:]
        if activeProject?.id == project.id, let rev = cueRevision {
            expectedRevisions[project.id] = rev
        }
        let trashed: (projects: [BilineProject], trashItem: BilineTrashItem, skippedMissingCount: Int)?
        do {
            trashed = try store.trashProjectsAtomically(
                ids: [project.id],
                expectedCueRevisions: expectedRevisions,
                kind: .project,
                title: project.title
            )
        } catch SQLiteStore.ProjectWriteError.conflict {
            projects = store.loadProjects()
            trashItems = store.loadTrashItems()
            jobs = store.loadJobs()
            if activeProject?.id == project.id && !hasUnsavedDraft {
                _ = reloadAfterConflict(discardLocalEdits: true)
            }
            showToast("另一窗口已更新，已刷新且未移入回收站。")
            return
        } catch {
            showToast(error.localizedDescription)
            return
        }

        guard let trashed, !trashed.projects.isEmpty else {
            projects = store.loadProjects()
            trashItems = store.loadTrashItems()
            jobs = store.loadJobs()
            BatchPipelineStore.shared.removeProjects(ids: [project.id])
            if activeProject?.id == project.id {
                if let next = projects.first {
                    openProject(next)
                } else {
                    resetClosedProject()
                }
            }
            showToast("该工程已被移入回收站，未重复创建空快照")
            return
        }

        if trashLocalFiles {
            var moved: [TrashedFileEntry] = []
            for p in trashed.projects {
                if let entry = moveProjectWorkDirToBilineTrash(for: p) {
                    moved.append(entry)
                }
            }
            if !moved.isEmpty {
                var updatedItem = trashed.trashItem
                updatedItem.movedFiles = moved
                let totalCues = updatedItem.totalCueCount
                updatedItem.detail = "\(totalCues) 句字幕 · 含缓存 \(Self.formatBytes(moved.reduce(0) { $0 + $1.byteSize }))"
                try? store.saveTrashItem(updatedItem)
            }
        }

        projects = store.loadProjects()
        trashItems = store.loadTrashItems()
        jobs = store.loadJobs()
        BatchPipelineStore.shared.removeProjects(ids: [project.id])
        broadcastSync(.bilineProjectsChanged)
        broadcastSync(.bilineTrashChanged)
        broadcastSync(.bilineJobsChanged)
        if activeProject?.id == project.id {
            if let next = projects.first {
                openProject(next)
            } else {
                resetClosedProject()
            }
        }
        showToast("已移入回收站（可随时一键还原或二次确认彻底删除）")
    }

    func deleteBatchGroup(groupId: UUID, groupName: String, memberProjects: [BilineProject], trashLocalFiles: Bool) {
        guard !memberProjects.isEmpty else { return }
        if memberProjects.contains(where: { $0.id == activeProject?.id }) && hasUnsavedDraft {
            showToast("请先处理本窗未保存的修改。")
            return
        }
        if memberProjects.contains(where: { Self.runningProjects.contains($0.id) }) {
            showToast("本批中有工程正在处理，已取消移除。")
            return
        }
        var expectedRevisions: [UUID: Double] = [:]
        if let activeId = activeProject?.id,
           memberProjects.contains(where: { $0.id == activeId }),
           let rev = cueRevision {
            expectedRevisions[activeId] = rev
        }
        let trashed: (projects: [BilineProject], trashItem: BilineTrashItem, skippedMissingCount: Int)?
        do {
            trashed = try store.trashProjectsAtomically(
                ids: memberProjects.map(\.id),
                expectedCueRevisions: expectedRevisions,
                kind: .batchGroup,
                title: groupName
            )
        } catch SQLiteStore.ProjectWriteError.conflict {
            projects = store.loadProjects()
            trashItems = store.loadTrashItems()
            jobs = store.loadJobs()
            if let activeId = activeProject?.id,
               memberProjects.contains(where: { $0.id == activeId }),
               !hasUnsavedDraft {
                _ = reloadAfterConflict(discardLocalEdits: true)
            }
            showToast("批量组合中有工程已在其他窗口更新，未移入回收站。")
            return
        } catch {
            showToast(error.localizedDescription)
            return
        }

        let removedIds = Set(memberProjects.map(\.id))
        guard let trashed, !trashed.projects.isEmpty else {
            projects = store.loadProjects()
            trashItems = store.loadTrashItems()
            jobs = store.loadJobs()
            BatchPipelineStore.shared.removeProjects(ids: removedIds)
            if let cur = activeProject?.id, removedIds.contains(cur) {
                if let next = projects.first { openProject(next) } else { resetClosedProject() }
            }
            showToast("该批量组合已被移入回收站，未重复生成空备份")
            return
        }

        if trashLocalFiles {
            var moved: [TrashedFileEntry] = []
            for p in trashed.projects {
                if let entry = moveProjectWorkDirToBilineTrash(for: p) {
                    moved.append(entry)
                }
            }
            if !moved.isEmpty {
                var updatedItem = trashed.trashItem
                updatedItem.movedFiles = moved
                let totalCues = updatedItem.totalCueCount
                updatedItem.detail = "\(trashed.projects.count) 条视频 · 共 \(totalCues) 句字幕 · 含缓存 \(Self.formatBytes(moved.reduce(0) { $0 + $1.byteSize }))"
                try? store.saveTrashItem(updatedItem)
            }
        }

        projects = store.loadProjects()
        trashItems = store.loadTrashItems()
        jobs = store.loadJobs()
        BatchPipelineStore.shared.removeProjects(ids: removedIds)
        broadcastSync(.bilineProjectsChanged)
        broadcastSync(.bilineTrashChanged)
        broadcastSync(.bilineJobsChanged)
        if let cur = activeProject?.id, removedIds.contains(cur) {
            if let next = projects.first { openProject(next) } else { resetClosedProject() }
        }
        showToast("已将批量组合「\(groupName)」移入回收站（可一键整批还原）")
    }

    func clearAllProjects(trashLocalFiles: Bool) {
        guard !hasUnsavedDraft else { showToast("请先处理本窗未保存的修改。"); return }
        guard Self.runningProjects.isEmpty else { showToast("有工程正在处理，已取消清空。"); return }
        let cleared: (projects: [BilineProject], trashItem: BilineTrashItem)?
        do {
            // Atomically snapshot ALL live SQLite projects & cues before deleting so stale `self.projects`
            // never drops projects created in another window (`P0-B` `testTrashStale`)!
            cleared = try store.clearAllProjectsToTrashAtomically()
        } catch {
            showToast(error.localizedDescription)
            return
        }
        guard let cleared, !cleared.projects.isEmpty else { return }

        if trashLocalFiles {
            var moved: [TrashedFileEntry] = []
            for p in cleared.projects {
                if let entry = moveProjectWorkDirToBilineTrash(for: p) {
                    moved.append(entry)
                }
            }
            if !moved.isEmpty {
                var updatedItem = cleared.trashItem
                updatedItem.movedFiles = moved
                try? store.saveTrashItem(updatedItem)
            }
        }

        projects = store.loadProjects()
        trashItems = store.loadTrashItems()
        jobs = store.loadJobs()
        BatchPipelineStore.shared.removeProjects(ids: Set(cleared.projects.map(\.id)))
        broadcastSync(.bilineProjectsChanged)
        broadcastSync(.bilineTrashChanged)
        broadcastSync(.bilineJobsChanged)
        resetClosedProject()
        log(.info, tag: "CLEAN", "已将 \(cleared.projects.count) 个工程移入 Biline 回收站（可还原，二次确认后才彻底清理）。")
        showToast("已将 \(cleared.projects.count) 个工程移入「回收站」，可随时还原")
    }

    func restoreTrashItem(_ item: BilineTrashItem) {
        // Atomically pop `item.id` from `trash_items` and restore only project IDs not already live in SQLite,
        // preventing stale duplicate restores from clobbering newer edits (`P0-B` `testTrashStale`)!
        let outcome: (item: BilineTrashItem, restoredProjects: [BilineProject], skippedExistingCount: Int)?
        do {
            outcome = try store.restoreTrashItemAtomically(id: item.id)
        } catch {
            showToast(error.localizedDescription)
            return
        }
        guard let outcome else {
            trashItems = store.loadTrashItems()
            showToast("该回收站记录已被还原或清理，未覆盖现有最新工程")
            return
        }

        let fm = FileManager.default
        var restoredFiles = 0
        for file in outcome.item.movedFiles {
            guard fm.fileExists(atPath: file.trashedPath) else { continue }
            let origURL = URL(fileURLWithPath: file.originalPath)
            let parent = origURL.deletingLastPathComponent()
            try? fm.createDirectory(at: parent, withIntermediateDirectories: true)
            var dest = origURL
            if fm.fileExists(atPath: dest.path) {
                let stem = origURL.deletingPathExtension().lastPathComponent
                let ext = origURL.pathExtension
                var idx = 1
                repeat {
                    let suffix = idx == 1 ? "_已还原" : "_已还原\(idx)"
                    dest = ext.isEmpty
                        ? parent.appendingPathComponent("\(stem)\(suffix)")
                        : parent.appendingPathComponent("\(stem)\(suffix)").appendingPathExtension(ext)
                    idx += 1
                } while fm.fileExists(atPath: dest.path)
            }
            if (try? fm.moveItem(at: URL(fileURLWithPath: file.trashedPath), to: dest)) != nil {
                restoredFiles += 1
            }
        }

        projects = store.loadProjects()
        trashItems = store.loadTrashItems()
        broadcastSync(.bilineProjectsChanged)
        broadcastSync(.bilineTrashChanged)
        if activeProject == nil, let firstRestored = outcome.restoredProjects.first {
            openProject(firstRestored)
        }
        if !outcome.restoredProjects.isEmpty {
            if outcome.skippedExistingCount > 0 && trashItems.contains(where: { $0.id == item.id }) {
                showToast("已还原 \(outcome.restoredProjects.count) 个工程，同 ID 冲突备份已保留在回收站")
            } else {
                showToast("已还原「\(outcome.item.title)」（\(outcome.restoredProjects.count) 个工程）")
            }
        } else if outcome.skippedExistingCount > 0 {
            if trashItems.contains(where: { $0.id == item.id }) {
                showToast("已有不同新稿，旧稿可另存副本还原。")
            } else {
                showToast("工程已在工作区存在最新手稿，已跳过旧备份覆盖")
            }
        } else {
            showToast("已还原「\(outcome.item.title)」\(restoredFiles > 0 ? "（文件已回到原目录）" : "")")
        }
    }

    func restoreTrashItemAsCopy(_ item: BilineTrashItem) {
        let copies: [BilineProject]
        do {
            copies = try store.restoreConflictingTrashItemAsCopy(id: item.id)
        } catch {
            showToast(error.localizedDescription)
            return
        }
        guard !copies.isEmpty else {
            trashItems = store.loadTrashItems()
            showToast("该回收站记录已被还原或清理")
            return
        }
        projects = store.loadProjects()
        trashItems = store.loadTrashItems()
        broadcastSync(.bilineProjectsChanged)
        broadcastSync(.bilineTrashChanged)
        if activeProject == nil, let first = copies.first {
            openProject(first)
        }
        showToast("已作为独立备份副本还原 \(copies.count) 个工程")
    }

    func restoreAllTrashItems() {
        let all = store.loadTrashItems().sorted { lhs, rhs in
            if (lhs.totalCueCount > 0) != (rhs.totalCueCount > 0) {
                return lhs.totalCueCount > 0
            }
            if lhs.totalCueCount != rhs.totalCueCount {
                return lhs.totalCueCount > rhs.totalCueCount
            }
            return lhs.deletedAt > rhs.deletedAt
        }
        guard !all.isEmpty else {
            trashItems = []
            return
        }
        for item in all {
            restoreTrashItem(item)
        }
        trashItems = store.loadTrashItems()
        if trashItems.isEmpty {
            showToast("已全部还原 \(all.count) 条回收站项目")
        } else {
            showToast("已还原无冲突项目，保留 \(trashItems.count) 条同 ID 差异备份供副本还原")
        }
    }

    /// Step-2 confirmed permanent deletion: hands physical files safely to macOS Trash (`trashItem`, never `rm`) and deletes SQLite record.
    func permanentlyDeleteTrashItem(_ item: BilineTrashItem) {
        let fm = FileManager.default
        for file in item.movedFiles {
            if fm.fileExists(atPath: file.trashedPath) {
                try? fm.trashItem(at: URL(fileURLWithPath: file.trashedPath), resultingItemURL: nil)
            }
        }
        try? store.deleteTrashItem(id: item.id)
        trashItems = store.loadTrashItems()
        broadcastSync(.bilineTrashChanged)
        showToast("已彻底移除「\(item.title)」")
    }

    /// Step-2 confirmed direct permanent delete from History (skips Biline Trash, hands any managed caches safely to macOS Trash, never touches original video).
    func permanentlyWipeProjects(_ targets: [BilineProject], label: String, expectedRevisions: [UUID: Double] = [:]) {
        guard !targets.isEmpty else { return }
        if targets.contains(where: { $0.id == activeProject?.id }) && (hasUnsavedDraft || saveProblem != nil) {
            showToast("工程有未保存修改或冲突，已取消彻底删除。")
            return
        }
        if targets.contains(where: { Self.runningProjects.contains($0.id) }) {
            showToast("有工程正在处理，已取消彻底删除。")
            return
        }
        var revMap = expectedRevisions
        if let curId = activeProject?.id, let curRev = cueRevision,
           targets.contains(where: { $0.id == curId }), revMap[curId] == nil {
            revMap[curId] = curRev
        }
        let updatedAtMap = Dictionary(uniqueKeysWithValues: targets.map { ($0.id, $0.updatedAt) })
        let deletedIds: [UUID]
        do {
            deletedIds = try store.permanentlyDeleteProjectsAtomically(
                ids: targets.map(\.id),
                expectedCueRevisions: revMap,
                expectedUpdatedAt: updatedAtMap
            )
        } catch SQLiteStore.ProjectWriteError.conflict {
            if targets.contains(where: { $0.id == activeProject?.id }) {
                saveProblem = .newer
            }
            projects = store.loadProjects()
            showToast("其他窗口刚更新了工程，已取消彻底删除。")
            return
        } catch {
            showToast("彻底删除失败：\(error.localizedDescription)")
            return
        }
        let removedIds = Set(deletedIds)
        for p in targets where removedIds.contains(p.id) {
            _ = trashProjectLocalFiles(for: p, silent: true)
        }
        projects = store.loadProjects()
        jobs = store.loadJobs()
        BatchPipelineStore.shared.removeProjects(ids: removedIds)
        broadcastSync(.bilineProjectsChanged)
        broadcastSync(.bilineJobsChanged)
        if let cur = activeProject?.id, removedIds.contains(cur) {
            if let next = projects.first { openProject(next) } else { resetClosedProject() }
        }
        showToast("已彻底清除「\(label)」记录（原视频完好保留）")
    }

    /// Step-2 confirmed empty trash bin (atomically scoped strictly to user-confirmed trash item IDs;
    /// aborts and refreshes if another window/connection added an unseen backup since confirmation, `R5 #03`).
    func emptyBilineTrash(expectedIds: Set<UUID>? = nil) {
        let confirmedIds = expectedIds ?? Set(trashItems.map(\.id))
        guard !confirmedIds.isEmpty else { return }
        let deletedItems: [BilineTrashItem]
        do {
            deletedItems = try store.emptyConfirmedTrashItemsAtomically(expectedIds: confirmedIds)
        } catch SQLiteStore.ProjectWriteError.conflict {
            trashItems = store.loadTrashItems()
            broadcastSync(.bilineTrashChanged)
            showToast("回收站有新增备份，请核对后再清空。")
            log(.warning, tag: "CLEAN", "清空回收站中止：检测到未在确认清单内的新增回收备份。")
            return
        } catch {
            trashItems = store.loadTrashItems()
            showToast("清空回收站失败：\(error.localizedDescription)")
            return
        }
        let fm = FileManager.default
        for item in deletedItems {
            for file in item.movedFiles where fm.fileExists(atPath: file.trashedPath) {
                try? fm.trashItem(at: URL(fileURLWithPath: file.trashedPath), resultingItemURL: nil)
            }
        }
        trashItems = store.loadTrashItems()
        broadcastSync(.bilineTrashChanged)
        log(.info, tag: "CLEAN", "已二次确认清空 Biline 回收站（共 \(deletedItems.count) 项）。")
        showToast("回收站已清空（\(deletedItems.count) 项）")
    }

    func projectWorkDirIfExists(for projectId: UUID) -> URL? {
        let fm = FileManager.default
        if let proj = (activeProject?.id == projectId ? activeProject : projects.first(where: { $0.id == projectId })),
           let alongsideRoot = alongsideWorkRoot(for: proj) {
            let candidate = alongsideRoot.appendingPathComponent(projectId.uuidString, isDirectory: true)
            if fm.fileExists(atPath: candidate.path) { return candidate }
        }
        let primary = workRoot.appendingPathComponent(projectId.uuidString, isDirectory: true)
        if fm.fileExists(atPath: primary.path) { return primary }
        let fallback = defaultWorkRoot.appendingPathComponent(projectId.uuidString, isDirectory: true)
        return fm.fileExists(atPath: fallback.path) ? fallback : nil
    }

    var displayWorkspaceRootPath: String {
        switch settings.workspaceStorageMode {
        case .alongsideSourceVideo:
            return "与原视频同目录（<原片目录>/Biline_Work）"
        case .customFolder:
            return (workRoot.path as NSString).abbreviatingWithTildeInPath
        case .systemDefault:
            return (defaultWorkRoot.path as NSString).abbreviatingWithTildeInPath
        }
    }

    var isUsingCustomWorkspaceRoot: Bool {
        settings.workspaceStorageMode == .customFolder && !settings.workspaceRootPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func activeProjectSourceDirectoryLabel(_ project: BilineProject) -> String? {
        guard let rawPath = project.videoPath ?? project.sourceSubtitlePath else { return nil }
        let parent = URL(fileURLWithPath: rawPath).deletingLastPathComponent().path
        return (parent as NSString).abbreviatingWithTildeInPath
    }

    /// Clears the batch queue and synchronously moves matching History projects into Biline's safe Trash (never touches original/burned videos).
    func trashBatchQueueProjects(projectIds: [UUID], groupName: String?) {
        let idSet = Set(projectIds)
        let matching = projects.filter { idSet.contains($0.id) }
        guard !matching.isEmpty else {
            showToast("已清空批量队列")
            return
        }
        if matching.count >= 2 {
            let label = (groupName?.isEmpty == false ? groupName! : nil)
                ?? matching.compactMap(\.batchGroupName).first { !$0.isEmpty }
                ?? "批量任务（\(matching.count) 条）"
            let gid = matching.compactMap(\.batchGroupId).first ?? matching[0].id
            deleteBatchGroup(groupId: gid, groupName: label, memberProjects: matching, trashLocalFiles: true)
        } else {
            deleteProject(matching[0], trashLocalFiles: true)
        }
    }

    /// Directly reveals the project's primary video/subtitle file in Finder (selecting the exact .mp4/.mov rather than opening an unselected folder).
    func revealProjectFolderSmart(_ project: BilineProject) {
        if let vPath = project.videoPath, FileManager.default.fileExists(atPath: vPath) {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: vPath)])
            return
        }
        if let sPath = project.sourceSubtitlePath, FileManager.default.fileExists(atPath: sPath) {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: sPath)])
            return
        }
        let dir = projectWorkDirIfExists(for: project.id) ?? projectWorkDir(for: project.id)
        NSWorkspace.shared.open(dir)
    }

    func revealProjectSourceInFinder(_ project: BilineProject) {
        if let vPath = project.videoPath, FileManager.default.fileExists(atPath: vPath) {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: vPath)])
            return
        }
        if let sPath = project.sourceSubtitlePath, FileManager.default.fileExists(atPath: sPath) {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: sPath)])
            return
        }
        revealProjectWorkspaceInFinder(project)
    }

    func revealProjectWorkspaceInFinder(_ project: BilineProject) {
        let dir = projectWorkDirIfExists(for: project.id) ?? projectWorkDir(for: project.id)
        NSWorkspace.shared.open(dir)
    }

    func revealWorkspaceRootInFinder() {
        let root = workRoot
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        NSWorkspace.shared.open(root)
    }

    func copyProjectSourcePath(_ project: BilineProject) {
        let target = project.videoPath ?? project.sourceSubtitlePath ?? (projectWorkDirIfExists(for: project.id) ?? projectWorkDir(for: project.id)).path
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(target, forType: .string)
        showToast("已复制路径到剪贴板")
    }

    private func recordPreviousWorkRootIfNeeded(_ oldRoot: URL, into updated: inout AppSettings) {
        let std = oldRoot.standardizedFileURL.path
        guard !std.isEmpty, std != defaultWorkRoot.standardizedFileURL.path else { return }
        if !updated.previousWorkspaceRoots.contains(std) {
            updated.previousWorkspaceRoots.append(std)
        }
    }

    func setWorkspaceStorageMode(_ mode: WorkspaceStorageMode) {
        let oldRoot = workRoot
        var updated = settings
        recordPreviousWorkRootIfNeeded(oldRoot, into: &updated)
        updated.workspaceStorageMode = mode
        if mode == .customFolder && updated.workspaceRootPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            saveSettings(updated)
            chooseCustomWorkspaceRoot()
            return
        }
        saveSettings(updated)
        let leftover = inactiveWorkCacheBytes()
        if leftover > 0 {
            showToast("工作区已设为：\(mode.title)（旧目录残留 \(Self.formatBytes(leftover)) 缓存，可一键清理）")
        } else {
            showToast("工作区存放模式已设为：\(mode.title)")
        }
    }

    func chooseCustomWorkspaceRoot() {
        let panel = NSOpenPanel()
        panel.title = "选择 Biline 工作区文件夹"
        panel.message = "音频、对轴数据和下载素材将存入 Biline_Work。"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = workRoot
        panel.prompt = "设为工作区目录"
        if panel.runModal() == .OK, let picked = panel.url {
            let oldRoot = workRoot
            var updated = settings
            recordPreviousWorkRootIfNeeded(oldRoot, into: &updated)
            updated.workspaceStorageMode = .customFolder
            updated.workspaceRootPath = picked.path
            saveSettings(updated)
            try? FileManager.default.createDirectory(at: workRoot, withIntermediateDirectories: true)
            let leftover = inactiveWorkCacheBytes()
            if leftover > 0 {
                showToast("已设工作区：\((picked.path as NSString).abbreviatingWithTildeInPath)（旧目录残留 \(Self.formatBytes(leftover)) 可一键清理）")
            } else {
                showToast("已设工作区目录：\((picked.path as NSString).abbreviatingWithTildeInPath)")
            }
        }
    }

    func resetWorkspaceRootToDefault() {
        let oldRoot = workRoot
        var updated = settings
        recordPreviousWorkRootIfNeeded(oldRoot, into: &updated)
        updated.workspaceStorageMode = .systemDefault
        updated.workspaceRootPath = ""
        saveSettings(updated)
        let leftover = inactiveWorkCacheBytes()
        if leftover > 0 {
            showToast("已恢复系统默认路径（旧目录残留 \(Self.formatBytes(leftover)) 缓存可一键清理）")
        } else {
            showToast("已恢复系统默认工作区路径")
        }
    }

    func defaultExportDirectory(for project: BilineProject?) -> URL {
        let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first!
        let srcDir: URL? = {
            guard let vPath = project?.videoPath, FileManager.default.fileExists(atPath: vPath) else { return nil }
            return URL(fileURLWithPath: vPath).deletingLastPathComponent()
        }()
        switch settings.defaultExportDirMode {
        case "desktop":
            return desktop
        case "custom":
            let custom = settings.customExportDirPath.trimmingCharacters(in: .whitespacesAndNewlines)
            if !custom.isEmpty {
                let u = URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true)
                if FileManager.default.fileExists(atPath: u.path) { return u }
            }
            return srcDir ?? desktop
        default:
            return srcDir ?? desktop
        }
    }

    func saveDefaultExportDirectory(mode: String, customPath: String? = nil) {
        var updated = settings
        updated.defaultExportDirMode = mode
        if let customPath {
            updated.customExportDirPath = customPath
        }
        saveSettings(updated)
    }

    func projectLocalFilesBytes(for projectId: UUID) -> Int64 {
        guard let dir = projectWorkDirIfExists(for: projectId) else { return 0 }
        return Self.directorySizeBytes(at: dir)
    }

    private func activePreferredWorkRoots() -> Set<String> {
        var active = Set<String>()
        switch settings.workspaceStorageMode {
        case .systemDefault:
            active.insert(defaultWorkRoot.standardizedFileURL.path)
        case .customFolder:
            active.insert(workRoot.standardizedFileURL.path)
        case .alongsideSourceVideo:
            for p in projects {
                if let a = alongsideWorkRoot(for: p) { active.insert(a.standardizedFileURL.path) }
            }
            if let a = activeProject.flatMap({ alongsideWorkRoot(for: $0) }) {
                active.insert(a.standardizedFileURL.path)
            }
        }
        return active
    }

    private func allCandidateWorkRoots() -> [URL] {
        var seen = Set<String>()
        var roots: [URL] = []
        func add(_ u: URL) {
            let p = u.standardizedFileURL.path
            if seen.insert(p).inserted { roots.append(u) }
        }
        add(defaultWorkRoot)
        add(workRoot)
        for raw in settings.previousWorkspaceRoots {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let u = URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath, isDirectory: true)
            if u.lastPathComponent == "Biline_Work" || u.lastPathComponent == "Work" {
                add(u)
            } else {
                add(u.appendingPathComponent("Biline_Work", isDirectory: true))
            }
        }
        for p in projects {
            if let a = alongsideWorkRoot(for: p) { add(a) }
        }
        if let a = activeProject.flatMap({ alongsideWorkRoot(for: $0) }) { add(a) }
        return roots
    }

    private func inactiveWorkRoots() -> [URL] {
        let activePaths = activePreferredWorkRoots()
        return allCandidateWorkRoots().filter { !activePaths.contains($0.standardizedFileURL.path) }
    }

    func totalManagedWorkBytes() -> Int64 {
        var total: Int64 = 0
        for root in allCandidateWorkRoots() where FileManager.default.fileExists(atPath: root.path) {
            total += Self.directorySizeBytes(at: root)
        }
        return total
    }

    func inactiveWorkCacheBytes() -> Int64 {
        var total: Int64 = 0
        for root in inactiveWorkRoots() where FileManager.default.fileExists(atPath: root.path) {
            total += Self.directorySizeBytes(at: root)
        }
        return total
    }

    private func trashWorkRoots(_ roots: [URL]) -> (trashedDirs: Int, freedBytes: Int64) {
        let fm = FileManager.default
        let inputs = projects.flatMap { [$0.videoPath, $0.sourceSubtitlePath].compactMap { $0 } }
        var trashedDirs = 0
        var freedBytes: Int64 = 0
        for root in roots {
            guard fm.fileExists(atPath: root.path),
                  let children = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else {
                continue
            }
            for dir in children {
                guard (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                      let pid = UUID(uuidString: dir.lastPathComponent) else { continue }
                guard (try? ExportDestination.canTrashWorkDirectory(dir, root: root, projectID: pid, sourcePaths: inputs)) == true else {
                    continue
                }
                let bytes = Self.directorySizeBytes(at: dir)
                if (try? fm.trashItem(at: dir, resultingItemURL: nil)) != nil {
                    trashedDirs += 1
                    freedBytes += bytes
                }
            }
            // Remove empty Biline_Work shell folders so no leftover empty directories remain on disk
            if root.lastPathComponent == "Biline_Work",
               let remaining = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]),
               remaining.isEmpty {
                _ = try? fm.trashItem(at: root, resultingItemURL: nil)
            }
        }
        let existingHistory = settings.previousWorkspaceRoots.filter { raw in
            let p = (raw as NSString).expandingTildeInPath
            return fm.fileExists(atPath: p)
        }
        if existingHistory != settings.previousWorkspaceRoots {
            settings.previousWorkspaceRoots = existingHistory
            try? store.saveSettings(settings)
        }
        return (trashedDirs, freedBytes)
    }

    @discardableResult
    func trashInactiveWorkCaches() -> (trashedDirs: Int, freedBytes: Int64) {
        guard Self.runningProjects.isEmpty else {
            showToast("有工程正在处理中，暂不清理旧目录缓存。")
            return (0, 0)
        }
        let res = trashWorkRoots(inactiveWorkRoots())
        if res.trashedDirs > 0 {
            let readable = Self.formatBytes(res.freedBytes)
            log(.info, tag: "CLEAN", "已将旧工作区的 \(res.trashedDirs) 个残留缓存目录（约 \(readable)）移入废纸篓并移除空目录。")
            showToast("已清理旧工作区残留缓存（\(readable) 已移入废纸篓）")
            objectWillChange.send()
        } else {
            showToast("旧工作区已清空，没有残留缓存")
        }
        return res
    }

    @discardableResult
    func trashAllSafeWorkCaches() -> (trashedDirs: Int, freedBytes: Int64) {
        guard Self.runningProjects.isEmpty else {
            showToast("有工程正在处理中，暂不清理临时缓存。")
            return (0, 0)
        }
        let res = trashWorkRoots(allCandidateWorkRoots())
        if res.trashedDirs > 0 {
            let readable = Self.formatBytes(res.freedBytes)
            log(.info, tag: "CLEAN", "已将 \(res.trashedDirs) 个临时工作缓存目录（约 \(readable)）移入废纸篓，未触碰原视频与 AI 去重缓存。")
            showToast("已将 \(res.trashedDirs) 个临时缓存目录（\(readable)）移入废纸篓")
            objectWillChange.send()
        } else {
            showToast("当前没有可安全清理的临时工作缓存")
        }
        return res
    }

    @discardableResult
    func trashProjectLocalFiles(for project: BilineProject, silent: Bool = false) -> Bool {
        guard !Self.runningProjects.contains(project.id) else {
            if !silent { showToast("该工程正在处理，已保留工作缓存。") }
            return false
        }
        guard let dir = projectWorkDirIfExists(for: project.id) else {
            if !silent { showToast("该工程暂无 Biline 本地缓存文件") }
            return false
        }
        do {
            // A downloaded video can live inside Work. It is still a project's source.
            let root = dir.deletingLastPathComponent()
            let inputs = (projects + [project]).flatMap { [$0.videoPath, $0.sourceSubtitlePath].compactMap { $0 } }
            guard try ExportDestination.canTrashWorkDirectory(dir, root: root, projectID: project.id, sourcePaths: inputs) else {
                if !silent { showToast("目录含源文件或不是独立工作缓存，已保留。") }
                return false
            }
            try FileManager.default.trashItem(at: dir, resultingItemURL: nil)
            if !silent {
                log(.info, tag: "CLEAN", "已将工程「\(project.title)」的本地工作缓存移入废纸篓（未动原视频）。")
                showToast("已将该工程本地缓存移入废纸篓")
            }
            objectWillChange.send()
            return true
        } catch {
            if !silent { showToast("移入废纸篓失败：\(error.localizedDescription)") }
            return false
        }
    }

    func deleteJob(_ job: TaskJob) {
        guard !Self.runningProjects.contains(job.projectId) else { showToast("请先等待该工程的任务结束。"); return }
        do { try store.deleteJob(id: job.id) }
        catch { showToast(error.localizedDescription); return }
        jobs = store.loadJobs()
        broadcastSync(.bilineJobsChanged)
    }

    func clearCompletedJobs() {
        try? store.clearCompletedJobs()
        jobs = store.loadJobs()
        showToast("已清空已完成/已取消的任务记录")
    }

    func clearAllJobs() {
        guard Self.runningProjects.isEmpty else { showToast("有任务正在处理，已保留队列。"); return }
        do { try store.clearAllJobs() }
        catch { showToast(error.localizedDescription); return }
        jobs = []
        broadcastSync(.bilineJobsChanged)
        showToast("已清空全部任务队列记录")
    }

    func clearUsageRecords() {
        guard Self.runningProjects.isEmpty else { showToast("有任务正在处理，已保留账单。"); return }
        do { try store.clearUsageLedger() }
        catch { showToast(error.localizedDescription); return }
        usageRecords = []
        broadcastSync(.bilineJobsChanged)
        let pendingCount = store.loadPendingBudgetReceipts().count
        showToast(pendingCount > 0 ? "已清空账单，保留 \(pendingCount) 条待核预留" : "已清空费用账单记录")
    }

    func clearLogs() {
        do { try store.clearRunLogs() }
        catch { showToast(error.localizedDescription); return }
        logs = []
        showToast("已清空运行日志")
    }

    func clearAllCaches() {
        guard Self.runningProjects.isEmpty else { showToast("有工程正在处理，已保留断点缓存。"); return }
        do { try store.clearAllCaches() }
        catch { showToast(error.localizedDescription); return }
        cacheStats = store.cacheCounts()
        broadcastSync(.bilineJobsChanged)
        log(.info, tag: "CLEAN", "已清空本地翻译缓存与语音转写缓存。")
        showToast("已清空本地翻译与转写缓存")
    }

    static func directorySizeBytes(at url: URL) -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            if let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
               values.isRegularFile == true {
                total += Int64(values.fileSize ?? 0)
            }
        }
        return total
    }

    static func formatBytes(_ bytes: Int64) -> String {
        if bytes <= 0 { return "0 B" }
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }

    // MARK: Player Controls (Clean AVPlayerLayer + Real Volume & FCP J/K/L)

    private func setupPlayerObserver() {
        let interval = CMTime(seconds: 0.05, preferredTimescale: 600)
        observations.player = player
        observations.timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let sec = CMTimeGetSeconds(time)
                if sec.isFinite {
                    let ms = max(0, Int((sec * 1000.0).rounded()))
                    self.currentTimeMs = ms
                    if let stopEndMs = self.gapAuditionEndMs, self.isPlaying, ms >= stopEndMs {
                        self.player.pause()
                        self.isPlaying = false
                        self.gapAuditionEndMs = nil
                    } else if self.loopActiveCue, let cue = self.selectedCue, self.isPlaying, ms >= cue.endMs {
                        self.seek(toMs: cue.startMs, fromCueSelection: true)
                    } else if self.isPlaying {
                        self.syncSelectionToPlayheadIfNeeded()
                    }
                }
                // Keep play button state synced with actual AVPlayer playback status
                let actuallyPlaying = (self.player.rate != 0 && self.player.error == nil)
                if self.isPlaying != actuallyPlaying {
                    self.isPlaying = actuallyPlaying
                }
            }
        }
    }

    func togglePlayPause() {
        guard player.currentItem != nil else {
            showToast("此工程未关联视频，请先导入。")
            return
        }
        if isPlaying {
            player.pause()
            isPlaying = false
            playbackRate = 1.0
        } else {
            if currentTimeMs >= mediaDurationMs - 100 {
                seek(toMs: 0)
            }
            player.volume = volume
            player.isMuted = isMuted
            player.playImmediately(atRate: 1.0)
            isPlaying = true
            playbackRate = 1.0
        }
    }

    func shuttle(delta: Float) {
        guard player.currentItem != nil else { return }
        if delta == 0 {
            player.pause()
            isPlaying = false
            playbackRate = 1.0
            return
        }
        let nextRate: Float
        if delta > 0 {
            nextRate = isPlaying && playbackRate >= 1.0 ? min(4.0, playbackRate * 2.0) : 1.0
        } else {
            nextRate = isPlaying && playbackRate <= -1.0 ? max(-4.0, playbackRate * 2.0) : -1.0
        }
        playbackRate = nextRate
        player.volume = volume
        player.isMuted = isMuted
        player.rate = nextRate
        isPlaying = true
    }

    func stepFrame(forward: Bool) {
        stepFrames(deltaFrames: forward ? 1 : -1)
    }

    /// DaVinci Resolve-style frame stepping (`←/→` = ±1 frame, `Shift+←/→` = ±10 frames).
    func stepFrames(deltaFrames: Int) {
        player.pause()
        isPlaying = false
        seek(toMs: TimelineMath.steppedTime(ms: currentTimeMs, frames: deltaFrames,
                                             fps: activeProject?.fps ?? 24, durationMs: mediaDurationMs))
    }

    /// DaVinci Resolve-style prev/next clip jump (`↑/↓` jumps to previous/next subtitle cue).
    func selectAdjacentCue(delta: Int, seekToCue: Bool = true) {
        let list = filteredCues.isEmpty ? cues : filteredCues
        guard !list.isEmpty else { return }
        let currentIndex = list.firstIndex(where: { $0.id == selectedCueId }) ?? (delta > 0 ? -1 : list.count)
        let nextIndex = max(0, min(list.count - 1, currentIndex + delta))
        let target = list[nextIndex]
        selectedCueId = target.id
        scrollRequestCueId = target.id
        if seekToCue {
            seek(toMs: target.startMs, fromCueSelection: true)
        }
    }

    /// DaVinci Resolve `C` blade shortcut: splits cue under playhead (or selected cue).
    func splitCueAtPlayheadOrSelected() {
        if let under = cues.first(where: { currentTimeMs > $0.startMs + 250 && currentTimeMs < $0.endMs - 250 }) {
            selectedCueId = under.id
            splitSelectedCue()
        } else {
            splitSelectedCue()
        }
    }

    /// DaVinci Resolve `G`/`H` timeline zoom out/in.
    func requestTimelineZoom(factor: Double) {
        timelineZoomStepFactor = factor
        timelineZoomStepNonce &+= 1
    }

    /// DaVinci Resolve `Shift+Z` zoom to fit.
    func requestTimelineZoomFit() {
        timelineZoomFitNonce &+= 1
    }

    /// DaVinci Resolve `N` toggle snapping.
    func toggleMagneticSnap() {
        magneticSnapEnabled.toggle()
        showToast(magneticSnapEnabled ? "时间轴磁吸：已开启 (N)" : "时间轴磁吸：已关闭 (N)")
    }

    /// DaVinci Resolve `Shift+F` / `P` cinema zoomed preview.
    func toggleCinemaPreview() {
        guard activeProject != nil else { return }
        withAnimation(.easeInOut(duration: 0.16)) {
            showCinemaPreview.toggle()
        }
    }

    func seek(toMs ms: Int, fromCueSelection: Bool = false) {
        let clamped = max(0, min(mediaDurationMs, ms))
        currentTimeMs = clamped
        if !fromCueSelection {
            syncSelectionToPlayheadIfNeeded()
        }
        guard player.currentItem != nil else { return }
        let cm = CMTime(seconds: Double(clamped) / 1000.0, preferredTimescale: 600)
        player.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func syncSelectionToPlayheadIfNeeded() {
        // Never yank focus or unpin a row while the user is actively editing inline subtitle text (P1-05)!
        guard autoFollowPlayhead, activeEditingCueId == nil, let active = activeCueAtPlayhead else { return }
        if selectedCueId != active.id {
            selectedCueId = active.id
        }
    }

    func toggleMute() {
        isMuted.toggle()
        if !isMuted && volume < 0.05 {
            volume = 0.85
        }
        player.volume = volume
        player.isMuted = isMuted
    }

    func setVolume(_ newVolume: Float) {
        let clamped = max(0, min(1, newVolume))
        volume = clamped
        isMuted = (clamped <= 0.005)
        player.volume = clamped
        player.isMuted = isMuted
    }

    /// Selection belongs to the editor. The viewer and "current" badge
    /// share the half-open time interval even when there is no AVPlayerItem.
    var activeCueAtPlayhead: SubtitleCue? {
        cues.first { currentTimeMs >= $0.startMs && currentTimeMs < $0.endMs }
    }

    var selectedCue: SubtitleCue? {
        guard let id = selectedCueId else { return nil }
        return cues.first(where: { $0.id == id })
    }

    var overlongCueCount: Int {
        cues.filter { $0.flags.contains(.zhTooLong) || $0.flags.contains(.srcTooLong) }.count
    }

    var untranslatedCueIndices: [Int] {
        cues.indices.filter { cues[$0].hasSourceText && cues[$0].targetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    var translatedCueIndices: [Int] {
        cues.indices.filter { !cues[$0].targetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    var translatedCueCount: Int {
        translatedCueIndices.count
    }

    var polishedCueCount: Int {
        cues.filter(\.isPolished).count
    }

    var humanConfirmedCueCount: Int {
        cues.filter { $0.effectiveReviewState == .humanConfirmed }.count
    }

    var pendingModifiedReviewIndices: [Int] {
        cues.indices.filter { cues[$0].effectiveReviewState == .needsPolishReview }
    }

    var pendingDeltaReviewIndices: [Int] {
        cues.indices.filter { cues[$0].needsTargetedAIReview }
    }

    var pendingDeltaReviewCount: Int {
        pendingDeltaReviewIndices.count
    }

    var suspectedDialogueGapCount: Int {
        suspectedGaps.filter { $0.classification == .suspectedDialogue }.count
    }

    var canUndoCueBatchOperation: Bool {
        !(activeProject?.batchUndoHistory.isEmpty ?? true)
    }

    /// True only while the workspace is actively editing in Studio with no modal sheet or cinema overlay.
    var isStudioInteractionActive: Bool {
        guard selectedSection == .studio, !showCinemaPreview,
              !showImportSheet, !showTranscribeSheet, !showTranslateSheet,
              !showGapRescueSheet, !showSmartMergeSheet, !showExportSheet,
              pendingCostGate == nil else {
            return false
        }
        if let window = workspaceHost?.window, window.attachedSheet != nil {
            return false
        }
        if NSApp?.modalWindow != nil {
            return false
        }
        return true
    }

    /// Strict guard for menu-bar shortcut actions so they never mutate cues from another tab,
    /// underneath a modal sheet, or while a text field holds first-responder focus.
    var canTriggerStudioMenuEdit: Bool {
        guard isStudioInteractionActive else { return false }
        if let window = workspaceHost?.window, StudioFocus.editing(window.firstResponder) {
            return false
        }
        return true
    }

    @discardableResult
    func undoSubtitleFromMenu() -> Bool {
        if let window = workspaceHost?.window, let responder = window.firstResponder, StudioFocus.editing(responder) {
            if let undoManager = (responder as? NSTextView)?.undoManager ?? responder.undoManager ?? window.undoManager,
               undoManager.canUndo {
                undoManager.undo()
            } else {
                NSApp?.sendAction(Selector(("undo:")), to: nil, from: nil)
            }
            return false
        }
        guard canTriggerStudioMenuEdit else { return false }
        return undoLastCueBatchOperation()
    }

    var latestCueBatchUndoLabel: String? {
        activeProject?.batchUndoHistory.last?.label
    }

    func cueMatchesIssueCategory(_ cue: SubtitleCue, category: CueIssueCategory) -> Bool {
        switch category {
        case .all:
            return !cue.flags.isEmpty || cue.needsTargetedAIReview
        case .widthOverflow:
            return cue.flags.contains(.widthOverflow)
        case .needsReview:
            return cue.needsTargetedAIReview || cue.flags.contains(.needsReview)
        case .tooShort:
            return cue.flags.contains(.tooShort)
        case .overlap:
            return cue.flags.contains(.overlap)
        case .charLength:
            return (cue.flags.contains(.zhTooLong) || cue.flags.contains(.srcTooLong)) && !cue.flags.contains(.widthOverflow)
        case .highCPS:
            return cue.flags.contains(.highCPS)
        case .suspectedHallucination:
            return cue.flags.contains(.suspectedHallucination)
        }
    }

    func issueCount(for category: CueIssueCategory) -> Int {
        cues.filter { cueMatchesIssueCategory($0, category: category) }.count
    }

    var selectedCueIndicesSorted: [Int] {
        cues.indices.filter { selectedCueIds.contains(cues[$0].id) }
    }

    func toggleMultiSelectCue(_ id: UUID) {
        if selectedCueIds.contains(id) {
            selectedCueIds.remove(id)
        } else {
            selectedCueIds.insert(id)
        }
    }

    func selectAllUntranslatedCues() {
        selectedCueIds = Set(untranslatedCueIndices.map { cues[$0].id })
        isMultiSelectMode = true
    }

    func selectAllFilteredCues() {
        commitInlineCueEdit(clearPins: true)
        pinnedFilterCueIds.removeAll()
        selectedCueIds = Set(filteredCues.map(\.id))
        isMultiSelectMode = true
    }

    func clearMultiSelection() {
        selectedCueIds.removeAll()
        isMultiSelectMode = false
    }

    func openTranslateSheet(
        mode: StudioTranslationMode? = nil,
        scope: TranslateScopeMode? = nil,
        forceRetranslate: Bool = false
    ) {
        guard !cues.isEmpty else {
            showToast("当前还没有字幕，请先在工作台执行「转写」或导入字幕")
            return
        }
        let resolvedMode: StudioTranslationMode
        if let mode {
            resolvedMode = mode
        } else if forceRetranslate {
            resolvedMode = settings.defaultStudioTranslationMode == .polishExisting ? .translateAndPolish : settings.defaultStudioTranslationMode
        } else if !pendingDeltaReviewIndices.isEmpty && (polishedCueCount > 0 || humanConfirmedCueCount > 0) {
            resolvedMode = .pendingDeltaReview
        } else if untranslatedCueIndices.isEmpty && !translatedCueIndices.isEmpty {
            resolvedMode = .polishExisting
        } else {
            resolvedMode = settings.defaultStudioTranslationMode == .polishExisting ? .translateAndPolish : settings.defaultStudioTranslationMode
        }
        studioTranslationInitialMode = resolvedMode

        if let scope {
            translateSheetInitialScope = scope
        } else if !selectedCueIds.isEmpty {
            translateSheetInitialScope = .selectedCues
        } else if resolvedMode == .pendingDeltaReview {
            translateSheetInitialScope = .untranslatedOnly
        } else if resolvedMode == .polishExisting {
            translateSheetInitialScope = translatedCueIndices.isEmpty ? .allCues : .untranslatedOnly
        } else if !untranslatedCueIndices.isEmpty {
            translateSheetInitialScope = .untranslatedOnly
        } else {
            translateSheetInitialScope = .allCues
        }
        translateSheetForceRetranslate = forceRetranslate
        showTranslateSheet = true
    }

    func openEditorialSheet(scope: EditorialScopeMode? = nil) {
        guard !cues.isEmpty else {
            showToast("当前还没有字幕，请先完成语音转写或导入字幕")
            return
        }
        guard !translatedCueIndices.isEmpty else {
            showToast("没有已译字幕。需要翻译时请在「翻译审校」选择边译边审。")
            return
        }
        let targetMode: StudioTranslationMode = .polishExisting
        let mappedScope: TranslateScopeMode? = {
            guard let scope else { return nil }
            switch scope {
            case .translatedOnly: return .untranslatedOnly
            case .selectedCues: return .selectedCues
            case .customRange: return .customRange
            case .allCues: return .allCues
            }
        }()
        openTranslateSheet(mode: targetMode, scope: mappedScope, forceRetranslate: false)
    }

    /// Strips any existing Chinese/ASCII parenthetical notes so model labels never stack double parentheses like `Model (A) (B)`.
    func cleanModelDisplayName(_ raw: String, badge: String? = nil) -> String {
        var base = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while let range = base.range(of: "\\s*[（(][^（()）]*[）)]\\s*$", options: .regularExpression) {
            let candidate = String(base[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if candidate.isEmpty { break }
            base = candidate
        }
        if let badge, !badge.isEmpty {
            return "\(base) · \(badge)"
        }
        return base
    }

    /// Splits overlong untranslated source cues into clean single-line slots before translation/editorial polish.
    private struct PreparedSelection: Sendable {
        let cues: [SubtitleCue]
        let indices: [Int]?
        let changed: Bool
    }

    private func prepareSingleLineSource(indices: [Int]?, strictSingleLine: Bool) -> PreparedSelection {
        let unchanged = PreparedSelection(cues: cues, indices: indices, changed: false)
        guard strictSingleLine, let project = activeProject, !cues.isEmpty else { return unchanged }
        let targetIds: Set<UUID> = {
            if let indices {
                return Set(indices.compactMap { cues.indices.contains($0) ? cues[$0].id : nil })
            }
            return Set(cues.map(\.id))
        }()
        let preset = project.customStyle
        var updatedCues: [SubtitleCue] = []
        var updatedTargetIds = Set<UUID>()
        var didSplitAny = false

        for cue in cues {
            let isTargeted = targetIds.contains(cue.id)
            let isUntranslated = cue.targetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if isTargeted && isUntranslated && !cue.isProtectedFromAutomatedOverwrite && cue.mergeOrigin == nil && cue.durationMs >= 1400 {
                let splitParts = SegmentationAndQC.splitAllOverlongCues(
                    [cue], preset: preset, videoWidth: project.width, videoHeight: project.height
                )
                if splitParts.count > 1, splitParts.allSatisfy({ $0.startMs >= cue.startMs && $0.endMs <= cue.endMs }) {
                    didSplitAny = true
                    for part in splitParts {
                        updatedCues.append(part)
                        updatedTargetIds.insert(part.id)
                    }
                    continue
                }
            }
            updatedCues.append(cue)
            if isTargeted {
                updatedTargetIds.insert(cue.id)
            }
        }

        guard didSplitAny else { return unchanged }
        for i in updatedCues.indices { updatedCues[i].index = i + 1 }
        let remapped = updatedCues.indices.filter { updatedTargetIds.contains(updatedCues[$0].id) }
        return PreparedSelection(cues: updatedCues, indices: indices == nil ? nil : remapped, changed: true)
    }

    func previewSingleLineSelection(indices: [Int]?, strictSingleLine: Bool) -> (cues: [SubtitleCue], indices: [Int]?) {
        let sel = prepareSingleLineSource(indices: indices, strictSingleLine: strictSingleLine)
        return (sel.cues, sel.indices)
    }

    private func applyApprovedSelection(_ selection: PreparedSelection) -> Bool {
        guard selection.changed else { return true }
        let original = cues
        cues = selection.cues
        guard persistActiveProject(checkingTextInputs: true) else {
            cues = original
            recomputeQC()
            return false
        }
        let ids = Set(cues.map(\.id))
        selectedCueIds.formIntersection(ids)
        if let id = selectedCueId, !ids.contains(id) {
            selectedCueId = selection.indices?.first.map { cues[$0].id } ?? cues.first?.id
        }
        return true
    }

    var filteredCues: [SubtitleCue] {
        let activeGloss = activeProjectGlossaryEntries()
        return cues.filter { cue in
            if cue.id == activeEditingCueId || pinnedFilterCueIds.contains(cue.id) {
                return true
            }
            let matchesFilter: Bool
            switch cueFilter {
            case .all: matchesFilter = true
            case .untranslated:
                matchesFilter = cue.targetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            case .polished:
                matchesFilter = cue.isPolished
            case .overlong: matchesFilter = cue.flags.contains(.zhTooLong) || cue.flags.contains(.srcTooLong) || cue.flags.contains(.widthOverflow)
            case .glossary:
                matchesFilter = cue.flags.contains(.glossaryAffected) || activeGloss.contains { g in
                    SegmentationAndQC.matchesGlossaryTerm(g.sourceTerm, in: cue.sourceText, caseSensitive: g.caseSensitive)
                }
            case .issues:
                matchesFilter = cueMatchesIssueCategory(cue, category: selectedIssueCategory)
            }
            guard matchesFilter else { return false }
            let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            if q.isEmpty { return true }
            return cue.sourceText.localizedCaseInsensitiveContains(q) || cue.targetText.localizedCaseInsensitiveContains(q)
        }
    }

    // MARK: Cue Editing (P0-3 Stable-ID Search-Safe Editing & Cancel/Commit) & QC Actions

    func beginInlineCueEdit(id: UUID) {
        if let prevId = activeEditingCueId, prevId != id {
            commitInlineCueEdit(id: prevId, clearPins: false)
        }
        guard let idx = cues.firstIndex(where: { $0.id == id }) else { return }
        if inlineEditSnapshots[id] == nil {
            inlineEditSnapshots[id] = cues[idx]
        }
        activeEditingCueId = id
        pinnedFilterCueIds.insert(id)
    }

    func updateCueTextInline(id: UUID, sourceText: String? = nil, targetText: String? = nil) {
        guard !cancellingInlineCueIds.contains(id) else { return }
        guard let idx = cues.firstIndex(where: { $0.id == id }) else { return }
        if let prevId = activeEditingCueId, prevId != id {
            commitInlineCueEdit(id: prevId, clearPins: false)
        }
        if inlineEditSnapshots[id] == nil {
            inlineEditSnapshots[id] = cues[idx]
        }
        activeEditingCueId = id
        pinnedFilterCueIds.insert(id)

        var updated = cues[idx]
        var changed = false
        if let newSrc = sourceText, newSrc != updated.sourceText {
            let mirrorSource = isChineseDirectMode && (updated.targetText.isEmpty || updated.targetText == updated.sourceText)
            updated.sourceText = newSrc
            updated.flags.remove(.suspectedHallucination)
            if mirrorSource {
                updated.targetText = newSrc
                updated.flags.remove(.needsReview)
            } else if !updated.targetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                updated.reviewStateOverride = .needsPolishReview
                updated.flags.insert(.needsReview)
            }
            changed = true
        }
        if let newTgt = targetText, newTgt != updated.targetText {
            updated.targetText = newTgt
            let trimmed = newTgt.trimmingCharacters(in: .whitespacesAndNewlines)
            updated.reviewStateOverride = trimmed.isEmpty ? .untranslated : .humanConfirmed
            if !trimmed.isEmpty {
                updated.flags.remove(.needsReview)
                // Detach old AI pre-polish snapshot once human manually finalizes target text so batch AI revert never clobbers it (P0-05)
                updated.prePolishTargetText = nil
            }
            changed = true
        }
        guard changed else { return }
        updated.clearSplitOffsetsIfChanged(from: cues[idx])
        cues[idx] = updated
        _ = persistActiveProject()
    }

    func commitInlineCueEdit(id: UUID? = nil, clearPins: Bool = true) {
        let targetId = id ?? activeEditingCueId
        guard let targetId else {
            if clearPins { pinnedFilterCueIds.removeAll() }
            return
        }
        guard !cancellingInlineCueIds.contains(targetId) else { return }
        let hadSnapshot = inlineEditSnapshots.removeValue(forKey: targetId) != nil
        if activeEditingCueId == targetId {
            activeEditingCueId = nil
        }
        if clearPins {
            pinnedFilterCueIds.remove(targetId)
        }
        if hadSnapshot, hasUnsavedDraft {
            _ = persistActiveProject(checkingTextInputs: true)
        }
    }

    func cancelInlineCueEdit(id: UUID? = nil) {
        let targetId = id ?? activeEditingCueId
        guard let targetId else { return }
        cancellingInlineCueIds.insert(targetId)
        defer { cancellingInlineCueIds.remove(targetId) }
        if let snapshot = inlineEditSnapshots.removeValue(forKey: targetId),
           let idx = cues.firstIndex(where: { $0.id == targetId }) {
            cues[idx] = snapshot
            _ = persistActiveProject()
        }
        if activeEditingCueId == targetId {
            activeEditingCueId = nil
        }
        pinnedFilterCueIds.remove(targetId)
    }

    func cancelActiveInlineCueEdit() {
        cancelInlineCueEdit(id: activeEditingCueId)
    }

    func markCueHumanConfirmed(id: UUID) {
        guard let idx = cues.firstIndex(where: { $0.id == id }) else { return }
        guard !cues[idx].targetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        cues[idx].reviewStateOverride = .humanConfirmed
        cues[idx].flags.remove(.needsReview)
        _ = persistActiveProject()
        showToast("已确认第 \(cues[idx].index) 句，自动复审将跳过。")
    }

    func confirmAllPendingMergedCues() {
        var count = 0
        for idx in cues.indices where cues[idx].effectiveReviewState == .needsPolishReview {
            if !cues[idx].targetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                cues[idx].reviewStateOverride = .humanConfirmed
                cues[idx].flags.remove(.needsReview)
                count += 1
            }
        }
        guard count > 0 else { return }
        _ = persistActiveProject()
        showToast("已确认 \(count) 句，免费。")
    }

    // MARK: P0-1 Full-Timeline Suspected Speech Gap Scan & Batch API Rescue

    func openGapRescueSheet() {
        guard activeProject != nil else {
            showToast("请先打开工程")
            return
        }
        showGapRescueSheet = true
        Task { await scanTimelineSpeechGaps() }
    }

    func activeASRModelId(for engine: TranscriptionEngine, modelOverride: String? = nil) -> String {
        if let m = modelOverride, !m.isEmpty { return m }
        switch engine {
        case .geminiAPI:
            return settings.geminiASRModel.isEmpty ? "gemini-3.8-flash" : settings.geminiASRModel
        case .openAIWhisper:
            return settings.openAIASRModel.isEmpty ? "whisper-1" : settings.openAIASRModel
        case .localWhisper:
            return TranscriptionService.discoverWhisperModels(extraPath: settings.whisperModelPath).first?.lastPathComponent ?? "local-whisper"
        case .localAppleSpeech:
            return "Apple Speech"
        }
    }

    var pendingResidualSubWindows: [ResidualSubWindowProposal] {
        guard let project = activeProject else { return [] }
        let liveCueIds = Set(cues.map(\.id))
        let records = project.completedGapRescues
        var out: [ResidualSubWindowProposal] = []
        var seen = Set<String>()
        for (recIdx, rec) in records.enumerated() where rec.coverageState == .partialUncovered {
            guard rec.producedCueIds.isEmpty || !liveCueIds.isDisjoint(with: rec.producedCueIds) else { continue }
            for sub in rec.residualSubWindows {
                let subLen = max(1, sub.endMs - sub.startMs)
                // Only a LATER rescue (`otherIdx > recIdx`) whose produced cues still exist on the timeline
                // can clear an earlier residual sub-window (`P1-02` `testNestedWindowsAndMissingProducts`)!
                let coveredByLater = records.enumerated().contains { otherIdx, other in
                    guard otherIdx > recIdx,
                         other.coverageState.isAppliedWithSpeech,
                         other.insertedCount > 0 else { return false }
                    let hasLiveProducts = other.producedCueIds.isEmpty
                        ? cues.contains { $0.endMs > other.startMs + 40 && $0.startMs < other.endMs - 40 }
                        : other.producedCueIds.contains { liveCueIds.contains($0) }
                    guard hasLiveProducts else { return false }
                    let overlap = min(other.endMs, sub.endMs) - max(other.startMs, sub.startMs)
                    guard overlap >= Int(Double(subLen) * 0.65) else { return false }
                    if other.coverageState == .partialUncovered {
                        return !other.residualSubWindows.isEmpty
                    }
                    return true
                }
                if !coveredByLater && seen.insert(sub.id).inserted {
                    out.append(sub)
                }
            }
        }
        return out.sorted { $0.startMs < $1.startMs }
    }

    func splitIntervalIntoVoiceIslands(startMs: Int, endMs: Int, visualTransitionMs: [Int] = []) -> [(startMs: Int, endMs: Int)] {
        TimelineGapDetector.proposeVoiceIslandSubWindows(
            in: (startMs, endMs),
            profileBins: audioProfile.samples?.bins ?? [],
            binMs: 50,
            referenceCues: cues,
            visualTransitionMs: visualTransitionMs
        ).map { (startMs: $0.startMs, endMs: $0.endMs) }
    }

    func splitIntervalIntoVoiceIslandsAsync(startMs: Int, endMs: Int) async -> [(startMs: Int, endMs: Int)] {
        await proposeVoiceIslandSubWindowsAsync(startMs: startMs, endMs: endMs).map { (startMs: $0.startMs, endMs: $0.endMs) }
    }

    func proposeVoiceIslandSubWindowsAsync(startMs: Int, endMs: Int) async -> [ResidualSubWindowProposal] {
        let boundId = activeProject?.id
        let boundPath = activeProject?.videoPath
        var cuts: [Int] = []
        if let vPath = boundPath, FileManager.default.fileExists(atPath: vPath) {
            cuts = await TimelineGapDetector.detectVisualTransitionTimestampsMs(
                from: URL(fileURLWithPath: vPath),
                in: (startMs, endMs)
            )
            guard activeProject?.id == boundId, activeProject?.videoPath == boundPath else { return [] }
        }
        return TimelineGapDetector.proposeVoiceIslandSubWindows(
            in: (startMs, endMs),
            profileBins: audioProfile.samples?.bins ?? [],
            binMs: 50,
            referenceCues: cues,
            visualTransitionMs: cuts
        )
    }

    func isGapIntervalAlreadyCompleted(
        engine: TranscriptionEngine,
        modelOverride: String? = nil,
        language: String,
        startMs: Int,
        endMs: Int
    ) -> Bool {
        guard let project = activeProject else { return false }
        let modelId = activeASRModelId(for: engine, modelOverride: modelOverride)
        let matching = project.completedGapRescues.filter {
            $0.matchesRequest(
                engineRawValue: engine.rawValue,
                modelId: modelId,
                language: language,
                startMs: startMs,
                endMs: endMs
            )
        }
        guard let latest = matching.last else { return false }
        // Empty / 0-cue / failed insertions are NEVER locked as completed!
        guard latest.insertedCount > 0, latest.coverageState.isAppliedWithSpeech else {
            return false
        }
        let currentCueIds = Set(cues.map(\.id))
        if !latest.producedCueIds.isEmpty {
            return latest.producedCueIds.contains { currentCueIds.contains($0) }
        }
        return cues.contains { $0.endMs > startMs + 40 && $0.startMs < endMs - 40 }
    }

    struct GapRescueRequestItem: Sendable, Hashable {
        var startMs: Int
        var endMs: Int
        var recognitionPreRollMs: Int
        var language: String?
        var parentRangeMs: (Int, Int)?

        init(startMs: Int, endMs: Int, recognitionPreRollMs: Int = 0, language: String? = nil, parentRangeMs: (Int, Int)? = nil) {
            self.startMs = startMs
            self.endMs = endMs
            self.recognitionPreRollMs = max(0, recognitionPreRollMs)
            self.language = language
            self.parentRangeMs = parentRangeMs
        }

        static func == (lhs: GapRescueRequestItem, rhs: GapRescueRequestItem) -> Bool {
            lhs.startMs == rhs.startMs
                && lhs.endMs == rhs.endMs
                && lhs.recognitionPreRollMs == rhs.recognitionPreRollMs
                && lhs.language == rhs.language
                && lhs.parentRangeMs?.0 == rhs.parentRangeMs?.0
                && lhs.parentRangeMs?.1 == rhs.parentRangeMs?.1
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(startMs)
            hasher.combine(endMs)
            hasher.combine(recognitionPreRollMs)
            hasher.combine(language)
            hasher.combine(parentRangeMs?.0)
            hasher.combine(parentRangeMs?.1)
        }
    }

    func startApprovedGapRetranscription(
        approvedProjectId: UUID,
        approvedMediaPath: String,
        approvedRevision: Double?,
        requests: [GapRescueRequestItem],
        engine: TranscriptionEngine,
        modelOverride: String? = nil,
        defaultLanguage: String = "auto",
        autoChainLocalPolish: Bool = false
    ) {
        guard !isBusy, saveProblem == nil,
              activeProject?.id == approvedProjectId,
              activeProject?.videoPath == approvedMediaPath,
              cueRevision == approvedRevision else { return }
        guard let stamp = try? MediaStamp(URL(fileURLWithPath: approvedMediaPath)) else {
            showToast("无法核实原片，请检查视频关联后再补转。")
            return
        }
        guard audioProfile.stamp == nil || audioProfile.stamp == stamp else {
            stopWorkspaceChecks()
            suspectedGaps = []
            showToast("原片已变化，请重新试听后再补转。")
            return
        }
        runningTaskHandle?.cancel()
        runningTaskHandle = Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await self.executeBatchGapRetranscription(
                requests: requests,
                engine: engine,
                modelOverride: modelOverride,
                defaultLanguage: defaultLanguage,
                autoChainLocalPolish: autoChainLocalPolish,
                boundProjectId: approvedProjectId,
                boundMediaPath: approvedMediaPath,
                boundInitialRevision: approvedRevision, approvedStamp: stamp
            )
        }
    }

    /// Previews `[startMs, endMs]` locally on the workspace player without unmuting or touching system volume.
    func previewGapInterval(startMs: Int, endMs: Int, autoPlay: Bool = true) {
        let clampedStart = max(0, min(mediaDurationMs, startMs))
        let clampedEnd = max(clampedStart + 200, min(mediaDurationMs, endMs))
        gapAuditionEndMs = clampedEnd
        seek(toMs: clampedStart, fromCueSelection: true)
        if autoPlay && player.currentItem != nil && !isPlaying {
            player.volume = volume
            player.isMuted = isMuted
            player.playImmediately(atRate: 1.0)
            isPlaying = true
            playbackRate = 1.0
        }
    }

    func stopGapAudition() {
        gapAuditionEndMs = nil
        if isPlaying {
            player.pause()
            isPlaying = false
        }
    }

    @discardableResult
    func runBatchGapRetranscription(
        intervals: [(startMs: Int, endMs: Int)],
        engine: TranscriptionEngine,
        modelOverride: String? = nil,
        language: String = "auto",
        autoChainLocalPolish: Bool = false
    ) async -> (insertedCues: [SubtitleCue], skippedDuplicateCount: Int, actualCostUSD: Double) {
        // Reject unapproved queued tasks that were scheduled before a synchronous project switch (`P0-02` switch-before-start)
        if pendingProjectSwitchFence != nil {
            return ([], 0, 0)
        }
        guard let project = activeProject, let vPath = project.videoPath else {
            showToast("当前工程尚未绑定本地视频文件")
            return ([], 0, 0)
        }
        let items = intervals.map { GapRescueRequestItem(startMs: $0.startMs, endMs: $0.endMs, language: language) }
        return await executeBatchGapRetranscription(
            requests: items,
            engine: engine,
            modelOverride: modelOverride,
            defaultLanguage: language,
            autoChainLocalPolish: autoChainLocalPolish,
            boundProjectId: project.id,
            boundMediaPath: vPath,
            boundInitialRevision: cueRevision
        )
    }

    @discardableResult
    func executeBatchGapRetranscription(
        requests: [GapRescueRequestItem],
        engine: TranscriptionEngine,
        modelOverride: String? = nil,
        defaultLanguage: String = "auto",
        autoChainLocalPolish: Bool = false,
        boundProjectId: UUID,
        boundMediaPath: String,
        boundInitialRevision: Double?, approvedStamp: MediaStamp? = nil
    ) async -> (insertedCues: [SubtitleCue], skippedDuplicateCount: Int, actualCostUSD: Double) {
        // Verify bound project, media, and subtitle revision BEFORE committing any active inline edit (`P0-A` `testQueuedWork`)!
        guard activeProject?.id == boundProjectId,
              activeProject?.videoPath == boundMediaPath,
              cueRevision == boundInitialRevision else {
            showToast("工程或字幕版本已变更，已安全取消过期的补转请求")
            return ([], 0, 0)
        }
        commitInlineCueEdit(clearPins: true)
        let boundRevisionAfterCommit = cueRevision
        guard var project = activeProject,
              project.id == boundProjectId,
              let vPath = project.videoPath,
              vPath == boundMediaPath,
              FileManager.default.fileExists(atPath: vPath) else {
            showToast("工程或字幕版本已变更，已安全取消过期的补转请求")
            return ([], 0, 0)
        }
        guard !isBusy, saveProblem == nil else {
            showToast("当前工程正在执行其他任务或有草稿冲突")
            return ([], 0, 0)
        }

        // Probe real media duration from disk so out-of-bounds intervals (e.g. 9.8–11.0s on a 7.0s file) are strictly rejected (`P0-01`)
        let mediaURL = URL(fileURLWithPath: vPath)
        guard let sourceStamp = try? MediaStamp(mediaURL),
              approvedStamp == nil || approvedStamp == sourceStamp else {
            showToast("补转原片已变化，请核实文件后重新选择区间。")
            return ([], 0, 0)
        }
        let probedAssetMs: Int? = await {
            let asset = AVURLAsset(url: mediaURL)
            guard let dur = try? await asset.load(.duration) else { return nil }
            let sec = CMTimeGetSeconds(dur)
            guard sec.isFinite, sec > 0 else { return nil }
            return Int((sec * 1000.0).rounded())
        }()

        // Re-verify project identity & revision right after async duration probe!
        guard let refreshedProj = activeProject,
              refreshedProj.id == boundProjectId,
              refreshedProj.videoPath == boundMediaPath,
              cueRevision == boundRevisionAfterCommit,
              !isBusy, saveProblem == nil else {
            return ([], 0, 0)
        }
        project = refreshedProj

        let assetCapMs = probedAssetMs ?? max(1, Int((project.durationSeconds * 1000.0).rounded()), mediaDurationMs)
        let resolvedModel = activeASRModelId(for: engine, modelOverride: modelOverride)

        var pendingRequests: [GapRescueRequestItem] = []
        var seenInRequest = Set<String>()
        var skippedDuplicates = 0
        var rejectedInvalidCount = 0

        for raw in requests {
            let reqLang = (raw.language?.isEmpty == false) ? raw.language! : defaultLanguage
            // Strict validation: never clamp an out-of-bounds start time into a different audio tail (`P0-01`)!
            guard raw.startMs >= 0,
                  raw.endMs > raw.startMs,
                  (raw.endMs - raw.startMs) >= 200,
                  raw.startMs < assetCapMs - 50 else {
                rejectedInvalidCount += 1
                continue
            }
            let clampedEnd = min(assetCapMs, raw.endMs)
            guard clampedEnd - raw.startMs >= 200 else {
                rejectedInvalidCount += 1
                continue
            }
            let key = "\(raw.startMs)-\(clampedEnd)-\(reqLang.lowercased())"
            guard seenInRequest.insert(key).inserted else {
                skippedDuplicates += 1
                continue
            }
            if isGapIntervalAlreadyCompleted(engine: engine, modelOverride: resolvedModel, language: reqLang, startMs: raw.startMs, endMs: clampedEnd) {
                skippedDuplicates += 1
                continue
            }
            pendingRequests.append(GapRescueRequestItem(
                startMs: raw.startMs,
                endMs: clampedEnd,
                recognitionPreRollMs: raw.recognitionPreRollMs,
                language: reqLang,
                parentRangeMs: raw.parentRangeMs
            ))
        }

        pendingRequests.sort { $0.startMs < $1.startMs }
        // Deduplicate parent intervals that enclose an explicitly queued child sub-window so parent + child never double-run (`P0-01`)
        if pendingRequests.count >= 2 {
            pendingRequests = pendingRequests.filter { candidate in
                let candDur = candidate.endMs - candidate.startMs
                let enclosesSmallerChild = pendingRequests.contains { other in
                    guard other != candidate else { return false }
                    let otherDur = other.endMs - other.startMs
                    guard otherDur < candDur - 150 else { return false }
                    return other.startMs >= candidate.startMs - 80 && other.endMs <= candidate.endMs + 80
                }
                return !enclosesSmallerChild
            }
        }
        guard !pendingRequests.isEmpty else {
            if rejectedInvalidCount > 0 && skippedDuplicates == 0 {
                showToast("区间无效或不足 0.2 秒，未发送请求。")
            } else {
                showToast("所选区间已完成，未重复发送。")
            }
            return ([], skippedDuplicates, 0)
        }

        var effectiveSettings = settings
        effectiveSettings.transcriptionEngine = engine
        if let m = modelOverride, !m.isEmpty {
            if engine == .geminiAPI { effectiveSettings.geminiASRModel = m }
            else if engine == .openAIWhisper { effectiveSettings.openAIASRModel = m }
        }

        if engine.isCloudAPI {
            let firstDurSec = Double(pendingRequests[0].endMs - pendingRequests[0].startMs + pendingRequests[0].recognitionPreRollMs) / 1000.0
            let firstEst = TranscriptionService.estimateCost(durationSeconds: firstDurSec, engine: engine, settings: effectiveSettings).estimatedCostUSD
            let currentSpend = ((try? store.monthSpendUSD()) ?? monthSpendUSD) + ((try? store.heldBudgetUSD()) ?? 0)
            if settings.monthlyBudgetLimitUSD > 0 && (currentSpend >= settings.monthlyBudgetLimitUSD || currentSpend + firstEst > settings.monthlyBudgetLimitUSD + 1e-9) {
                showToast(String(format: "本月已用及预留 $%.4f，预计超出 $%.2f 上限，未发送。", currentSpend, settings.monthlyBudgetLimitUSD))
                return ([], skippedDuplicates, 0)
            }
        }

        var job = TaskJob(
            projectId: project.id,
            projectTitle: project.title,
            kind: "transcribe",
            status: .running,
            progress: 0.05,
            currentStage: .transcribe,
            totalChunks: pendingRequests.count,
            detailMessage: "正在批量补转 \(pendingRequests.count) 个漏句区间（\(resolvedModel)）…"
        )
        cancelledJobIds.remove(job.id)
        guard beginJob(project.id, jobId: job.id) else {
            return ([], skippedDuplicates, 0)
        }
        let jobId = job.id
        var finishedNormally = false
        defer {
            cancelledJobIds.remove(jobId)
            if !finishedNormally { endJob(project.id) }
        }
        upsertJob(job)
        setBusy(true, label: "局部补转 \(pendingRequests.count) 个区间中…", progress: 0.05)
        liveTask = LiveTaskBanner(
            kind: .transcribe,
            phase: .running,
            title: "正在局部补转 \(pendingRequests.count) 个区间 · \(resolvedModel)",
            subtitle: "保留区间外全部原字幕、译文与时间码不动…",
            progress: 0.05,
            completedCount: 0,
            totalCount: pendingRequests.count,
            startedAt: Date()
        )

        // Ensure acoustic profile is available for post-rescue coverage diagnosis (`P1-01`)
        let profileBins = await audioProfile.load(mediaURL)?.bins ?? []

        var allInserted: [SubtitleCue] = []
        var totalCost = 0.0
        var totalSaved = 0.0
        var partialWarningCount = 0
        var rejectedCount = 0
        var hasPendingReceipt = false
        var expectedRevision = boundRevisionAfterCommit
        let applicableGlossary = glossaryEntries(forPackId: project.selectedGlossaryPackId, projectId: project.id)
        let baseWorkDir = projectWorkDir(for: project.id).appendingPathComponent("gap_rescues", isDirectory: true)

        do {
            for (idx, item) in pendingRequests.enumerated() {
                if Task.isCancelled || cancelledJobIds.contains(jobId) {
                    throw CancellationError()
                }
                guard activeProject?.id == boundProjectId,
                      activeProject?.videoPath == boundMediaPath,
                      transcriptionStillCurrent(revision: expectedRevision, job: &job) else {
                    return (allInserted, skippedDuplicates, totalCost)
                }

                let range = (startMs: item.startMs, endMs: item.endMs)
                let reqLang = item.language ?? defaultLanguage
                let rl = "\(PacificTime.formatTimecode(ms: range.startMs))–\(PacificTime.formatTimecode(ms: range.endMs))"
                let basePct = Double(idx) / Double(max(1, pendingRequests.count))
                liveTask?.subtitle = "正在补转第 \(idx + 1)/\(pendingRequests.count) 段（\(rl) · \(reqLang)）…"
                liveTask?.progress = max(0.05, basePct)

                let input = try TaskLifecycleGuards.TranscriptionInput(
                    projectId: boundProjectId, revision: expectedRevision, url: mediaURL, stamp: sourceStamp, store: store)
                let res: TranscriptionResult
                do {
                    res = try await TranscriptionService.transcribe(
                        videoURL: mediaURL,
                        engine: engine,
                        language: reqLang,
                        videoTitle: project.title,
                        glossary: applicableGlossary,
                        timeRangeMs: range,
                        recognitionPreRollMs: item.recognitionPreRollMs,
                        settings: effectiveSettings,
                        preset: project.customStyle,
                        workingDir: baseWorkDir.appendingPathComponent("\(range.startMs)_\(range.endMs)_\(reqLang)", isDirectory: true),
                        store: store,
                        keyStore: keyStore,
                        transport: transport,
                        allowCloudIntroForLocal: false,
                        usageProject: project,
                        input: input,
                        reviewIntro: { [weak self] proposal in
                            await self?.requestIntroDecision(proposal, jobId: jobId) ?? .skip
                        },
                        onProgress: nil
                    )
                } catch IntroReviewError.skipped {
                    // Opening audition was skipped or not confirmed -> 0 requests, 0 completion lock!
                    showToast("片头区间未完成试听确认，已跳过发送（$0.00）")
                    continue
                }

                totalCost += res.actualCostUSD
                totalSaved += res.savedByCacheUSD
                usageRecords = store.loadUsageRecords()

                if Task.isCancelled || cancelledJobIds.contains(jobId) {
                    throw CancellationError()
                }
                guard activeProject?.id == boundProjectId,
                      activeProject?.videoPath == boundMediaPath,
                      transcriptionStillCurrent(revision: expectedRevision, job: &job) else {
                    return (allInserted, skippedDuplicates, totalCost)
                }

                try input.verify()
                let beforeSplice = cues
                rejectedCount += res.rejectedNonSpeechCount
                hasPendingReceipt = hasPendingReceipt || res.hasPendingReceipt
                if rejectedCount > 0 {
                    liveTask?.subtitle = "已自动拦截 \(rejectedCount) 条无人声幻觉"
                }
                var incoming = res.cues.map { raw -> SubtitleCue in
                    var copy = raw
                    copy.reviewStateOverride = .untranslated
                    return copy
                }
                incoming = TimelineGapDetector.flagAmbiguousShortRescueCues(
                    incoming,
                    rescueWindowMs: max(200, range.endMs - range.startMs)
                )
                if let wf = waveform, !incoming.isEmpty {
                    incoming = SegmentationAndQC.snapCuesToWaveformVAD(
                        cues: incoming,
                        waveform: wf,
                        maxSnapWindowMs: engine == .geminiAPI ? 260 : 180
                    )
                }

                // Identify mutable draft cues ONLY from prior incomplete parent rescues covering this sub-window (`P1-01`)
                let mutableParentDraftIds: Set<UUID> = Set(
                    project.completedGapRescues
                        .filter { rec in
                            rec.coverageState == .partialUncovered
                                && rec.startMs <= range.startMs + 80
                                && rec.endMs >= range.endMs - 80
                        }
                        .flatMap(\.producedCueIds)
                )

                var insertedThisRange: [SubtitleCue] = []
                if !incoming.isEmpty {
                    do {
                        let spliced = try TranscriptionService.replacingCues(
                            existing: cues,
                            incoming: incoming,
                            range: range,
                            wholeFile: false,
                            mutableDraftCueIds: mutableParentDraftIds
                        )
                        cues = spliced.cues
                        insertedThisRange = spliced.inserted
                    } catch {
                        // Splice rejected -> do NOT lock interval as completed (`P1-02`)!
                        log(.warning, tag: "ASR", "区间 \(rl) 未合并（\(error.localizedDescription)），保留原字幕并允许后续重试。")
                    }
                }

                // Evaluate actual voiced speech coverage inside `range` (`P1-01` & `P1-02`)
                let coverageEval = TimelineGapDetector.analyzeRescueCoverage(
                    requestedRange: range,
                    insertedCues: insertedThisRange,
                    profileBins: profileBins,
                    binMs: 50,
                    referenceCues: cues
                )
                if coverageEval.state == .partialUncovered {
                    partialWarningCount += 1
                }

                // Only persist completion record when valid dialogue cues were actually spliced onto the track!
                if !insertedThisRange.isEmpty {
                    project.completedGapRescues.append(CompletedGapRescueRecord(
                        engineRawValue: engine.rawValue,
                        modelId: resolvedModel,
                        language: reqLang,
                        startMs: range.startMs,
                        endMs: range.endMs,
                        insertedCount: insertedThisRange.count,
                        coverageState: coverageEval.state,
                        voicedCoverageRatio: coverageEval.voicedCoverageRatio,
                        residualSubWindows: coverageEval.residualSubWindows,
                        producedCueIds: insertedThisRange.map(\.id)
                    ))
                    let prior = activeProject
                    activeProject = project
                    guard persistActiveProject(checkingSourceStamp: sourceStamp) else {
                        activeProject = prior
                        cues = beforeSplice
                        recomputeQC()
                        stopForDraftConflict(&job)
                        return (allInserted, skippedDuplicates, totalCost)
                    }
                    allInserted.append(contentsOf: insertedThisRange)
                    expectedRevision = cueRevision
                }

                let doneFrac = Double(idx + 1) / Double(pendingRequests.count)
                liveTask?.completedCount = idx + 1
                liveTask?.progress = doneFrac
                liveTask?.actualCostUSD = totalCost
                liveTask?.savedByCacheUSD = totalSaved
                job.completedChunks = idx + 1
                job.progress = doneFrac
                job.actualCostUSD = totalCost
                job.detailMessage = "补转 \(idx + 1)/\(pendingRequests.count) 段 · 新增 \(allInserted.count) 句 · 拦截 \(rejectedCount) 条"
                upsertJob(job)
            }

            usageRecords = store.loadUsageRecords()
            cacheStats = store.cacheCounts()
            if let firstNew = allInserted.first {
                selectedCueId = firstNew.id
                scrollRequestCueId = firstNew.id
            }

            let billing = Self.transcriptionCharge(totalCost, pending: hasPendingReceipt)
            let residualTotal = pendingResidualSubWindows.count
            let rejectedNote = rejectedCount > 0 ? " · 已自动拦截 \(rejectedCount) 条无人声幻觉" : ""
            job.status = .completed
            job.progress = 1.0
            job.detailMessage = String(
                format: "补转 %d 段%@ · 新增 %d 句 · %@",
                pendingRequests.count,
                residualTotal > 0 ? "（待试听 \(residualTotal) 处）" : "完成",
                allInserted.count,
                billing
            ) + rejectedNote
            upsertJob(job)

            liveTask = LiveTaskBanner(
                kind: .transcribe,
                phase: .completed,
                title: allInserted.isEmpty
                    ? "未识别到可用对白，原稿已保留"
                    : (partialWarningCount > 0
                        ? "新增 \(allInserted.count) 句 · 另有 \(residualTotal) 处可试听"
                        : "补转完成 · 新增 \(allInserted.count) 句"),
                subtitle: String(
                    format: "已处理 %d 段%@ · %@",
                    pendingRequests.count,
                    skippedDuplicates > 0 ? "（跳过 \(skippedDuplicates) 段）" : "",
                    billing
                ) + rejectedNote,
                progress: 1.0,
                completedCount: pendingRequests.count,
                totalCount: pendingRequests.count,
                actualCostUSD: totalCost,
                savedByCacheUSD: totalSaved,
                latestCueId: allInserted.first?.id
            )
            log(.success, tag: "ASR", job.detailMessage)

            endJob(project.id)
            finishedNormally = true

            await scanTimelineSpeechGaps(forceRescanAudio: false)
            guard activeProject?.id == boundProjectId, activeProject?.videoPath == boundMediaPath else {
                return (allInserted, skippedDuplicates, totalCost)
            }
            refreshSmartMergeProposals()

            if autoChainLocalPolish, !allInserted.isEmpty, !isChineseDirectMode {
                let newIds = Set(allInserted.map(\.id))
                requestPendingDeltaPolish(onlyCueIds: newIds, skipCostGate: false)
            }
            return (allInserted, skippedDuplicates, totalCost)
        } catch is CancellationError {
            usageRecords = store.loadUsageRecords()
            job.status = .pausedResumable
            job.detailMessage = "已保存补转进度，请核对在途费用。"
            upsertJob(job)
            liveTask?.phase = .paused
            liveTask?.title = "局部补转已暂停 · 已新增 \(allInserted.count) 句"
            liveTask?.subtitle = "已停止发送，已发请求请查服务商账单。"
            liveTask?.canResume = false
            return (allInserted, skippedDuplicates, totalCost)
        } catch {
            usageRecords = store.loadUsageRecords()
            job.status = .pausedResumable
            job.errorMessage = error.localizedDescription
            upsertJob(job)
            liveTask?.phase = .failed
            liveTask?.title = "局部补转中断（若服务端已返回计费，已记入账单）"
            liveTask?.errorReason = error.localizedDescription
            showToast(error.localizedDescription)
            return (allInserted, skippedDuplicates, totalCost)
        }
    }

    // MARK: P0-2 Smart Fragment Merge, Batch Undo & P1-2 Short-Cue Extension

    func openSmartMergeSheet() {
        guard !cues.isEmpty else {
            showToast("当前还没有字幕条目")
            return
        }
        commitInlineCueEdit(clearPins: true)
        refreshSmartMergeProposals()
        showSmartMergeSheet = true
    }

    func refreshSmartMergeProposals() {
        guard let project = activeProject, cues.count >= 2 else {
            smartMergeProposals = []
            return
        }
        smartMergeProposals = SmartCueMerger.recommendMerges(
            cues: cues,
            preset: project.customStyle,
            videoWidth: project.width,
            videoHeight: project.height
        )
    }

    @discardableResult
    func applySmartMergeBatch(
        acceptedPairIds: Set<String>,
        customTargetsByPairId: [String: String] = [:],
        label: String? = nil
    ) -> Int {
        guard var project = activeProject, !isBusy, saveProblem == nil, !acceptedPairIds.isEmpty else {
            return 0
        }
        commitInlineCueEdit(clearPins: true)
        let beforeCues = cues
        let result = SmartCueMerger.applySelectedMergesWithUndoGroups(
            cues: beforeCues,
            acceptedPairIds: acceptedPairIds,
            customTargetsByPairId: customTargetsByPairId
        )
        guard result.mergedCount > 0 else { return 0 }

        let snapshotLabel = label ?? "智能合并 \(result.mergedCount) 组碎句（\(beforeCues.count) → \(result.cues.count) 句）"
        project.batchUndoHistory.append(CueBatchUndoSnapshot(
            label: snapshotLabel,
            replacementGroups: result.undoGroups,
            previousCues: []
        ))
        if project.batchUndoHistory.count > 8 {
            project.batchUndoHistory.removeFirst(project.batchUndoHistory.count - 8)
        }

        cues = result.cues
        activeProject = project
        guard persistActiveProject() else {
            cues = beforeCues
            recomputeQC()
            return 0
        }
        if let sid = selectedCueId, !cues.contains(where: { $0.id == sid }) {
            selectedCueId = cues.first?.id
        }
        refreshSmartMergeProposals()
        log(.success, tag: "MERGE", "\(snapshotLabel)，原已审校句保持不变，合并句已标为「已改待复审」。")
        showToast("已合并 \(result.mergedCount) 组碎句（\(beforeCues.count) → \(cues.count) 句，可随时整批撤销）")
        return result.mergedCount
    }

    @discardableResult
    func undoLastCueBatchOperation() -> Bool {
        guard !isBusy, saveProblem == nil else {
            showToast("当前有任务运行中或草稿冲突，暂不能撤销")
            return false
        }
        guard refreshStudioProject() else { return false }
        commitInlineCueEdit(clearPins: true)
        guard saveProblem == nil, var project = activeProject else { return false }
        guard let snapshot = project.batchUndoHistory.last else {
            showToast("当前没有可撤销的批量操作记录")
            return false
        }
        let beforeUndoCount = cues.count

        let nextCues: [SubtitleCue]
        if let deletion = snapshot.deletion {
            guard let restored = deletion.restored(into: cues) else {
                showToast("原位置已有新字幕，未覆盖。请先移开再撤销。")
                return false
            }
            nextCues = restored
        } else if !snapshot.replacementGroups.isEmpty {
            // Targeted UUID-scoped undo (`P0-03`): ONLY revert the exact UUIDs produced by that batch op,
            // leaving any subsequent edits to other cues OR newly rescued gap cues 100% untouched!
            var groupByFirstId: [UUID: CueUndoReplacementGroup] = [:]
            var secondaryIds = Set<UUID>()
            for grp in snapshot.replacementGroups {
                guard let firstId = grp.producedCueIds.first else { continue }
                groupByFirstId[firstId] = grp
                for extraId in grp.producedCueIds.dropFirst() {
                    secondaryIds.insert(extraId)
                }
            }
            let currentIdSet = Set(cues.map(\.id))
            guard groupByFirstId.keys.contains(where: { currentIdSet.contains($0) }) else {
                showToast("相关字幕已替换或删除，已跳过旧记录。")
                project.batchUndoHistory.removeLast()
                activeProject = project
                _ = persistActiveProject()
                return false
            }

            var rebuilt: [SubtitleCue] = []
            rebuilt.reserveCapacity(cues.count + snapshot.replacementGroups.count)
            var appliedGroups = 0
            for cue in cues {
                if secondaryIds.contains(cue.id) {
                    continue
                }
                if let grp = groupByFirstId[cue.id] {
                    // Protect ANY post-batch modification (source text, target text, timecode, lock, human confirmation, or vertical placement) (`P0-A`).
                    // Timing-only undo preserves orthogonal manual vertical placement adjustments while restoring startMs/endMs!
                    guard let restored = grp.safeRestoredCues(for: cue) else {
                        rebuilt.append(cue)
                        continue
                    }
                    rebuilt.append(contentsOf: restored)
                    appliedGroups += 1
                } else {
                    rebuilt.append(cue)
                }
            }
            guard appliedGroups > 0 else {
                showToast("合并句已被人工定稿修改，为防丢稿未回退人工定稿")
                return false
            }
            rebuilt.sort { $0.startMs < $1.startMs }
            for i in rebuilt.indices { rebuilt[i].index = i + 1 }
            nextCues = rebuilt
        } else if !snapshot.previousCues.isEmpty {
            // Legacy whole-track snapshots have no expected post-edit rows. They cannot
            // safely replace a newer draft, even if all surviving UUIDs still match.
            showToast("旧记录无法核实改动，已保留当前稿。")
            return false
        } else {
            return false
        }

        project.batchUndoHistory.removeLast()
        guard saveCueStructure(nextCues, project: project) else { return false }
        if let restored = snapshot.deletion?.rows.first {
            let focus = activeCueAtPlayhead ?? restored
            selectedCueId = focus.id
            scrollRequestCueId = focus.id
        } else if selectedCueId == nil || !cues.contains(where: { $0.id == selectedCueId }) {
            selectedCueId = cues.first?.id
        }
        selectedCueIds.formIntersection(cues.map(\.id))
        refreshSmartMergeProposals()
        log(.info, tag: "MERGE", "已撤销批量操作「\(snapshot.label)」，字幕恢复为 \(cues.count) 句（原 \(beforeUndoCount) 句）。")
        showToast("已撤销「\(snapshot.label)」，恢复至 \(cues.count) 句")
        return true
    }

    /// Safely extends `<750ms` standalone short cues into trailing silent gaps (leaving `>=60ms` buffer before the next cue),
    /// with targeted UUID-scoped batch undo support.
    @discardableResult
    func extendShortCuesIntoSafeTrailingSilence(targetMinDurationMs: Int = 820) -> Int {
        guard var project = activeProject, !isBusy, saveProblem == nil, !cues.isEmpty else { return 0 }
        commitInlineCueEdit(clearPins: true)
        let beforeCues = cues
        let maxTimelineMs = max(mediaDurationMs, Int((project.durationSeconds * 1000.0).rounded()), cues.last?.endMs ?? 1_000)
        var updated = cues
        var undoGroups: [CueUndoReplacementGroup] = []
        var fixedCount = 0

        for i in updated.indices where !updated[i].isLocked && updated[i].durationMs < 750 {
            let maxEnd = (i + 1 < updated.count) ? (updated[i + 1].startMs - 60) : maxTimelineMs
            let desiredEnd = min(maxEnd, updated[i].startMs + targetMinDurationMs)
            if desiredEnd > updated[i].endMs + 40 {
                let originalCue = updated[i]
                updated[i].endMs = desiredEnd
                undoGroups.append(CueUndoReplacementGroup(
                    producedCueIds: [updated[i].id],
                    expectedProducedTexts: ["\(updated[i].sourceText)\n\(updated[i].targetText)"],
                    expectedProducedCues: [updated[i]],
                    restoredCues: [originalCue],
                    timingOnly: true
                ))
                fixedCount += 1
            }
        }
        guard fixedCount > 0 else {
            showToast("句后没有可用空隙，未延长。")
            return 0
        }

        let snapLabel = "延展 \(fixedCount) 条短句尾停"
        project.batchUndoHistory.append(CueBatchUndoSnapshot(label: snapLabel, replacementGroups: undoGroups))
        if project.batchUndoHistory.count > 8 {
            project.batchUndoHistory.removeFirst(project.batchUndoHistory.count - 8)
        }
        cues = updated
        activeProject = project
        guard persistActiveProject() else {
            cues = beforeCues
            recomputeQC()
            return 0
        }
        showToast("已延长 \(fixedCount) 句，可撤销。")
        return fixedCount
    }

    // MARK: P1-1 Targeted Local Delta Re-Polish (Only Untranslated & Merged/Modified Cues!)

    func openPendingDeltaPolishSheet() {
        guard !cues.isEmpty else {
            showToast("当前还没有字幕条目")
            return
        }
        guard !pendingDeltaReviewIndices.isEmpty else {
            showToast("暂无待复审字幕。")
            return
        }
        openTranslateSheet(mode: .pendingDeltaReview, scope: .untranslatedOnly, forceRetranslate: false)
    }

    func requestPendingDeltaPolish(
        onlyCueIds: Set<UUID>? = nil,
        providerOverride: TranslationProvider? = nil,
        modelOverride: String? = nil,
        styleOverride: EditorialPolishStyle? = nil,
        skipCostGate: Bool = false
    ) {
        let targetIndices = cues.indices.filter { idx in
            guard cues[idx].needsTargetedAIReview else { return false }
            if let filterIds = onlyCueIds {
                return filterIds.contains(cues[idx].id)
            }
            return true
        }
        guard !targetIndices.isEmpty else {
            showToast("没有待复审字幕，未发请求。")
            return
        }
        let untransCount = targetIndices.filter { cues[$0].effectiveReviewState == .untranslated }.count
        let modCount = targetIndices.count - untransCount
        let scopeDesc: String = {
            if untransCount > 0 && modCount > 0 {
                return "局部补译复审 \(targetIndices.count) 句（新增未译 \(untransCount) + 已改待审 \(modCount)）"
            } else if untransCount > 0 {
                return "仅局部补译审校新增 \(untransCount) 句"
            } else {
                return "仅局部复审合并/改动 \(modCount) 句"
            }
        }()
        requestEditorialPolish(
            indices: targetIndices,
            providerOverride: providerOverride,
            modelOverride: modelOverride,
            styleOverride: styleOverride,
            fixObviousASRTypos: true,
            forceBypassCache: false,
            skipCostGate: skipCostGate,
            onlyExisting: false,
            allowSourceResplit: false,
            isDeltaReviewScope: true,
            title: scopeDesc
        )
    }

    // MARK: P2 Project-Scoped Higgsfield Bilingual Master Style Helper

    func applyHiggsfieldProjectExportStyle() {
        finishStyleAdjustment()
        guard var project = activeProject, saveProblem == nil else { return }
        ensureStyleHistoryContext(for: project)
        let isVert = project.height > project.width
        let nextStyle = HiggsfieldExportPreset.projectScopedStyle(inheriting: project.customStyle, isVertical: isVert)
        if !project.customStyle.hasSameVisualStyle(as: nextStyle) {
            pushStyleUndoSnapshot(project.customStyle)
            project.customStyle = nextStyle
        }
        if project.workflowMode == .monolingualDirect {
            project.workflowMode = .bilingual
        }
        activeProject = project
        _ = persistActiveProject()
        showToast("已为当前工程套用双语样式。")
    }

    func updateCue(_ updated: SubtitleCue, persist: Bool = true) {
        guard let idx = cues.firstIndex(where: { $0.id == updated.id }) else {
            // Support per-child vertical offset adjustments from Export Width Review split previews (`R5 #30`)
            if let parentId = updated.originCueIds?.first,
               let partIndex = updated.splitPartIndex,
               let parentIdx = cues.firstIndex(where: { $0.id == parentId }),
               WidthInputs.isCurrentPreviewPart(updated, of: cues[parentIdx]) {
                var parent = cues[parentIdx]
                var map = parent.splitPartOffsetsAt1080p ?? [:]
                if let off = updated.verticalOffsetAt1080p {
                    map[partIndex] = off
                } else {
                    map.removeValue(forKey: partIndex)
                }
                parent.splitPartOffsetsAt1080p = map.isEmpty ? nil : map
                cues[parentIdx] = parent
                if persist { persistActiveProject() }
            }
            return
        }
        let existing = cues[idx]
        var normalized = updated
        normalized.clearSplitOffsetsIfChanged(from: existing)
        if normalized.sourceText != existing.sourceText { normalized.flags.remove(.suspectedHallucination) }
        if normalized.targetText != existing.targetText {
            let trimmed = normalized.targetText.trimmingCharacters(in: .whitespacesAndNewlines)
            if normalized.reviewStateOverride == existing.reviewStateOverride {
                normalized.reviewStateOverride = trimmed.isEmpty ? .untranslated : .humanConfirmed
            }
            if !trimmed.isEmpty && normalized.effectiveReviewState == .humanConfirmed {
                normalized.flags.remove(.needsReview)
                normalized.prePolishTargetText = nil
            }
        } else if normalized.sourceText != existing.sourceText,
                  !normalized.targetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  normalized.effectiveReviewState != .humanConfirmed {
            normalized.reviewStateOverride = .needsPolishReview
            normalized.flags.insert(.needsReview)
        }
        cues[idx] = normalized
        if persist { persistActiveProject() }
    }

    func setActiveCueStartToPlayhead() {
        commitInlineCueEdit(clearPins: true)
        guard var cue = selectedCue, currentTimeMs < cue.endMs - 160 else { return }
        cue.startMs = currentTimeMs
        updateCue(cue)
    }

    func setActiveCueEndToPlayhead() {
        commitInlineCueEdit(clearPins: true)
        guard var cue = selectedCue, currentTimeMs > cue.startMs + 160 else { return }
        cue.endMs = currentTimeMs
        updateCue(cue)
    }

    func splitSelectedCue() {
        commitInlineCueEdit(clearPins: true)
        guard let id = selectedCueId, let idx = cues.firstIndex(where: { $0.id == id }) else { return }
        let parts = SegmentationAndQC.splitCue(cues[idx], atMs: currentTimeMs)
        cues.replaceSubrange(idx...idx, with: parts)
        cues = SegmentationAndQC.fixOverlaps(cues, minGapMs: 40)
        selectedCueId = parts.first?.id
        persistActiveProject()
        showToast("已智能拆分为 2 句")
    }

    func mergeSelectedWithNext() {
        // Commit any active inline text edit FIRST so subsequent Esc never clobbers the merged cue (`P0-04`)!
        commitInlineCueEdit(clearPins: true)
        guard var project = activeProject, !isBusy, saveProblem == nil,
              let id = selectedCueId, let idx = cues.firstIndex(where: { $0.id == id }), idx + 1 < cues.count else { return }
        let left = cues[idx]
        let right = cues[idx + 1]
        let merged = SmartCueMerger.mergePair(left, right)
        let grp = CueUndoReplacementGroup(
            producedCueIds: [merged.id],
            expectedProducedTexts: ["\(merged.sourceText)\n\(merged.targetText)"],
            expectedProducedCues: [merged],
            restoredCues: [left, right]
        )
        project.batchUndoHistory.append(CueBatchUndoSnapshot(
            label: "单句合并 #\(left.index)+#\(right.index)",
            replacementGroups: [grp]
        ))
        if project.batchUndoHistory.count > 8 {
            project.batchUndoHistory.removeFirst(project.batchUndoHistory.count - 8)
        }
        cues.replaceSubrange(idx...(idx + 1), with: [merged])
        for i in cues.indices { cues[i].index = i + 1 }
        selectedCueId = merged.id
        activeProject = project
        persistActiveProject()
        refreshSmartMergeProposals()
        showToast("已合并相邻两句（可撤销）")
    }

    func splitAllOverlongCues() {
        commitInlineCueEdit(clearPins: true)
        guard let project = activeProject else { return }
        let before = cues.count
        cues = SegmentationAndQC.splitAllOverlongCues(
            cues, preset: project.customStyle, videoWidth: project.width, videoHeight: project.height
        )
        persistActiveProject()
        showToast("已完成单行拆句：\(before) → \(cues.count) 句")
    }

    func fixAllOverlaps() {
        commitInlineCueEdit(clearPins: true)
        cues = SegmentationAndQC.fixOverlaps(cues, minGapMs: 40)
        persistActiveProject()
        showToast("已消除全部时间重叠（保持 ≥40ms 间隙）")
    }

    func snapAllCuesToWaveform() {
        commitInlineCueEdit(clearPins: true)
        guard let wf = waveform else {
            showToast("请先载入视频以提取人声波形")
            return
        }
        cues = SegmentationAndQC.snapCuesToWaveformVAD(cues: cues, waveform: wf)
        if var p = activeProject {
            p.plan[.alignSegment] = .completed(summary: "VAD 波形吸附")
            activeProject = p
        }
        persistActiveProject()
        log(.success, tag: "ALIGN", "已按音频人声起止自动吸附 \(cues.count) 句字幕入出点。")
        showToast("已按人声波形自动磁吸对齐")
    }

    func startOfflineTimelineRecalibration() {
        guard !isBusy, saveProblem == nil else {
            showToast("当前有任务运行中或草稿待处理，请稍后再试。")
            return
        }
        guard let project = activeProject, let vPath = project.videoPath, FileManager.default.fileExists(atPath: vPath) else {
            showToast("请先关联本地视频再对轴。")
            return
        }
        guard !cues.isEmpty else {
            showToast("当前还没有字幕条目，请先执行语音转写。")
            return
        }
        let projectID = project.id
        let revision = cueRevision
        runningTaskHandle?.cancel()
        runningTaskHandle = Task { @MainActor [weak self] in
            guard let self, self.activeProject?.id == projectID, self.cueRevision == revision else { return }
            await self.runOfflineTimelineRecalibration()
        }
    }

    func runOfflineTimelineRecalibration() async {
        guard var project = activeProject, let vPath = project.videoPath else { return }
        let startCount = cues.count
        var job = TaskJob(
            projectId: project.id,
            projectTitle: project.title,
            kind: "transcribe",
            status: .running,
            progress: 0.05,
            currentStage: .alignSegment,
            detailMessage: "正在本机重新对轴（免费）…"
        )
        guard beginJob(project.id, jobId: job.id) else { return }
        let recalibRevision = cueRevision
        defer { endJob(project.id) }
        upsertJob(job)
        setBusy(true, label: "本机对轴中（免费）…", progress: 0.05)
        liveTask = LiveTaskBanner(
            kind: .transcribe,
            phase: .running,
            title: "正在本机重新校准时间轴 · $0.00 离线",
            subtitle: "正在本机检查字幕时间，免费。",
            progress: 0.05,
            startedAt: Date()
        )

        do {
            let workDir = projectWorkDirIfExists(for: project.id) ?? projectWorkDir(for: project.id)
            let jobId = job.id
            var recalibrated = try await TranscriptionService.recalibrateExistingCuesOffline(
                videoURL: URL(fileURLWithPath: vPath),
                existingCues: cues,
                language: project.sourceLanguage,
                settings: settings,
                preset: project.customStyle,
                workingDir: workDir,
                onProgress: { [weak self] pct, msg in
                    Task { @MainActor [weak self] in
                        guard let self, self.activeJobId == jobId else { return }
                        self.busyProgress = pct
                        self.busyLabel = msg
                        self.liveTask?.progress = max(0.05, min(1.0, pct))
                        self.liveTask?.subtitle = msg
                        if var j = self.jobs.first(where: { $0.id == jobId }) {
                            j.progress = pct
                            j.detailMessage = msg
                            self.upsertJob(j)
                        }
                    }
                }
            )
            try Task.checkCancellation()
            guard transcriptionStillCurrent(revision: recalibRevision, job: &job) else { return }
            if let wf = waveform {
                recalibrated = SegmentationAndQC.snapCuesToWaveformVAD(cues: recalibrated, waveform: wf, maxSnapWindowMs: 220)
            }
            let before = cues
            let previousProject = activeProject
            cues = recalibrated
            project.plan[.alignSegment] = .completed(summary: "Metal 毫秒重校准")
            activeProject = project
            guard persistActiveProject() else {
                activeProject = previousProject
                cues = before
                recomputeQC()
                stopForDraftConflict(&job)
                return
            }
            job.status = .completed
            job.progress = 1.0
            job.detailMessage = "时间轴离线重校准完成（\(startCount) → \(cues.count) 句 · $0.00）"
            upsertJob(job)
            log(.success, tag: "ALIGN", "本机 Metal 离线重新校准完成：\(startCount) → \(cues.count) 句（$0.00）。")
            liveTask = LiveTaskBanner(
                kind: .transcribe,
                phase: .completed,
                title: "时间轴重新校准完成 · 共 \(cues.count) 句（$0.00）",
                subtitle: "已在本机完成对轴，未产生云端费用。",
                progress: 1.0,
                completedCount: cues.count,
                totalCount: cues.count,
                actualCostUSD: 0,
                latestCueId: cues.first?.id
            )
            showToast("已完成全片时间轴离线重校准（\(cues.count) 句 · $0.00）")
        } catch is CancellationError {
            job.status = .cancelled
            job.detailMessage = "已取消离线重校准，原时间轴保持不变"
            upsertJob(job)
            liveTask = nil
            showToast("已取消离线重新对轴")
        } catch {
            job.status = .pausedResumable
            job.errorMessage = error.localizedDescription
            upsertJob(job)
            liveTask?.phase = .failed
            liveTask?.title = "离线重新对轴未完成"
            liveTask?.errorReason = error.localizedDescription
            log(.error, tag: "ALIGN", error.localizedDescription)
            showToast(error.localizedDescription)
        }
    }

    // MARK: Import & Smart Skip Workflow

    func createProjectFromProbe(
        probe: MediaProbeResult,
        plan: PipelinePlan,
        autoRunTranscription: Bool,
        autoRunTranslation: Bool
    ) async {
        guard !isBusy, saveProblem == nil || !hasUnsavedDraft else {
            showToast("当前窗口有任务或未保存的草稿，请在新窗口导入。")
            return
        }
        let initialPreset = probe.isVertical ? SubtitleStylePreset.verticalShortsPreset : SubtitleStylePreset.warmAmberDefault
        var project = BilineProject(
            title: probe.title,
            sourceKind: probe.sourceKind,
            sourceURL: probe.sourceURL,
            videoPath: probe.videoPath,
            sourceSubtitlePath: probe.externalSubtitlePath,
            width: probe.width,
            height: probe.height,
            fps: probe.fps,
            durationSeconds: probe.durationSeconds,
            stylePresetId: initialPreset.id,
            customStyle: initialPreset,
            activeProvider: settings.defaultProvider,
            activeModelId: settings.defaultProvider == .openAI ? settings.defaultOpenAIModel : settings.defaultGeminiModel,
            plan: plan
        )

        var importedCues: [SubtitleCue] = []
        let workDir = projectWorkDir(for: project.id)

        if probe.sourceKind == "youtube", let urlStr = probe.sourceURL {
            setBusy(true, label: "正在通过 yt-dlp 断点续传下载视频与字幕…", progress: 0.15)
            do {
                let lang = probe.youtubeManualSubs.first(where: { $0.hasPrefix("en") }) ?? probe.youtubeManualSubs.first
                let dl = try await YouTubeService.downloadVideoAndSubs(
                    urlString: urlStr,
                    into: workDir,
                    preferredSubLang: lang,
                    ytdlpPath: settings.ytdlpPath
                )
                project.videoPath = dl.videoURL.path
                if let sub = dl.subtitleURL {
                    project.sourceSubtitlePath = sub.path
                    if let parsed = try? SubtitleCodec.parse(fileURL: sub) {
                        importedCues = parsed.cues
                        project.plan[.transcribe] = .skipped(reason: "已抓取 YouTube 字幕（\(importedCues.count) 句），跳过转写")
                    }
                }
                project.plan[.importMedia] = .completed(summary: "YouTube 下载完成")
                log(.success, tag: "IMPORT", "YouTube 下载完成：\(project.title)")
            } catch {
                setBusy(false)
                project.plan[.importMedia] = .failed(message: error.localizedDescription, resumeFromChunk: nil)
                log(.error, tag: "IMPORT", error.localizedDescription)
                showToast(error.localizedDescription)
                return
            }
            setBusy(false)
        } else {
            if let subPath = probe.externalSubtitlePath {
                if let parsed = try? SubtitleCodec.parse(fileURL: URL(fileURLWithPath: subPath)) {
                    importedCues = parsed.cues
                    log(.success, tag: "IMPORT", "已直接解析外挂字幕 \(importedCues.count) 句（双语：\(parsed.detectedBilingual ? "是" : "否")）。")
                }
            } else if probe.hasEmbeddedSubtitles, let vPath = probe.videoPath {
                let extracted = workDir.appendingPathComponent("embedded.srt")
                if let srt = try? await MediaProbeService.extractEmbeddedSubtitles(
                    videoURL: URL(fileURLWithPath: vPath),
                    outputSRT: extracted,
                    ffmpegPath: settings.ffmpegPath
                ), let parsed = try? SubtitleCodec.parse(fileURL: srt) {
                    importedCues = parsed.cues
                    project.sourceSubtitlePath = srt.path
                    project.plan[.transcribe] = .skipped(reason: "已提取内嵌软字幕（\(importedCues.count) 句）")
                    log(.success, tag: "IMPORT", "已提取内嵌软字幕 \(importedCues.count) 句。")
                }
            }
            project.plan[.importMedia] = .completed(summary: "本地素材就绪")
        }

        updateSkipPlan(&project, imported: importedCues)
        do { try store.saveProjectSnapshot(project, cues: importedCues, creating: true) }
        catch { showToast(error.localizedDescription); return }
        projects = store.loadProjects()
        broadcastSync(.bilineProjectsChanged)
        guard openProject(project) else { return }
        selectedSection = .studio

        if autoRunTranscription && importedCues.isEmpty && !project.plan[.transcribe].isSkipped {
            if let check = probe.inspection, !check.canBurn || check.audioChannels == nil {
                showToast("解码预检未通过或没有音轨，未启动转写。")
                return
            }
            if settings.transcriptionEngine.isCloudAPI {
                // Never charge cloud API silently on import — always show Cost Gate confirmation sheet first
                showTranscribeSheet = true
            } else {
                await runTranscription(engine: settings.transcriptionEngine, language: project.sourceLanguage, force: true)
            }
        }
        if autoRunTranslation && !untranslatedCueIndices.isEmpty && !project.plan[.translate].isSkipped {
            requestTranslationWithCostGate(indices: untranslatedCueIndices, allowAutoConfirm: false)
        }
    }

    private func updateSkipPlan(_ project: inout BilineProject, imported: [SubtitleCue]) {
        guard !imported.isEmpty else {
            project.plan[.transcribe] = .pending
            project.plan[.alignSegment] = .pending
            project.plan[.translate] = .pending
            return
        }
        project.plan[.translate] = imported.allSatisfy(\.isBilingualReady)
            ? .skipped(reason: "双语字幕完整，跳过翻译") : .pending
    }

    // MARK: Global Drag-and-Drop & True Multi-Window Concurrent Ingest

    var isWelcomeSampleProject: Bool {
        guard let p = activeProject else { return true }
        return Self.isBuiltInWelcomeSample(p)
    }

    var hasActiveRunningTask: Bool {
        isBusy || liveTask?.phase == .running
    }

    static let supportedVideoExtensions: Set<String> = ["mp4", "mov", "mkv", "m4v", "webm", "avi", "ts", "mts"]
    static let supportedSubtitleExtensions: Set<String> = ["srt", "vtt", "ass", "ssa"]

    /// Creates and persists a project in SQLite WITHOUT switching the current window's active project (for multi-window / batch spawn).
    func createProjectSilently(
        videoURL: URL,
        externalSubtitleURL: URL? = nil,
        batchGroupId: UUID? = nil,
        batchGroupName: String? = nil
    ) async -> BilineProject? {
        do {
            let probe = try await MediaProbeService.probeLocalVideo(videoURL: videoURL, externalSubtitleURL: externalSubtitleURL)
            let plan = SmartSkipPlanner.makePlan(for: probe)
            let initialPreset = probe.isVertical ? SubtitleStylePreset.verticalShortsPreset : SubtitleStylePreset.warmAmberDefault
            var project = BilineProject(
                title: probe.title,
                sourceKind: probe.sourceKind,
                sourceURL: probe.sourceURL,
                videoPath: probe.videoPath,
                sourceSubtitlePath: probe.externalSubtitlePath,
                width: probe.width,
                height: probe.height,
                fps: probe.fps,
                durationSeconds: probe.durationSeconds,
                stylePresetId: initialPreset.id,
                customStyle: initialPreset,
                activeProvider: settings.defaultProvider,
                activeModelId: settings.defaultProvider == .openAI ? settings.defaultOpenAIModel : settings.defaultGeminiModel,
                plan: plan,
                batchGroupId: batchGroupId,
                batchGroupName: batchGroupName
            )
            var importedCues: [SubtitleCue] = []
            if let subPath = probe.externalSubtitlePath,
               let parsed = try? SubtitleCodec.parse(fileURL: URL(fileURLWithPath: subPath)) {
                importedCues = parsed.cues
            } else if probe.hasEmbeddedSubtitles, let vPath = probe.videoPath {
                let extracted = projectWorkDir(for: project.id).appendingPathComponent("embedded.srt")
                if let srt = try? await MediaProbeService.extractEmbeddedSubtitles(
                    videoURL: URL(fileURLWithPath: vPath),
                    outputSRT: extracted,
                    ffmpegPath: settings.ffmpegPath
                ), let parsed = try? SubtitleCodec.parse(fileURL: srt) {
                    importedCues = parsed.cues
                    project.sourceSubtitlePath = srt.path
                    project.plan[.transcribe] = .skipped(reason: "已提取内嵌软字幕（\(importedCues.count) 句）")
                }
            }
            project.plan[.importMedia] = .completed(summary: "本地素材就绪")
            updateSkipPlan(&project, imported: importedCues)
            try store.saveProjectSnapshot(project, cues: importedCues, creating: true)
            projects = store.loadProjects()
            broadcastSync(.bilineProjectsChanged)
            log(.success, tag: "IMPORT", "拖入导入工程：\(project.title)（\(project.width)×\(project.height)）")
            return project
        } catch {
            showToast("解析视频失败（\(videoURL.lastPathComponent)）：\(error.localizedDescription)")
            return nil
        }
    }

    func createProjectSilently(subtitleURL: URL) -> BilineProject? {
        guard let parsed = try? SubtitleCodec.parse(fileURL: subtitleURL), !parsed.cues.isEmpty else {
            showToast("解析字幕失败：\(subtitleURL.lastPathComponent)")
            return nil
        }
        let probe = MediaProbeResult(
            sourceKind: "local",
            title: subtitleURL.deletingPathExtension().lastPathComponent,
            externalSubtitlePath: subtitleURL.path,
            detectedSubtitleIsBilingual: parsed.isFullyBilingual
        )
        var plan = SmartSkipPlanner.makePlan(for: probe)
        plan[.importMedia] = .completed(summary: "外挂字幕就绪")
        let project = BilineProject(
            title: probe.title,
            sourceKind: "local",
            sourceSubtitlePath: subtitleURL.path,
            durationSeconds: Double(parsed.cues.last?.endMs ?? 18_000) / 1000.0,
            stylePresetId: SubtitleStylePreset.warmAmberDefault.id,
            customStyle: .warmAmberDefault,
            activeProvider: settings.defaultProvider,
            activeModelId: settings.defaultProvider == .openAI ? settings.defaultOpenAIModel : settings.defaultGeminiModel,
            plan: plan
        )
        do { try store.saveProjectSnapshot(project, cues: parsed.cues, creating: true) }
        catch { showToast(error.localizedDescription); return nil }
        projects = store.loadProjects()
        broadcastSync(.bilineProjectsChanged)
        return project
    }

    /// Handles one or multiple dropped video/subtitle files anywhere on the app shell.
    /// - ≥2 videos dropped together → automatically routes ALL into Batch Pipeline Queue (0 extra windows!).
    /// - Single video from UI drag-and-drop (`allowAutoNewWindow == false`) → opens in current idle window, or adds to Batch Queue if busy.
    /// - External Finder `open -a` (`allowAutoNewWindow == true`) preserves independent multi-window routing.
    func handleDroppedFileURLs(
        _ rawURLs: [URL],
        allowAutoNewWindow: Bool = true,
        batchStore: BatchPipelineStore? = nil,
        openNewWindow: @escaping (UUID) -> Void
    ) async {
        let targetBatch = batchStore ?? .shared
        var seen = Set<URL>()
        let urls = rawURLs.filter {
            $0.isFileURL && seen.insert($0.standardizedFileURL.resolvingSymlinksInPath()).inserted
                && FileManager.default.fileExists(atPath: $0.path)
        }
        guard !urls.isEmpty else { return }

        let videos = urls.filter { Self.supportedVideoExtensions.contains($0.pathExtension.lowercased()) }
        let subtitles = urls.filter { Self.supportedSubtitleExtensions.contains($0.pathExtension.lowercased()) }

        guard !videos.isEmpty || !subtitles.isEmpty else {
            showToast("支持直接拖入 MP4 / MOV / MKV / WebM 视频或 SRT / ASS / VTT 字幕文件")
            return
        }

        // A dropped subtitle must never replace a draft awaiting a save decision.
        func canReuseWindow() -> Bool {
            !hasActiveRunningTask && saveProblem == nil && !hasUnsavedDraft
        }

        // Case 0 (v0.2 D1): Multiple videos dropped together -> Unified Batch Pipeline Queue + Shared Batch Group!
        if videos.count >= 2 {
            let groupId = targetBatch.activeBatchGroupId ?? UUID()
            let groupName = targetBatch.activeBatchGroupName ?? BilineProject.deriveBatchGroupName(from: videos)
            targetBatch.activeBatchGroupId = groupId
            targetBatch.activeBatchGroupName = groupName
            var created: [BilineProject] = []
            for videoURL in videos {
                let stem = videoURL.deletingPathExtension().lastPathComponent.lowercased()
                let pairedSub = subtitles.first(where: { $0.deletingPathExtension().lastPathComponent.lowercased() == stem })
                if let project = await createProjectSilently(
                    videoURL: videoURL,
                    externalSubtitleURL: pairedSub,
                    batchGroupId: groupId,
                    batchGroupName: groupName
                ) {
                    created.append(project)
                }
            }
            if !created.isEmpty {
                let added = targetBatch.enqueue(projects: created, store: store)
                selectedRecordsTab = .batch
                selectedSection = .records
                showToast("已将 \(added) 条视频加入「\(groupName)」。")
            }
            return
        }

        // Case 1: Only subtitle file(s) dropped
        if videos.isEmpty {
            if let firstSub = subtitles.first {
                if !isWelcomeSampleProject && canReuseWindow() && activeProject != nil {
                    attachExternalSubtitleToActiveProject(url: firstSub)
                    selectedSection = .studio
                } else if let proj = createProjectSilently(subtitleURL: firstSub) {
                    if canReuseWindow() && (isWelcomeSampleProject || !allowAutoNewWindow) {
                        openProject(proj)
                        selectedSection = .studio
                    } else if allowAutoNewWindow {
                        openNewWindow(proj.id)
                        showToast("已在新独立窗口打开字幕工程「\(proj.title)」")
                    } else {
                        _ = targetBatch.enqueue(projects: [proj], store: store)
                        selectedRecordsTab = .batch
                        selectedSection = .records
                        showToast("当前窗口有未保存内容，已将「\(proj.title)」加入批量队列")
                    }
                }
            }
            for extraSub in subtitles.dropFirst() {
                if let proj = createProjectSilently(subtitleURL: extraSub) {
                    if allowAutoNewWindow {
                        openNewWindow(proj.id)
                    } else {
                        _ = targetBatch.enqueue(projects: [proj], store: store)
                    }
                }
            }
            return
        }

        // Case 2: Single video dropped (optionally paired with 1 matching subtitle)
        var canUseCurrentWindow = canReuseWindow() && (isWelcomeSampleProject || !allowAutoNewWindow)
        var openedInNewWindowCount = 0

        for videoURL in videos {
            let pairedSub: URL? = {
                if videos.count == 1 && subtitles.count == 1 {
                    return subtitles.first
                }
                let stem = videoURL.deletingPathExtension().lastPathComponent.lowercased()
                return subtitles.first(where: { $0.deletingPathExtension().lastPathComponent.lowercased() == stem })
            }()

            guard let project = await createProjectSilently(videoURL: videoURL, externalSubtitleURL: pairedSub) else { continue }
            if canUseCurrentWindow && (isWelcomeSampleProject || !allowAutoNewWindow) && canReuseWindow() {
                openProject(project)
                selectedSection = .studio
                canUseCurrentWindow = false
                showToast("已导入「\(project.title)」")
            } else if allowAutoNewWindow {
                openNewWindow(project.id)
                openedInNewWindowCount += 1
            } else {
                _ = targetBatch.enqueue(projects: [project], store: store)
                selectedRecordsTab = .batch
                selectedSection = .records
                showToast("当前窗口正在忙碌，已将「\(project.title)」加入批量流水线")
            }
        }

        if openedInNewWindowCount > 0 {
            showToast(openedInNewWindowCount == 1
                ? "已在新独立窗口打开视频，可与当前窗口并行处理"
                : "已为 \(openedInNewWindowCount) 条视频分别开启独立工作窗口")
        }
    }

    // MARK: Unified Cloud (Gemini / OpenAI) + Local Offline Speech-to-Text

    func openTranscribeFlow() {
        guard saveProblem == nil else { showToast("请先另存草稿或重载最新工程。"); return }
        if let inspection, inspection.audioIssue != nil || inspection.audioChannels == nil {
            showToast(inspection.audioIssue ?? "当前视频没有音轨，可导入外挂字幕。")
            return
        }
        guard activeProject?.videoPath != nil else {
            showToast("当前工程尚未绑定视频文件")
            return
        }
        showTranscribeSheet = true
    }

    private func requestIntroDecision(_ proposal: IntroOffer, jobId: UUID) async -> IntroDecision {
        guard activeJobId == jobId, introAudition.isHostAttached else { return .skip }
        player.pause()
        liveTask?.subtitle = "正在等待本机试听和确认"
        let decision = await introAudition.ask(proposal, muted: isMuted, volume: volume)
        guard activeJobId == jobId, !Task.isCancelled else { return .skip }
        return decision
    }

    func startTranscriptionTask(
        engine: TranscriptionEngine,
        language: String,
        force: Bool = true,
        timeRangeMs: (startMs: Int, endMs: Int)? = nil,
        modelOverride: String? = nil,
        glossaryPackIdOverride: String? = nil,
        autoRescueIntroGapOverride: Bool? = nil,
        allowCloudIntroForLocal: Bool = false
    ) {
        guard !isBusy, saveProblem == nil, let projectID = activeProject?.id else { return }
        let revision = cueRevision
        guard let path = activeProject?.videoPath, let stamp = try? MediaStamp(URL(fileURLWithPath: path)) else {
            showToast("无法核实原片，请检查视频关联后再转写。")
            return
        }
        if let rescue = autoRescueIntroGapOverride, settings.autoRescueIntroGap != rescue {
            settings.autoRescueIntroGap = rescue
            try? store.saveSettings(settings)
        }
        runningTaskHandle?.cancel()
        runningTaskHandle = Task { @MainActor [weak self] in
            guard let self, self.activeProject?.id == projectID, self.cueRevision == revision else { return }
            await self.runTranscription(
                engine: engine,
                language: language,
                force: force,
                timeRangeMs: timeRangeMs,
                modelOverride: modelOverride,
                glossaryPackIdOverride: glossaryPackIdOverride,
                allowCloudIntroForLocal: allowCloudIntroForLocal, approvedStamp: stamp
            )
        }
    }

    static func transcriptionCharge(_ amount: Double, pending: Bool) -> String {
        if pending {
            return amount > 0 ? String(format: "已结算 $%.4f · 另有待核回执", amount) : "费用待核，请先查账单"
        }
        return amount > 0 ? String(format: "实花 $%.4f", amount) : "$0.00"
    }

    func runLocalTranscription(force: Bool = false) async {
        await runTranscription(engine: settings.transcriptionEngine, language: activeProject?.sourceLanguage ?? "auto", force: force)
    }

    func runTranscription(
        engine: TranscriptionEngine,
        language: String,
        force: Bool = true,
        timeRangeMs: (startMs: Int, endMs: Int)? = nil,
        modelOverride: String? = nil,
        glossaryPackIdOverride: String? = nil,
        allowCloudIntroForLocal: Bool = false,
        approvedStamp: MediaStamp? = nil
    ) async {
        guard var project = activeProject, let vPath = project.videoPath else {
            showToast("当前工程尚未绑定视频文件")
            return
        }
        let mediaURL = URL(fileURLWithPath: vPath)
        guard let sourceStamp = try? MediaStamp(mediaURL),
              approvedStamp == nil || approvedStamp == sourceStamp else {
            lastResumeAction = nil
            showToast("转写原片已变化，请检查视频关联后重新确认。")
            return
        }
        if !force && timeRangeMs == nil && project.plan[.transcribe].isSkipped && !cues.isEmpty {
            showTranscribeSheet = true
            return
        }

        // Persist user's chosen engine, model, glossary pack & language so next time it remembers automatically
        var settingsChanged = false
        if settings.transcriptionEngine != engine {
            settings.transcriptionEngine = engine
            settingsChanged = true
        }
        if let m = modelOverride, !m.isEmpty {
            if engine == .geminiAPI && settings.geminiASRModel != m {
                settings.geminiASRModel = m
                settingsChanged = true
            } else if engine == .openAIWhisper && settings.openAIASRModel != m {
                settings.openAIASRModel = m
                settingsChanged = true
            }
        }
        if settingsChanged {
            try? store.saveSettings(settings)
        }

        var projectChanged = false
        if timeRangeMs == nil && project.sourceLanguage != language {
            project.sourceLanguage = language
            projectChanged = true
        }
        if let gp = glossaryPackIdOverride, project.selectedGlossaryPackId != gp {
            project.selectedGlossaryPackId = gp
            projectChanged = true
        }
        if projectChanged {
            activeProject = project
            guard persistActiveProject() else { return }
        }

        // Monthly budget guardrail for cloud ASR (`0` = unlimited)
        if (engine.isCloudAPI || allowCloudIntroForLocal),
           settings.monthlyBudgetLimitUSD > 0,
           (monthSpendUSD + heldMonthBudgetUSD) >= settings.monthlyBudgetLimitUSD {
            showToast(String(format: "已用和预留 $%.3f 达上限 $%.2f，转写暂停。", monthSpendUSD + heldMonthBudgetUSD, settings.monthlyBudgetLimitUSD))
            return
        }

        let rangeLabel = timeRangeMs.map { "\(PacificTime.formatTimecode(ms: $0.startMs))–\(PacificTime.formatTimecode(ms: $0.endMs))" }
        let activeASRModel = engine == .geminiAPI ? settings.geminiASRModel : (engine == .openAIWhisper ? settings.openAIASRModel : engine.shortLabel)
        var job = TaskJob(
            projectId: project.id,
            projectTitle: project.title,
            kind: "transcribe",
            status: .running,
            progress: 0.06,
            currentStage: .transcribe,
            detailMessage: rangeLabel.map { "\(engine.shortLabel) 补转区间 \($0)…" } ?? "\(engine.shortLabel) 转写准备中…"
        )
        guard beginJob(project.id, jobId: job.id) else { return }
        let transcriptionRevision = cueRevision
        defer { endJob(project.id) }
        upsertJob(job)
        setBusy(true, label: rangeLabel.map { "\(engine.shortLabel) 补转区间 \($0)…" } ?? "\(engine.shortLabel) 语音转写中…", progress: 0.06)
        let transcriptionID = project.id
        lastResumeAction = { [weak self] in
            guard let self, self.activeProject?.id == transcriptionID else { return }
            self.runningTaskHandle = Task { @MainActor [weak self] in
                guard let self, self.activeProject?.id == transcriptionID else { return }
                await self.runTranscription(
                    engine: engine,
                    language: language,
                    force: force,
                    timeRangeMs: timeRangeMs,
                    modelOverride: modelOverride,
                    glossaryPackIdOverride: glossaryPackIdOverride,
                    allowCloudIntroForLocal: allowCloudIntroForLocal, approvedStamp: sourceStamp
                )
            }
        }
        liveTask = LiveTaskBanner(
            kind: .transcribe,
            phase: .running,
            title: rangeLabel.map { "正在局部补转 \($0) · \(activeASRModel)" } ?? "正在语音转写 · \(activeASRModel)",
            subtitle: engine.isCloudAPI ? "正在准备音频，按段识别并复用匹配缓存…" : "正在准备本机音频并离线识别…",
            progress: 0.06,
            startedAt: Date()
        )

        do {
            let workDir = projectWorkDir(for: project.id)
            let jobId = job.id
            let packId = glossaryPackIdOverride ?? project.selectedGlossaryPackId
            let applicableGlossary = glossaryEntries(forPackId: packId, projectId: project.id)
            let input = try TaskLifecycleGuards.TranscriptionInput(
                projectId: project.id, revision: transcriptionRevision, url: mediaURL, stamp: sourceStamp, store: store)
            let result = try await TranscriptionService.transcribe(
                videoURL: mediaURL,
                engine: engine,
                language: language,
                videoTitle: project.title,
                glossary: applicableGlossary,
                timeRangeMs: timeRangeMs,
                settings: settings,
                preset: project.customStyle,
                workingDir: workDir,
                store: store,
                keyStore: keyStore,
                transport: transport,
                allowCloudIntroForLocal: allowCloudIntroForLocal,
                usageProject: project,
                input: input,
                reviewIntro: { [weak self] proposal in
                    await self?.requestIntroDecision(proposal, jobId: jobId) ?? .skip
                },
                onProgress: { [weak self] pct, msg in
                    Task { @MainActor [weak self] in
                        guard let self, self.activeJobId == jobId else { return }
                        self.busyProgress = pct
                        self.busyLabel = msg
                        self.liveTask?.progress = max(0.05, min(1.0, pct))
                        self.liveTask?.subtitle = msg
                        if var j = self.jobs.first(where: { $0.id == jobId }) {
                            j.progress = pct
                            j.detailMessage = msg
                            self.upsertJob(j)
                        }
                    }
                }
            )
            try Task.checkCancellation()
            guard transcriptionStillCurrent(revision: transcriptionRevision, job: &job) else { return }
            usageRecords = store.loadUsageRecords()
            cacheStats = store.cacheCounts()
            try input.verify()
            let costTag = Self.transcriptionCharge(result.actualCostUSD, pending: result.hasPendingReceipt)
            let rejectedNote = result.rejectedNonSpeechCount > 0
                ? "已自动拦截 \(result.rejectedNonSpeechCount) 条无人声幻觉" : ""
            if !rejectedNote.isEmpty {
                liveTask?.subtitle = rejectedNote
                if result.cues.isEmpty {
                    let cost = costTag
                    job.detailMessage = "\(rejectedNote) · 原稿已保留 · \(cost)"
                    job.status = .completed
                    job.progress = 1
                    job.actualCostUSD = result.actualCostUSD
                    upsertJob(job)
                    lastResumeAction = nil
                    liveTask = LiveTaskBanner(kind: .transcribe, phase: .completed,
                                              title: "未识别到可用对白，原稿已保留",
                                              subtitle: "\(rejectedNote) · \(cost)",
                                              errorReason: result.warningMessage, progress: 1,
                                              actualCostUSD: result.actualCostUSD,
                                              savedByCacheUSD: result.savedByCacheUSD)
                    return
                }
            }
            var insertedCues = result.cues
            if let wf = waveform {
                insertedCues = SegmentationAndQC.snapCuesToWaveformVAD(cues: insertedCues, waveform: wf, maxSnapWindowMs: engine == .geminiAPI ? 320 : 240)
            }

            let before = cues
            let limits = timeRangeMs ?? (startMs: 0, endMs: mediaDurationMs)
            let replacement = try TranscriptionService.replacingCues(
                existing: before, incoming: insertedCues, range: limits, wholeFile: timeRangeMs == nil
            )
            let previousProject = activeProject
            cues = replacement.cues
            insertedCues = replacement.inserted

            if timeRangeMs == nil { project.resetTrackHistory() }
            project.plan[.transcribe] = .completed(summary: "\(engine.shortLabel) · \(cues.count) 句")
            project.plan[.alignSegment] = .completed(summary: "单行智能断句")

            // v0.2 Auto-detect Chinese / Douyin source -> switch cleanly to Chinese-Direct single-track mode!
            var switchedToChineseDirect = false
            if timeRangeMs == nil && settings.autoDetectChineseDirectMode
                && (language.lowercased().hasPrefix("zh") || SimplifiedChineseConverter.isPredominantlyChinese(cues)) {
                let norm = SimplifiedChineseConverter.prepareCuesForChineseDirect(
                    cues,
                    convertTraditionalToSimplified: settings.autoConvertTraditionalToSimplified
                )
                cues = norm.cues
                project.workflowMode = .monolingualDirect
                project.customStyle = SimplifiedChineseConverter.singleTrackChineseStyle(
                    from: project.customStyle,
                    isVertical: project.height > project.width
                )
                project.plan[.translate] = .skipped(reason: "中文原语直出，已自动跳过翻译")
                switchedToChineseDirect = true
            }
            activeProject = project
            guard persistActiveProject(checkingSourceStamp: sourceStamp) else {
                activeProject = previousProject
                cues = before
                recomputeQC()
                stopForDraftConflict(&job)
                return
            }
            if switchedToChineseDirect {
                showToast("识别为中文原片：已切为「中文直出」并跳过翻译")
            }
            selectedCueId = insertedCues.first?.id ?? cues.first?.id
            if let target = selectedCueId { scrollRequestCueId = target }

            // Paid chunks and their actual provider are already recorded even on a partial run.
            if result.savedByCacheUSD > 0 || !engine.isCloudAPI {
                try store.appendUsage(UsageRecord(
                    projectId: project.id, projectTitle: project.title, provider: result.engineUsed,
                    modelId: result.modelUsed, savedUSD: result.savedByCacheUSD,
                    localAudioSeconds: engine.isCloudAPI ? 0 : result.audioDurationSeconds
                ))
            }
            usageRecords = store.loadUsageRecords()
            cacheStats = store.cacheCounts()

            job.status = .completed
            job.progress = 1.0
            if let rl = rangeLabel {
                job.detailMessage = "补转 \(rl) 新增 \(insertedCues.count) 句 · 总计 \(cues.count) 句（\(costTag)）"
                log(.success, tag: "ASR", "\(engine.shortLabel) 局部补转 \(rl) 完成（\(result.modelUsed)）：新增 \(insertedCues.count) 句，合并后共 \(cues.count) 句，\(costTag)。")
                if let warn = result.warningMessage, !warn.isEmpty {
                    log(.warning, tag: "ASR", warn)
                    showToast(warn)
                }
                liveTask = LiveTaskBanner(
                    kind: .transcribe,
                    phase: .completed,
                    title: "局部补转完成 · 新增 \(insertedCues.count) 句",
                    subtitle: "区间 \(rl) 已合并入时间轴，当前共 \(cues.count) 句 · \(costTag)",
                    errorReason: result.warningMessage,
                    progress: 1.0,
                    completedCount: insertedCues.count,
                    totalCount: cues.count,
                    actualCostUSD: result.actualCostUSD,
                    savedByCacheUSD: result.savedByCacheUSD,
                    latestCueId: insertedCues.first?.id
                )
            } else {
                let alignNote = result.alignmentMethod.isEmpty ? "" : " · \(result.alignmentMethod)"
                let rescueNote = result.rescuedIntroCueCount > 0 ? " · 已确认补听片头 \(result.rescuedIntroCueCount) 句" : ""
                job.detailMessage = "完成 \(cues.count) 句 · \(result.modelUsed)\(alignNote)\(rescueNote)（\(costTag)）"
                log(.success, tag: "ASR", "\(engine.shortLabel) 转写完成（\(result.modelUsed)\(alignNote)\(rescueNote)）：生成 \(cues.count) 句，\(costTag)，缓存命中 \(result.cacheHitChunks) 块。")
                if let warn = result.warningMessage, !warn.isEmpty {
                    log(.warning, tag: "ASR", warn)
                    showToast(warn)
                }
                liveTask = LiveTaskBanner(
                    kind: .transcribe,
                    phase: .completed,
                    title: result.rescuedIntroCueCount > 0
                        ? "语音转写完成 · 共 \(cues.count) 句（含补听片头 \(result.rescuedIntroCueCount) 句）"
                        : "语音转写完成 · 共 \(cues.count) 句",
                    subtitle: "\(result.modelUsed)\(alignNote) · \(costTag)（缓存复用 \(result.cacheHitChunks) 块）",
                    errorReason: result.warningMessage,
                    progress: 1.0,
                    completedCount: cues.count,
                    totalCount: cues.count,
                    actualCostUSD: result.actualCostUSD,
                    savedByCacheUSD: result.savedByCacheUSD,
                    latestCueId: cues.first?.id
                )
            }
            if !rejectedNote.isEmpty {
                job.detailMessage += " · \(rejectedNote)"
                liveTask?.subtitle = "\(rejectedNote) · \(costTag)"
            }
            upsertJob(job)
        } catch MediaPreflightError.sourceChanged {
            usageRecords = store.loadUsageRecords()
            cacheStats = store.cacheCounts()
            lastResumeAction = nil
            job.status = .cancelled
            job.detailMessage = "转写原片已更换，保留已记账的回执，未写入旧字幕。"
            upsertJob(job)
            liveTask?.phase = .failed
            liveTask?.title = job.detailMessage
            liveTask?.subtitle = "请核实关联的原片，再重新确认转写。"
            liveTask?.canResume = false
            showToast(job.detailMessage)
        } catch is IntroReviewError {
            job.status = .cancelled
            job.detailMessage = "已跳过片头补听，未提交本段请求。"
            upsertJob(job)
            liveTask = nil
            lastResumeAction = nil
            showToast(job.detailMessage)
        } catch is CancellationError {
            guard transcriptionStillCurrent(revision: transcriptionRevision, job: &job) else { return }
            job.status = .pausedResumable
            job.detailMessage = "已手动暂停，已完成分段已缓存"
            upsertJob(job)
            liveTask?.phase = .paused
            liveTask?.title = "语音转写已暂停"
            liveTask?.subtitle = "可复用缓存，缺回执先核对账单。"
            liveTask?.canResume = true
            log(.info, tag: "ASR", "语音转写已由用户暂停。")
        } catch {
            guard transcriptionStillCurrent(revision: transcriptionRevision, job: &job) else { return }
            job.status = .pausedResumable
            job.errorMessage = error.localizedDescription
            upsertJob(job)
            if timeRangeMs == nil {
                project.plan[.transcribe] = .failed(message: error.localizedDescription, resumeFromChunk: nil)
                activeProject = project
                guard persistActiveProject(checkingSourceStamp: sourceStamp) else { stopForDraftConflict(&job); return }
            }
            liveTask?.phase = .failed
            liveTask?.title = timeRangeMs == nil ? "语音转写中断" : "局部补转未完成"
            liveTask?.errorReason = error.localizedDescription
            liveTask?.canResume = true
            log(.error, tag: "ASR", error.localizedDescription)
            showToast(error.localizedDescription)
        }
    }

    // MARK: Dual-Engine Context Translation with Cost Gate, Glossary Pack & Segment Re-translation

    private struct StudioTextAction: Sendable {
        var sourceIds: [UUID]
        let editorial: Bool
        var provider: TranslationProvider?
        var model: String?
        var pack: String?
        var style: EditorialPolishStyle?
        var alternateOnly = false
        var bypass = false
        var fixASR = false
        var onlyExisting = false
        var allowResplit = true
        var delta = false

        func resolve(_ project: BilineProject, _ settings: AppSettings) -> TextInputs {
            let engine = provider ?? (editorial ? settings.editorialProvider : project.activeProvider)
            let analysis = engine == .openAI ? settings.editorialOpenAIModel : settings.editorialGeminiModel
            return TextInputs(provider: engine, model: model ?? (editorial ? analysis : project.activeModelId),
                pack: pack ?? project.selectedGlossaryPackId, style: editorial ? (style ?? settings.editorialPolishStyle) : nil,
                chunkSize: editorial ? 32 : max(1, settings.chunkSizeCues),
                strict: allowResplit && !alternateOnly && settings.strictSingleLineGuard)
        }
    }

    private struct TextInputs: Equatable, Sendable {
        let provider: TranslationProvider
        let model: String
        let pack: String
        let style: EditorialPolishStyle?
        let chunkSize: Int
        let strict: Bool
    }

    private struct StudioTextQuote: Sendable {
        let projectId: UUID
        let revision: Double
        let action: StudioTextAction
        let inputs: TextInputs
        let selection: PreparedSelection
        let indices: [Int]
        let terms: [GlossaryEntry]
        let storedTerms: String
        let estimate: CostEstimate

        func accepts(_ approved: CostEstimate) -> Bool {
            TaskLifecycleGuards.authorizesPaidPreApproval(
                approved: approved, current: estimate, projectId: projectId, cueRevision: revision,
                preSplitEligibleIds: estimate.approvedSourceCueIds ?? [], postSplitEligibleIds: estimate.targetCueIds,
                expectedChunkSize: inputs.chunkSize)
        }
    }

    private var studioQuoteID = UUID()

    /// Drop only derived UI state, not the paid ASR/translation cache or pending receipts.
    func invalidateCueActions() {
        pendingCostGate = nil
        studioQuoteID = UUID()
        lastResumeAction = nil
        liveTask?.canResume = false
        if let latest = liveTask?.latestCueId, !cues.contains(where: { $0.id == latest }) {
            liveTask?.latestCueId = nil
        }
        newCueFocusId = nil
        pinnedFilterCueIds.removeAll()
        inlineEditSnapshots.removeAll()
    }

    // A peer can save metadata without touching cueRevision. Adopt those changes when
    // this window has no conflicting draft, otherwise keep the local edits for review.
    @discardableResult
    func refreshStudioProject() -> Bool {
        guard let project = activeProject, let stored = lastStoredProject, stored.id == project.id,
              let revision = cueRevision, saveProblem == nil else { return false }
        do {
            let disk = try store.projectSnapshot(id: project.id)
            guard disk.revision == revision, disk.project.videoPath == stored.videoPath else {
                throw SQLiteStore.ProjectWriteError.conflict
            }
            if !TaskLifecycleGuards.sameTextProject(stored, disk.project) {
                guard TaskLifecycleGuards.sameTextProject(project, stored) ||
                      TaskLifecycleGuards.sameTextProject(project, disk.project) else {
                    throw SQLiteStore.ProjectWriteError.conflict
                }
                activeProject = disk.project
                lastStoredProject = disk.project
            }
            return true
        } catch {
            noteSaveProblem(error)
            showToast("工程内容已更新，请保留草稿或重载后重新确认。")
            return false
        }
    }

    private func studioSelectionIds(_ indices: [Int]?) -> [UUID] {
        guard let indices else { return cues.map(\.id) }
        let selected = Set(indices)
        return cues.indices.filter { selected.contains($0) }.map { cues[$0].id }
    }

    private func studioTextQuote(_ action: StudioTextAction, prior: StudioTextQuote? = nil,
                                 displayedTerms: String? = nil) -> StudioTextQuote? {
        guard refreshStudioProject(), let project = activeProject, let revision = cueRevision else { return nil }
        let inputs = action.resolve(project, settings)
        let requested = Set(action.sourceIds)
        let eligible = cues.indices.filter { index in
            let cue = cues[index]
            guard requested.contains(cue.id), cue.hasSourceText else { return false }
            if action.alternateOnly { return true }
            if cue.isProtectedFromAutomatedOverwrite { return false }
            if action.onlyExisting && cue.targetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return false }
            return !action.delta || cue.needsTargetedAIReview
        }
        guard !eligible.isEmpty else {
            showToast("没有可提交的字幕，已保留定稿和锁定句。")
            return nil
        }
        let selection = prepareSingleLineSource(indices: eligible, strictSingleLine: inputs.strict)
        let indices = selection.indices ?? eligible
        // Check both the original lineage and any newly generated children before saving a split.
        let sources = eligible.map { cues[$0] }
        let items = selection.changed ? sources + indices.map { selection.cues[$0] } : sources
        guard !store.hasUnresolvedBudgetReceipt(projectId: project.id, cues: items) else {
            showToast("所选句段有待核回执，请先在「费用与日志」核销后再继续。")
            return nil
        }
        let storedTerms = TaskLifecycleGuards.storedGlossarySignature(store: store, pack: inputs.pack, projectId: project.id)
        var terms = glossaryEntries(forPackId: inputs.pack, projectId: project.id)
        let missedNotification = prior.map {
            $0.inputs.pack == inputs.pack && $0.storedTerms != storedTerms &&
                TaskLifecycleGuards.glossarySignature(terms) == TaskLifecycleGuards.glossarySignature($0.terms)
        } ?? false
        if missedNotification || (displayedTerms != nil && displayedTerms != storedTerms) {
            // A different process may update SQLite before the window receives its notification.
            glossaryPacks = store.loadGlossaryPacks()
            glossary = store.loadGlossaryEntries()
            terms = glossaryEntries(forPackId: inputs.pack, projectId: project.id)
        }
        let language = inputs.style == .chineseTypoFix ? "zh-Hans" : project.targetLanguage
        let sourceLimit = project.customStyle.maxSourceCharsPerLine
        let limit = TranslationTargetLanguage.isCJKCompact(forCode: language) ? project.customStyle.maxChineseCharsPerLine : sourceLimit
        let estimate: CostEstimate
        if let style = inputs.style {
            estimate = editorialPipeline.estimateCost(
                cues: selection.cues, indicesToPolish: indices,
                videoSummary: project.videoSummary.isEmpty ? project.title : project.videoSummary,
                glossary: terms, provider: inputs.provider, modelId: inputs.model, style: style,
                fixObviousASRTypos: action.fixASR, targetLanguage: language, maxZhChars: limit,
                maxSourceChars: sourceLimit, windowSize: inputs.chunkSize, forceBypassCache: action.bypass)
        } else {
            estimate = translationPipeline.estimateCost(
                cues: selection.cues, indicesToTranslate: indices,
                videoSummary: TranslationPipeline.effectiveSummary(project.videoSummary, title: project.title),
                glossary: terms, provider: inputs.provider, modelId: inputs.model, targetLanguage: language,
                maxZhChars: limit, maxSourceChars: sourceLimit, chunkSize: inputs.chunkSize,
                storeAsAlternateOnly: action.alternateOnly, forceBypassCache: action.bypass)
        }
        return StudioTextQuote(projectId: project.id, revision: revision, action: action, inputs: inputs,
                               selection: selection, indices: indices, terms: terms, storedTerms: storedTerms,
                               estimate: estimate.withApprovalContext(projectId: project.id, cueRevision: revision,
                                                                      sourceCueIds: sources.map(\.id),
                                                                      storedGlossaryFingerprint: storedTerms))
    }

    private func presentStudioQuote(_ quote: StudioTextQuote, title: String) {
        let id = UUID()
        studioQuoteID = id
        pendingCostGate = PendingCostGate(title: title, estimate: quote.estimate) { [weak self] in
            guard let self, self.studioQuoteID == id else { return }
            self.pendingCostGate = nil
            self.studioQuoteID = UUID()
            guard let current = self.revalidateStudioQuote(quote) else { return }
            self.dispatchStudioQuote(current)
        }
    }

    private func revalidateStudioQuote(_ approved: StudioTextQuote) -> StudioTextQuote? {
        guard !isBusy, activeProject?.id == approved.projectId, cueRevision == approved.revision,
              let current = studioTextQuote(approved.action, prior: approved) else { return nil }
        guard current.estimate.quotedPaidCueIds.isEmpty ||
            (current.inputs == approved.inputs && current.accepts(approved.estimate)) else {
            presentStudioQuote(current, title: "翻译或审校输入已更新，请重新确认费用")
            return nil
        }
        return current
    }

    private func submitStudioText(_ action: StudioTextAction, skip: Bool, approved: CostEstimate?,
                                  automatic: Bool, title: String) {
        guard let quote = studioTextQuote(action, displayedTerms: approved?.storedGlossaryFingerprint) else { return }
        let accepted = approved.map { skip && quote.accepts($0) } ??
            (skip || (automatic && settings.autoConfirmThresholdUSD > 0 &&
                      quote.estimate.estimatedCostUSD <= settings.autoConfirmThresholdUSD))
        if !quote.estimate.quotedPaidCueIds.isEmpty && !accepted {
            presentStudioQuote(quote, title: title)
        } else {
            dispatchStudioQuote(quote)
        }
    }

    private func dispatchStudioQuote(_ approved: StudioTextQuote) {
        guard !isBusy else { return }
        studioQuoteID = UUID()
        runningTaskHandle?.cancel()
        runningTaskHandle = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, let live = self.revalidateStudioQuote(approved),
                  self.applyApprovedSelection(live.selection) else { return }
            if live.action.editorial {
                await self.executeEditorialPolish(live)
            } else {
                await self.executeTranslation(live)
            }
        }
    }

    private func attemptVerifier(_ quote: StudioTextQuote, project: BilineProject, jobId: UUID,
                                 tracker: TaskLifecycleGuards.TextBillingTracker)
        -> @Sendable (Int, Double?, Double) async throws -> Void {
        let store = store
        let memoryTerms = TaskLifecycleGuards.glossarySignature(quote.terms)
        return { [weak self] chunk, revision, amount in
            guard let self, let revision,
                  await self.activeTextInputsMatch(quote, project: project, jobId: jobId, terms: memoryTerms),
                  let disk = try? store.projectSnapshot(id: quote.projectId), disk.revision == revision,
                  TaskLifecycleGuards.sameTextProject(project, disk.project),
                  TaskLifecycleGuards.storedGlossarySignature(store: store, pack: quote.inputs.pack,
                                                               projectId: quote.projectId) == quote.storedTerms else {
                throw TranslationError.cacheInvalidatedRequiresApproval(chunkIndex: chunk)
            }
            try tracker.authorize(amount, chunk: chunk, ceiling: quote.estimate.estimatedCostUSD)
        }
    }

    private func activeTextInputsMatch(_ quote: StudioTextQuote, project: BilineProject, jobId: UUID, terms: String) -> Bool {
        guard !Task.isCancelled, activeJobId == jobId, let activeProject, saveProblem == nil,
              TaskLifecycleGuards.sameTextProject(activeProject, project),
              quote.action.resolve(activeProject, settings) == quote.inputs else { return false }
        let live = glossaryEntries(forPackId: quote.inputs.pack, projectId: quote.projectId)
        return TaskLifecycleGuards.glossarySignature(live) == terms
    }

    func requestTranslationWithCostGate(
        indices: [Int]? = nil,
        providerOverride: TranslationProvider? = nil,
        modelOverride: String? = nil,
        glossaryPackIdOverride: String? = nil,
        alternateOnly: Bool = false,
        forceBypassCache: Bool = false,
        skipCostGate: Bool = false,
        approvedEstimate: CostEstimate? = nil,
        allowAutoConfirm: Bool = true,
        title: String = "双语上下文翻译"
    ) {
        guard saveProblem == nil else { showToast("请先另存草稿或重载最新工程。"); return }
        guard activeProject != nil, !cues.isEmpty else { showToast("当前没有可翻译的字幕条目"); return }
        let action = StudioTextAction(sourceIds: studioSelectionIds(indices), editorial: false,
                                      provider: providerOverride, model: modelOverride, pack: glossaryPackIdOverride,
                                      alternateOnly: alternateOnly, bypass: forceBypassCache)
        submitStudioText(action, skip: skipCostGate, approved: approvedEstimate,
                         automatic: allowAutoConfirm && indices != nil, title: title)
    }

    /// A later writer may have committed while a response was in flight. Never
    /// adopt that revision as our own when pausing or writing the failure state.
    private func restoreJobCheckpoint(_ selection: RemainingSelection, job: inout TaskJob) -> Bool {
        do {
            let snapshot = try store.projectSnapshot(id: job.projectId)
            guard saveProblem == nil, snapshot.revision == selection.revision else {
                stopForDraftConflict(&job)
                return false
            }
            cueRevision = snapshot.revision
            cues = snapshot.cues
            recomputeQC()
            lastStoredCues = cues
            usageRecords = store.loadUsageRecords()
            cacheStats = store.cacheCounts()
            return true
        } catch {
            noteSaveProblem(error)
            stopForDraftConflict(&job)
            return false
        }
    }

    private func transcriptionStillCurrent(revision: Double?, job: inout TaskJob) -> Bool {
        if saveProblem == nil, let revision, revision == cueRevision,
           revision == store.cueRevision(for: job.projectId) { return true }
        if saveProblem == nil {
            do { _ = try store.projectSnapshot(id: job.projectId) }
            catch { noteSaveProblem(error) }
        }
        stopForDraftConflict(&job)
        return false
    }

    private func stopForDraftConflict(_ job: inout TaskJob) {
        let problem = saveProblem ?? .newer
        saveProblem = problem
        lastResumeAction = nil
        job.status = .cancelled
        job.detailMessage = "工程版本有变，任务已停止"
        job.errorMessage = problem.label
        if problem != .deleted { upsertJob(job) }
        liveTask?.phase = .failed
        liveTask?.title = job.detailMessage
        liveTask?.subtitle = "请先另存本窗草稿或重载工程。"
        liveTask?.errorReason = problem.label
        liveTask?.canResume = false
        usageRecords = store.loadUsageRecords()
        cacheStats = store.cacheCounts()
    }

    private func pauseStudioJob(_ quote: StudioTextQuote, remaining: RemainingSelection,
                                tracker: TaskLifecycleGuards.TextBillingTracker, job: inout TaskJob) {
        job.actualCostUSD = tracker.settledUSD
        guard restoreJobCheckpoint(remaining, job: &job) else { return }
        guard refreshStudioProject() else { stopForDraftConflict(&job); return }
        // The checkpoint was already advanced transactionally by the engine. Re-saving
        // the old job's copy of the project here would overwrite the new peer summary.
        job.status = .pausedResumable
        job.detailMessage = "稿件、词库、缓存或费用已变化，等待重新确认"
        upsertJob(job)
        liveTask?.phase = .paused
        liveTask?.title = job.detailMessage
        liveTask?.actualCostUSD = tracker.settledUSD
        liveTask?.canResume = true
        endJob(job.projectId)
        guard !Task.isCancelled, !cancelledJobIds.contains(job.id) else { return }
        var retry = quote.action
        retry.sourceIds = remaining.remainingIDs()
        guard !retry.sourceIds.isEmpty, let next = studioTextQuote(retry, prior: quote) else { return }
        if next.estimate.quotedPaidCueIds.isEmpty {
            dispatchStudioQuote(next)
        } else {
            presentStudioQuote(next, title: "请重新确认剩余 \(next.indices.count) 句费用")
        }
    }

    private func executeTranslation(_ quote: StudioTextQuote) async {
        guard !Task.isCancelled, var project = activeProject, project.id == quote.projectId,
              saveProblem == nil, !isBusy else { return }
        let indices = quote.indices
        let provider = quote.inputs.provider
        let modelId = quote.inputs.model
        let glossaryPackId = quote.inputs.pack
        let forceBypassCache = quote.action.bypass
        let boundProjectId = quote.projectId
        let estimate = quote.estimate
        let approvedCueIds = estimate.targetCueIds
        let authorizedPaidIds = Set(estimate.quotedPaidCueIds)
        let tracker = TaskLifecycleGuards.TextBillingTracker()
        let alternateOnly = quote.action.alternateOnly
        if !alternateOnly {
            project.activeProvider = provider
            project.activeModelId = modelId
            project.selectedGlossaryPackId = glossaryPackId
        }
        project.pendingResumeCheckpoint = ResumableTaskCheckpoint(
            kind: "translate",
            remainingCueIds: approvedCueIds,
            provider: provider,
            modelId: modelId,
            glossaryPackId: glossaryPackId,
            alternateOnly: alternateOnly,
            forceBypassCache: forceBypassCache
        )
        activeProject = project
        guard persistActiveProject(checkingTextInputs: true) else { return }
        let applicableGlossary = quote.terms
        let packLabel = glossaryPackName(for: glossaryPackId)

        var job = TaskJob(
            projectId: project.id,
            projectTitle: project.title,
            kind: "translate",
            status: .running,
            progress: 0.05,
            currentStage: .translate,
            completedChunks: estimate.cachedChunks,
            totalChunks: estimate.totalChunks,
            estimatedCostUSD: estimate.estimatedCostUSD,
            detailMessage: "正在调用 \(provider.displayName) \(modelId)（词库：\(packLabel)）…"
        )
        let totalTarget = indices.count
        let jobId = job.id
        cancelledJobIds.remove(jobId)
        guard beginJob(project.id, jobId: jobId) else { return }
        defer {
            cancelledJobIds.remove(jobId)
            if activeJobId == jobId { endJob(project.id) }
        }
        upsertJob(job)
        setBusy(true, label: forceBypassCache ? "强制重译中（\(modelId)）…" : "双语上下文翻译中（\(modelId)）…", progress: 0.04)
        let remaining = RemainingSelection(cues: cues, indices: indices, revision: cueRevision)
        lastResumeAction = { [weak self] in
            guard let self, self.activeProject?.id == boundProjectId else { return }
            let rawIndices = remaining.remaining(in: self.cues)
            let resumeIndices = alternateOnly
                ? rawIndices
                : rawIndices.filter {
                    self.cues.indices.contains($0)
                        && !self.cues[$0].isProtectedFromAutomatedOverwrite
                }
            guard !resumeIndices.isEmpty else { self.showToast("原批准选区已完成或已人工定稿，无需继续计费请求。"); return }
            self.requestTranslationWithCostGate(
                indices: resumeIndices,
                providerOverride: provider,
                modelOverride: modelId,
                glossaryPackIdOverride: glossaryPackId,
                alternateOnly: alternateOnly,
                forceBypassCache: forceBypassCache,
                skipCostGate: false,
                allowAutoConfirm: false,
                title: "从断点继续双语翻译"
            )
        }
        liveTask = LiveTaskBanner(
            kind: .translate,
            phase: .running,
            title: forceBypassCache ? "正在强制重译 · \(modelId)" : "正在双语翻译 · \(modelId)",
            subtitle: "准备第 1/\(max(1, estimate.totalChunks)) 块（共 \(totalTarget) 句 · 词库：\(packLabel)）…",
            progress: 0.02,
            completedCount: 0,
            totalCount: totalTarget,
            startedAt: Date()
        )

        do {
            let (updatedCues, summary) = try await translationPipeline.translateCues(
                project: project,
                cues: cues,
                indicesToTranslate: indices,
                glossary: applicableGlossary,
                provider: provider,
                modelId: modelId,
                settings: settings,
                storeAsAlternateOnly: alternateOnly,
                forceBypassCache: forceBypassCache,
                allowPaidNetworkCalls: !authorizedPaidIds.isEmpty,
                authorizedPaidCueIds: authorizedPaidIds,
                verifyAttemptCost: attemptVerifier(quote, project: project, jobId: jobId, tracker: tracker),
                expectedCueRevision: cueRevision,
                onUsageSettled: { tracker.addSettled($0) },
                onPendingReceiptMarked: { tracker.markPending() },
                onProgress: { [weak self] update in
                    if !update.isStartingChunk {
                        remaining.record(completed: update.completedCues, revision: update.committedRevision)
                    }
                    Task { @MainActor [weak self] in
                        guard let self,
                              self.activeJobId == jobId,
                              self.activeProject?.id == boundProjectId,
                              self.saveProblem == nil else { return }
                        let frac = Double(update.completedChunks) / Double(max(1, update.totalChunks))
                        self.busyProgress = frac
                        self.busyLabel = update.message

                        // Stream every finished chunk straight into live subtitle list!
                        if let liveCues = update.updatedCues {
                            self.cues = liveCues
                            self.recomputeQC()
                            self.cacheStats = self.store.cacheCounts()
                        }

                        self.liveTask?.progress = max(0.02, min(1.0, frac))
                        self.liveTask?.completedCount = update.completedCues
                        self.liveTask?.totalCount = max(1, update.totalCues)
                        self.liveTask?.actualCostUSD = update.actualCostUSD
                        self.liveTask?.savedByCacheUSD = update.savedByCacheUSD
                        self.liveTask?.latestRangeLabel = update.currentRangeLabel
                        if let cueId = update.latestCueId {
                            self.liveTask?.latestCueId = cueId
                            if self.autoFollowTaskProgress && !update.isStartingChunk {
                                self.scrollRequestCueId = cueId
                            }
                        }
                        self.liveTask?.subtitle = update.message

                        if var j = self.jobs.first(where: { $0.id == jobId }) {
                            j.progress = frac
                            j.completedChunks = update.completedChunks
                            j.actualCostUSD = update.actualCostUSD
                            j.detailMessage = update.message
                            self.upsertJob(j)
                        }
                    }
                }
            )
            job.actualCostUSD = tracker.settledUSD
            guard saveProblem == nil, activeProject?.id == boundProjectId else { stopForDraftConflict(&job); return }
            cueRevision = summary.cueRevision
            cues = updatedCues
            project.pendingResumeCheckpoint = nil
            if !alternateOnly && cues.allSatisfy({ !$0.targetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                project.plan[.translate] = .completed(summary: String(format: "%@ · $%.4f", modelId, summary.actualCostUSD))
            }
            activeProject = project
            guard persistActiveProject(checkingTextInputs: true) else { stopForDraftConflict(&job); return }
            usageRecords = store.loadUsageRecords()
            cacheStats = store.cacheCounts()

            job.status = .completed
            job.progress = 1.0
            job.completedChunks = estimate.totalChunks
            job.actualCostUSD = summary.actualCostUSD
            job.detailMessage = String(format: "完成 %d 句 · 词库「%@」（缓存复用 %d 块省 $%.4f）", summary.translatedCuesCount, packLabel, summary.cacheHitChunks, summary.savedByCacheUSD)
            upsertJob(job)

            liveTask = LiveTaskBanner(
                kind: .translate,
                phase: .completed,
                title: "双语翻译完成 · 共 \(summary.translatedCuesCount) 句",
                subtitle: String(format: "%@ · 实花 $%.4f（缓存省 $%.4f）", modelId, summary.actualCostUSD, summary.savedByCacheUSD),
                progress: 1.0,
                completedCount: summary.translatedCuesCount,
                totalCount: summary.translatedCuesCount,
                actualCostUSD: summary.actualCostUSD,
                savedByCacheUSD: summary.savedByCacheUSD,
                latestCueId: cues.last(where: { !$0.targetText.isEmpty })?.id
            )
            log(.success, tag: "TRANSLATE", "\(provider.displayName) \(modelId)（词库：\(packLabel)）翻译完成：API \(summary.apiCalledChunks) 块 + 缓存复用 \(summary.cacheHitChunks) 块，实花 \(String(format: "$%.4f", summary.actualCostUSD))。")
        } catch TranslationError.cacheInvalidatedRequiresApproval {
            pauseStudioJob(quote, remaining: remaining, tracker: tracker, job: &job)
        } catch is CancellationError {
            job.actualCostUSD = tracker.settledUSD
            guard restoreJobCheckpoint(remaining, job: &job) else { return }
            project.pendingResumeCheckpoint = ResumableTaskCheckpoint(
                kind: "translate",
                remainingCueIds: remaining.remainingIDs(),
                provider: provider,
                modelId: modelId,
                glossaryPackId: glossaryPackId,
                alternateOnly: alternateOnly,
                forceBypassCache: forceBypassCache
            )
            activeProject = project
            _ = persistActiveProject(checkingTextInputs: true)
            let doneNow = cues.filter { !$0.targetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.count
            let nextUntranslated = cues.first(where: { $0.targetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
            job.status = .pausedResumable
            job.detailMessage = "已手动暂停（已安全落盘 \(doneNow)/\(cues.count) 句）"
            upsertJob(job)
            liveTask?.phase = .paused
            liveTask?.title = "双语翻译已暂停 · 已保存 \(doneNow)/\(cues.count) 句"
            liveTask?.subtitle = "仅续做原范围未完成句，缺回执先核对账单。"
            liveTask?.latestCueId = nextUntranslated?.id ?? liveTask?.latestCueId
            liveTask?.canResume = true
            log(.info, tag: "TRANSLATE", "双语翻译已由用户暂停，已安全落盘 \(doneNow)/\(cues.count) 句。")
        } catch {
            job.actualCostUSD = tracker.settledUSD
            guard restoreJobCheckpoint(remaining, job: &job) else { return }
            project.pendingResumeCheckpoint = ResumableTaskCheckpoint(
                kind: "translate",
                remainingCueIds: remaining.remainingIDs(),
                provider: provider,
                modelId: modelId,
                glossaryPackId: glossaryPackId,
                alternateOnly: alternateOnly,
                forceBypassCache: forceBypassCache
            )
            let doneNow = cues.filter { !$0.targetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.count
            let nextUntranslated = cues.first(where: { $0.targetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
            let nextIdxLabel = nextUntranslated.map { "#\($0.index)" } ?? ""
            job.status = .pausedResumable
            job.errorMessage = error.localizedDescription
            upsertJob(job)
            project.plan[.translate] = .failed(message: error.localizedDescription, resumeFromChunk: nil)
            activeProject = project
            guard persistActiveProject(checkingTextInputs: true) else { stopForDraftConflict(&job); return }
            liveTask?.phase = .failed
            liveTask?.title = "双语翻译在 \(nextIdxLabel.isEmpty ? "中途" : nextIdxLabel) 中断 · 已保存 \(doneNow)/\(cues.count) 句"
            liveTask?.errorReason = error.localizedDescription
            liveTask?.latestCueId = nextUntranslated?.id ?? liveTask?.latestCueId
            liveTask?.canResume = true
            log(.error, tag: "TRANSLATE", error.localizedDescription)
        }
    }

    // MARK: AI Editorial Polish & Cross-Cue Flow Reflow (Locked Timestamps + Independent Analysis Model)

    func requestEditorialPolish(
        indices: [Int]? = nil,
        providerOverride: TranslationProvider? = nil,
        modelOverride: String? = nil,
        styleOverride: EditorialPolishStyle? = nil,
        fixObviousASRTypos: Bool = true,
        glossaryPackIdOverride: String? = nil,
        forceBypassCache: Bool = false,
        skipCostGate: Bool = false,
        approvedEstimate: CostEstimate? = nil,
        onlyExisting: Bool = false,
        allowSourceResplit: Bool = true,
        isDeltaReviewScope: Bool = false,
        title: String = "AI 智能审校与上下文重排"
    ) {
        commitInlineCueEdit(clearPins: true)
        guard saveProblem == nil else { showToast("请先另存草稿或重载最新工程。"); return }
        guard activeProject != nil, !cues.isEmpty else { showToast("当前没有可审校的字幕条目"); return }
        let selected = indices ?? (translatedCueIndices.isEmpty ? Array(cues.indices) : translatedCueIndices)
        let action = StudioTextAction(sourceIds: studioSelectionIds(selected), editorial: true,
                                      provider: providerOverride, model: modelOverride, pack: glossaryPackIdOverride,
                                      style: styleOverride, bypass: forceBypassCache, fixASR: fixObviousASRTypos,
                                      onlyExisting: onlyExisting, allowResplit: allowSourceResplit, delta: isDeltaReviewScope)
        submitStudioText(action, skip: skipCostGate, approved: approvedEstimate, automatic: false, title: title)
    }

    private func rememberEditorialChoice(_ inputs: TextInputs) {
        guard let style = inputs.style else { return }
        let provider = inputs.provider
        let currentModel = provider == .openAI ? settings.editorialOpenAIModel : settings.editorialGeminiModel
        guard settings.editorialProvider != provider || currentModel != inputs.model ||
              settings.editorialPolishStyle != style else { return }
        func apply(to value: inout AppSettings) {
            value.editorialProvider = provider
            if provider == .openAI { value.editorialOpenAIModel = inputs.model }
            else { value.editorialGeminiModel = inputs.model }
            value.editorialPolishStyle = style
        }
        apply(to: &settings)
        var latest = store.loadSettings()
        apply(to: &latest)
        try? store.saveSettings(latest)
    }

    private func executeEditorialPolish(_ quote: StudioTextQuote) async {
        guard !Task.isCancelled, var project = activeProject, project.id == quote.projectId,
              saveProblem == nil, !isBusy else { return }
        let indices = quote.indices
        let provider = quote.inputs.provider
        let modelId = quote.inputs.model
        let glossaryPackId = quote.inputs.pack
        let forceBypassCache = quote.action.bypass
        let boundProjectId = quote.projectId
        let estimate = quote.estimate
        let approvedCueIds = estimate.targetCueIds
        let authorizedPaidIds = Set(estimate.quotedPaidCueIds)
        let tracker = TaskLifecycleGuards.TextBillingTracker()
        guard let style = quote.inputs.style else { return }
        let fixObviousASRTypos = quote.action.fixASR
        let onlyExisting = quote.action.onlyExisting
        let allowSourceResplit = quote.action.allowResplit
        let isDeltaReviewScope = quote.action.delta
        rememberEditorialChoice(quote.inputs)
        project.pendingResumeCheckpoint = ResumableTaskCheckpoint(
            kind: "editorial",
            remainingCueIds: approvedCueIds,
            provider: provider,
            modelId: modelId,
            glossaryPackId: glossaryPackId,
            forceBypassCache: forceBypassCache,
            editorialStyle: style,
            fixObviousASRTypos: fixObviousASRTypos,
            onlyExisting: onlyExisting,
            allowSourceResplit: allowSourceResplit,
            isDeltaReviewScope: isDeltaReviewScope
        )
        activeProject = project
        guard persistActiveProject(checkingTextInputs: true) else { return }
        let applicableGlossary = quote.terms
        let packLabel = glossaryPackName(for: glossaryPackId)

        var job = TaskJob(
            projectId: project.id,
            projectTitle: project.title,
            kind: "editorial",
            status: .running,
            progress: 0.04,
            currentStage: .translate,
            completedChunks: estimate.cachedChunks,
            totalChunks: estimate.totalChunks,
            estimatedCostUSD: estimate.estimatedCostUSD,
            detailMessage: "正在用 \(modelId) 通读段落并智能顺排（\(style.title) · 锁时间轴）…"
        )
        let jobId = job.id
        cancelledJobIds.remove(jobId)
        guard beginJob(project.id, jobId: jobId) else { return }
        defer {
            cancelledJobIds.remove(jobId)
            if activeJobId == jobId { endJob(project.id) }
        }
        upsertJob(job)
        setBusy(true, label: "智能审校重排中（\(modelId)）…", progress: 0.04)

        let remaining = RemainingSelection(cues: cues, indices: indices, revision: cueRevision)
        lastResumeAction = { [weak self] in
            guard let self, self.activeProject?.id == boundProjectId else { return }
            let rawPending = remaining.remaining(in: self.cues)
            // Exclude any cue that the user manually finalized (`humanConfirmed`) or locked after interruption (`P0-B`)!
            let pending = rawPending.filter { idx in
                guard self.cues.indices.contains(idx), !self.cues[idx].isLocked else { return false }
                if isDeltaReviewScope {
                    return self.cues[idx].needsTargetedAIReview
                }
                return self.cues[idx].effectiveReviewState != .humanConfirmed
            }
            guard !pending.isEmpty else { self.showToast("原待审选区已全部人工确认或完成，无需继续计费请求。"); return }
            self.requestEditorialPolish(
                indices: pending,
                providerOverride: provider,
                modelOverride: modelId,
                styleOverride: style,
                fixObviousASRTypos: fixObviousASRTypos,
                glossaryPackIdOverride: glossaryPackId,
                forceBypassCache: forceBypassCache,
                skipCostGate: false,
                onlyExisting: onlyExisting,
                allowSourceResplit: allowSourceResplit,
                isDeltaReviewScope: isDeltaReviewScope,
                title: "从断点继续智能审校"
            )
        }

        liveTask = LiveTaskBanner(
            kind: .editorial,
            phase: .running,
            title: "正在智能审校重排 · \(modelId)",
            subtitle: "通读第 1/\(max(1, estimate.totalChunks)) 段（共 \(indices.count) 句 · \(style.title) · 时间轴 100% 锁定）…",
            progress: 0.03,
            completedCount: 0,
            totalCount: indices.count,
            startedAt: Date()
        )

        do {
            let (updatedCues, summary) = try await editorialPipeline.polishCues(
                project: project,
                cues: cues,
                indicesToPolish: indices,
                glossary: applicableGlossary,
                provider: provider,
                modelId: modelId,
                style: style,
                fixObviousASRTypos: fixObviousASRTypos,
                settings: settings,
                windowSize: 32,
                forceBypassCache: forceBypassCache,
                allowPaidNetworkCalls: !authorizedPaidIds.isEmpty,
                authorizedPaidCueIds: authorizedPaidIds,
                verifyAttemptCost: attemptVerifier(quote, project: project, jobId: jobId, tracker: tracker),
                expectedCueRevision: cueRevision,
                onUsageSettled: { tracker.addSettled($0) },
                onPendingReceiptMarked: { tracker.markPending() },
                onProgress: { [weak self] update in
                    if !update.isStartingChunk {
                        remaining.record(completed: update.completedCues, revision: update.committedRevision)
                    }
                    Task { @MainActor [weak self] in
                        guard let self,
                              self.activeJobId == jobId,
                              self.activeProject?.id == boundProjectId,
                              self.saveProblem == nil else { return }
                        let frac = Double(update.completedChunks) / Double(max(1, update.totalChunks))
                        self.busyProgress = frac
                        self.busyLabel = update.message

                        if let liveCues = update.updatedCues {
                            self.cues = liveCues
                            self.recomputeQC()
                            self.cacheStats = self.store.cacheCounts()
                        }

                        self.liveTask?.progress = max(0.03, min(1.0, frac))
                        self.liveTask?.completedCount = update.completedCues
                        self.liveTask?.totalCount = max(1, update.totalCues)
                        self.liveTask?.actualCostUSD = update.actualCostUSD
                        self.liveTask?.savedByCacheUSD = update.savedByCacheUSD
                        self.liveTask?.latestRangeLabel = update.currentRangeLabel
                        if let cueId = update.latestCueId {
                            self.liveTask?.latestCueId = cueId
                            if self.autoFollowTaskProgress && !update.isStartingChunk {
                                self.scrollRequestCueId = cueId
                            }
                        }
                        self.liveTask?.subtitle = update.message

                        if var j = self.jobs.first(where: { $0.id == jobId }) {
                            j.progress = frac
                            j.completedChunks = update.completedChunks
                            j.actualCostUSD = update.actualCostUSD
                            j.detailMessage = update.message
                            self.upsertJob(j)
                        }
                    }
                }
            )
            job.actualCostUSD = tracker.settledUSD
            guard saveProblem == nil, activeProject?.id == boundProjectId else { stopForDraftConflict(&job); return }
            cueRevision = summary.cueRevision
            cues = updatedCues
            var updatedProject = project
            if summary.stoppedByBudgetGuard {
                updatedProject.pendingResumeCheckpoint = ResumableTaskCheckpoint(
                    kind: "editorial",
                    remainingCueIds: remaining.remainingIDs(),
                    provider: provider,
                    modelId: modelId,
                    glossaryPackId: glossaryPackId,
                    forceBypassCache: forceBypassCache,
                    editorialStyle: style,
                    fixObviousASRTypos: fixObviousASRTypos,
                    onlyExisting: onlyExisting,
                    allowSourceResplit: allowSourceResplit,
                    isDeltaReviewScope: isDeltaReviewScope
                )
                activeProject = updatedProject
                guard persistActiveProject(checkingTextInputs: true) else { stopForDraftConflict(&job); return }
                usageRecords = store.loadUsageRecords()
                cacheStats = store.cacheCounts()
                let msg = summary.budgetWarningMessage ?? "剩余预算不足，已暂停发送。"
                job.status = .pausedResumable
                job.actualCostUSD = summary.actualCostUSD
                job.errorMessage = msg
                job.detailMessage = msg
                upsertJob(job)
                liveTask?.phase = .failed
                liveTask?.title = "智能审校触发预算保护 · 未超支暂停"
                liveTask?.errorReason = msg
                liveTask?.canResume = true
                showToast(msg)
                return
            }
            updatedProject.pendingResumeCheckpoint = nil
            if !cues.contains(where: { $0.targetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                updatedProject.plan[.translate] = .completed(summary: String(format: "%@ · 边译边审 $%.4f", modelId, summary.actualCostUSD))
            }
            activeProject = updatedProject
            guard persistActiveProject(checkingTextInputs: true) else { stopForDraftConflict(&job); return }
            usageRecords = store.loadUsageRecords()
            cacheStats = store.cacheCounts()

            let srcNote = summary.sourceFixedCount > 0 ? "（含修英文错词 \(summary.sourceFixedCount) 处）" : ""
            job.status = .completed
            job.progress = 1.0
            job.completedChunks = estimate.totalChunks
            job.actualCostUSD = summary.actualCostUSD
            job.detailMessage = String(format: "审校 %d 句 · 优化 %d 句%@ · 词库「%@」", summary.totalReviewedCues, summary.modifiedCuesCount, srcNote, packLabel)
            upsertJob(job)

            liveTask = LiveTaskBanner(
                kind: .editorial,
                phase: .completed,
                title: "智能审校完成 · 优化 \(summary.modifiedCuesCount)/\(summary.totalReviewedCues) 句\(srcNote)",
                subtitle: String(format: "%@（%@）· 时间轴不变 · 实花 $%.4f", modelId, style.title, summary.actualCostUSD),
                progress: 1.0,
                completedCount: summary.totalReviewedCues,
                totalCount: summary.totalReviewedCues,
                actualCostUSD: summary.actualCostUSD,
                savedByCacheUSD: summary.savedByCacheUSD,
                latestCueId: cues.first(where: \.isPolished)?.id ?? cues.first?.id
            )
            log(.success, tag: "POLISH", "\(provider.displayName) \(modelId) 智能审校完成（\(style.title)）：通读 \(summary.totalReviewedCues) 句，优化 \(summary.modifiedCuesCount) 句\(srcNote)，实花 \(String(format: "$%.4f", summary.actualCostUSD))。")
        } catch TranslationError.cacheInvalidatedRequiresApproval {
            pauseStudioJob(quote, remaining: remaining, tracker: tracker, job: &job)
        } catch is CancellationError {
            job.actualCostUSD = tracker.settledUSD
            guard restoreJobCheckpoint(remaining, job: &job) else { return }
            project.pendingResumeCheckpoint = ResumableTaskCheckpoint(
                kind: "editorial",
                remainingCueIds: remaining.remainingIDs(),
                provider: provider,
                modelId: modelId,
                glossaryPackId: glossaryPackId,
                forceBypassCache: forceBypassCache,
                editorialStyle: style,
                fixObviousASRTypos: fixObviousASRTypos,
                onlyExisting: onlyExisting,
                allowSourceResplit: allowSourceResplit,
                isDeltaReviewScope: isDeltaReviewScope
            )
            activeProject = project
            _ = persistActiveProject(checkingTextInputs: true)
            job.status = .pausedResumable
            job.detailMessage = "已手动暂停（已完成段落已缓存）"
            upsertJob(job)
            liveTask?.phase = .paused
            liveTask?.title = "智能审校已暂停 · 已优化 \(polishedCueCount) 句"
            liveTask?.subtitle = "仅续做原范围未完成段，缺回执先核对账单。"
            liveTask?.canResume = true
            log(.info, tag: "POLISH", "智能审校已由用户暂停。")
        } catch {
            job.actualCostUSD = tracker.settledUSD
            guard restoreJobCheckpoint(remaining, job: &job) else { return }
            project.pendingResumeCheckpoint = ResumableTaskCheckpoint(
                kind: "editorial",
                remainingCueIds: remaining.remainingIDs(),
                provider: provider,
                modelId: modelId,
                glossaryPackId: glossaryPackId,
                forceBypassCache: forceBypassCache,
                editorialStyle: style,
                fixObviousASRTypos: fixObviousASRTypos,
                onlyExisting: onlyExisting,
                allowSourceResplit: allowSourceResplit,
                isDeltaReviewScope: isDeltaReviewScope
            )
            activeProject = project
            _ = persistActiveProject(checkingTextInputs: true)
            job.status = .pausedResumable
            job.errorMessage = error.localizedDescription
            upsertJob(job)
            liveTask?.phase = .failed
            liveTask?.title = "智能审校中断 · 已安全保留已完成段落"
            liveTask?.errorReason = error.localizedDescription
            liveTask?.canResume = true
            log(.error, tag: "POLISH", error.localizedDescription)
        }
    }

    func revertPolishedCue(id: UUID) {
        commitInlineCueEdit(clearPins: true)
        guard let idx = cues.firstIndex(where: { $0.id == id }) else { return }
        guard cues[idx].effectiveReviewState != .humanConfirmed else {
            showToast("该句已由人工确认定稿，未执行 AI 原译回滚")
            return
        }
        if let origZh = cues[idx].prePolishTargetText {
            cues[idx].targetText = origZh
        }
        if let origSrc = cues[idx].prePolishSourceText {
            cues[idx].sourceText = origSrc
        }
        cues[idx].prePolishTargetText = nil
        cues[idx].prePolishSourceText = nil
        cues[idx].polishNote = nil
        cues[idx].reviewStateOverride = nil
        persistActiveProject()
        showToast("已将第 #\(cues[idx].index) 句还原为审校前原译")
    }

    func revertAllPolishedCues() {
        commitInlineCueEdit(clearPins: true)
        var count = 0
        for idx in cues.indices where cues[idx].isPolished && cues[idx].effectiveReviewState != .humanConfirmed {
            if let origZh = cues[idx].prePolishTargetText {
                cues[idx].targetText = origZh
            }
            if let origSrc = cues[idx].prePolishSourceText {
                cues[idx].sourceText = origSrc
            }
            cues[idx].prePolishTargetText = nil
            cues[idx].prePolishSourceText = nil
            cues[idx].polishNote = nil
            cues[idx].reviewStateOverride = nil
            count += 1
        }
        guard count > 0 else { return }
        if cueFilter == .polished { cueFilter = .all }
        persistActiveProject()
        log(.info, tag: "POLISH", "已一键撤回全部 \(count) 句智能审校修改，恢复原译。")
        showToast("已撤回全部 \(count) 句审校修改")
    }

    func acceptAllPolishedCues() {
        commitInlineCueEdit(clearPins: true)
        var count = 0
        for idx in cues.indices where cues[idx].isPolished {
            cues[idx].prePolishTargetText = nil
            cues[idx].prePolishSourceText = nil
            cues[idx].polishNote = nil
            cues[idx].reviewStateOverride = .humanConfirmed
            cues[idx].flags.remove(.needsReview)
            count += 1
        }
        guard count > 0 else { return }
        if cueFilter == .polished { cueFilter = .all }
        persistActiveProject()
        showToast("已确认定稿全部 \(count) 句审校结果")
    }

    // MARK: Live Task Controls (Pause / Resume / Jump)

    func cancelRunningTask() {
        scheduledBurn = nil
        queuedBurn = nil
        burnEncoder?.cancel()
        if let jid = activeJobId {
            cancelledJobIds.insert(jid)
        }
        introAudition.skipPending()
        runningTaskHandle?.cancel()
        runningTaskHandle = nil
    }

    func resumeLastTask() {
        guard !isBusy, saveProblem == nil else { return }
        if let action = lastResumeAction {
            action()
        } else {
            openTranslateSheet(scope: untranslatedCueIndices.isEmpty ? .allCues : .untranslatedOnly)
        }
    }

    func jumpToLiveTaskCue() {
        let targetId: UUID? = {
            if let id = liveTask?.latestCueId, cues.contains(where: { $0.id == id }) {
                return id
            }
            if let firstUntranslated = cues.first(where: { $0.targetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                return firstUntranslated.id
            }
            return cues.last(where: { !$0.targetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })?.id
        }()
        guard let targetId else { return }
        selectedSection = .studio
        if !filteredCues.contains(where: { $0.id == targetId }) {
            cueFilter = .all
            searchText = ""
        }
        selectedCueId = targetId
        scrollRequestCueId = targetId
        if let cue = cues.first(where: { $0.id == targetId }) {
            seek(toMs: cue.startMs, fromCueSelection: true)
        }
    }

    func dismissLiveTaskBanner() {
        if liveTask?.phase != .running {
            liveTask = nil
        }
    }

    func retranslateSelectedCueOnly() {
        guard let id = selectedCueId, let idx = cues.firstIndex(where: { $0.id == id }) else { return }
        requestTranslationWithCostGate(indices: [idx], forceBypassCache: true, title: "强制重译第 #\(idx + 1) 句")
    }

    func compareSelectedCueWithAlternateEngine() {
        guard let project = activeProject, let id = selectedCueId, let idx = cues.firstIndex(where: { $0.id == id }) else { return }
        let altProvider: TranslationProvider = (project.activeProvider == .openAI) ? .gemini : .openAI
        let altModel = (altProvider == .openAI) ? settings.defaultOpenAIModel : settings.defaultGeminiModel
        requestTranslationWithCostGate(
            indices: [idx],
            providerOverride: altProvider,
            modelOverride: altModel,
            alternateOnly: true,
            title: "用 \(altProvider.displayName) \(altModel) 对比第 #\(idx + 1) 句"
        )
    }

    func adoptAlternateTranslation(cueId: UUID, engineKey: String) {
        guard let idx = cues.firstIndex(where: { $0.id == cueId }),
              let text = cues[idx].altTranslations[engineKey] else { return }
        let previous = cues[idx]
        cues[idx].targetText = text
        cues[idx].clearSplitOffsetsIfChanged(from: previous)
        cues[idx].lastEngineUsed = engineKey
        persistActiveProject()
        showToast("已采纳 \(engineKey) 译文（$0 缓存切换）")
    }

    // MARK: Multi-Pack Glossary Management (Import / Export / Choose Pack)

    func glossaryEntries(forPackId packId: String, projectId: UUID? = nil) -> [GlossaryEntry] {
        TaskLifecycleGuards.selectedTerms(glossary, pack: packId, projectId: projectId, availablePacks: glossaryPacks.map(\.id))
    }

    func activeProjectGlossaryEntries() -> [GlossaryEntry] {
        guard let p = activeProject else { return glossary }
        return glossaryEntries(forPackId: p.selectedGlossaryPackId, projectId: p.id)
    }

    func glossaryPackName(for packId: String) -> String {
        if packId == GlossaryPack.noPackId { return "不使用词库" }
        if packId == GlossaryPack.allPacksId { return "全部词库（\(glossary.count) 条）" }
        if packId.hasPrefix(GlossaryPack.multiPrefix) {
            let ids = GlossaryPack.selectedPackIds(from: packId, allPackIds: glossaryPacks.map(\.id))
            let names = glossaryPacks.filter { ids.contains($0.id) }.map(\.name)
            let count = glossaryEntries(forPackId: packId).count
            if names.isEmpty { return "全部词库（\(glossary.count) 条）" }
            if names.count == 1 { return "\(names[0])（\(count) 条）" }
            return "\(names.joined(separator: " + "))（\(count) 条）"
        }
        return glossaryPacks.first(where: { $0.id == packId })?.name ?? "默认创作词库"
    }

    func setActiveProjectGlossaryPack(_ packId: String) {
        guard var p = activeProject else { return }
        p.selectedGlossaryPackId = packId
        activeProject = p
        guard persistActiveProject() else { return }
        projects = store.loadProjects()
    }

    func toggleActiveProjectGlossaryPack(_ packId: String) {
        guard let p = activeProject else { return }
        let next = GlossaryPack.toggling(packId, in: p.selectedGlossaryPackId, allPackIds: glossaryPacks.map(\.id))
        setActiveProjectGlossaryPack(next)
    }

    @discardableResult
    func createGlossaryPack(name: String, notes: String = "") -> GlossaryPack? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let pack = GlossaryPack(name: trimmed, notes: notes.trimmingCharacters(in: .whitespacesAndNewlines), isBuiltIn: false)
        try? store.saveGlossaryPack(pack)
        glossaryPacks = store.loadGlossaryPacks()
        selectedGlossaryPackIdInEditor = pack.id
        broadcastSync(.bilineGlossaryChanged)
        log(.info, tag: "GLOSSARY", "已新建词库「\(pack.name)」。")
        showToast("已新建词库「\(pack.name)」")
        return pack
    }

    func renameGlossaryPack(id: String, name: String, notes: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var pack = glossaryPacks.first(where: { $0.id == id }) else { return }
        pack.name = trimmed
        pack.notes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        try? store.saveGlossaryPack(pack)
        glossaryPacks = store.loadGlossaryPacks()
        broadcastSync(.bilineGlossaryChanged)
        showToast("已更新词库「\(trimmed)」")
    }

    func deleteGlossaryPack(id: String) {
        guard let pack = glossaryPacks.first(where: { $0.id == id }), !pack.isBuiltIn else {
            showToast("内置默认词库不可删除")
            return
        }
        let entriesInPack = glossary.filter { $0.packId == id }
        for e in entriesInPack {
            try? store.deleteGlossaryEntry(id: e.id)
        }
        try? store.deleteGlossaryPack(id: id)
        glossaryPacks = store.loadGlossaryPacks()
        glossary = store.loadGlossaryEntries()
        broadcastSync(.bilineGlossaryChanged)
        if selectedGlossaryPackIdInEditor == id {
            selectedGlossaryPackIdInEditor = glossaryPacks.first?.id ?? GlossaryPack.defaultPack.id
        }
        if var p = activeProject, p.selectedGlossaryPackId == id {
            p.selectedGlossaryPackId = GlossaryPack.allPacksId
            activeProject = p
            guard persistActiveProject() else { return }
        }
        showToast("已删除词库「\(pack.name)」（含 \(entriesInPack.count) 条术语）")
    }

    @discardableResult
    func importGlossaryFile(url: URL, intoPackId packId: String) -> Int {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            showToast("读取词库文件失败，请确认使用 UTF-8 编码")
            return 0
        }
        return importGlossaryText(text, filename: url.lastPathComponent, intoPackId: packId)
    }

    @discardableResult
    func importGlossaryText(_ text: String, filename: String = "paste.txt", intoPackId packId: String) -> Int {
        let parsed = GlossaryPackCodec.importEntries(fromText: text, filename: filename, packId: packId)
        guard !parsed.isEmpty else {
            showToast("未识别到可导入的术语行（支持 CSV / TSV / TXT / JSON）")
            return 0
        }
        let existingInPack = glossary.filter { $0.packId == packId }
        var existingByLower: [String: GlossaryEntry] = [:]
        for item in existingInPack {
            existingByLower[item.sourceTerm.lowercased()] = item
        }
        var addedOrUpdated = 0
        for item in parsed {
            var toSave = item
            if let old = existingByLower[item.sourceTerm.lowercased()] {
                toSave.id = old.id
            }
            try? store.saveGlossaryEntry(toSave)
            addedOrUpdated += 1
        }
        glossary = store.loadGlossaryEntries()
        broadcastSync(.bilineGlossaryChanged)
        let packName = glossaryPackName(for: packId)
        log(.success, tag: "GLOSSARY", "已向词库「\(packName)」导入/更新 \(addedOrUpdated) 条术语（来源：\(filename)）。")
        showToast("已导入 \(addedOrUpdated) 条术语到「\(packName)」")
        return addedOrUpdated
    }

    /// Imports glossary lines directly from a local Subtitle Edit `Settings.json` file.
    @discardableResult
    func importFromSubtitleEdit(url: URL? = nil, intoPackId packId: String) -> Int {
        guard let targetURL = url ?? DefaultGlossaries.defaultSubtitleEditSettingsURL() else {
            showToast("未在本机默认位置检测到 Subtitle Edit Settings.json，请手动选择文件")
            return 0
        }
        do {
            let parsed = try DefaultGlossaries.parseSubtitleEditSettingsJSON(at: targetURL, targetPackId: packId)
            guard !parsed.isEmpty else {
                showToast("Subtitle Edit 配置中未检测到术语条目")
                return 0
            }
            var existingByLower: [String: GlossaryEntry] = [:]
            for item in glossary {
                existingByLower[item.sourceTerm.lowercased()] = item
            }
            var added = 0
            var updated = 0
            for var item in parsed {
                if let old = existingByLower[item.sourceTerm.lowercased()] {
                    item.id = old.id
                    item.packId = old.packId
                    updated += 1
                } else {
                    added += 1
                }
                try? store.saveGlossaryEntry(item)
            }
            glossary = store.loadGlossaryEntries()
            broadcastSync(.bilineGlossaryChanged)
            log(.success, tag: "GLOSSARY", "已从 Subtitle Edit 导入术语：新增 \(added) 条，更新 \(updated) 条（总计 \(glossary.count) 条）。")
            showToast("Subtitle Edit 导入完成：新增 \(added) 条，更新 \(updated) 条")
            return added + updated
        } catch {
            showToast("读取 Subtitle Edit 词库失败：\(error.localizedDescription)")
            return 0
        }
    }

    /// Merges the built-in open-source sanitized starter packs (AI video, cinematography, DaVinci) without overwriting user entries.
    @discardableResult
    func restorePublicStarterGlossaries() -> Int {
        for pack in DefaultGlossaries.publicStarterPacks {
            if !glossaryPacks.contains(where: { $0.id == pack.id }) {
                try? store.saveGlossaryPack(pack)
            }
        }
        let existingKeys = Set(glossary.map { $0.sourceTerm.lowercased() })
        var inserted = 0
        for entry in DefaultGlossaries.publicStarterEntries where !existingKeys.contains(entry.sourceTerm.lowercased()) {
            try? store.saveGlossaryEntry(entry)
            inserted += 1
        }
        glossaryPacks = store.loadGlossaryPacks()
        glossary = store.loadGlossaryEntries()
        broadcastSync(.bilineGlossaryChanged)
        showToast(inserted > 0 ? "已补充 \(inserted) 条开源基础术语（保留你原有词条不动）" : "开源基础术语已全部存在，无需重复补充")
        return inserted
    }

    /// Exports the sanitized, zero-PII open-source starter glossary suitable for publishing on GitHub.
    func exportPublicSanitizedGlossary(to url: URL, format: String) -> Bool {
        let pack = GlossaryPack(
            id: "biline_public_starter",
            name: "Biline 开源基础术语词库（脱敏公开版）",
            notes: "涵盖 AI 视频、镜头与后期常用词。",
            isBuiltIn: true
        )
        let entries = DefaultGlossaries.publicStarterEntries
        let content = format.lowercased() == "json"
            ? GlossaryPackCodec.exportJSON(pack: pack, entries: entries)
            : GlossaryPackCodec.exportCSV(entries: entries)
        do {
            try content.write(to: url, atomically: true, encoding: .utf8)
            NSWorkspace.shared.activateFileViewerSelecting([url])
            showToast("已导出 GitHub 脱敏基础词库（\(entries.count) 条）：\(url.lastPathComponent)")
            return true
        } catch {
            showToast("导出公开词库失败：\(error.localizedDescription)")
            return false
        }
    }

    func exportGlossaryPack(packId: String, to url: URL, format: String) -> Bool {
        let pack = glossaryPacks.first(where: { $0.id == packId }) ?? GlossaryPack.defaultPack
        let entries = glossaryEntries(forPackId: packId)
        let content = format.lowercased() == "json"
            ? GlossaryPackCodec.exportJSON(pack: pack, entries: entries)
            : GlossaryPackCodec.exportCSV(entries: entries)
        do {
            try content.write(to: url, atomically: true, encoding: .utf8)
            NSWorkspace.shared.activateFileViewerSelecting([url])
            showToast("已导出词库（\(entries.count) 条）：\(url.lastPathComponent)")
            return true
        } catch {
            showToast("导出词库失败：\(error.localizedDescription)")
            return false
        }
    }

    func addOrUpdateGlossary(_ entry: GlossaryEntry) {
        try? store.saveGlossaryEntry(entry)
        glossary = store.loadGlossaryEntries()
        broadcastSync(.bilineGlossaryChanged)
        let affectedIds = Set(SegmentationAndQC.findCuesAffectedByGlossary(cues: cues, term: entry.sourceTerm, caseSensitive: entry.caseSensitive))
        if !affectedIds.isEmpty {
            for i in cues.indices where affectedIds.contains(cues[i].id) {
                cues[i].flags.insert(.glossaryAffected)
            }
            persistActiveProject()
            log(.warning, tag: "GLOSSARY", "术语「\(entry.sourceTerm) → \(entry.targetTerm)」影响当前片 \(affectedIds.count) 句。")
            showToast("术语已保存：标出 \(affectedIds.count) 句受影响字幕")
        } else {
            showToast("术语「\(entry.sourceTerm)」已保存")
        }
    }

    func deleteGlossary(_ entry: GlossaryEntry) {
        try? store.deleteGlossaryEntry(id: entry.id)
        glossary = store.loadGlossaryEntries()
        broadcastSync(.bilineGlossaryChanged)
    }

    func retranslateGlossaryAffectedCues() {
        let indices = cues.indices.filter { cues[$0].flags.contains(.glossaryAffected) }
        guard !indices.isEmpty else {
            showToast("当前没有待更新的术语命中句")
            return
        }
        requestTranslationWithCostGate(indices: indices, forceBypassCache: true, title: "仅重译受术语影响的 \(indices.count) 句")
    }

    // MARK: Live API Model Auto-Discovery ($0.00 Read-Only)

    func availableTranslationModels(for provider: TranslationProvider) -> [DiscoveredModel] {
        let discovered = (provider == .openAI ? settings.discoveredOpenAIModels : settings.discoveredGeminiModels)
            .filter(\.supportsTranslation)
        var list: [DiscoveredModel]
        if !discovered.isEmpty {
            list = discovered
        } else {
            list = ModelPricing.catalog2026
                .filter { $0.provider == provider }
                .map { DiscoveredModel(id: $0.modelId, displayName: $0.displayName, provider: provider, supportsTranslation: true, supportsAudioTranscription: provider == .gemini) }
        }
        let requiredIds = [
            provider == .openAI ? settings.defaultOpenAIModel : settings.defaultGeminiModel,
            activeProject?.activeProvider == provider ? (activeProject?.activeModelId ?? "") : "",
        ].filter { !$0.isEmpty }
        for reqId in requiredIds where !list.contains(where: { $0.id == reqId }) {
            let label = ModelPricing.catalog2026.first(where: { $0.provider == provider && $0.modelId == reqId })?.displayName ?? reqId
            list.insert(DiscoveredModel(id: reqId, displayName: label, provider: provider, supportsTranslation: true, supportsAudioTranscription: provider == .gemini), at: 0)
        }
        return list
    }

    func availableEditorialModels(for provider: TranslationProvider) -> [DiscoveredModel] {
        var list = availableTranslationModels(for: provider)
        let savedId = (provider == .openAI) ? settings.editorialOpenAIModel : settings.editorialGeminiModel
        if !savedId.isEmpty && !list.contains(where: { $0.id == savedId }) {
            let label = ModelPricing.catalog2026.first(where: { $0.provider == provider && $0.modelId == savedId })?.displayName ?? savedId
            list.insert(DiscoveredModel(id: savedId, displayName: label, provider: provider, supportsTranslation: true, supportsAudioTranscription: provider == .gemini), at: 0)
        }
        let recId = ModelDiscoveryService.recommendedEditorialModel(for: provider, from: list)
        return list.map { m in
            var copy = m
            let isEdRec = (m.id == recId)
            copy.isRecommended = isEdRec
            if isEdRec {
                copy.displayName = cleanModelDisplayName(copy.displayName, badge: "推荐审校")
                copy.tierNote = "结合上下文翻译和审校。"
            } else {
                copy.displayName = cleanModelDisplayName(copy.displayName)
            }
            return copy
        }
    }

    func availableASRModels(for engine: TranscriptionEngine) -> [DiscoveredModel] {
        switch engine {
        case .geminiAPI:
            let discovered = settings.discoveredGeminiModels.filter(\.supportsAudioTranscription)
            var list: [DiscoveredModel] = !discovered.isEmpty
                ? discovered
                : ModelPricing.catalog2026
                    .filter { $0.provider == .gemini }
                    .map { DiscoveredModel(id: $0.modelId, displayName: $0.displayName, provider: .gemini, supportsTranslation: true, supportsAudioTranscription: true) }
            let cur = settings.geminiASRModel
            if !cur.isEmpty && !list.contains(where: { $0.id == cur }) {
                list.insert(DiscoveredModel(id: cur, displayName: cur, provider: .gemini, supportsTranslation: true, supportsAudioTranscription: true), at: 0)
            }
            return list
        case .openAIWhisper:
            let discovered = settings.discoveredOpenAIModels.filter(\.supportsAudioTranscription)
            var list = discovered.map { m -> DiscoveredModel in
                var copy = m
                let low = m.id.lowercased()
                if low == "gpt-transcribe" {
                    copy.displayName = "gpt-transcribe · 最新高准确（自动对轴）"
                    copy.tierNote = "缺少时间戳时，本机免费对轴。"
                } else if low == "whisper-1" {
                    copy.displayName = "whisper-1 · 词级时间戳（片头先试听）"
                    copy.tierNote = "逐词对轴，片头先试听再补转。"
                } else if low == "gpt-4o-transcribe" {
                    copy.displayName = "gpt-4o-transcribe · 多语种（自动对轴）"
                    copy.tierNote = "按停顿分段，本机对轴。"
                } else if low == "gpt-4o-mini-transcribe" {
                    copy.displayName = "gpt-4o-mini-transcribe · 轻量省钱（自动对轴）"
                    copy.tierNote = "按停顿分段，本机对轴。"
                }
                return copy
            }
            if !list.contains(where: { $0.id == "whisper-1" }) {
                list.insert(DiscoveredModel(id: "whisper-1", displayName: "whisper-1 · 词级时间戳（片头先试听）", provider: .openAI, supportsTranslation: false, supportsAudioTranscription: true, isRecommended: true, tierNote: "逐词对轴，片头先试听再补转。"), at: 0)
            }
            let cur = settings.openAIASRModel
            if !cur.isEmpty && !list.contains(where: { $0.id == cur }) {
                list.insert(DiscoveredModel(id: cur, displayName: cur, provider: .openAI, supportsTranslation: false, supportsAudioTranscription: true), at: 0)
            }
            return list
        case .localWhisper, .localAppleSpeech:
            return []
        }
    }

    func autoDiscoverModelsIfNeeded() async {
        let openAIHasLegacyCache = !settings.discoveredOpenAIModels.contains(where: { $0.isRecommended })
            || settings.discoveredOpenAIModels.contains(where: { $0.id.lowercased().contains("healthcare") })
        let geminiHasImageJunk = settings.discoveredGeminiModels.contains(where: { $0.id.lowercased().contains("nano-banana") })
            || !settings.discoveredGeminiModels.contains(where: { $0.isRecommended })
        let staleOver6h = settings.modelsLastSyncedAt.map { Date().timeIntervalSince($0) > 21_600 } ?? true

        let needOpenAI = keyStore.hasKey(for: .openAI) && (settings.discoveredOpenAIModels.isEmpty || openAIHasLegacyCache || staleOver6h)
        let needGemini = keyStore.hasKey(for: .gemini) && (settings.discoveredGeminiModels.isEmpty || geminiHasImageJunk || staleOver6h)
        guard needOpenAI || needGemini else { return }
        await refreshAvailableModels(for: nil, silent: true)
    }

    func applyRecommendedLatestModels(silent: Bool = false) {
        var changed: [String] = []
        if let recOA = ModelDiscoveryService.recommendedTranslationModel(for: .openAI, from: settings.discoveredOpenAIModels) {
            settings.defaultOpenAIModel = recOA
            changed.append("OpenAI 翻译: \(recOA)")
        }
        if let recGem = ModelDiscoveryService.recommendedTranslationModel(for: .gemini, from: settings.discoveredGeminiModels) {
            settings.defaultGeminiModel = recGem
            changed.append("Gemini 翻译: \(recGem)")
        }
        if let recOAEd = ModelDiscoveryService.recommendedEditorialModel(for: .openAI, from: settings.discoveredOpenAIModels) {
            settings.editorialOpenAIModel = recOAEd
            changed.append("OpenAI 审校: \(recOAEd)")
        }
        if let recGemEd = ModelDiscoveryService.recommendedEditorialModel(for: .gemini, from: settings.discoveredGeminiModels) {
            settings.editorialGeminiModel = recGemEd
            changed.append("Gemini 审校: \(recGemEd)")
        }
        if let recGemASR = ModelDiscoveryService.recommendedASRModel(for: .geminiAPI, from: settings.discoveredGeminiModels) {
            settings.geminiASRModel = recGemASR
            changed.append("Gemini 转写: \(recGemASR)")
        }
        if let recOAASR = ModelDiscoveryService.recommendedASRModel(for: .openAIWhisper, from: settings.discoveredOpenAIModels) {
            settings.openAIASRModel = recOAASR
            changed.append("OpenAI 转写: \(recOAASR)")
        }
        try? store.saveSettings(settings)
        if var p = activeProject {
            p.activeModelId = (p.activeProvider == .openAI) ? settings.defaultOpenAIModel : settings.defaultGeminiModel
            activeProject = p
            guard persistActiveProject() else { return }
        }
        if !silent {
            showToast(changed.isEmpty ? "请先刷新可用模型" : "已一键切换至最新推荐模型组合")
        }
    }

    func refreshAvailableModels(for provider: TranslationProvider? = nil, silent: Bool = false) async {
        let targets: [TranslationProvider] = provider.map { [$0] } ?? [.openAI, .gemini]
        isDiscoveringModels = true
        defer { isDiscoveringModels = false }

        var summaryParts: [String] = []
        var errors: [String] = []
        let legacyOpenAIDefaults: Set<String> = ["gpt-5.4-mini", "gpt-5.4", "gpt-4.1-mini", "gpt-4o-mini", "gpt-4o"]
        let legacyGeminiDefaults: Set<String> = ["gemini-2.5-flash", "gemini-2.5-flash-lite", "gemini-3.8-flash"]

        for p in targets {
            guard let key = keyStore.loadKey(for: p), !key.isEmpty else { continue }
            do {
                let fetched = try await ModelDiscoveryService.fetchAvailableModels(
                    provider: p,
                    apiKey: key,
                    openAIBaseURL: settings.openAIBaseURL
                )
                if p == .openAI {
                    settings.discoveredOpenAIModels = fetched
                    let chatModels = fetched.filter(\.supportsTranslation)
                    if let recChat = ModelDiscoveryService.recommendedTranslationModel(for: .openAI, from: fetched),
                       (!chatModels.contains(where: { $0.id == settings.defaultOpenAIModel }) || legacyOpenAIDefaults.contains(settings.defaultOpenAIModel)) {
                        settings.defaultOpenAIModel = recChat
                    }
                    if let recEd = ModelDiscoveryService.recommendedEditorialModel(for: .openAI, from: fetched),
                       (!chatModels.contains(where: { $0.id == settings.editorialOpenAIModel }) || legacyOpenAIDefaults.contains(settings.editorialOpenAIModel)) {
                        settings.editorialOpenAIModel = recEd
                    }
                    if let recASR = ModelDiscoveryService.recommendedASRModel(for: .openAIWhisper, from: fetched),
                       !fetched.contains(where: { $0.id == settings.openAIASRModel && $0.supportsAudioTranscription }) {
                        settings.openAIASRModel = recASR
                    }
                    if var proj = activeProject, proj.activeProvider == .openAI, legacyOpenAIDefaults.contains(proj.activeModelId) {
                        proj.activeModelId = settings.defaultOpenAIModel
                        activeProject = proj
                        persistActiveProject()
                    }
                    summaryParts.append("OpenAI \(chatModels.count) 译 / \(fetched.filter(\.supportsAudioTranscription).count) 听")
                } else {
                    settings.discoveredGeminiModels = fetched
                    let gemChat = fetched.filter(\.supportsTranslation)
                    if let recGem = ModelDiscoveryService.recommendedTranslationModel(for: .gemini, from: fetched),
                       (!gemChat.contains(where: { $0.id == settings.defaultGeminiModel }) || legacyGeminiDefaults.contains(settings.defaultGeminiModel)) {
                        settings.defaultGeminiModel = recGem
                    }
                    if let recGemEd = ModelDiscoveryService.recommendedEditorialModel(for: .gemini, from: fetched),
                       (!gemChat.contains(where: { $0.id == settings.editorialGeminiModel }) || legacyGeminiDefaults.contains(settings.editorialGeminiModel)) {
                        settings.editorialGeminiModel = recGemEd
                    }
                    let gemASR = fetched.filter(\.supportsAudioTranscription)
                    if let recASR = ModelDiscoveryService.recommendedASRModel(for: .geminiAPI, from: fetched),
                       !gemASR.contains(where: { $0.id == settings.geminiASRModel }) {
                        settings.geminiASRModel = recASR
                    }
                    if var proj = activeProject, proj.activeProvider == .gemini, legacyGeminiDefaults.contains(proj.activeModelId) {
                        proj.activeModelId = settings.defaultGeminiModel
                        activeProject = proj
                        persistActiveProject()
                    }
                    summaryParts.append("Gemini \(gemChat.count) 译 / \(gemASR.count) 听")
                }
            } catch {
                errors.append("\(p.displayName)：\(error.localizedDescription)")
            }
        }

        if !summaryParts.isEmpty {
            settings.modelsLastSyncedAt = Date()
            try? store.saveSettings(settings)
            let msg = "已自动识别模型：" + summaryParts.joined(separator: " · ")
            modelDiscoveryStatus = msg
            log(.success, tag: "MODELS", msg + "（$0.00 只读查询）")
            if !silent { showToast(msg) }
        } else if !errors.isEmpty {
            let errText = errors.joined(separator: "；")
            modelDiscoveryStatus = errText
            log(.warning, tag: "MODELS", errText)
            if !silent { showToast(errText) }
        } else if !silent {
            modelDiscoveryStatus = "请先在设置中保存 OpenAI 或 Gemini API Key"
            showToast("请先保存 OpenAI 或 Gemini API Key")
        }
    }

    // MARK: Style Undo / One-Click Revert, Presets & Export / Hardware Burn-in

    private func resetStyleHistory(for project: BilineProject?) {
        styleHistoryProjectId = project?.id
        styleSessionBaseline = project?.customStyle
        styleUndoStack.removeAll()
        styleRedoStack.removeAll()
        lastColorWheelPushAt = nil
    }

    private func ensureStyleHistoryContext(for project: BilineProject) {
        if styleHistoryProjectId != project.id {
            resetStyleHistory(for: project)
        } else if styleSessionBaseline == nil {
            styleSessionBaseline = project.customStyle
        }
    }

    private func pushStyleUndoSnapshot(_ snapshot: SubtitleStylePreset) {
        if let last = styleUndoStack.last, last.hasSameVisualStyle(as: snapshot) {
            return
        }
        styleUndoStack.append(snapshot)
        if styleUndoStack.count > 40 {
            styleUndoStack.removeFirst(styleUndoStack.count - 40)
        }
        styleRedoStack.removeAll()
    }

    var canUndoStyle: Bool { !styleUndoStack.isEmpty }
    var canRedoStyle: Bool { !styleRedoStack.isEmpty }

    var activeMatchedPreset: SubtitleStylePreset? {
        guard let project = activeProject else { return nil }
        return stylePresets.first { $0.id == project.stylePresetId }
    }

    var isStyleModifiedFromPreset: Bool {
        guard let project = activeProject, let matched = activeMatchedPreset else { return false }
        return !project.customStyle.hasSameVisualStyle(as: matched)
    }

    var isStyleModifiedFromBaseline: Bool {
        guard let project = activeProject, let baseline = styleSessionBaseline else { return false }
        return !project.customStyle.hasSameVisualStyle(as: baseline)
    }

    var canQuickRevertStyle: Bool {
        isStyleModifiedFromBaseline || isStyleModifiedFromPreset
    }

    /// Sliders publish the new style on every sample. Full-project QC, SQLite,
    /// undo snapshot and cross-window notification run only when the drag ends.
    func beginStyleAdjustment() {
        guard let project = activeProject, adjustingStyle == nil else { return }
        ensureStyleHistoryContext(for: project)
        adjustingStyle = (project.id, project.customStyle)
    }

    func editStyle(for id: UUID, _ change: (inout SubtitleStylePreset) -> Void) {
        guard var project = activeProject, project.id == id else { return }
        ensureStyleHistoryContext(for: project)
        let previous = project.customStyle
        change(&project.customStyle)
        guard previous != project.customStyle else { return }
        if adjustingStyle?.project != id {
            // Coalesce rapid continuous ColorPicker drags while keeping every deliberate click undoable
            let isColorOnlyChange = (previous.chineseTop.colorHex != project.customStyle.chineseTop.colorHex
                                     || previous.originalBottom.colorHex != project.customStyle.originalBottom.colorHex)
            let now = Date()
            if isColorOnlyChange, let lastAt = lastColorWheelPushAt, now.timeIntervalSince(lastAt) < 0.45 {
                lastColorWheelPushAt = now
            } else {
                pushStyleUndoSnapshot(previous)
                lastColorWheelPushAt = isColorOnlyChange ? now : nil
            }
        }
        activeProject = project
        if adjustingStyle?.project != id { persistActiveProject() }
    }

    func finishStyleAdjustment() {
        guard let session = adjustingStyle else { return }
        adjustingStyle = nil
        guard let project = activeProject, project.id == session.project,
              project.customStyle != session.initial else { return }
        ensureStyleHistoryContext(for: project)
        pushStyleUndoSnapshot(session.initial)
        persistActiveProject()
    }

    func undoStyleChange() {
        finishStyleAdjustment()
        guard var project = activeProject, let previous = styleUndoStack.popLast() else { return }
        styleRedoStack.append(project.customStyle)
        project.customStyle = previous
        if stylePresets.contains(where: { $0.id == previous.id }) {
            project.stylePresetId = previous.id
        }
        activeProject = project
        showSafeZone = previous.isVerticalSafeZone || project.height > project.width
        persistActiveProject()
        showToast("已撤回上一步样式调整")
    }

    func redoStyleChange() {
        finishStyleAdjustment()
        guard var project = activeProject, let next = styleRedoStack.popLast() else { return }
        styleUndoStack.append(project.customStyle)
        project.customStyle = next
        if stylePresets.contains(where: { $0.id == next.id }) {
            project.stylePresetId = next.id
        }
        activeProject = project
        showSafeZone = next.isVerticalSafeZone || project.height > project.width
        persistActiveProject()
        showToast("已恢复刚撤回的样式")
    }

    func resetStyleToSessionBaseline() {
        finishStyleAdjustment()
        guard var project = activeProject, let baseline = styleSessionBaseline else { return }
        guard !project.customStyle.hasSameVisualStyle(as: baseline) else {
            showToast("当前已经是修改前的样式")
            return
        }
        pushStyleUndoSnapshot(project.customStyle)
        project.customStyle = baseline
        if stylePresets.contains(where: { $0.id == baseline.id }) {
            project.stylePresetId = baseline.id
        }
        activeProject = project
        showSafeZone = baseline.isVerticalSafeZone || project.height > project.width
        persistActiveProject()
        showToast("已还原初始样式，可撤销。")
    }

    func resetStyleToSelectedPreset() {
        finishStyleAdjustment()
        guard var project = activeProject else { return }
        let target = activeMatchedPreset ?? .warmAmberDefault
        guard !project.customStyle.hasSameVisualStyle(as: target) else {
            showToast("当前已经是预设「\(target.name)」的默认参数")
            return
        }
        pushStyleUndoSnapshot(project.customStyle)
        project.stylePresetId = target.id
        project.customStyle = target
        activeProject = project
        showSafeZone = target.isVerticalSafeZone || project.height > project.width
        persistActiveProject()
        showToast("已恢复预设「\(target.name)」默认参数")
    }

    func quickRevertStyle() {
        if isStyleModifiedFromBaseline {
            resetStyleToSessionBaseline()
        } else if isStyleModifiedFromPreset {
            resetStyleToSelectedPreset()
        }
    }

    func applyStylePreset(_ preset: SubtitleStylePreset) {
        finishStyleAdjustment()
        guard var project = activeProject else { return }
        ensureStyleHistoryContext(for: project)
        if !project.customStyle.hasSameVisualStyle(as: preset) {
            pushStyleUndoSnapshot(project.customStyle)
        }
        project.stylePresetId = preset.id
        project.customStyle = preset
        activeProject = project
        showSafeZone = preset.isVerticalSafeZone || project.height > project.width
        persistActiveProject()
        showToast("已应用预设：\(preset.name)")
    }

    func nextSuggestedPresetName() -> String {
        let existing = Set(stylePresets.map(\.name))
        for i in 1...99 {
            let candidate = "我的样式 \(i)"
            if !existing.contains(candidate) { return candidate }
        }
        return "我的自定义样式"
    }

    @discardableResult
    func saveCurrentStyleAsPreset(name: String) -> Bool {
        finishStyleAdjustment()
        guard var project = activeProject else { return false }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            showToast("请先输入预设名称")
            return false
        }
        var copy = project.customStyle
        copy.id = "custom_\(UUID().uuidString.prefix(8))"
        copy.name = trimmed
        copy.isBuiltIn = false
        do {
            try store.saveStylePreset(copy)
        } catch {
            showToast("保存预设失败：\(error.localizedDescription)")
            return false
        }
        stylePresets = SubtitleStylePreset.mergingStoredOverrides(store.loadCustomStylePresets())
        project.stylePresetId = copy.id
        project.customStyle = copy
        styleSessionBaseline = copy
        activeProject = project
        persistActiveProject()
        broadcastSync(.bilineStylePresetsChanged)
        showToast("已保存自建预设「\(trimmed)」（所有工程通用）")
        return true
    }

    func isBuiltInPresetCustomized(_ preset: SubtitleStylePreset) -> Bool {
        guard preset.isBuiltIn,
              let factory = SubtitleStylePreset.builtInPresets.first(where: { $0.id == preset.id }) else {
            return false
        }
        return !preset.hasSameVisualStyle(as: factory)
    }

    @discardableResult
    func updateActiveStylePreset() -> Bool {
        guard let matched = activeMatchedPreset else { return false }
        return overwriteStylePreset(matched)
    }

    @discardableResult
    func overwriteStylePreset(_ preset: SubtitleStylePreset) -> Bool {
        finishStyleAdjustment()
        guard var project = activeProject else { return false }
        var copy = project.customStyle
        copy.id = preset.id
        copy.name = preset.name
        copy.isBuiltIn = preset.isBuiltIn
        do {
            try store.saveStylePreset(copy)
        } catch {
            showToast("更新预设失败：\(error.localizedDescription)")
            return false
        }
        stylePresets = SubtitleStylePreset.mergingStoredOverrides(store.loadCustomStylePresets())
        project.stylePresetId = copy.id
        project.customStyle = copy
        styleSessionBaseline = copy
        activeProject = project
        persistActiveProject()
        broadcastSync(.bilineStylePresetsChanged)
        showToast("已更新预设「\(preset.name)」（之后所有工程均按新版生效）")
        return true
    }

    func resetBuiltInPresetToFactory(_ preset: SubtitleStylePreset) {
        guard preset.isBuiltIn,
              let factory = SubtitleStylePreset.builtInPresets.first(where: { $0.id == preset.id }) else {
            return
        }
        try? store.deleteStylePreset(id: preset.id)
        stylePresets = SubtitleStylePreset.mergingStoredOverrides(store.loadCustomStylePresets())
        if var p = activeProject, p.stylePresetId == preset.id {
            pushStyleUndoSnapshot(p.customStyle)
            p.customStyle = factory
            styleSessionBaseline = factory
            activeProject = p
            showSafeZone = factory.isVerticalSafeZone || p.height > p.width
            persistActiveProject()
        }
        broadcastSync(.bilineStylePresetsChanged)
        showToast("已将预设「\(factory.name)」恢复为出厂默认参数")
    }

    func deleteCustomStylePreset(_ preset: SubtitleStylePreset) {
        guard !preset.isBuiltIn else {
            showToast("内置预设不可删除，如需还原请点「恢复出厂默认参数」")
            return
        }
        do {
            try store.deleteStylePreset(id: preset.id)
        } catch {
            showToast("删除预设失败：\(error.localizedDescription)")
            return
        }
        stylePresets = SubtitleStylePreset.mergingStoredOverrides(store.loadCustomStylePresets())
        if var p = activeProject, p.stylePresetId == preset.id {
            p.stylePresetId = SubtitleStylePreset.builtInPresets.first?.id ?? "preset_yt_warm_amber_16x9"
            activeProject = p
            persistActiveProject()
        }
        broadcastSync(.bilineStylePresetsChanged)
        showToast("已删除自建预设「\(preset.name)」")
    }

    var protectedSourceURLs: [URL] {
        guard let project = activeProject else { return [] }
        return [project.videoPath, project.sourceSubtitlePath].compactMap { path in
            path.map { URL(fileURLWithPath: $0) }
        }
    }

    struct PreparedSubtitleFile {
        let destination: ExportDestination
        let text: String
        let allowOverwrite: Bool
    }

    func prepareSubtitleDeliveries(
        to directory: URL,
        baseName: String? = nil,
        includeASS: Bool,
        includeSRT: Bool,
        includeVTT: Bool = false,
        includeTXT: Bool = false,
        includesVideo: Bool = false,
        mode: SubtitleExportMode,
        reviewedCues: [SubtitleCue]? = nil,
        allowOverwrite: Bool = false
    ) throws -> [PreparedSubtitleFile] {
        guard let project = activeProject else { return [] }
        let cues = reviewedCues ?? self.cues
        let rawBase = (baseName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? project.title
        let safeName = rawBase
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "-")
        let delivery = TaskLifecycleGuards.resolveDelivery(
            cues: cues, preset: project.customStyle, mode: mode, includesVideo: includesVideo, includeASS: includeASS,
            mediaDurationSeconds: project.durationSeconds, mediaFPS: project.fps, media: inspection
        )
        let formats = SubtitleCodec.OutputFormat.selected(ass: includeASS, srt: includeSRT, vtt: includeVTT, txt: includeTXT)
        return try formats.map { format in
            let url = directory.appendingPathComponent(format.fileName(base: safeName))
            let dest = try ExportDestination(url: url, protecting: protectedSourceURLs)
            if !allowOverwrite && FileManager.default.fileExists(atPath: url.path) {
                throw ExportDestination.ExportError.existingFileCollision(url.lastPathComponent)
            }
            let text = SubtitleCodec.serialize(format, delivery: delivery, project: project, media: inspection)
            return PreparedSubtitleFile(destination: dest, text: text, allowOverwrite: allowOverwrite)
        }
    }

    func commitPreparedSubtitles(_ files: [PreparedSubtitleFile], revealInFinder: Bool) throws -> [URL] {
        guard !files.isEmpty else { return [] }
        try TaskLifecycleGuards.verifyStagedSubtitleDeliverables(
            files.map { ($0.destination.url.pathExtension, $0.text) }
        )
        let targetParentDir = files[0].destination.url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: targetParentDir, withIntermediateDirectories: true)
        let stageDir = targetParentDir.appendingPathComponent(".biline-sub-stage-\(UUID().uuidString)", isDirectory: true)
        let backupDir = stageDir.appendingPathComponent("rollback", isDirectory: true)
        try FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.trashItem(at: stageDir, resultingItemURL: nil) }

        var stagedItems: [ExportDestination.StagedItem] = []
        for (idx, item) in files.enumerated() {
            let tmpURL = stageDir.appendingPathComponent("\(idx)_\(item.destination.url.lastPathComponent)")
            try Data(item.text.utf8).write(to: tmpURL, options: .atomic)
            let stagedStamp = try MediaStamp(tmpURL)
            stagedItems.append(ExportDestination.StagedItem(
                destination: item.destination,
                stagedURL: tmpURL,
                allowOverwrite: item.allowOverwrite,
                expectedStagedStamp: stagedStamp, expectedSubtitleText: item.text
            ))
        }

        let exported = try ExportDestination.publishStagedGroup(stagedItems, rollbackBackupDir: backupDir)
        if !exported.isEmpty {
            if revealInFinder {
                NSWorkspace.shared.activateFileViewerSelecting(exported)
            }
            log(.success, tag: "EXPORT", "已导出字幕文件：\(exported.map(\.lastPathComponent).joined(separator: ", "))")
            showToast("已导出 \(exported.map(\.lastPathComponent).joined(separator: "、"))")
        }
        return exported
    }

    func exportSubtitles(
        to directory: URL,
        baseName: String? = nil,
        includeASS: Bool,
        includeSRT: Bool,
        includeVTT: Bool = false,
        includeTXT: Bool = false,
        mode: SubtitleExportMode,
        reviewedCues: [SubtitleCue]? = nil,
        allowOverwrite: Bool = false,
        revealInFinder: Bool = true
    ) throws -> [URL] {
        let prepared = try prepareSubtitleDeliveries(
            to: directory,
            baseName: baseName,
            includeASS: includeASS,
            includeSRT: includeSRT,
            includeVTT: includeVTT,
            includeTXT: includeTXT,
            mode: mode,
            reviewedCues: reviewedCues,
            allowOverwrite: allowOverwrite
        )
        return try commitPreparedSubtitles(prepared, revealInFinder: revealInFinder)
    }

    func startBurnHardSubtitles(
        to outputURL: URL,
        mode: SubtitleExportMode,
        preset: BurnDeliveryPreset,
        options: BurnCustomOptions = BurnCustomOptions(),
        sdrConsent: SDRConsent? = nil,
        reviewedCues: [SubtitleCue]? = nil,
        companionSubtitles: [PreparedSubtitleFile] = [],
        requiresCompanionSubtitles: Bool = false,
        allowOverwrite: Bool = false,
        confirmedDestination: ExportDestination? = nil,
        persistDefaultCodec: Bool = false,
        trashOriginalAfterBurn: Bool = false,
        revealInFinder: Bool = true
    ) {
        guard let project = activeProject, let vPath = project.videoPath, FileManager.default.fileExists(atPath: vPath) else {
            showToast("请先关联原片再烧录。")
            return
        }
        // A second click must never cancel unrelated work. A replacement can
        // wait only for the exact burn whose cancellation is already in flight.
        var waitFor: UUID?
        if isBusy {
            guard let id = activeJobId, cancelledJobIds.contains(id), burnEncoder != nil else {
                showToast("当前任务仍在运行，请先暂停或等待完成。")
                return
            }
            waitFor = id
        }
        guard queuedBurn == nil, scheduledBurn == nil else {
            showToast("已有一项烧录等待启动，请勿重复提交。")
            return
        }
        if requiresCompanionSubtitles && companionSubtitles.isEmpty {
            let rejectedJob = TaskJob(
                projectId: project.id,
                projectTitle: project.title,
                kind: "burn",
                status: .cancelled,
                progress: 0,
                currentStage: .exportBurn,
                detailMessage: "组合导出缺少字幕文件，已取消",
                errorMessage: "组合导出（成片 + 字幕）至少需勾选一种字幕格式。"
            )
            upsertJob(rejectedJob)
            showToast("组合导出至少需选择一种字幕格式")
            return
        }
        // Capture BOTH destination identity and inspected source stamp synchronously at confirmation time so a racing
        // file appearing or source video replaced before async task start is intercepted (`P0-D`)!
        let capturedSourceStamp: MediaStamp? = inspection?.stamp ?? (try? MediaStamp(URL(fileURLWithPath: vPath)))
        let capturedVideoDest: ExportDestination
        do {
            capturedVideoDest = try confirmedDestination ?? ExportDestination(url: outputURL, protecting: protectedSourceURLs)
            if !allowOverwrite && capturedVideoDest.hasExistingFile {
                throw ExportDestination.ExportError.existingFileCollision(outputURL.lastPathComponent)
            }
        } catch {
            let rejectedJob = TaskJob(
                projectId: project.id,
                projectTitle: project.title,
                kind: "burn",
                status: .cancelled,
                progress: 0,
                currentStage: .exportBurn,
                detailMessage: "导出冲突已拦截",
                errorMessage: error.localizedDescription
            )
            upsertJob(rejectedJob)
            showToast(error.localizedDescription)
            return
        }
        if persistDefaultCodec && settings.defaultBurnCodec != preset.codec.rawValue {
            settings.defaultBurnCodec = preset.codec.rawValue
            try? store.saveSettings(settings)
            broadcastSync(.bilineSettingsChanged)
        }
        let boundProjectId = project.id
        let boundMediaPath = vPath
        let boundRevision = cueRevision
        let boundCues = reviewedCues ?? cues
        let archive = trashOriginalAfterBurn ? bilineTrashRoot : nil
        guard let capturedSourceStamp, let boundRevision else {
            showToast("未能确认当前原片或字幕版本，请重新预检。")
            return
        }
        let launch: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            let token = UUID()
            self.scheduledBurn = token
            self.runningTaskHandle = Task { @MainActor [weak self] in
                guard let self, self.scheduledBurn == token else { return }
                self.scheduledBurn = nil
                guard !Task.isCancelled else { return }
                await self.burnHardSubtitles(
                    to: outputURL,
                    mode: mode,
                    codec: preset.codec,
                    presetLabel: preset.title,
                    options: options,
                    sdrConsent: sdrConsent,
                    expectedSourceStamp: capturedSourceStamp,
                    reviewedCues: boundCues,
                    companionSubtitles: companionSubtitles,
                    allowOverwrite: allowOverwrite,
                    confirmedDestination: capturedVideoDest,
                    trashOriginalAfterBurn: trashOriginalAfterBurn,
                    revealInFinder: revealInFinder,
                    confirmedArchive: archive,
                    boundProjectId: boundProjectId,
                    boundMediaPath: boundMediaPath,
                    boundExpectedRevision: boundRevision
                )
            }
        }
        if let waitFor {
            queuedBurn = (waitFor, launch)
            showToast("正在结束上次烧录，清理完成后自动开始本次导出。")
        } else {
            launch()
        }
    }

    func burnHardSubtitles(
        to outputURL: URL,
        mode: SubtitleExportMode,
        codec: BurnCodec,
        presetLabel: String? = nil,
        options: BurnCustomOptions = BurnCustomOptions(),
        sdrConsent: SDRConsent? = nil,
        expectedSourceStamp: MediaStamp? = nil,
        reviewedCues: [SubtitleCue]? = nil,
        companionSubtitles: [PreparedSubtitleFile] = [],
        allowOverwrite: Bool = false,
        confirmedDestination: ExportDestination? = nil,
        trashOriginalAfterBurn: Bool = false,
        revealInFinder: Bool = true,
        confirmedArchive: URL? = nil,
        boundProjectId: UUID? = nil,
        boundMediaPath: String? = nil,
        boundExpectedRevision: Double? = nil
    ) async {
        guard !Task.isCancelled else { return }
        if let expectedId = boundProjectId {
            guard activeProject?.id == expectedId,
                  activeProject?.videoPath == boundMediaPath,
                  cueRevision == boundExpectedRevision,
                  saveProblem == nil, !isBusy else {
                showToast("等待期间工程或任务状态已变更，未启动烧录。请重新确认。")
                return
            }
        }
        guard let project = activeProject, let vPath = project.videoPath, FileManager.default.fileExists(atPath: vPath) else {
            showToast("请先关联原片再烧录。")
            return
        }
        let srcURL = URL(fileURLWithPath: vPath)
        guard let revision = boundExpectedRevision ?? cueRevision,
              let sourceStamp = expectedSourceStamp ?? (try? MediaStamp(srcURL)) else {
            showToast("无法确认当前工程或源片，请刷新后重试。")
            return
        }
        let effectiveProjectId = project.id
        let manuscript = cues
        let effectiveCues = reviewedCues ?? manuscript
        let effectiveStyle = project.customStyle
        let deliveryMedia = inspection
        let archive = trashOriginalAfterBurn ? (confirmedArchive ?? bilineTrashRoot) : nil
        let effectiveProtected = protectedSourceURLs
        let deliveryTag = presetLabel ?? codec.label
        let audioHint = options.normalizeAudioForNLE
            ? (codec == .prores422LT ? "48kHz 立体声 PCM · 达芬奇直进" : "48kHz 立体声 AAC · 达芬奇兼容")
            : "原音轨直通"

        var job = TaskJob(
            projectId: project.id,
            projectTitle: project.title,
            kind: "burn",
            status: .running,
            progress: 0.03,
            currentStage: .exportBurn,
            detailMessage: "\(deliveryTag) · \(audioHint)…"
        )
        let jobId = job.id
        cancelledJobIds.remove(jobId)
        guard beginJob(project.id, jobId: jobId) else { return }
        let encoder = BurnEncodingSession()
        burnEncoder = encoder
        defer {
            cancelledJobIds.remove(jobId)
            burnEncoder = nil
            let next = queuedBurn
            queuedBurn = nil
            endJob(project.id)
            if next?.owner == jobId { next?.start() }
        }
        upsertJob(job)
        setBusy(true, label: "Apple Silicon 硬件烧录中（\(deliveryTag)）…", progress: 0.03)
        liveTask = LiveTaskBanner(
            kind: .burn,
            phase: .running,
            title: "正在硬件烧录 · \(outputURL.lastPathComponent)",
            subtitle: "\(deliveryTag) · \(audioHint)（点击右侧可中止）",
            progress: 0.03,
            startedAt: Date()
        )

        var publishedMovePending = false
        let groupStageDir = outputURL.deletingLastPathComponent()
            .appendingPathComponent(".biline-group-\(UUID().uuidString)", isDirectory: true)
        defer {
            if FileManager.default.fileExists(atPath: groupStageDir.path) {
                try? FileManager.default.trashItem(at: groupStageDir, resultingItemURL: nil)
            }
        }

        do {
            try FileManager.default.createDirectory(at: groupStageDir, withIntermediateDirectories: true)
            let videoDest = try confirmedDestination ?? ExportDestination(url: outputURL, protecting: effectiveProtected)
            try videoDest.validateReadyForPublish(allowOverwrite: allowOverwrite)
            for sub in companionSubtitles {
                try sub.destination.validateReadyForPublish(allowOverwrite: sub.allowOverwrite)
            }

            let stagedVideoURL = groupStageDir.appendingPathComponent("video.\(codec.fileExtension)")
            final class BurnThrottleBox: @unchecked Sendable {
                var lastUIUpdate = Date.distantPast
                var lastJobPersist = Date.distantPast
            }
            let throttle = BurnThrottleBox()
            let res = try await SubtitleBurner.burnHardSubtitlesNative(
                sourceVideoURL: URL(fileURLWithPath: vPath),
                outputVideoURL: outputURL,
                cues: effectiveCues,
                preset: effectiveStyle,
                mode: mode,
                codec: codec,
                options: options,
                sdrConsent: sdrConsent,
                expectedSourceStamp: sourceStamp,
                allowOverwrite: allowOverwrite,
                preparedDestination: videoDest,
                deferPublishToStagingURL: stagedVideoURL,
                requireVisibleCues: true,
                encodingSession: encoder,
                onWaiting: { [weak self] in
                    Task { @MainActor [weak self] in
                        guard let self, self.activeJobId == jobId, self.activeProject?.id == effectiveProjectId,
                              !self.cancelledJobIds.contains(jobId) else { return }
                        self.busyLabel = BurnEncodingSession.waitNotice
                        self.liveTask?.subtitle = BurnEncodingSession.waitNotice
                    }
                },
                onProgress: nil,
                onMetrics: { [weak self] m in
                    let now = Date()
                    guard now.timeIntervalSince(throttle.lastUIUpdate) >= 0.45 || m.progress >= 0.99 else { return }
                    throttle.lastUIUpdate = now
                    let shouldPersistJob = now.timeIntervalSince(throttle.lastJobPersist) >= 2.0 || m.progress >= 0.99
                    if shouldPersistJob { throttle.lastJobPersist = now }
                    Task { @MainActor [weak self] in
                        guard let self, self.activeJobId == jobId, self.activeProject?.id == effectiveProjectId,
                              !self.cancelledJobIds.contains(jobId) else { return }
                        let pctText = String(format: "%.0f%%", m.progress * 100)
                        let fpsText = m.fps > 1 ? String(format: "%.0f fps", m.fps) : "加速预热中"
                        let etaPart = m.formattedETA.map { " · \($0)" } ?? ""
                        let msg = "\(deliveryTag) · \(pctText)（\(fpsText)\(etaPart)）"
                        self.busyProgress = m.progress
                        self.busyLabel = msg
                        if var banner = self.liveTask {
                            banner.progress = max(0.03, min(1.0, m.progress))
                            banner.completedCount = m.renderedFrames
                            banner.totalCount = m.totalFrames
                            banner.subtitle = msg
                            self.liveTask = banner
                        }
                        if shouldPersistJob, var j = self.jobs.first(where: { $0.id == jobId }) {
                            j.progress = m.progress
                            j.detailMessage = msg
                            self.upsertJob(j)
                        }
                    }
                }
            )

            // Final cancellation & ownership gate right after returning to @MainActor from background encoder (`F20`).
            try Task.checkCancellation()
            guard !cancelledJobIds.contains(jobId),
                  activeJobId == jobId,
                  activeProject?.id == effectiveProjectId else {
                throw CancellationError()
            }

            try TaskLifecycleGuards.verifyPreBurnOrPublishSnapshot(
                projectId: effectiveProjectId, expectedRevision: revision,
                expectedSourceURL: srcURL, expectedSourceStamp: sourceStamp, store: store
            )

            // Destinations are already confirmed. Their pre-review payloads may
            // predate a split or a track switch, so rebuild ASS as well as text.
            let delivery = TaskLifecycleGuards.resolveDelivery(
                cues: effectiveCues, preset: effectiveStyle, mode: mode, includesVideo: true,
                includeASS: companionSubtitles.contains { $0.destination.url.pathExtension.lowercased() == "ass" },
                mediaDurationSeconds: project.durationSeconds, mediaFPS: project.fps, media: deliveryMedia
            )
            let effectiveCompanions: [PreparedSubtitleFile] = try companionSubtitles.map { sub in
                let url = sub.destination.url
                guard let format = SubtitleCodec.OutputFormat(rawValue: url.pathExtension.lowercased()) else {
                    throw ExportDestination.ExportError.stagedArtifactChanged(url.lastPathComponent)
                }
                let text = SubtitleCodec.serialize(format, delivery: delivery, project: project, media: deliveryMedia)
                return PreparedSubtitleFile(destination: sub.destination, text: text, allowOverwrite: sub.allowOverwrite)
            }
            try TaskLifecycleGuards.verifyStagedSubtitleDeliverables(
                effectiveCompanions.map { ($0.destination.url.pathExtension, $0.text) }
            )

            // Capture staged video & subtitle MediaStamps, then re-verify actual on-disk staged artifacts (`F14`/`F15`/`F19`).
            guard let stagedVideoStamp = res.stagedStamp else {
                throw ExportDestination.ExportError.stagedArtifactChanged(outputURL.lastPathComponent)
            }
            var groupItems: [ExportDestination.StagedItem] = [
                ExportDestination.StagedItem(
                    destination: videoDest,
                    stagedURL: stagedVideoURL,
                    allowOverwrite: allowOverwrite,
                    expectedStagedStamp: stagedVideoStamp
                ),
            ]
            for (idx, sub) in effectiveCompanions.enumerated() {
                let subStageURL = groupStageDir.appendingPathComponent("sub_\(idx)_\(sub.destination.url.lastPathComponent)")
                try Data(sub.text.utf8).write(to: subStageURL, options: .atomic)
                let subStamp = try MediaStamp(subStageURL)
                groupItems.append(ExportDestination.StagedItem(
                    destination: sub.destination,
                    stagedURL: subStageURL,
                    allowOverwrite: sub.allowOverwrite,
                    expectedStagedStamp: subStamp, expectedSubtitleText: sub.text
                ))
            }
            try await TaskLifecycleGuards.verifyStagedDeliverablesOnDisk(groupItems, encodedVideo: res)

            // Re-check cancellation & ownership after async disk verification right before atomic publication (`F20`).
            try Task.checkCancellation()
            guard !cancelledJobIds.contains(jobId),
                  activeJobId == jobId,
                  activeProject?.id == effectiveProjectId else {
                throw CancellationError()
            }
            guard activeProject?.videoPath == vPath, activeProject?.customStyle == effectiveStyle,
                  cues == manuscript, cueRevision == revision else {
                throw SQLiteStore.ProjectWriteError.conflict
            }
            // Record a requested move in the publication transaction. A failure
            // after publication may resume verification, never another render.
            let deliveryStore = store
            let published = try TaskLifecycleGuards.publishVerifiedGroup(
                groupItems, rollbackBackupDir: groupStageDir.appendingPathComponent("rollback", isDirectory: true),
                projectId: effectiveProjectId, expectedRevision: revision,
                expectedSourceURL: srcURL, expectedSourceStamp: sourceStamp, store: store
            ) { files in
                if trashOriginalAfterBurn {
                    try deliveryStore.registerBatchDelivery(BatchDeliveryRecord(
                        id: jobId, origin: .workbench, projectId: effectiveProjectId, title: project.title,
                        expectedRevision: revision, sourceURL: srcURL, sourceStamp: sourceStamp,
                        requestsCleanup: true, costUSD: 0, deliveries: files
                    ))
                }
            }
            let replacedHint = trashOriginalAfterBurn ? " · 原片已入回收站" : ""
            let summary = String(format: "%.1fs · %@%@", res.elapsedSeconds, deliveryTag, replacedHint)
            let finalDeliveredURL: URL
            let saved: BilineProject
            if trashOriginalAfterBurn {
                publishedMovePending = true
                try Task.checkCancellation()
                guard !cancelledJobIds.contains(jobId), activeJobId == jobId else {
                    throw CancellationError()
                }
                guard let archive else { throw CocoaError(.fileNoSuchFile) }
                let moved = try store.moveBatchOriginal(id: jobId, bin: archive)
                guard let video = moved.deliveredVideoURL, moved.movedOriginal else {
                    throw MediaPreflightError.sourceChanged
                }
                finalDeliveredURL = video
                trashItems = store.loadTrashItems()
                broadcastSync(.bilineTrashChanged)
                _ = try store.finishBatchDelivery(id: jobId, summary: summary)
                publishedMovePending = false
                saved = try store.projectSnapshot(id: effectiveProjectId).project
            } else {
                finalDeliveredURL = res.outputURL
                saved = try store.commitPublishedExport(
                    projectId: effectiveProjectId, expectedCueRevision: revision,
                    expectedSourceURL: srcURL, expectedSourceStamp: sourceStamp,
                    deliveries: published, summary: summary
                )
            }

            if published.count > 1 {
                let names = published.dropFirst().map { $0.url.lastPathComponent }.joined(separator: ", ")
                log(.success, tag: "EXPORT", "已同步交付配套字幕：\(names)")
            }
            // Update only the two fields changed by a successful delivery. The
            // reviewed projection is never assigned to the manuscript or undo history.
            if activeProject?.id == effectiveProjectId {
                activeProject?.plan[.exportBurn] = saved.plan[.exportBurn]
                activeProject?.videoPath = saved.videoPath
                if trashOriginalAfterBurn { inspectSource() }
                if lastStoredProject?.id == saved.id {
                    lastStoredProject?.plan[.exportBurn] = saved.plan[.exportBurn]
                    lastStoredProject?.videoPath = saved.videoPath
                }
                projects = store.loadProjects()
                broadcastSync(.bilineProjectsChanged)
            }

            job.status = .completed
            job.progress = 1.0
            job.detailMessage = String(format: "成片已输出（%d 帧，%.1fs · %@%@）", res.frameCount, res.elapsedSeconds, res.audioStrategy, replacedHint)
            upsertJob(job)
            liveTask = LiveTaskBanner(
                kind: .burn,
                phase: .completed,
                title: "硬字幕成片烧录完成 · \(finalDeliveredURL.lastPathComponent)",
                subtitle: String(format: "%@ · %d 帧 · 用时 %.1f 秒（%@%@）", deliveryTag, res.frameCount, res.elapsedSeconds, res.audioStrategy, replacedHint),
                progress: 1.0,
                completedCount: res.frameCount,
                totalCount: res.frameCount
            )

            if revealInFinder {
                NSWorkspace.shared.activateFileViewerSelecting([finalDeliveredURL])
            }
            log(.success, tag: "BURN", "硬件烧录完成：\(finalDeliveredURL.lastPathComponent)（\(deliveryTag)，\(res.frameCount) 帧，\(String(format: "%.1f", res.elapsedSeconds))s，\(res.audioStrategy)\(replacedHint)）。")
        } catch where publishedMovePending {
            // Publication succeeded. Report what is on disk and leave a durable
            // recovery entry instead of claiming that no files have changed.
            job.status = .pausedResumable
            job.detailMessage = "成品已交付，待核对原片和工程关联"
            job.errorMessage = error.localizedDescription
            upsertJob(job)
            liveTask?.phase = .failed
            liveTask?.title = "成品已交付，请核对工程记录"
            liveTask?.errorReason = "\(error.localizedDescription) 请在“批量与记录”核对本次交付，无需再次烧录。"
            liveTask?.canResume = false
            trashItems = store.loadTrashItems()
            broadcastSync(.bilineProjectsChanged)
            broadcastSync(.bilineTrashChanged)
        } catch where error is CancellationError || Task.isCancelled || cancelledJobIds.contains(jobId) {
            // The burner owns its unique staging file. The destination may predate this job.
            job.status = .cancelled
            job.detailMessage = "用户已取消烧录（保留已有文件）"
            upsertJob(job)
            liveTask?.phase = .paused
            liveTask?.title = "硬字幕烧录已取消"
            liveTask?.subtitle = "原片和已有导出文件均未替换，可重新发起烧录。"
            liveTask?.canResume = false
            log(.info, tag: "BURN", "硬字幕烧录已由用户取消。")
        } catch {
            // NEVER restore the stale pre-burn `project` snapshot onto `activeProject` or persist it to SQLite (`F22`)!
            // Doing so would revert newer same-window inspector style edits, presets, or cue edits made during burning.
            job.status = .pausedResumable
            job.errorMessage = error.localizedDescription
            upsertJob(job)
            if !(error is SQLiteStore.ProjectWriteError),
               activeProject?.id == effectiveProjectId,
               cueRevision == revision {
                activeProject?.plan[.exportBurn] = .failed(message: error.localizedDescription, resumeFromChunk: nil)
            }
            liveTask?.phase = .failed
            liveTask?.title = "硬字幕烧录失败"
            liveTask?.errorReason = error.localizedDescription
            liveTask?.canResume = false
            log(.error, tag: "BURN", error.localizedDescription)
        }
    }

    // MARK: Settings, Diagnostics & Ledger Summaries

    func saveSettings(_ newSettings: AppSettings) {
        settings = newSettings
        try? store.saveSettings(newSettings)
        Self.applyAppearance(newSettings.appearanceMode)
        broadcastSync(.bilineSettingsChanged)
        Task { await refreshDiagnostics() }
    }

    func refreshDiagnostics() async {
        hasWhisperCLI = ShellRunner.locateBinary("whisper-cli", preferred: settings.whisperCLIPath) != nil
        discoveredWhisperModels = TranscriptionService.discoverWhisperModels(extraPath: settings.whisperModelPath)
        hasYtdlp = ShellRunner.locateBinary("yt-dlp", preferred: settings.ytdlpPath) != nil
        hasFFmpeg = ShellRunner.locateBinary("ffmpeg", preferred: settings.ffmpegPath) != nil
        ffmpegHasLibass = await SubtitleBurner.ffmpegSupportsLibass(ffmpegPath: settings.ffmpegPath)
    }

    var monthSpendUSD: Double {
        (try? store.monthSpendUSD()) ?? settings.monthlyBudgetLimitUSD
    }

    var heldMonthBudgetUSD: Double {
        (try? store.heldBudgetUSD()) ?? 0.0
    }

    var pendingBudgetReceipts: [PendingBudgetReceipt] {
        store.loadPendingBudgetReceipts()
    }

    func reconcilePendingBudgetReceipt(_ receipt: PendingBudgetReceipt, didCharge: Bool) {
        do {
            try store.reconcilePendingBudgetReceipt(
                id: receipt.id,
                verifiedCostUSD: didCharge ? receipt.reservedUSD : 0,
                projectTitle: projects.first(where: { $0.id == receipt.projectId })?.title ?? "待核回执核销"
            )
            usageRecords = store.loadUsageRecords()
            broadcastSync(.bilineJobsChanged)
            objectWillChange.send()
            showToast(didCharge ? "已按预留额度转入正式账单" : "已释放未扣费预留额度")
        } catch {
            showToast(error.localizedDescription)
        }
    }

    var totalSavedByCacheUSD: Double {
        usageRecords.reduce(0) { $0 + $1.savedUSD }
    }

    var totalLocalAudioSeconds: Double {
        usageRecords.reduce(0) { $0 + $1.localAudioSeconds }
    }

    func activeProjectSpendUSD() -> Double {
        guard let pid = activeProject?.id else { return 0 }
        return usageRecords.filter { $0.projectId == pid }.reduce(0) { $0 + $1.costUSD }
    }

    func activeProjectSavedUSD() -> Double {
        guard let pid = activeProject?.id else { return 0 }
        return usageRecords.filter { $0.projectId == pid }.reduce(0) { $0 + $1.savedUSD }
    }

    func exportRedactedDiagnosticsLog() -> String {
        logs.map { LogRedactor.redact("[\(PacificTime.fullTimestamp($0.createdAt))] [\($0.level.rawValue)] [\($0.tag)] \($0.message)") }
            .joined(separator: "\n")
    }

    // MARK: Helpers

    private func upsertJob(_ job: TaskJob) {
        try? store.saveJob(job)
        jobs = store.loadJobs()
        broadcastSync(.bilineJobsChanged)
    }

    func log(_ level: LogLevel, tag: String, _ message: String) {
        let entry = RunLogEntry(projectId: activeProject?.id, level: level, tag: tag, message: message)
        try? store.appendLog(entry)
        logs = store.loadLogs(limit: 150)
    }

    private func setBusy(_ flag: Bool, label: String = "", progress: Double = 0) {
        isBusy = flag
        busyLabel = label
        busyProgress = progress
    }

    func showToast(_ message: String) {
        toastMessage = message
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            if self?.toastMessage == message { self?.toastMessage = nil }
        }
    }

    private func projectWorkDir(for projectId: UUID) -> URL {
        if let existing = projectWorkDirIfExists(for: projectId) {
            return existing
        }
        let baseRoot: URL = {
            if settings.workspaceStorageMode == .alongsideSourceVideo,
               let proj = (activeProject?.id == projectId ? activeProject : projects.first(where: { $0.id == projectId })),
               let alongside = alongsideWorkRoot(for: proj) {
                return alongside
            }
            return workRoot
        }()
        let dir = baseRoot.appendingPathComponent(projectId.uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}
