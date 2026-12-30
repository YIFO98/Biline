import SwiftUI
import AppKit
import AVFoundation
import UniformTypeIdentifiers
import BilineCore

// MARK: - Clean Native AVPlayerLayer Surface (Zero Overlapping AVKit Control Bar!)

final class PlayerLayerHostView: NSView {
    let playerLayer = AVPlayerLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.fromHex("#121216").cgColor
        playerLayer.videoGravity = .resizeAspect
        layer?.addSublayer(playerLayer)
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        CATransaction.commit()
    }
}

struct CleanVideoLayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> PlayerLayerHostView {
        let view = PlayerLayerHostView()
        view.playerLayer.player = player
        return view
    }

    func updateNSView(_ nsView: PlayerLayerHostView, context: Context) {
        if nsView.playerLayer.player !== player {
            nsView.playerLayer.player = player
        }
    }
}

// MARK: - Shared CoreText subtitle overlay

struct LiveSubtitleOverlayView: View {
    let caption: StylePreviewImage?
    let showSafeZone: Bool
    let sideInset: CGFloat

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .bottom) {
                if showSafeZone {
                    let isVert = geo.size.height > geo.size.width
                    let insets = EdgeInsets(
                        top: geo.size.height * (isVert ? 0.12 : 0.06),
                        leading: geo.size.width * sideInset,
                        bottom: geo.size.height * (isVert ? 0.22 : 0.08),
                        trailing: geo.size.width * sideInset
                    )
                    ZStack(alignment: .topTrailing) {
                        RoundedRectangle(cornerRadius: 6)
                            .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
                            .foregroundColor(Color(hex: "#F6C95E").opacity(0.68))

                        Text(isVert ? "9:16 安全区 · 仅预览不烧录" : "16:9 安全区 · 仅预览不烧录")
                            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                            .foregroundColor(Color(hex: "#F6C95E").opacity(0.92))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.black.opacity(0.55))
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                            .padding(6)
                    }
                    .padding(insets)
                }

                if let caption { CaptionImageLayer(caption: caption) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }
        .allowsHitTesting(false)
    }
}

// MARK: - Main Unified All-in-One Studio Workspace

struct StudioWorkspaceView: View {
    @EnvironmentObject var state: AppState
    @ObservedObject private var batch = BatchPipelineStore.shared
    @StateObject private var preview = StylePreviewWindow()
    @State private var taskBannerCollapsed = false

    private var polishingBatchItem: BatchQueueItem? {
        guard let pid = batch.activePolishingItemId,
              let item = batch.items.first(where: { $0.id == pid }),
              item.projectId == state.activeProject?.id else { return nil }
        return item
    }

    private var canPreviewStyle: Bool {
        state.activeProject != nil && !state.showCinemaPreview
            && !state.showExportSheet && !state.showSettingsSheet && !state.showImportSheet
            && !state.showTranslateSheet && !state.showTranscribeSheet
            && !state.showGapRescueSheet && !state.showSmartMergeSheet
            && state.pendingCostGate == nil
    }

    var body: some View {
        GeometryReader { area in
            let layout = state.editLayout
            let inspector = state.showStyleInspector
            let size = layout.dimensions(in: area.size, inspector: inspector)
            let space = max(1, size.upper + size.lower)
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    if layout.indexVisible {
                        subtitleTablePane
                            .frame(width: layout.indexWidth, height: size.upper, alignment: .top)
                            .clipped()
                        EditDivider(vertical: true, value: layout.indexWidth,
                                    reset: EditLayout.defaultIndex) { width in
                            state.editLayout.resizeIndex(to: width)
                        }
                    }
                    EditMonitor(state: state, preview: preview, options: preview.options)
                        .frame(width: size.viewer, height: size.upper)
                    if inspector {
                        InlineStyleDrawer()
                            .frame(width: EditLayout.inspectorWidth, height: size.upper)
                            .overlay(alignment: .leading) { Divider().background(BilineTheme.border) }
                            .clipped()
                    }
                }
                .frame(width: area.size.width, height: size.upper, alignment: .leading)
                .clipped()

                EditDivider(vertical: false, value: size.upper,
                            reset: space * EditLayout.defaultFraction) { height in
                    state.editLayout.resizeStage(to: height / space)
                }

                WaveformTimelineView()
                    .background(StudioFocusRegion(focus: state.studioFocus))
                    .frame(width: area.size.width, height: size.lower)
                    .clipped()
            }
        }
        .background(BilineTheme.canvasBg)
        .safeAreaInset(edge: .top, spacing: 0) {
            if let item = polishingBatchItem, let proj = state.activeProject {
                HStack(spacing: 10) {
                    Image(systemName: "square.stack.3d.up")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(BilineTheme.warmGold)
                    Text("正在工作台精修批量视频「\(item.title)」· 可改字幕、重新对轴、重译或调样式（改动自动保存）")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundColor(BilineTheme.paperWhite)
                        .lineLimit(1)
                    Spacer()
                    Button {
                        batch.markPolishedInStudio(id: item.id, store: state.store)
                        batch.activePolishingItemId = nil
                        state.selectedRecordsTab = .batch
                        state.selectedSection = .records
                    } label: {
                        Label("返回批量队列", systemImage: "arrow.uturn.backward")
                            .font(.system(size: 12.5, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button("锁定独立样式并返回") {
                        batch.setCustomStyleOverride(for: item.id, preset: proj.customStyle)
                        batch.markPolishedInStudio(id: item.id, store: state.store)
                        batch.activePolishingItemId = nil
                        state.selectedRecordsTab = .batch
                        state.selectedSection = .records
                        state.showToast("已保存「\(item.title)」的微调与独立样式")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(BilineTheme.warmGoldDim)
                    .controlSize(.small)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(BilineTheme.warmGold.opacity(0.14))
                .overlay(alignment: .bottom) { Divider().background(BilineTheme.warmGold.opacity(0.4)) }
            }
        }
        .overlay(alignment: .top) {
            if let task = state.liveTask {
                floatingTaskProgressHUD(task)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: state.liveTask)
        .animation(.easeInOut(duration: 0.16), value: taskBannerCollapsed)
        .onChange(of: state.liveTask?.phase) { _, newPhase in
            if newPhase == .failed || newPhase == .completed || newPhase == .paused {
                taskBannerCollapsed = false
            }
        }
        .onChange(of: state.liveTask?.kind) { _, _ in
            taskBannerCollapsed = false
        }
        .onChange(of: state.showStyleInspector) { _, visible in
            if !visible { preview.close(); state.finishStyleAdjustment() }
        }
        .onChange(of: canPreviewStyle) { _, available in
            if !available { preview.close(); state.finishStyleAdjustment() }
        }
        .onChange(of: state.activeProject?.id) { _, _ in
            preview.options.sample = false
            preview.options.zoom = .picture
        }
        .onDisappear {
            preview.close()
            state.finishStyleAdjustment()
        }
    }

    // MARK: Zero-Compression Luminous Floating Task Progress HUD (Never Shrinks Video Stage!)

    private func floatingTaskProgressHUD(_ task: LiveTaskBanner) -> some View {
        let accent: Color = {
            switch task.phase {
            case .running: return BilineTheme.warmGold
            case .paused: return BilineTheme.warmGoldDim
            case .failed: return BilineTheme.red
            case .completed: return BilineTheme.green
            }
        }()
        let pct = max(0, min(1, task.progress))
        let pctInt = Int((pct * 100).rounded())

        return VStack(spacing: 0) {
            // Edge-to-edge luminous top progress line (unmistakable even when HUD is collapsed)
            if task.phase == .running || task.phase == .paused {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Rectangle()
                            .fill(accent.opacity(0.16))
                        Rectangle()
                            .fill(
                                LinearGradient(
                                    colors: [accent.opacity(0.85), accent],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                            )
                            .frame(width: max(8, geo.size.width * CGFloat(pct)))
                            .shadow(color: accent.opacity(0.55), radius: 4, y: 1)
                            .animation(.easeOut(duration: 0.22), value: pct)
                    }
                }
                .frame(height: 3.5)
            }

            HStack {
                Spacer(minLength: 16)
                if taskBannerCollapsed {
                    collapsedTaskHUD(task, accent: accent, pctInt: pctInt)
                } else {
                    expandedTaskHUD(task, accent: accent, pct: pct, pctInt: pctInt)
                }
                Spacer(minLength: 16)
            }
            .padding(.top, 9)
        }
    }

    private func collapsedTaskHUD(_ task: LiveTaskBanner, accent: Color, pctInt: Int) -> some View {
        HStack(spacing: 8) {
            if task.phase == .running {
                ProgressView()
                    .controlSize(.small)
                    .tint(accent)
            } else {
                Image(systemName: task.phase == .completed ? "checkmark.circle.fill" : (task.phase == .failed ? "exclamationmark.triangle.fill" : "pause.circle.fill"))
                    .font(.system(size: 13))
                    .foregroundColor(accent)
            }

            Text(task.title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(BilineTheme.paperWhite)
                .lineLimit(1)

            if task.phase == .running || task.phase == .paused {
                Text("\(pctInt)%")
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .foregroundColor(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(accent)
                    .clipShape(Capsule())
            }

            Button {
                taskBannerCollapsed = false
            } label: {
                Label("展开", systemImage: "chevron.down")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)

            if task.phase == .running {
                Button {
                    state.cancelRunningTask()
                } label: {
                    Image(systemName: "pause.fill")
                        .font(.system(size: 10, weight: .bold))
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .help("暂停当前任务")
            } else {
                Button {
                    state.dismissLiveTaskBanner()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(BilineTheme.textMuted)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 7)
        .background(BilineTheme.panelBg.opacity(0.96))
        .overlay(Capsule().stroke(accent.opacity(0.75), lineWidth: 1.4))
        .clipShape(Capsule())
        .shadow(color: Color.black.opacity(0.22), radius: 12, y: 5)
    }

    private func expandedTaskHUD(_ task: LiveTaskBanner, accent: Color, pct: Double, pctInt: Int) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 9) {
                switch task.phase {
                case .running:
                    ProgressView()
                        .controlSize(.small)
                        .tint(accent)
                case .paused:
                    Image(systemName: "pause.circle.fill")
                        .font(.system(size: 15))
                        .foregroundColor(BilineTheme.warmGold)
                case .failed:
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 15))
                        .foregroundColor(BilineTheme.red)
                case .completed:
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 15))
                        .foregroundColor(BilineTheme.green)
                }

                Text(task.title)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(BilineTheme.paperWhite)
                    .lineLimit(1)

                if task.phase == .running || task.phase == .paused {
                    Text("\(pctInt)%")
                        .font(.system(size: 12.5, weight: .bold, design: .monospaced))
                        .foregroundColor(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2.5)
                        .background(accent)
                        .clipShape(Capsule())
                }

                if task.totalCount > 0 && (task.kind == .translate || task.kind == .editorial) {
                    Text("\(task.completedCount)/\(task.totalCount) 句")
                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                        .foregroundColor(BilineTheme.textSecondary)
                }

                if !task.latestRangeLabel.isEmpty && task.phase == .running {
                    Text("当前 \(task.latestRangeLabel)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(BilineTheme.teal)
                }

                if task.actualCostUSD > 0 {
                    Text(String(format: "实花 $%.4f", task.actualCostUSD))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(BilineTheme.textMuted)
                }

                Spacer(minLength: 8)

                // Contextual Controls
                if task.phase == .running {
                    if task.kind == .translate || task.kind == .editorial {
                        Button {
                            state.autoFollowTaskProgress.toggle()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: state.autoFollowTaskProgress ? "location.fill" : "location")
                                    .font(.system(size: 10))
                                Text("跟随进度")
                                    .font(.system(size: 11, weight: state.autoFollowTaskProgress ? .semibold : .regular))
                            }
                            .foregroundColor(state.autoFollowTaskProgress ? BilineTheme.warmGold : BilineTheme.textSecondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(state.autoFollowTaskProgress ? BilineTheme.warmGold.opacity(0.14) : BilineTheme.cardBg)
                            .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .help("开启后，每完成一段自动把左侧列表滚动到最新位置")

                        Button("跳到当前") {
                            state.jumpToLiveTaskCue()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    Button {
                        state.cancelRunningTask()
                    } label: {
                        Label("暂停", systemImage: "pause.fill")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("暂停后可复用匹配的缓存。云端请求已发出但未收到回执时，重试可能再次计费。")

                    Button {
                        taskBannerCollapsed = true
                    } label: {
                        Image(systemName: "chevron.up")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundColor(BilineTheme.textMuted)
                            .padding(4)
                    }
                    .buttonStyle(.plain)
                    .help("收起为悬浮小胶囊（不影响后台进度）")
                } else if task.phase == .paused || task.phase == .failed {
                    if task.latestCueId != nil {
                        Button("定位断点") {
                            state.jumpToLiveTaskCue()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    if task.canResume {
                        Button {
                            state.resumeLastTask()
                        } label: {
                            Label(
                                task.kind == .editorial ? "继续审校剩余字幕" : "从断点继续",
                                systemImage: "play.fill"
                            )
                            .font(.system(size: 11.5, weight: .semibold))
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(BilineTheme.warmGoldDim)
                        .controlSize(.small)
                    }
                    Button {
                        state.dismissLiveTaskBanner()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundColor(BilineTheme.textMuted)
                            .padding(4)
                    }
                    .buttonStyle(.plain)
                    .help("收起提示")
                } else {
                    if task.kind == .editorial && state.polishedCueCount > 0 {
                        Button("对比已审校 (\(state.polishedCueCount))") {
                            state.cueFilter = .polished
                            if let first = state.cues.first(where: \.isPolished) {
                                state.selectedCueId = first.id
                                state.scrollRequestCueId = first.id
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    } else if task.latestCueId != nil && task.kind != .transcribe {
                        Button("查看结果") {
                            state.jumpToLiveTaskCue()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    // Clear Next-Step Action Button directly on Completion HUD
                    if task.kind == .transcribe && !state.untranslatedCueIndices.isEmpty {
                        Button {
                            state.dismissLiveTaskBanner()
                            state.openTranslateSheet()
                        } label: {
                            Label("下一步：翻译审校 ⌘T", systemImage: "arrow.right.circle.fill")
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(BilineTheme.warmGoldDim)
                        .controlSize(.small)
                    } else if task.kind == .translate || task.kind == .editorial {
                        Button {
                            state.dismissLiveTaskBanner()
                            state.showExportSheet = true
                        } label: {
                            Label("下一步：导出 / 烧录 ⌘E", systemImage: "arrow.right.circle.fill")
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(BilineTheme.warmGoldDim)
                        .controlSize(.small)
                    }

                    Button {
                        state.dismissLiveTaskBanner()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundColor(BilineTheme.textMuted)
                            .padding(4)
                    }
                    .buttonStyle(.plain)
                }
            }

            if task.phase == .running || task.phase == .paused {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(accent.opacity(0.16))
                        Capsule()
                            .fill(
                                LinearGradient(
                                    colors: [accent.opacity(0.82), accent],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                            )
                            .frame(width: max(8, geo.size.width * CGFloat(pct)))
                            .animation(.easeOut(duration: 0.22), value: pct)
                    }
                }
                .frame(height: 7)
            }

            HStack(spacing: 8) {
                Text(task.subtitle)
                    .font(.system(size: 11.5))
                    .foregroundColor(BilineTheme.textSecondary)
                    .lineLimit(2)
                Spacer(minLength: 0)
            }

            if let reason = task.errorReason, !reason.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    Text("原因：")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(task.phase == .failed ? BilineTheme.red : BilineTheme.warmGold)
                    Text(reason)
                        .font(.system(size: 11))
                        .foregroundColor(BilineTheme.paperWhite.opacity(0.9))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background((task.phase == .failed ? BilineTheme.red : BilineTheme.warmGold).opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 6))
            }
        }
        .padding(.horizontal, 15)
        .padding(.vertical, 10)
        .frame(maxWidth: 760)
        .background(BilineTheme.panelBg.opacity(0.97))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(accent.opacity(task.phase == .running ? 0.8 : 0.6), lineWidth: 1.4)
        )
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .shadow(color: Color.black.opacity(0.24), radius: 16, y: 6)
    }

    // MARK: Left Pane — Clean Bilingual Subtitle List with Multi-Select & Launchpad

    private var subtitleTablePane: some View {
        VStack(spacing: 0) {
            VStack(spacing: 6) {
                // Row 1: Search + Multi-select + Follow Playhead
                HStack(spacing: 6) {
                    HStack(spacing: 5) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 11))
                            .foregroundColor(BilineTheme.textMuted)
                        TextField("搜索原文或中文…", text: $state.searchText)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12))
                            .foregroundColor(BilineTheme.paperWhite)
                        if !state.searchText.isEmpty {
                            Button { state.searchText = "" } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 10.5))
                                    .foregroundColor(BilineTheme.textMuted)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(BilineTheme.cardBg)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(BilineTheme.borderSubtle, lineWidth: 1))

                    Button {
                        state.isMultiSelectMode.toggle()
                        if !state.isMultiSelectMode {
                            state.selectedCueIds.removeAll()
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: state.isMultiSelectMode ? "checklist.checked" : "checklist")
                                .font(.system(size: 10.5))
                            Text(state.isMultiSelectMode ? "多选开" : "多选")
                                .font(.system(size: 11, weight: state.isMultiSelectMode ? .semibold : .regular))
                        }
                        .foregroundColor(state.isMultiSelectMode ? BilineTheme.warmGold : BilineTheme.textSecondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .background(state.isMultiSelectMode ? BilineTheme.warmGold.opacity(0.14) : BilineTheme.cardBg)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                    .disabled(state.cues.isEmpty)
                    .help("开启后可勾选任意片段批量翻译或强制重新翻译")

                    Button {
                        state.autoFollowPlayhead.toggle()
                        if state.autoFollowPlayhead {
                            state.syncSelectionToPlayheadIfNeeded()
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: state.autoFollowPlayhead ? "location.fill" : "location")
                                .font(.system(size: 11.5))
                            Text("跟随")
                                .font(.system(size: 12.5, weight: state.autoFollowPlayhead ? .semibold : .medium))
                        }
                        .foregroundColor(state.autoFollowPlayhead ? BilineTheme.warmGold : BilineTheme.textSecondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4.5)
                        .background(state.autoFollowPlayhead ? BilineTheme.warmGold.opacity(0.14) : BilineTheme.cardBg)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                    .help("开启后，右侧视频播到哪句，左侧自动高亮并滚动到哪句")
                }

                // Row 2: Crisp Filter Chips
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(CueFilter.allCases) { f in
                            let count = badgeCount(for: f)
                            if f != .polished || count > 0 || state.cueFilter == .polished {
                                let isOn = state.cueFilter == f
                                let highlightHint = (f == .overlong && count > 0 && !isOn)
                                let isPolishedChip = (f == .polished)
                                Button {
                                    if let window = state.workspaceHost?.window { state.studioFocus.resign(in: window) }
                                    state.cueFilter = f
                                } label: {
                                    Text(count > 0 ? "\(f.rawValue) \(count)" : f.rawValue)
                                        .font(.system(size: 12.5, weight: isOn ? .semibold : .medium))
                                        .foregroundColor(isOn ? (isPolishedChip ? BilineTheme.teal : BilineTheme.warmGold) : (isPolishedChip ? BilineTheme.teal.opacity(0.85) : (highlightHint ? BilineTheme.warmGoldDim : BilineTheme.textSecondary)))
                                        .padding(.horizontal, 9)
                                        .padding(.vertical, 4)
                                        .background(isOn ? (isPolishedChip ? BilineTheme.teal.opacity(0.14) : BilineTheme.warmGold.opacity(0.14)) : Color.clear)
                                        .clipShape(RoundedRectangle(cornerRadius: 6))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }

                // Row 3: Quick Automation & Delta Review Strip (Gap Rescue · Smart Fragment Merge · Undo · Delta Polish)
                if !state.cues.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 5) {
                            if state.activeProject?.videoPath != nil {
                                Button {
                                    state.openGapRescueSheet()
                                } label: {
                                    HStack(spacing: 3.5) {
                                        Image(systemName: "waveform.badge.magnifyingglass")
                                            .font(.system(size: 10.5, weight: .semibold))
                                        Text(state.suspectedDialogueGapCount > 0 ? "查漏补转 \(state.suspectedDialogueGapCount)" : "查漏补转")
                                            .font(.system(size: 11.5, weight: .medium))
                                    }
                                    .foregroundColor(state.suspectedDialogueGapCount > 0 ? BilineTheme.warmGold : BilineTheme.paperWhite)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3.5)
                                    .background(state.suspectedDialogueGapCount > 0 ? BilineTheme.warmGold.opacity(0.14) : BilineTheme.cardBg)
                                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(BilineTheme.borderSubtle, lineWidth: 0.7))
                                    .clipShape(RoundedRectangle(cornerRadius: 6))
                                }
                                .buttonStyle(.plain)
                                .help("扫描全片片头与片中疑似漏转对白（支持英/韩/日混剪 · ⇧⌘G），本机预听并局部补转")
                            }

                            Button {
                                state.openSmartMergeSheet()
                            } label: {
                                HStack(spacing: 3.5) {
                                    Image(systemName: "arrow.triangle.merge")
                                        .font(.system(size: 10.5, weight: .semibold))
                                    Text("碎句合并")
                                        .font(.system(size: 11.5, weight: .medium))
                                }
                                .foregroundColor(BilineTheme.paperWhite)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3.5)
                                .background(BilineTheme.cardBg)
                                .overlay(RoundedRectangle(cornerRadius: 6).stroke(BilineTheme.borderSubtle, lineWidth: 0.7))
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                            }
                            .buttonStyle(.plain)
                            .help("智能识别超短孤词、被拆断专名与相邻微短句（⌥⌘M），批量预览双语与宽度后一键合并")

                            if state.canUndoCueBatchOperation {
                                Button {
                                    _ = state.undoLastCueBatchOperation()
                                } label: {
                                    HStack(spacing: 3) {
                                        Image(systemName: "arrow.uturn.backward")
                                            .font(.system(size: 10, weight: .semibold))
                                        Text("撤销合并")
                                            .font(.system(size: 11.5, weight: .medium))
                                    }
                                    .foregroundColor(BilineTheme.warmGold)
                                    .padding(.horizontal, 7.5)
                                    .padding(.vertical, 3.5)
                                    .background(BilineTheme.warmGold.opacity(0.12))
                                    .clipShape(RoundedRectangle(cornerRadius: 6))
                                }
                                .buttonStyle(.plain)
                                .help((state.latestCueBatchUndoLabel ?? "撤销上一次批量合并") + "（⌥⌘Z · 最多保留 8 步）")
                            }

                            if state.pendingDeltaReviewCount > 0 && !state.isChineseDirectMode {
                                Button {
                                    state.openPendingDeltaPolishSheet()
                                } label: {
                                    HStack(spacing: 3.5) {
                                        Image(systemName: "sparkles")
                                            .font(.system(size: 10.5, weight: .semibold))
                                        Text("局部复审 \(state.pendingDeltaReviewCount)")
                                            .font(.system(size: 11.5, weight: .semibold))
                                    }
                                    .foregroundColor(BilineTheme.teal)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3.5)
                                    .background(BilineTheme.teal.opacity(0.14))
                                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(BilineTheme.teal.opacity(0.45), lineWidth: 0.7))
                                    .clipShape(RoundedRectangle(cornerRadius: 6))
                                }
                                .buttonStyle(.plain)
                                .help("仅把新增未译句与合并/已改待复审句发给 AI 局部补译顺排，原已审句免重复扣费")
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(BilineTheme.panelBg)

            // Multi-Select Segment Action Strip
            if state.isMultiSelectMode && !state.cues.isEmpty {
                Divider().background(BilineTheme.borderSubtle)
                HStack(spacing: 6) {
                    Text("已选 \(state.selectedCueIds.count) 句")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundColor(BilineTheme.warmGold)

                    if !state.untranslatedCueIndices.isEmpty {
                        Button("选全部未译(\(state.untranslatedCueIndices.count))") {
                            state.selectAllUntranslatedCues()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }

                    Button("全选当前") {
                        state.selectAllFilteredCues()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)

                    Button("取消") {
                        state.clearMultiSelection()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11))
                    .foregroundColor(BilineTheme.textSecondary)

                    Spacer()

                    Button("边译边审已选") {
                        state.openTranslateSheet(mode: .translateAndPolish, scope: .selectedCues, forceRetranslate: false)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(BilineTheme.warmGoldDim)
                    .controlSize(.mini)
                    .disabled(state.selectedCueIds.isEmpty)

                    Button("快速重译") {
                        state.openTranslateSheet(mode: .fastTranslate, scope: .selectedCues, forceRetranslate: true)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(state.selectedCueIds.isEmpty)

                    Button("仅审校") {
                        state.openEditorialSheet(scope: .selectedCues)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(state.selectedCueIds.isEmpty)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(BilineTheme.warmGold.opacity(0.08))
            }

            // Contextual Editorial Review Bar ONLY when viewing "已审校" filter
            if state.cueFilter == .polished && state.polishedCueCount > 0 {
                Divider().background(BilineTheme.borderSubtle)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Image(systemName: "wand.and.stars")
                            .font(.system(size: 11.5))
                            .foregroundColor(BilineTheme.teal)
                        Text("AI 已审校优化 \(state.polishedCueCount) 句（原时间轴 100% 锁定未动）")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundColor(BilineTheme.paperWhite)
                        Spacer()
                    }
                    Text("点选任意字幕可对比审校前原译并单句还原；确认满意后可一键定稿，或全部撤回。")
                        .font(.system(size: 11))
                        .foregroundColor(BilineTheme.textSecondary)
                    HStack(spacing: 6) {
                        Button("满意，确认定稿") {
                            state.acceptAllPolishedCues()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(BilineTheme.teal)
                        .controlSize(.mini)

                        Button("一键撤回全部审校") {
                            state.revertAllPolishedCues()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)

                        Spacer()
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(BilineTheme.teal.opacity(0.08))
            }

            // Contextual Helper Card ONLY when user clicks the "超单行" filter chip (Separates True Overflow vs Char-Only!)
            if state.cueFilter == .overlong && (state.overlongCueCount > 0 || state.qcSummary.widthOverflowCount > 0) {
                Divider().background(BilineTheme.borderSubtle)
                let realOver = state.qcSummary.widthOverflowCount
                let charOnly = state.qcSummary.charLengthOnlyCount
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Image(systemName: realOver > 0 ? "exclamationmark.triangle.fill" : "checkmark.shield.fill")
                            .font(.system(size: 11.5))
                            .foregroundColor(realOver > 0 ? BilineTheme.red : BilineTheme.green)
                        Text(realOver > 0
                             ? "真实宽度越界 \(realOver) 句 · 字数偏长（未越界）\(charOnly) 句"
                             : "实测烧录宽度 0 越界（这 \(charOnly) 句仅超建议字数上限，无需强拆）")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundColor(BilineTheme.paperWhite)
                        Spacer()
                    }
                    Text(realOver > 0
                         ? "标有「真实越界」的条目在当前画幅会超出安全边距，建议在导出面板逐句缩小/拆句，或在右侧调小字号。"
                         : "按当前画幅与字号实测 CoreText 像素宽度全部在安全区内，不会折行或裁切；仅在想追求更短句式时才需精简。")
                        .font(.system(size: 11))
                        .foregroundColor(BilineTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 6) {
                        if realOver > 0 {
                            Button("去导出面板逐句修复越界") {
                                state.showExportSheet = true
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(BilineTheme.warmGoldDim)
                            .controlSize(.mini)
                        }
                        Button("去「排版」调字号/上限") {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                state.showStyleInspector = true
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)

                        Spacer()
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background((realOver > 0 ? BilineTheme.red : BilineTheme.green).opacity(0.07))
            }

            // P1-2 Separated Smart QC Categories & Targeted Batch Repair Panel when viewing "待处理"
            if state.cueFilter == .issues {
                Divider().background(BilineTheme.borderSubtle)
                issuesCategorizedRepairPanel
            }

            Divider().background(BilineTheme.border)

            if state.activeProject == nil {
                VStack(spacing: 10) {
                    Image(systemName: "text.alignleft")
                        .font(.system(size: 26, weight: .light))
                        .foregroundColor(BilineTheme.textMuted.opacity(0.75))
                    Text("暂无字幕")
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundColor(BilineTheme.textSecondary)
                    Text("导入视频或字幕文件后，逐句字幕与时间轴将在此处展开。")
                        .font(.system(size: 12))
                        .foregroundColor(BilineTheme.textMuted)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 230)

                    #if !BILINE_OFFLINE_TESTS
                    if !state.keyStore.hasKey(for: .gemini) && !state.keyStore.hasKey(for: .openAI) {
                        Button {
                            state.openSettings(tab: .apiAndModels)
                        } label: {
                            Label("先去「快速开始」填 API Key", systemImage: "bolt.circle")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .padding(.top, 4)
                    }
                    #endif
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(20)
            } else if state.cues.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        HStack(spacing: 10) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 20))
                                .foregroundColor(BilineTheme.green)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("视频已就绪，请选择下一步操作")
                                    .font(.system(size: 14.5, weight: .bold))
                                    .foregroundColor(BilineTheme.paperWhite)
                                if let p = state.activeProject {
                                    Text("\(p.title) · \(p.width)×\(p.height) · \(PacificTime.formatTimecode(ms: Int(p.durationSeconds * 1000)))")
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundColor(BilineTheme.textSecondary)
                                        .lineLimit(1)
                                }
                            }
                        }

                        // Action Card 1: Speech to Text
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Label("① 语音转文字（推荐第一步）", systemImage: "waveform.badge.mic")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundColor(BilineTheme.warmGold)
                                Spacer()
                                PillBadge(text: state.settings.transcriptionEngine.shortLabel, color: BilineTheme.teal)
                            }
                            Text("支持 Gemini API（多语种/动漫混剪精准识词）、OpenAI Whisper API 或本机离线转写（$0），自动按当前词库注入专名。")
                                .font(.system(size: 11.5))
                                .foregroundColor(BilineTheme.textSecondary)
                            HStack {
                                Button("开始语音转写…") {
                                    state.openTranscribeFlow()
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(BilineTheme.warmGoldDim)
                                .controlSize(.small)
                                .disabled(state.activeProject?.videoPath == nil)

                                Button("查看 / 导入词库") {
                                    state.selectedSection = .glossary
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                        .padding(12)
                        .background(BilineTheme.panelBg)
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(BilineTheme.warmGold.opacity(0.45), lineWidth: 1))
                        .clipShape(RoundedRectangle(cornerRadius: 10))

                        // Action Card 2: Attach existing SRT/VTT/ASS
                        VStack(alignment: .leading, spacing: 8) {
                            Label("已有字幕？直接导入跳过转写", systemImage: "doc.text.fill")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(BilineTheme.paperWhite)
                            Text("支持 SRT / VTT / ASS 字幕文件；导入后可直接在本工作台进行双语翻译、实时样式调整与 MP4 硬字幕烧录。")
                                .font(.system(size: 11.5))
                                .foregroundColor(BilineTheme.textSecondary)
                            Button("选择字幕文件导入…") {
                                pickAndAttachSubtitle()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        .padding(12)
                        .background(BilineTheme.panelBg)
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(BilineTheme.border, lineWidth: 1))
                        .clipShape(RoundedRectangle(cornerRadius: 10))

                        // Clear 4-Step Roadmap Summary
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.system(size: 11))
                                .foregroundColor(BilineTheme.textMuted)
                            Text("完整流程：顶部流程条随时触发 转写 → 翻译 → 审校 → 排版 → 导出")
                                .font(.system(size: 11))
                                .foregroundColor(BilineTheme.textMuted)
                        }
                        .padding(.top, 2)
                    }
                    .padding(16)
                }
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 6) {
                            let playheadCueId = state.activeCueAtPlayhead?.id
                            ForEach(state.filteredCues) { cue in
                                CueRowCard(
                                    cue: cue,
                                    isSelected: cue.id == state.selectedCueId,
                                    isAtPlayhead: cue.id == playheadCueId,
                                    isMultiSelectMode: state.isMultiSelectMode,
                                    isChecked: state.selectedCueIds.contains(cue.id),
                                    onToggleCheck: { state.toggleMultiSelectCue(cue.id) }
                                )
                                .id(cue.id)
                                .onTapGesture {
                                    if state.isMultiSelectMode {
                                        state.toggleMultiSelectCue(cue.id)
                                    } else {
                                        state.selectedCueId = cue.id
                                        state.seek(toMs: cue.startMs, fromCueSelection: true)
                                    }
                                }
                            }
                        }
                        .padding(10)
                    }
                    .onChange(of: state.activeCueAtPlayhead?.id) { _, newId in
                        guard state.autoFollowPlayhead, let newId else { return }
                        if state.filteredCues.contains(where: { $0.id == newId }) {
                            withAnimation(.easeInOut(duration: 0.22)) {
                                proxy.scrollTo(newId, anchor: .center)
                            }
                        }
                    }
                    .onChange(of: state.selectedCueId) { _, newId in
                        guard state.autoFollowPlayhead, let newId else { return }
                        if state.filteredCues.contains(where: { $0.id == newId }) {
                            withAnimation(.easeInOut(duration: 0.22)) {
                                proxy.scrollTo(newId, anchor: .center)
                            }
                        }
                    }
                    .onChange(of: state.scrollRequestCueId) { _, newId in
                        guard let newId else { return }
                        if state.filteredCues.contains(where: { $0.id == newId }) {
                            withAnimation(.easeInOut(duration: 0.28)) {
                                proxy.scrollTo(newId, anchor: .center)
                            }
                        }
                    }
                }
            }
        }
        .background(BilineTheme.canvasBg)
    }

    private func pickAndAttachSubtitle() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [
            UTType(filenameExtension: "srt") ?? .plainText,
            UTType(filenameExtension: "ass") ?? .plainText,
            UTType(filenameExtension: "vtt") ?? .plainText,
            UTType(filenameExtension: "ssa") ?? .plainText,
        ]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            state.attachExternalSubtitleToActiveProject(url: url)
        }
    }

    private func badgeCount(for filter: CueFilter) -> Int {
        switch filter {
        case .all: return state.cues.count
        case .untranslated: return state.untranslatedCueIndices.count
        case .polished: return state.polishedCueCount
        case .overlong: return state.overlongCueCount
        case .glossary: return state.qcSummary.glossaryAffectedCount
        case .issues: return state.issueCount(for: .all)
        }
    }

    private var issuesCategorizedRepairPanel: some View {
        let qc = state.qcSummary
        return VStack(alignment: .leading, spacing: 7) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    ForEach(CueIssueCategory.allCases) { cat in
                        let cnt = state.issueCount(for: cat)
                        let active = state.selectedIssueCategory == cat
                        let chipColor: Color = {
                            if cat == .widthOverflow { return cnt > 0 ? BilineTheme.red : BilineTheme.green }
                            if cat == .overlap && cnt > 0 { return BilineTheme.red }
                            if cat == .needsReview && cnt > 0 { return BilineTheme.teal }
                            return BilineTheme.warmGold
                        }()
                        Button {
                            state.selectedIssueCategory = cat
                        } label: {
                            Text("\(cat.rawValue) \(cnt)")
                                .font(.system(size: 11.5, weight: active ? .semibold : .medium))
                                .foregroundColor(active ? chipColor : (cat == .widthOverflow && cnt == 0 ? BilineTheme.green : BilineTheme.textSecondary))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3.5)
                                .background(active ? chipColor.opacity(0.15) : BilineTheme.cardBg)
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }

                    if state.activeProject?.videoPath != nil {
                        Button {
                            state.openGapRescueSheet()
                        } label: {
                            Text("疑似漏词 \(state.suspectedDialogueGapCount)")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundColor(BilineTheme.warmGold)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3.5)
                                .background(BilineTheme.warmGold.opacity(0.12))
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            // Category-specific 1-click batch repair bar
            HStack(spacing: 6) {
                switch state.selectedIssueCategory {
                case .widthOverflow:
                    if qc.widthOverflowCount == 0 {
                        Text("烧录安全宽度越界为 0（无需拆句）；片尾若有原画大字可在导出页抽检遮挡。")
                            .font(.system(size: 10.5))
                            .foregroundColor(BilineTheme.green)
                        Spacer()
                        Button("导出前遮挡预检") { state.showExportSheet = true }
                            .buttonStyle(.bordered).controlSize(.mini)
                    } else {
                        Text("发现 \(qc.widthOverflowCount) 句超出当前画幅安全宽度：")
                            .font(.system(size: 10.5))
                            .foregroundColor(BilineTheme.red)
                        Spacer()
                        Button("逐句缩小 / 拆句") { state.showExportSheet = true }
                            .buttonStyle(.borderedProminent).tint(BilineTheme.warmGoldDim).controlSize(.mini)
                    }
                case .needsReview:
                    Text("新增未译 \(state.untranslatedCueIndices.count) 句 · 合并/改动待复审 \(state.pendingModifiedReviewIndices.count) 句")
                        .font(.system(size: 10.5))
                        .foregroundColor(BilineTheme.textSecondary)
                    Spacer()
                    if state.pendingModifiedReviewIndices.count > 0 {
                        Button("全标已确认 ($0)") { state.confirmAllPendingMergedCues() }
                            .buttonStyle(.bordered).controlSize(.mini)
                    }
                    if state.pendingDeltaReviewCount > 0 && !state.isChineseDirectMode {
                        Button("局部补译复审") { state.openPendingDeltaPolishSheet() }
                            .buttonStyle(.borderedProminent).tint(BilineTheme.teal).controlSize(.mini)
                    }
                case .tooShort:
                    Text("短于 0.75s 共 \(qc.tooShortCount) 条（推荐合并相邻碎句，或向后延展静音尾停）")
                        .font(.system(size: 10.5))
                        .foregroundColor(BilineTheme.textSecondary)
                    Spacer()
                    Button("延展尾停 ($0)") { _ = state.extendShortCuesIntoSafeTrailingSilence() }
                        .buttonStyle(.bordered).controlSize(.mini)
                    Button("智能碎句合并") { state.openSmartMergeSheet() }
                        .buttonStyle(.borderedProminent).tint(BilineTheme.warmGoldDim).controlSize(.mini)
                case .overlap:
                    Text("相邻时间重叠 \(qc.overlapCount) 处")
                        .font(.system(size: 10.5))
                        .foregroundColor(BilineTheme.textSecondary)
                    Spacer()
                    Button("一键防重叠 ($0)") { state.fixAllOverlaps() }
                        .buttonStyle(.borderedProminent).tint(BilineTheme.green).controlSize(.mini)
                case .charLength:
                    Text("这 \(qc.charLengthOnlyCount) 句仅超字数建议，实测画幅烧录 0 越界，不强制拆句。")
                        .font(.system(size: 10.5))
                        .foregroundColor(BilineTheme.textSecondary)
                    Spacer()
                case .highCPS:
                    Text("阅读速度 >11.5 字/秒共 \(qc.highCPSCount) 句（紧凑教学口播常见，无越界无需强拆）")
                        .font(.system(size: 10.5))
                        .foregroundColor(BilineTheme.textSecondary)
                    Spacer()
                    Button("碎句合并") { state.openSmartMergeSheet() }
                        .buttonStyle(.bordered).controlSize(.mini)
                case .all:
                    Text("真越界 \(qc.widthOverflowCount) · 待审 \(state.pendingDeltaReviewCount) · 短句 \(qc.tooShortCount) · 重叠 \(qc.overlapCount) · 字数提醒 \(qc.charLengthOnlyCount)")
                        .font(.system(size: 10.5))
                        .foregroundColor(BilineTheme.textSecondary)
                        .lineLimit(1)
                    Spacer()
                    if qc.tooShortCount > 0 {
                        Button("碎句合并") { state.openSmartMergeSheet() }
                            .buttonStyle(.bordered).controlSize(.mini)
                    }
                    if state.pendingDeltaReviewCount > 0 && !state.isChineseDirectMode {
                        Button("局部复审") { state.openPendingDeltaPolishSheet() }
                            .buttonStyle(.borderedProminent).tint(BilineTheme.teal).controlSize(.mini)
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(BilineTheme.panelBg.opacity(0.92))
    }

}

// MARK: - Inline Bilingual Cue Card (Adaptive Light & Dark)

struct CueRowCard: View {
    @EnvironmentObject var state: AppState
    let cue: SubtitleCue
    let isSelected: Bool
    var isAtPlayhead: Bool = false
    var isMultiSelectMode: Bool = false
    var isChecked: Bool = false
    var onToggleCheck: (() -> Void)? = nil

    private enum EditFieldKind: Hashable {
        case target
        case source
    }
    @FocusState private var focusedField: EditFieldKind?

    var body: some View {
        let hasOverlap = cue.flags.contains(.overlap)
        let hasRealOverflow = cue.flags.contains(.widthOverflow)
        let isCharLongOnly = (cue.flags.contains(.zhTooLong) || cue.flags.contains(.srcTooLong)) && !hasRealOverflow
        let isOverlong = hasRealOverflow || isCharLongOnly
        let reviewState = cue.effectiveReviewState
        let isUntranslated = reviewState == .untranslated
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                if isMultiSelectMode {
                    Button {
                        onToggleCheck?()
                    } label: {
                        Image(systemName: isChecked ? "checkmark.square.fill" : "square")
                            .font(.system(size: 13))
                            .foregroundColor(isChecked ? BilineTheme.warmGold : BilineTheme.textMuted)
                    }
                    .buttonStyle(.plain)
                }
                if isAtPlayhead {
                    Circle()
                        .fill(BilineTheme.green)
                        .frame(width: 6, height: 6)
                }
                Text("#\(cue.index)")
                    .lineLimit(1)
                    .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                    .foregroundColor(isSelected || isAtPlayhead || isChecked ? BilineTheme.warmGold : BilineTheme.textSecondary)
                Text("\(PacificTime.formatTimecode(ms: cue.startMs)) → \(PacificTime.formatTimecode(ms: cue.endMs))")
                    .font(.system(size: 12, design: .monospaced))
                    .lineLimit(1).minimumScaleFactor(0.8).layoutPriority(1)
                    .foregroundColor(BilineTheme.textMuted)
                if isAtPlayhead {
                    Text("当前")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(BilineTheme.green)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(BilineTheme.green.opacity(0.14))
                        .clipShape(Capsule())
                }
                Spacer()
                switch reviewState {
                case .untranslated:
                    PillBadge(text: "新增未译", color: BilineTheme.warmGold)
                case .needsPolishReview:
                    PillBadge(text: cue.mergeOrigin != nil ? "合并待审" : "已改待审", color: BilineTheme.warmGold)
                case .aiPolished:
                    PillBadge(text: "已审校", color: BilineTheme.teal)
                case .humanConfirmed:
                    PillBadge(text: "人工确认", color: BilineTheme.green)
                case .draftTranslated:
                    EmptyView()
                }
                if cue.flags.contains(.glossaryAffected) {
                    PillBadge(text: "术语待更", color: BilineTheme.purple)
                }

                if hasRealOverflow {
                    PillBadge(text: "真实越界", color: BilineTheme.red)
                } else if isCharLongOnly {
                    HStack(spacing: 3) {
                        PillBadge(text: cue.flags.contains(.zhTooLong) ? "\(cue.targetText.count)字·未越界" : "原文长·未越界", color: BilineTheme.warmGold)
                        BilineInfoTip(text: "字数高于建议上限，但当前画幅烧录宽度实测未越界，无需强制拆句。")
                    }
                } else if !isUntranslated && !cue.targetText.isEmpty {
                    Text("\(cue.targetText.count)字")
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundColor(BilineTheme.textMuted)
                }
                if hasOverlap {
                    PillBadge(text: "时间重叠", color: BilineTheme.red)
                }
            }
            .lineLimit(1)

            if isSelected && !isMultiSelectMode {
                TextField("中文译文…", text: Binding(
                    get: { state.cues.first(where: { $0.id == cue.id })?.targetText ?? cue.targetText },
                    set: { state.updateCueTextInline(id: cue.id, targetText: $0) }
                ))
                .focused($focusedField, equals: .target)
                .onSubmit {
                    focusedField = nil
                    state.commitInlineCueEdit(id: cue.id, clearPins: true)
                }
                .onExitCommand {
                    state.cancelInlineCueEdit(id: cue.id)
                    focusedField = nil
                }
                .accessibilityLabel("中文字幕编辑框 #\(cue.index)")
                .textFieldStyle(.plain)
                .font(.system(size: 14.5, weight: .semibold))
                .foregroundColor(BilineTheme.warmGold)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(BilineTheme.canvasBg)
                .clipShape(RoundedRectangle(cornerRadius: 6))

                TextField("原文…", text: Binding(
                    get: { state.cues.first(where: { $0.id == cue.id })?.sourceText ?? cue.sourceText },
                    set: { state.updateCueTextInline(id: cue.id, sourceText: $0) }
                ))
                .focused($focusedField, equals: .source)
                .onSubmit {
                    focusedField = nil
                    state.commitInlineCueEdit(id: cue.id, clearPins: true)
                }
                .onExitCommand {
                    state.cancelInlineCueEdit(id: cue.id)
                    focusedField = nil
                }
                .accessibilityLabel("原文编辑框 #\(cue.index)")
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .foregroundColor(BilineTheme.paperWhite)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(BilineTheme.canvasBg.opacity(0.7))
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .onChange(of: focusedField) { oldFocus, newFocus in
                    if newFocus != nil {
                        state.beginInlineCueEdit(id: cue.id)
                    } else if oldFocus != nil {
                        state.commitInlineCueEdit(id: cue.id, clearPins: true)
                    }
                }

                if reviewState == .needsPolishReview {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.triangle.merge")
                            .font(.system(size: 10))
                            .foregroundColor(BilineTheme.warmGold)
                        Text(cue.mergeOrigin != nil ? "已由 \(cue.mergeOrigin!.mergedCount) 条碎句智能并合（待复审或直接确认）" : "原文已修改，建议核对译文或局部复审")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundColor(BilineTheme.warmGold)
                            .lineLimit(1)
                        Spacer()
                        Button("人工确认 ($0)") {
                            state.markCueHumanConfirmed(id: cue.id)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        if !state.isChineseDirectMode {
                            Button("局部复审") {
                                state.requestPendingDeltaPolish(onlyCueIds: [cue.id])
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(BilineTheme.teal)
                            .controlSize(.mini)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(BilineTheme.warmGold.opacity(0.09))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                }

                if cue.isPolished {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Image(systemName: "wand.and.stars")
                                .font(.system(size: 10))
                                .foregroundColor(BilineTheme.teal)
                            Text("审校说明：\(cue.polishNote ?? "已顺排上下文衔接")")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundColor(BilineTheme.teal)
                            Spacer()
                            Button("还原原译") {
                                state.revertPolishedCue(id: cue.id)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                        if let origZh = cue.prePolishTargetText, !origZh.isEmpty {
                            Text("原译：\(origZh)")
                                .font(.system(size: 10.5))
                                .foregroundColor(BilineTheme.textMuted)
                                .lineLimit(2)
                        }
                        if let origSrc = cue.prePolishSourceText, !origSrc.isEmpty {
                            Text("原听写：\(origSrc)")
                                .font(.system(size: 10.5))
                                .foregroundColor(BilineTheme.textMuted)
                                .lineLimit(2)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(BilineTheme.teal.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                }

                HStack(spacing: 5) {
                    Button {
                        state.loopActiveCue = true
                        state.seek(toMs: cue.startMs)
                        if !state.isPlaying { state.togglePlayPause() }
                    } label: { Label("循环", systemImage: "repeat").font(.system(size: 11.5)) }
                        .buttonStyle(.bordered).controlSize(.mini)

                    Button { state.splitSelectedCue() } label: { Label("拆句", systemImage: "scissors").font(.system(size: 11.5)) }
                        .buttonStyle(.bordered).controlSize(.mini)

                    Button { state.mergeSelectedWithNext() } label: { Label("合并", systemImage: "arrow.triangle.merge").font(.system(size: 11.5)) }
                        .buttonStyle(.bordered).controlSize(.mini)

                    Spacer()

                    Button { state.retranslateSelectedCueOnly() } label: { Label("重译", systemImage: "arrow.clockwise").font(.system(size: 11.5)) }
                        .buttonStyle(.bordered).tint(BilineTheme.warmGold).controlSize(.mini)

                    Button { state.compareSelectedCueWithAlternateEngine() } label: { Label("对比", systemImage: "arrow.left.arrow.right").font(.system(size: 11.5)) }
                        .buttonStyle(.bordered).tint(BilineTheme.teal).controlSize(.mini)
                }
                .labelStyle(.titleOnly)
                .lineLimit(1)
                .padding(.top, 2)

                if cue.altTranslations.count >= 2 {
                    HStack(spacing: 6) {
                        ForEach(cue.altTranslations.keys.sorted(), id: \.self) { eng in
                            let picked = (cue.lastEngineUsed == eng)
                            Button {
                                state.adoptAlternateTranslation(cueId: cue.id, engineKey: eng)
                            } label: {
                                Text("\(picked ? "✓ " : "")\(eng): \(cue.altTranslations[eng] ?? "")")
                                    .font(.system(size: 10.5))
                                    .lineLimit(1)
                                    .foregroundColor(picked ? BilineTheme.warmGold : BilineTheme.textSecondary)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(picked ? BilineTheme.warmGold.opacity(0.14) : BilineTheme.canvasBg)
                                    .clipShape(RoundedRectangle(cornerRadius: 5))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            } else {
                if !cue.targetText.isEmpty {
                    Text(cue.targetText)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(BilineTheme.warmGold)
                        .lineLimit(2)
                }
                Text(cue.sourceText)
                    .font(.system(size: 12))
                    .foregroundColor(BilineTheme.paperWhite.opacity(0.9))
                    .lineLimit(2)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .background((isSelected || isChecked) ? BilineTheme.cardSelectedBg : (hasOverlap ? BilineTheme.cardAlertBg : BilineTheme.panelBg))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke((isSelected || isChecked) ? BilineTheme.warmGold.opacity(0.7) : (hasOverlap ? BilineTheme.red.opacity(0.45) : (isOverlong ? BilineTheme.warmGold.opacity(0.32) : BilineTheme.borderSubtle)), lineWidth: (isSelected || isChecked) ? 1.5 : 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

// MARK: - Full-Canvas Cinema Zoomed Inspection Overlay (Shift+F / P / Double-Click Video)

struct CinemaZoomPreviewOverlay: View {
    @EnvironmentObject var state: AppState
    @State private var zoomScale: CGFloat = 1.0 // 1.0 = Fit, 1.5 = 150%, 2.0 = 200%, 2.5 = 250%
    @State private var panOffset: CGSize = .zero
    @State private var dragStartOffset: CGSize = .zero
    @State private var showStyleDrawer: Bool = false
    @FocusState private var editingTranslation: Bool
    @State private var editingCueID: UUID?

    private let zoomLevels: [(label: String, scale: CGFloat)] = [
        ("适应", 1.0),
        ("150%", 1.5),
        ("200%", 2.0),
        ("250%", 2.5),
    ]

    var body: some View {
        let project = state.activeProject
        let ratio = state.videoPreviewAspect
        let activeCue = editingCueID.flatMap { id in state.cues.first { $0.id == id } }
            ?? state.activeCueAtPlayhead

        VStack(spacing: 0) {
            // Top Cinema HUD Bar
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(project?.title ?? "放大查阅")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(.white)
                        .lineLimit(1)
                    if let p = project {
                        Text("\(p.width)×\(p.height) · \(Int(p.fps.rounded()))fps · \(PacificTime.formatTimecode(ms: state.currentTimeMs)) / \(PacificTime.formatTimecode(ms: state.mediaDurationMs))")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(.white.opacity(0.62))
                    }
                }

                Spacer()

                // Zoom Ratio Selector
                HStack(spacing: 3) {
                    ForEach(zoomLevels, id: \.scale) { item in
                        let active = abs(zoomScale - item.scale) < 0.05
                        Button {
                            withAnimation(.easeInOut(duration: 0.16)) {
                                zoomScale = item.scale
                                if item.scale <= 1.01 {
                                    panOffset = .zero
                                    dragStartOffset = .zero
                                }
                            }
                        } label: {
                            Text(item.label)
                                .font(.system(size: 11, weight: active ? .semibold : .medium, design: .monospaced))
                                .foregroundColor(active ? Color(hex: "#141316") : .white.opacity(0.8))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(active ? Color(hex: "#F6C95E") : Color.clear)
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .focusEffectDisabled()
                    }
                }
                .padding(3)
                .background(Color.white.opacity(0.08))
                .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 0.5))
                .clipShape(Capsule())

                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        showStyleDrawer.toggle()
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "textformat.size").font(.system(size: 10.5, weight: .semibold))
                        Text(showStyleDrawer ? "收起样式" : "调样式").font(.system(size: 11.5, weight: .semibold))
                    }
                    .foregroundColor(showStyleDrawer ? Color(hex: "#141316") : Color(hex: "#F6C95E"))
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5)
                    .background(showStyleDrawer ? Color(hex: "#F6C95E") : Color(hex: "#F6C95E").opacity(0.16))
                    .overlay(Capsule().stroke(Color(hex: "#F6C95E").opacity(0.75), lineWidth: 0.8))
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .help("在影院放大画面旁实时调整字号、字体、颜色与水平偏移")

                Button {
                    state.showSafeZone.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "rectangle.dashed").font(.system(size: 10.5))
                        Text("安全线").font(.system(size: 11, weight: .medium))
                    }
                    .foregroundColor(state.showSafeZone ? Color(hex: "#F6C95E") : .white.opacity(0.8))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(state.showSafeZone ? Color(hex: "#F6C95E").opacity(0.18) : Color.white.opacity(0.08))
                    .overlay(Capsule().stroke(state.showSafeZone ? Color(hex: "#F6C95E").opacity(0.6) : Color.white.opacity(0.14), lineWidth: 0.5))
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .help("字幕安全区参考线（仅预览辅助，不会烧录进成片）：提醒字幕避开进度条、水印与竖屏底部文案遮挡")

                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        state.showCinemaPreview = false
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "xmark")
                            .font(.system(size: 10.5, weight: .bold))
                        Text("退出放大 (P / Esc)")
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5.5)
                    .background(Color.white.opacity(0.12))
                    .overlay(Capsule().stroke(Color.white.opacity(0.2), lineWidth: 0.5))
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background(Color(hex: "#141418"))

            Divider().background(Color.white.opacity(0.1))

            // Center Full-Canvas Zoom & Pan Stage + Optional Live Style Drawer
            HStack(spacing: 0) {
                GeometryReader { geo in
                    ZStack {
                        Color(hex: "#0A0A0D")

                        ZStack {
                            if project?.videoPath != nil && state.previewBackdrop == "video" {
                                CleanVideoLayerView(player: state.player)
                            } else {
                                StudioBackdrop(key: state.previewBackdrop)
                            }

                            LiveSubtitleOverlayView(
                                caption: state.currentSubtitleImage,
                                showSafeZone: state.showSafeZone,
                                sideInset: CGFloat(project?.customStyle.sideMarginRatio ?? 0.06)
                            )
                        }
                        .aspectRatio(ratio, contentMode: .fit)
                        .background(StudioFocusRegion(focus: state.studioFocus, cinema: true))
                        .scaleEffect(zoomScale)
                        .offset(panOffset)
                        .frame(maxWidth: geo.size.width - 28, maxHeight: geo.size.height - 20)
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture()
                                .onChanged { value in
                                    guard zoomScale > 1.01 else { return }
                                    panOffset = CGSize(
                                        width: dragStartOffset.width + value.translation.width,
                                        height: dragStartOffset.height + value.translation.height
                                    )
                                }
                                .onEnded { _ in
                                    dragStartOffset = panOffset
                                }
                        )
                        .onTapGesture(count: 2) {
                            withAnimation(.easeInOut(duration: 0.16)) {
                                if zoomScale > 1.05 {
                                    zoomScale = 1.0
                                    panOffset = .zero
                                    dragStartOffset = .zero
                                } else {
                                    zoomScale = 1.5
                                }
                            }
                        }
                        .onTapGesture {
                            state.togglePlayPause()
                        }

                        if zoomScale > 1.05 {
                            VStack {
                                Spacer()
                                Text("按住画面拖拽平移细节 · 双击重置为适应画幅")
                                    .font(.system(size: 11))
                                    .foregroundColor(.white.opacity(0.72))
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 4)
                                    .background(Color.black.opacity(0.6))
                                    .clipShape(Capsule())
                                    .padding(.bottom, 10)
                            }
                            .allowsHitTesting(false)
                        }
                    }
                    .clipped()
                }

                if showStyleDrawer {
                    Divider().background(Color.white.opacity(0.14))
                    InlineStyleDrawer(
                        onClose: {
                            withAnimation(.easeInOut(duration: 0.16)) {
                                showStyleDrawer = false
                            }
                        },
                        onOpenExport: {
                            state.showCinemaPreview = false
                            state.showExportSheet = true
                        }
                    )
                    .frame(width: EditLayout.inspectorWidth)
                    .clipped()
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }

            Divider().background(Color.white.opacity(0.1))

            // Bottom Theater Transport + Inline Subtitle Quick-Edit Strip
            VStack(spacing: 10) {
                Slider(
                    value: Binding(
                        get: { Double(state.currentTimeMs) },
                        set: { state.seek(toMs: Int($0.rounded())) }
                    ),
                    in: 0...Double(max(1000, state.mediaDurationMs))
                )
                .tint(Color(hex: "#F6C95E"))
                .controlSize(.small)

                HStack(spacing: 12) {
                    HStack(spacing: 6) {
                        Button { state.shuttle(delta: -1) } label: {
                            Image(systemName: "backward.fill").font(.system(size: 11))
                        }
                        .buttonStyle(.bordered).controlSize(.small).help("倒放 (J)")

                        Button { state.togglePlayPause() } label: {
                            Image(systemName: state.isPlaying ? "pause.fill" : "play.fill")
                                .frame(width: 26)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(BilineTheme.warmGoldDim)
                        .controlSize(.small)
                        .help("播放 / 暂停 (Space)")

                        Button { state.shuttle(delta: 1) } label: {
                            Image(systemName: "forward.fill").font(.system(size: 11))
                        }
                        .buttonStyle(.bordered).controlSize(.small).help("快进 (L)")

                        Button { state.stepFrame(forward: false) } label: { Image(systemName: "backward.frame") }
                            .buttonStyle(.bordered).controlSize(.small).help("上一帧 (←)")
                        Button { state.stepFrame(forward: true) } label: { Image(systemName: "forward.frame") }
                            .buttonStyle(.bordered).controlSize(.small).help("下一帧 (→)")

                        Divider().frame(height: 16).opacity(0.3)

                        Button { state.selectAdjacentCue(delta: -1) } label: {
                            Label("上一句", systemImage: "chevron.up").font(.system(size: 11))
                        }
                        .buttonStyle(.bordered).controlSize(.small).help("上一句字幕 (↑)")

                        Button { state.selectAdjacentCue(delta: 1) } label: {
                            Label("下一句", systemImage: "chevron.down").font(.system(size: 11))
                        }
                        .buttonStyle(.bordered).controlSize(.small).help("下一句字幕 (↓)")
                    }

                    // Live Inline Chinese Quick-Edit Right Inside Cinema Preview
                    // Permanently mounted inside a fixed-height slot so cue gaps never collapse/re-pop the HUD or resize the video viewport.
                    HStack(spacing: 8) {
                        Text(activeCue.map { "#\($0.index)" } ?? "—")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundColor(activeCue != nil ? Color(hex: "#F6C95E") : .white.opacity(0.32))
                            .frame(minWidth: 34, alignment: .trailing)

                        ZStack(alignment: .leading) {
                            if let cue = activeCue {
                                TextField("直接微调当前句中文译文…", text: Binding(
                                    get: { state.cues.first(where: { $0.id == cue.id })?.targetText ?? "" },
                                    set: { value in
                                        guard var latest = state.cues.first(where: { $0.id == cue.id }) else { return }
                                        latest.targetText = value
                                        state.updateCue(latest)
                                    }
                                ))
                                .focused($editingTranslation)
                                .onChange(of: editingTranslation) { _, focused in
                                    editingCueID = focused ? cue.id : nil
                                    if focused && state.isPlaying { state.shuttle(delta: 0) }
                                }
                                .onSubmit { editingTranslation = false }
                                .textFieldStyle(.plain)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundColor(.white)
                                .padding(.horizontal, 10)
                            } else {
                                Text("字幕空隙 · 播放到字幕区间时可直接微调译文")
                                    .font(.system(size: 12, weight: .regular))
                                    .foregroundColor(.white.opacity(0.32))
                                    .lineLimit(1)
                                    .padding(.horizontal, 10)
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 28, maxHeight: 28, alignment: .leading)
                        .background(Color.white.opacity(activeCue != nil ? 0.08 : 0.035))
                        .overlay(
                            RoundedRectangle(cornerRadius: 7)
                                .stroke(Color.white.opacity(activeCue != nil ? 0.16 : 0.08), lineWidth: 0.5)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 7))
                    }
                    .frame(maxWidth: .infinity, minHeight: 28, maxHeight: 28)
                    .animation(nil, value: activeCue?.id)

                    // Volume Control
                    HStack(spacing: 6) {
                        Button { state.toggleMute() } label: {
                            Image(systemName: state.isMuted || state.volume <= 0.01 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                                .foregroundColor(state.isMuted ? Color(hex: "#F6C95E") : .white)
                        }
                        .buttonStyle(.plain)

                        Slider(
                            value: Binding(
                                get: { state.isMuted ? 0 : Double(state.volume) },
                                set: { state.setVolume(Float($0)) }
                            ),
                            in: 0...1
                        )
                        .tint(Color(hex: "#F6C95E"))
                        .controlSize(.mini)
                        .frame(width: 72)
                    }
                }
                .frame(height: 30)

                HStack(spacing: 12) {
                    Text("快捷键：空格 播放/暂停 · J/K/L 变速 · ←/→ 逐帧 · ↑/↓ 切句 · P / Esc 退出放大 · 右上「调样式」可直接改字号字体")
                        .font(.system(size: 10.5))
                        .foregroundColor(.white.opacity(0.48))
                        .lineLimit(1)
                    Spacer()
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            .background(Color(hex: "#141418"))
        }
        .background(Color(hex: "#0A0A0D"))
    }
}

// MARK: - Apple-Pro Inline Right-Side Style Inspector Drawer (Visual Preset Cards + 3-Tab Inspector)

struct InlineStyleDrawer: View {
    @EnvironmentObject var state: AppState
    var onClose: (() -> Void)? = nil
    var onOpenExport: (() -> Void)? = nil
    @State private var showSavePresetSheet = false
    @State private var newPresetName = ""
    @FocusState private var presetNameFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            // Refined Header with Frameless Close
            HStack(spacing: 8) {
                Image(systemName: "textformat.size")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(BilineTheme.warmGold)
                HStack(spacing: 4) {
                    Text("样式检视器")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(BilineTheme.paperWhite)
                    BilineInfoTip(text: "字号自动按短边 1080 等比换算，横竖屏视觉一致，所见即烧录效果（快捷键 ⌘Y）。")
                }
                Spacer()
                Button {
                    if let onClose {
                        onClose()
                    } else {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            state.showStyleInspector = false
                        }
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(BilineTheme.textSecondary)
                        .frame(width: 24, height: 24)
                        .background(BilineTheme.cardBg)
                        .overlay(Circle().stroke(BilineTheme.borderSubtle, lineWidth: 0.5))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .help("收起样式排版抽屉（⌘Y）")
            }
            .padding(.horizontal, 12)
            .frame(height: 40)
            .background(BilineTheme.panelBg)

            Divider().background(BilineTheme.border)

            if let project = state.activeProject {
                // Always-Accessible Style Undo / Redo / One-Click Revert Strip
                HStack(spacing: 5) {
                    Button {
                        state.undoStyleChange()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "arrow.uturn.backward")
                                .font(.system(size: 10, weight: .semibold))
                            Text("撤回")
                                .font(.system(size: 11, weight: .medium))
                        }
                        .foregroundColor(state.canUndoStyle ? BilineTheme.paperWhite : BilineTheme.textMuted.opacity(0.55))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(state.canUndoStyle ? BilineTheme.cardBg : Color.clear)
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(BilineTheme.borderSubtle, lineWidth: 0.7))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    .disabled(!state.canUndoStyle)
                    .help("撤回上一步样式修改（最多保留 40 步）")

                    Button {
                        state.redoStyleChange()
                    } label: {
                        Image(systemName: "arrow.uturn.forward")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(state.canRedoStyle ? BilineTheme.paperWhite : BilineTheme.textMuted.opacity(0.45))
                            .frame(width: 24, height: 22)
                            .background(state.canRedoStyle ? BilineTheme.cardBg : Color.clear)
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(BilineTheme.borderSubtle, lineWidth: 0.7))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    .disabled(!state.canRedoStyle)
                    .help("重做刚撤回的样式修改")

                    Spacer(minLength: 2)

                    Button {
                        state.quickRevertStyle()
                    } label: {
                        HStack(spacing: 3.5) {
                            Image(systemName: "arrow.counterclockwise")
                                .font(.system(size: 10, weight: .semibold))
                            Text("一键还原")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .foregroundColor(state.canQuickRevertStyle ? BilineTheme.warmGold : BilineTheme.textMuted.opacity(0.5))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(state.canQuickRevertStyle ? BilineTheme.warmGold.opacity(0.13) : Color.clear)
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(state.canQuickRevertStyle ? BilineTheme.warmGold.opacity(0.6) : BilineTheme.borderSubtle, lineWidth: 0.8))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    .disabled(!state.canQuickRevertStyle)
                    .help(state.isStyleModifiedFromBaseline ? "一键还原到进入本工程修改前的样式（可点撤回反悔）" : "一键恢复当前选中预设的默认参数")

                    Menu {
                        Button("还原到刚才修改前") {
                            state.resetStyleToSessionBaseline()
                        }
                        .disabled(!state.isStyleModifiedFromBaseline)

                        if let matched = state.activeMatchedPreset {
                            Button("恢复「\(matched.name)」当前预设参数") {
                                state.resetStyleToSelectedPreset()
                            }
                            .disabled(!state.isStyleModifiedFromPreset)

                            if matched.isBuiltIn && state.isBuiltInPresetCustomized(matched) {
                                Button("恢复「\(matched.name)」出厂默认") {
                                    state.resetBuiltInPresetToFactory(matched)
                                }
                            }
                        }

                        Divider()
                        Button("切回出厂暖黄样式") {
                            state.applyStylePreset(.warmAmberDefault)
                        }
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundColor(BilineTheme.textSecondary)
                            .frame(width: 22, height: 22)
                            .background(BilineTheme.cardBg)
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(BilineTheme.borderSubtle, lineWidth: 0.7))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .focusEffectDisabled()
                    .help("更多还原选项：还原修改前 / 恢复所选预设 / 恢复出厂默认")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(BilineTheme.panelBg.opacity(0.85))

                Divider().background(BilineTheme.borderSubtle)

                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        // Visual 2-Column Preset Swatch Grid
                        VStack(alignment: .leading, spacing: 7) {
                            HStack(spacing: 5) {
                                Text("精选风格预设")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundColor(BilineTheme.textSecondary)
                                    .lineLimit(1)
                                Spacer(minLength: 2)
                                if state.isStyleModifiedFromPreset, let matched = state.activeMatchedPreset {
                                    Button {
                                        state.updateActiveStylePreset()
                                    } label: {
                                        HStack(spacing: 3) {
                                            Image(systemName: "arrow.triangle.2.circlepath")
                                                .font(.system(size: 9, weight: .bold))
                                            Text("更新预设")
                                                .font(.system(size: 10.5, weight: .semibold))
                                        }
                                        .foregroundColor(.white)
                                        .padding(.horizontal, 7.5)
                                        .padding(.vertical, 3)
                                        .background(BilineTheme.warmGoldDim)
                                        .clipShape(Capsule())
                                    }
                                    .buttonStyle(.plain)
                                    .focusEffectDisabled()
                                    .help("直接用当前调好的字体、字号和颜色更新「\(matched.name)」（之后所有工程都会按这版生效）")
                                }
                                Button {
                                    newPresetName = state.nextSuggestedPresetName()
                                    showSavePresetSheet = true
                                } label: {
                                    HStack(spacing: 3) {
                                        Image(systemName: "plus")
                                            .font(.system(size: 9.5, weight: .bold))
                                        Text("另存")
                                            .font(.system(size: 10.5, weight: .semibold))
                                    }
                                    .foregroundColor(BilineTheme.warmGold)
                                    .padding(.horizontal, 7.5)
                                    .padding(.vertical, 3)
                                    .background(BilineTheme.warmGold.opacity(0.12))
                                    .overlay(Capsule().stroke(BilineTheme.warmGold.opacity(0.45), lineWidth: 0.7))
                                    .clipShape(Capsule())
                                }
                                .buttonStyle(.plain)
                                .focusEffectDisabled()
                                .help("将当前样式另存为一个新的自定义预设，所有工程均可复用")
                            }

                            LazyVGrid(columns: [GridItem(.flexible(), spacing: 7), GridItem(.flexible(), spacing: 7)], spacing: 7) {
                                ForEach(state.stylePresets) { preset in
                                    presetSwatchCard(preset: preset, isSelected: project.stylePresetId == preset.id)
                                }
                            }
                        }

                        // Clean 3-Tab Segmented Inspector (Zero Cluttered Vertical Scroll Wall)
                        Picker("样式分类", selection: $state.inspectorTab) {
                            ForEach(StyleInspectorTab.allCases) { tab in
                                Text(tab.rawValue).tag(tab)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .controlSize(.small)

                        switch state.inspectorTab {
                        case .chinese:
                            let topRole = project.customStyle.swapTrackOrder ? "当前：原文" : "当前：译文"
                            trackInspectorCard(
                                title: "上轨主字幕（\(topRole)）",
                                accent: BilineTheme.warmGold,
                                fonts: StyleTypeface.chinese,
                                swatches: ["#F6C95E", "#FFD97D", "#F4F2EC", "#73D689", "#74C7EC"],
                                style: Binding(
                                    get: { state.activeProject?.customStyle.chineseTop ?? project.customStyle.chineseTop },
                                    set: { value in state.editStyle(for: project.id) { $0.chineseTop = value } }
                                )
                            )
                        case .original:
                            let bottomRole = project.customStyle.swapTrackOrder ? "当前：译文" : "当前：原文"
                            trackInspectorCard(
                                title: "下轨副字幕（\(bottomRole)）",
                                accent: BilineTheme.paperWhite,
                                fonts: StyleTypeface.original,
                                swatches: ["#F4F2EC", "#D5D0C6", "#F6C95E", "#6AD4C3", "#A6ADC8"],
                                style: Binding(
                                    get: { state.activeProject?.customStyle.originalBottom ?? project.customStyle.originalBottom },
                                    set: { value in state.editStyle(for: project.id) { $0.originalBottom = value } }
                                )
                            )
                        case .layout:
                            layoutAndSafetyCard(project: project)
                        }
                    }
                    .padding(10)
                }

                Divider().background(BilineTheme.border)
                VStack(spacing: 6) {
                    HStack(spacing: 6) {
                        Image(systemName: "keyboard")
                            .font(.system(size: 9.5))
                            .foregroundColor(BilineTheme.textMuted)
                        Text("空格 播放 · P 放大调样式 · ⌘Y 开关 · ⌘E 导出")
                            .font(.system(size: 10))
                            .foregroundColor(BilineTheme.textMuted)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 2)

                    Button {
                        if let onOpenExport {
                            onOpenExport()
                        } else {
                            state.showExportSheet = true
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "square.and.arrow.up.fill")
                                .font(.system(size: 11.5, weight: .semibold))
                            Text("导出字幕 / 烧录成片… (⌘E)")
                                .font(.system(size: 12.5, weight: .semibold))
                        }
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(BilineTheme.warmGoldDim)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                }
                .padding(7)
                .background(BilineTheme.panelBg)
                .sheet(isPresented: $showSavePresetSheet) {
                    savePresetSheet(project: project)
                }
            }
        }
        .background(BilineTheme.canvasBg)
    }

    private func savePresetSheet(project: BilineProject) -> some View {
        let style = project.customStyle
        let activePreset = state.activeMatchedPreset
        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("保存自定义字幕预设", systemImage: "bookmark.fill")
                    .font(.system(size: 14.5, weight: .bold))
                    .foregroundColor(BilineTheme.paperWhite)
                Spacer()
                Button { showSavePresetSheet = false } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(BilineTheme.textSecondary)
                        .frame(width: 24, height: 24)
                        .background(BilineTheme.cardBg)
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
            }

            // Live summary of what will be saved
            HStack(spacing: 10) {
                Text("字")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundColor(Color(hex: style.chineseTop.colorHex))
                    .frame(width: 34, height: 34)
                    .background(BilineTheme.cinemaFrame, in: RoundedRectangle(cornerRadius: 7))
                VStack(alignment: .leading, spacing: 2) {
                    Text("中 \(Int(style.chineseTop.fontSizeAt1080p.rounded()))pt · 原 \(Int(style.originalBottom.fontSizeAt1080p.rounded()))pt · \(style.horizontalAlignment.label)")
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .foregroundColor(BilineTheme.paperWhite)
                    Text("底边距 \(Int(style.bottomMarginAt1080p.rounded()))px · X \(String(format: "%+.0fpx", style.horizontalOffsetAt1080p)) · \(style.isVerticalSafeZone ? "9:16 竖屏" : "16:9 横屏")")
                        .font(.system(size: 10.5))
                        .foregroundColor(BilineTheme.textSecondary)
                }
                Spacer()
            }
            .padding(10)
            .background(BilineTheme.panelBg)
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(BilineTheme.borderSubtle, lineWidth: 0.7))
            .clipShape(RoundedRectangle(cornerRadius: 9))

            VStack(alignment: .leading, spacing: 6) {
                Text("新预设名称")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(BilineTheme.textSecondary)
                TextField("如：B站横屏 / 小红书竖屏 / 暖黄大字", text: $newPresetName)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12.5))
                    .focused($presetNameFocused)
                    .onSubmit {
                        if state.saveCurrentStyleAsPreset(name: newPresetName) {
                            showSavePresetSheet = false
                        }
                    }
                Text("保存到本机预设库，后续所有工程均可直接套用；随时可在卡片上右键覆盖或删除。")
                    .font(.system(size: 10.5))
                    .foregroundColor(BilineTheme.textMuted)
            }

            HStack(spacing: 8) {
                if let currentPreset = activePreset {
                    Button("直接更新「\(currentPreset.name)」") {
                        if state.overwriteStylePreset(currentPreset) {
                            showSavePresetSheet = false
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                }
                Spacer()
                Button("取消") { showSavePresetSheet = false }
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.cancelAction)
                Button("保存为新预设") {
                    if state.saveCurrentStyleAsPreset(name: newPresetName) {
                        showSavePresetSheet = false
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(BilineTheme.warmGoldDim)
                .keyboardShortcut(.defaultAction)
                .disabled(newPresetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(18)
        .frame(width: 400)
        .background(BilineTheme.canvasBg)
        .onAppear { presetNameFocused = true }
    }

    private func presetSwatchCard(preset: SubtitleStylePreset, isSelected: Bool) -> some View {
        Button {
            state.applyStylePreset(preset)
        } label: {
            HStack(spacing: 6) {
                Text("字")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(Color(hex: preset.chineseTop.colorHex))
                    .frame(width: 24, height: 24)
                    .background(BilineTheme.cinemaFrame, in: RoundedRectangle(cornerRadius: 5))
                VStack(alignment: .leading, spacing: 1) {
                    Text(preset.name).lineLimit(1)
                        .font(.system(size: 10.5, weight: isSelected ? .semibold : .medium))
                    Text("\(preset.isVerticalSafeZone ? "竖屏" : "横屏") · \(Int(preset.chineseTop.fontSizeAt1080p)) pt\(state.isBuiltInPresetCustomized(preset) ? " · 已改" : "")")
                        .font(.system(size: 9.5)).foregroundStyle(BilineTheme.textSecondary)
                }
                Spacer(minLength: 0)
                if isSelected {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 10))
                }
            }
            .foregroundStyle(isSelected ? BilineTheme.warmGold : BilineTheme.paperWhite)
            .frame(height: 32)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(isSelected ? BilineTheme.warmGold.opacity(0.11) : BilineTheme.panelBg)
            .overlay(
                RoundedRectangle(cornerRadius: 9)
                    .stroke(isSelected ? BilineTheme.warmGold : BilineTheme.borderSubtle, lineWidth: isSelected ? 1.4 : 0.7)
            )
            .clipShape(RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .contextMenu {
            Button("用当前样式更新「\(preset.name)」") {
                state.overwriteStylePreset(preset)
            }
            if preset.isBuiltIn {
                if state.isBuiltInPresetCustomized(preset) {
                    Divider()
                    Button("恢复「\(preset.name)」出厂默认") {
                        state.resetBuiltInPresetToFactory(preset)
                    }
                }
            } else {
                Divider()
                Button("删除自建预设「\(preset.name)」", role: .destructive) {
                    state.deleteCustomStylePreset(preset)
                }
            }
        }
        .help("\(preset.name)（右键可用当前样式直接更新\(preset.isBuiltIn ? "或恢复出厂默认" : "或删除")）")
    }

    private func trackInspectorCard(
        title: String,
        accent: Color,
        fonts: [StyleTypeface],
        swatches: [String],
        style: Binding<TrackStyle>
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(accent)
                Spacer()
                Toggle("", isOn: style.enabled)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .tint(BilineTheme.warmGoldDim)
                    .labelsHidden()
            }

            Divider().opacity(0.5)

            compactSlider("字号", value: style.fontSizeAt1080p, range: 24...84, unit: "pt")

            // Font Family (Curated + All Installed macOS Fonts via NSFontManager) & Weight
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("字体与字重")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(BilineTheme.textSecondary)
                    Spacer()
                    Text("已识别本机 \(StyleTypeface.installedMacFamilies.count) 种字体")
                        .font(.system(size: 9.5))
                        .foregroundColor(BilineTheme.textMuted)
                }
                HStack(spacing: 6) {
                    let track = style.wrappedValue
                    let family = fonts.first { $0.contains(track.fontName) }
                    let weight = family?.weight(for: track) ?? track.fontWeight
                    Menu {
                        Section("常用字幕推荐") {
                            ForEach(fonts) { face in
                                Button {
                                    style.wrappedValue = face.applying(to: style.wrappedValue, weight: weight)
                                } label: {
                                    if family?.id == face.id {
                                        Label(face.id, systemImage: "checkmark")
                                    } else {
                                        Text(face.id)
                                    }
                                }
                            }
                        }
                        Divider()
                        Menu("更多本机已安装字体（\(StyleTypeface.installedMacFamilies.count) 种）") {
                            ForEach(StyleTypeface.installedMacFamilies, id: \.self) { macFamily in
                                Button {
                                    var next = style.wrappedValue
                                    next.fontName = macFamily
                                    next.fontWeight = weight
                                    style.wrappedValue = next
                                } label: {
                                    if family == nil && track.fontName == macFamily {
                                        Label(macFamily, systemImage: "checkmark")
                                    } else {
                                        Text(macFamily)
                                    }
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(StyleTypeface.displayName(for: track.fontName, curated: fonts))
                                .font(.system(size: 11.5))
                                .foregroundColor(BilineTheme.paperWhite)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer(minLength: 2)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundColor(BilineTheme.textMuted)
                        }
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                        .background(BilineTheme.cardBg)
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(BilineTheme.borderSubtle, lineWidth: 0.7))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .focusEffectDisabled()

                    Picker("字重", selection: Binding(
                        get: { weight },
                        set: { value in
                            if let family {
                                style.wrappedValue = family.applying(to: style.wrappedValue, weight: value)
                            } else {
                                style.wrappedValue.fontWeight = value
                            }
                        }
                    )) {
                        ForEach(family?.availableWeights ?? [400, 500, 600, 700], id: \.self) { value in
                            Text(StyleTypeface.weightLabel(value)).tag(value)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(width: 72)
                }
            }

            // Color Swatches + Custom Color Picker
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("字体颜色")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(BilineTheme.textSecondary)
                    Spacer()
                    Text(style.wrappedValue.colorHex.uppercased())
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundColor(BilineTheme.textMuted)
                }
                HStack(spacing: 8) {
                    ForEach(swatches, id: \.self) { hex in
                        let active = style.wrappedValue.colorHex.uppercased() == hex.uppercased()
                        Circle()
                            .fill(Color(hex: hex))
                            .frame(width: 20, height: 20)
                            .overlay(
                                Circle()
                                    .stroke(active ? BilineTheme.warmGold : Color.black.opacity(0.25), lineWidth: active ? 2 : 0.8)
                            )
                            .onTapGesture { style.wrappedValue.colorHex = hex }
                    }
                    Spacer()
                    ColorPicker("", selection: Binding(
                        get: { Color(hex: style.wrappedValue.colorHex) },
                        set: { style.wrappedValue.colorHex = $0.toHexString() }
                    ))
                    .labelsHidden()
                }
            }

            Divider().opacity(0.5)

            // Crisp Sliders
            VStack(spacing: 9) {
                compactSlider("描边", value: style.outlineWidth, range: 0...4.5, unit: "px")
                compactSlider("投影", value: style.shadowDepth, range: 0...6.0, unit: "px")
                compactSlider("字距", value: style.letterSpacing, range: -1.0...6.0, unit: "pt")
            }
        }
        .padding(12)
        .background(BilineTheme.panelBg)
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(BilineTheme.border, lineWidth: 0.6))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private func layoutAndSafetyCard(project: BilineProject) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("水平对齐").font(.system(size: 12, weight: .semibold))
                .foregroundStyle(BilineTheme.textSecondary)
            BilineOpticalSegmentedControl(
                options: SubtitleHorizontalAlignment.allCases,
                selection: Binding(
                    get: { project.customStyle.horizontalAlignment },
                    set: { alignment in state.editStyle(for: project.id) { $0.horizontalAlignment = alignment } }
                ),
                title: \.label,
                height: 30,
                fontSize: 12.5
            )

            HStack(spacing: 4) {
                Text("水平偏移 X").font(.system(size: 11.5))
                    .foregroundStyle(BilineTheme.textSecondary).fixedSize()
                Slider(value: Binding(
                    get: { project.customStyle.horizontalOffsetAt1080p },
                    set: { value in state.editStyle(for: project.id) {
                        $0.horizontalOffsetAt1080p = EditLayout.snappedOffset(value)
                    }}
                ), in: -300...300, onEditingChanged: { editing in
                    if editing { state.beginStyleAdjustment() }
                    else { state.finishStyleAdjustment() }
                })
                .tint(BilineTheme.warmGold)
                .controlSize(.mini)
                .accessibilityLabel("水平偏移 X")
                .accessibilityAdjustableAction { direction in
                    state.editStyle(for: project.id) {
                        let step = direction == .increment ? 2.0 : -2.0
                        $0.horizontalOffsetAt1080p = EditLayout.snappedOffset($0.horizontalOffsetAt1080p + step)
                    }
                }
                Text(String(format: "%+.1fpx", project.customStyle.horizontalOffsetAt1080p))
                    .font(.system(size: 10.5, design: .monospaced))
                    .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                    .frame(minWidth: 56, alignment: .trailing)
                Button("归零") { state.editStyle(for: project.id) { $0.horizontalOffsetAt1080p = 0 } }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(project.customStyle.horizontalOffsetAt1080p == 0)
                    .fixedSize()
            }
            .help("按短边 1080 换算，负值向左、正值向右，每格 2 px。偏移不修改时间轴。")

            Divider().opacity(0.5)

            // Bilingual Track Vertical Order (Draggable Optical Glass Sliding Pill!)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 4) {
                    Text("双语上下顺序")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(BilineTheme.textSecondary)
                    BilineInfoTip(text: "支持点击飞滑或按住左右拖动切换「译文在上 · 原文在下」或「原文在上 · 译文在下」，主轨样式自动随上方那一行，实时同步监视器、导出与硬字幕烧录。")
                }
                BilineOpticalSegmentedControl(
                    options: BilingualTrackOrderOption.allCases,
                    selection: Binding(
                        get: { BilingualTrackOrderOption.from(swapTrackOrder: project.customStyle.swapTrackOrder) },
                        set: { opt in state.editStyle(for: project.id) { $0.swapTrackOrder = opt.swapTrackOrder } }
                    ),
                    title: \.label,
                    height: 30,
                    fontSize: 12
                )
            }

            Divider().opacity(0.5)

            // Non-Destructive Broadcast Subtitle Punctuation Switcher (Optical Glass Sliding Pill!)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 4) {
                    Text("字幕标点")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(BilineTheme.textSecondary)
                    BilineInfoTip(text: "实时作用于监视器预览、字幕导出与硬字幕烧录，不改动原稿文本。「去句逗号」会去掉句末句号与逗号、把句中逗号改空格，保留问号/感叹号和小数缩写。")
                }
                BilineOpticalSegmentedControl(
                    options: SubtitlePunctuationStyle.allCases,
                    selection: Binding(
                        get: { project.customStyle.punctuationStyle },
                        set: { style in state.editStyle(for: project.id) { $0.punctuationStyle = style } }
                    ),
                    title: \.shortLabel,
                    height: 30,
                    fontSize: 12
                )
            }

            Divider().opacity(0.5)
            VStack(alignment: .leading, spacing: 6) {
                Text("字幕压测背景（检验亮暗场清晰度）")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(BilineTheme.textSecondary)
                Picker("", selection: $state.previewBackdrop) {
                    Text("原片").tag("video")
                    Text("暗场").tag("dark")
                    Text("白底").tag("bright")
                    Text("暖金").tag("golden")
                }
                .pickerStyle(.segmented)
                .controlSize(.small)
            }

            Divider().opacity(0.5)

            HStack {
                HStack(spacing: 4) {
                    Text("半透明黑底板")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(BilineTheme.paperWhite)
                    BilineInfoTip(text: "默认关闭（无黑底更干净）；画面底色杂乱时可打开增加字幕对比度。")
                }
                Spacer()
                Toggle("", isOn: Binding(
                    get: { project.customStyle.hasBackgroundBox },
                    set: { enabled in
                        state.editStyle(for: project.id) {
                            $0.hasBackgroundBox = enabled
                            $0.backgroundOpacity = enabled ? 0.55 : 0
                        }
                    }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .tint(BilineTheme.warmGoldDim)
            }

            HStack {
                HStack(spacing: 4) {
                    Text("9:16 竖屏高位安全区")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(BilineTheme.paperWhite)
                    BilineInfoTip(text: "抬高字幕底部边距，避开抖音 / Shorts / 小红书底部的标题与按钮遮挡。")
                }
                Spacer()
                Toggle("", isOn: Binding(
                    get: { project.customStyle.isVerticalSafeZone },
                    set: { enabled in
                        state.editStyle(for: project.id) { $0.isVerticalSafeZone = enabled }
                        state.showSafeZone = enabled
                    }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .tint(BilineTheme.warmGoldDim)
            }

            Divider().opacity(0.5)

            VStack(spacing: 9) {
                compactSlider("双轨行距", value: Binding(
                    get: { project.customStyle.lineSpacing },
                    set: { value in state.editStyle(for: project.id) { $0.lineSpacing = value } }
                ), range: 0...28, unit: "px")

                compactSlider("底部边距", value: Binding(
                    get: { project.customStyle.bottomMarginAt1080p },
                    set: { value in state.editStyle(for: project.id) { $0.bottomMarginAt1080p = value } }
                ), range: 16...360, unit: "px")

                HStack {
                    Text("中文单行上限")
                        .font(.system(size: 11.5))
                        .foregroundColor(BilineTheme.textSecondary)
                    Spacer()
                    Stepper("\(project.customStyle.maxChineseCharsPerLine) 字", value: Binding(
                        get: { project.customStyle.maxChineseCharsPerLine },
                        set: { value in state.editStyle(for: project.id) { $0.maxChineseCharsPerLine = value } }
                    ), in: 10...28)
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                }
            }
        }
        .padding(12)
        .background(BilineTheme.panelBg)
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(BilineTheme.border, lineWidth: 0.6))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private func compactSlider(_ label: String, value: Binding<Double>, range: ClosedRange<Double>, unit: String) -> some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.system(size: 12))
                .foregroundColor(BilineTheme.textSecondary)
                .frame(width: 56, alignment: .leading)
            Slider(value: value, in: range, onEditingChanged: { editing in
                if editing { state.beginStyleAdjustment() }
                else { state.finishStyleAdjustment() }
            })
                .tint(BilineTheme.warmGold)
                .controlSize(.mini)
            Text(String(format: "%.1f%@", value.wrappedValue, unit))
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundColor(BilineTheme.paperWhite)
                .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                .frame(minWidth: 58, alignment: .trailing)
        }
    }
}
