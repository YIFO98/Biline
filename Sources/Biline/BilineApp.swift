import SwiftUI
import AppKit
import UniformTypeIdentifiers
import BilineCore

// MARK: - Focused Window AppState Key (Enables Independent Multi-Window Menu Commands)

private struct ActiveAppStateKey: FocusedValueKey {
    typealias Value = AppState
}

extension FocusedValues {
    var activeAppState: AppState? {
        get { self[ActiveAppStateKey.self] }
        set { self[ActiveAppStateKey.self] = newValue }
    }
}

final class BilineAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        UpdateController.shared.scheduleLaunchCheckIfNeeded()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard !urls.isEmpty else { return }
        WorkspaceFiles.shared.enqueue(urls)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let temporary = SQLiteStore.sharedAppStore.isTemporarySession
        let unresolved = WorkspaceExitGuard.shared.hasUnresolvedDraft
        guard temporary || unresolved else { return .terminateNow }
        let warning = NSAlert()
        warning.messageText = unresolved ? "退出会丢失未保存的草稿" : "退出会丢失临时会话"
        var lines = [String]()
        if unresolved { lines.append("有窗口的修改尚未保存。请先另存本窗草稿或导出字幕。") }
        if temporary { lines.append("当前工程和词库没有保存到正式库。请先导出需要保留的字幕和术语。") }
        warning.informativeText = lines.joined(separator: "\n")
        warning.addButton(withTitle: "返回应用")
        warning.addButton(withTitle: "仍然退出")
        return warning.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
    }
}

@main
struct BilineApp: App {
    @NSApplicationDelegateAdaptor(BilineAppDelegate.self) var appDelegate
    @FocusedValue(\.activeAppState) private var focusedState

    var body: some Scene {
        WindowGroup("Biline · 字轨", id: "workspace", for: WorkspaceTarget.self) { $target in
            WorkspaceWindowRoot(target: $target)
        } defaultValue: {
            WorkspaceTarget()
        }
        // AppDelegate routes file URLs via WorkspaceFiles. SwiftUI must not
        // also materialize a default scene for the same external event.
        .handlesExternalEvents(matching: [])
        .defaultSize(width: 1340, height: 830)
        .commands {
            BilineMenuCommands(focusedState: focusedState)
        }
    }
}

struct BilineMenuCommands: Commands {
    let focusedState: AppState?
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("新建 / 导入视频与字幕…") {
                focusedState?.showImportSheet = true
            }
            .keyboardShortcut("n", modifiers: .command)

            Button("新建独立工作窗口（并行处理另一条视频）") {
                openWindow(id: "workspace", value: WorkspaceTarget())
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])
        }
        CommandGroup(after: .appSettings) {
            Button("Biline 设置与钥匙串…") {
                focusedState?.openSettings()
            }
            .keyboardShortcut(",", modifiers: .command)

            Button("检查更新…") {
                UpdateController.shared.checkNow()
                focusedState?.openSettings(tab: .updatesAndAbout)
            }
        }
        CommandMenu("视图与外观") {
            Button("展开或收起字幕索引") { focusedState?.toggleSubtitleIndex() }
                .keyboardShortcut("l", modifiers: [.command, .shift])
            Divider()
            ForEach(AppAppearanceMode.allCases, id: \.self) { mode in
                Button("外观：\(mode.label)") {
                    AppState.setApplicationAppearance(mode, in: .sharedAppStore)
                }
            }
            Divider()
            Button("放大查阅视频预览 (⇧F / P)") {
                focusedState?.toggleCinemaPreview()
            }
        }
        CommandMenu("字幕精校") {
            Button("播放 / 暂停 (Space)") { focusedState?.togglePlayPause() }
                .keyboardShortcut("k", modifiers: .command)
            Button("静音 / 取消静音") { focusedState?.toggleMute() }
                .keyboardShortcut("m", modifiers: [.command, .shift])
            Button("循环播放当前句") { focusedState?.loopActiveCue.toggle() }
                .keyboardShortcut("l", modifiers: .command)
            Divider()
            Button("当前句入点吸附播放头 (Q / [)") { focusedState?.setActiveCueStartToPlayhead() }
            Button("当前句出点吸附播放头 (W / ])") { focusedState?.setActiveCueEndToPlayhead() }
            Button("在播放头拆分为两句 (C / ⌘B)") { focusedState?.splitCueAtPlayheadOrSelected() }
                .keyboardShortcut("b", modifiers: .command)
            Button("与下一句合并") { focusedState?.mergeSelectedWithNext() }
                .keyboardShortcut("m", modifiers: .command)
            Button("切换时间轴磁吸 (N)") { focusedState?.toggleMagneticSnap() }
            Button("时间轴缩放至全片 (⇧Z)") { focusedState?.requestTimelineZoomFit() }
            Button("按人声波形吸附对齐") { focusedState?.snapAllCuesToWaveform() }
            Divider()
            Button("仅重译当前句") { focusedState?.retranslateSelectedCueOnly() }
                .keyboardShortcut("r", modifiers: [.command, .shift])
            Button("翻译与智能审校…") { focusedState?.openTranslateSheet() }
                .keyboardShortcut("t", modifiers: .command)
            Button("仅审校已译字幕…") { focusedState?.openEditorialSheet() }
                .keyboardShortcut("p", modifiers: [.command, .shift])
            Button("切换右侧样式排版抽屉") {
                focusedState?.selectedSection = .studio
                focusedState?.showStyleInspector.toggle()
            }
            .keyboardShortcut("y", modifiers: .command)
            Button("导出字幕 / 烧录成片…") { focusedState?.showExportSheet = true }
                .keyboardShortcut("e", modifiers: .command)
        }
    }
}

/// Each window owns an independent AppState (isolated AVPlayer, activeProject, cues, runningTaskHandle & liveTask)
/// while sharing one thread-safe WAL SQLiteStore and cross-window live sync notifications.
struct WorkspaceWindowRoot: View {
    @StateObject private var state: AppState
    @Binding private var target: WorkspaceTarget

    init(target: Binding<WorkspaceTarget>) {
        _target = target
        let projectID = target.wrappedValue.projectID
        _state = StateObject(wrappedValue: AppState(initialProjectId: projectID))
    }

    var body: some View {
        MainShellView()
            .environmentObject(state)
            .focusedSceneValue(\.activeAppState, state)
            .preferredColorScheme(state.preferredSwiftUIScheme)
            .frame(minWidth: 1080, minHeight: 700)
            .navigationTitle(windowTitle)
            .protectingDraft(state.protectsDraft)
            .onAppear {
                WorkspaceExitGuard.shared.register(state)
                AppState.applyAppearance(state.settings.appearanceMode)
            }
            .onDisappear { WorkspaceExitGuard.shared.unregister(state) }
            .background(WorkspaceBinding(state: state, projectID: state.activeProject?.id, title: windowTitle)
                .frame(width: 0, height: 0))
            .onChange(of: state.activeProject?.id, initial: true) { _, id in
                if target.projectID != id { target.projectID = id }
            }
    }

    private var windowTitle: String {
        if let title = state.activeProject?.title, !title.isEmpty {
            return "\(title) — Biline · 字轨"
        }
        return "Biline · 字轨"
    }
}

// MARK: - Per-Window DaVinci Resolve (`Resolve-BD`) Keyboard Monitor (Never Hijacks Text Editing or Open Sheets)

struct DaVinciHotkeyHost: NSViewRepresentable {
    let state: AppState

    func makeCoordinator() -> Coordinator {
        Coordinator(state: state)
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        state.workspaceHost = view
        context.coordinator.attach(to: view)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.state = state
        context.coordinator.hostView = nsView
        state.workspaceHost = nsView
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.detach()
    }

    @MainActor
    final class Coordinator {
        weak var state: AppState?
        weak var hostView: NSView?
        private var monitor: Any?

        init(state: AppState) {
            self.state = state
        }

        func attach(to view: NSView) {
            self.hostView = view
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown]) { [weak self] event in
                guard let self else { return event }
                return self.handle(event)
            }
        }

        func detach() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            hostView = nil
        }

        @MainActor
        private func handle(_ event: NSEvent) -> NSEvent? {
            guard let hostWindow = hostView?.window,
                  event.window === hostWindow,
                  hostWindow.isKeyWindow, hostWindow.attachedSheet == nil,
                  NSApp.modalWindow == nil, NSApp.mainMenu?.highlightedItem == nil,
                  RunLoop.current.currentMode != .eventTracking,
                  let state else {
                return event
            }

            guard state.selectedSection == .studio || state.showCinemaPreview else { return event }
            if event.type == .leftMouseDown {
                state.studioFocus.click(in: hostWindow, at: event.locationInWindow, cinema: state.showCinemaPreview)
                return event
            }

            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            switch state.studioFocus.route(in: hostWindow, key: event.keyCode, modifiers: mods,
                                            repeating: event.isARepeat) {
            case .consumed: return nil
            case .editor: return event
            case .shortcuts: break
            }
            guard mods.isDisjoint(with: [.command, .option, .control]) else { return event }

            let keyCode = event.keyCode
            let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""

            // Esc closes Cinema Preview
            if keyCode == 53 && state.showCinemaPreview {
                Task { @MainActor in
                    withAnimation(.easeInOut(duration: 0.16)) { state.showCinemaPreview = false }
                }
                return nil
            }

            // Space: Play / Pause (Resolve-BD: controlPlayToggle)
            if keyCode == 49 && mods.isEmpty {
                Task { @MainActor in state.togglePlayPause() }
                return nil
            }

            // Left / Right arrows: ±1 frame; Shift+Left / Shift+Right: ±10 frames (Resolve-BD)
            if keyCode == 123 { // Left
                let frames = mods.contains(.shift) ? -10 : -1
                Task { @MainActor in state.stepFrames(deltaFrames: frames) }
                return nil
            }
            if keyCode == 124 { // Right
                let frames = mods.contains(.shift) ? 10 : 1
                Task { @MainActor in state.stepFrames(deltaFrames: frames) }
                return nil
            }

            // Up / Down arrows: Previous / Next cue (Resolve-BD: controlClipPrev / Next)
            if keyCode == 126 && mods.isEmpty { // Up
                Task { @MainActor in state.selectAdjacentCue(delta: -1) }
                return nil
            }
            if keyCode == 125 && mods.isEmpty { // Down
                Task { @MainActor in state.selectAdjacentCue(delta: 1) }
                return nil
            }

            // Home / End: Timeline Start / End (Resolve-BD)
            if keyCode == 115 && mods.isEmpty { // Home
                Task { @MainActor in state.seek(toMs: 0) }
                return nil
            }
            if keyCode == 119 && mods.isEmpty { // End
                Task { @MainActor in state.seek(toMs: state.mediaDurationMs) }
                return nil
            }

            // Shift + Z: Zoom to Fit (Resolve-BD: viewZoomViewerToFit / Timeline fit)
            if mods == .shift && chars == "z" {
                Task { @MainActor in state.requestTimelineZoomFit() }
                return nil
            }

            // Shift + F or P: Cinema Zoomed Preview (Resolve-BD: workspaceViewerModeCinemaViewer / FullViewer)
            if !event.isARepeat && ((mods == .shift && chars == "f") || (mods.isEmpty && chars == "p")) {
                Task { @MainActor in state.toggleCinemaPreview() }
                return nil
            }

            guard mods.isEmpty else { return event }

            switch chars {
            case "j": // Reverse shuttle
                Task { @MainActor in state.shuttle(delta: -1) }
                return nil
            case "k": // Stop shuttle
                Task { @MainActor in state.shuttle(delta: 0) }
                return nil
            case "l": // Forward shuttle
                Task { @MainActor in state.shuttle(delta: 1) }
                return nil
            case "g": // Zoom out timeline (Resolve-BD: viewZoomSub)
                Task { @MainActor in state.requestTimelineZoom(factor: 0.78) }
                return nil
            case "h": // Zoom in timeline (Resolve-BD: viewZoomAdd)
                Task { @MainActor in state.requestTimelineZoom(factor: 1.28) }
                return nil
            case "n": // Toggle snapping (Resolve-BD: editSnapping)
                Task { @MainActor in state.toggleMagneticSnap() }
                return nil
            case "q", "[": // Trim cue start to playhead (Resolve-BD: editRippleStartToPlayhead)
                Task { @MainActor in
                    state.setActiveCueStartToPlayhead()
                    state.showToast("已将当前句入点吸附至播放头 (Q)")
                }
                return nil
            case "w", "]": // Trim cue end to playhead (Resolve-BD: editRippleEndToPlayhead)
                Task { @MainActor in
                    state.setActiveCueEndToPlayhead()
                    state.showToast("已将当前句出点吸附至播放头 (W)")
                }
                return nil
            case "c" where !event.isARepeat: // Split cue at playhead (Resolve-BD: editBlade / split)
                Task { @MainActor in state.splitCueAtPlayheadOrSelected() }
                return nil
            default:
                return event
            }
        }
    }
}

// MARK: - Edit workspace, global drop and cinema preview

struct MainShellView: View {
    @EnvironmentObject var state: AppState
    @Environment(\.openWindow) private var openWindow
    @Environment(\.colorScheme) private var colorScheme
    @State private var isGlobalDropTargeted = false

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                topUnifiedToolbar
                Divider().background(BilineTheme.border)

                ZStack(alignment: .bottom) {
                    contentRouter
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    // Compact floating return pill if a live task is running while user is on another tab
                    if state.selectedSection != .studio, let task = state.liveTask, task.phase == .running {
                        HStack(spacing: 10) {
                            ProgressView()
                                .controlSize(.mini)
                            Text("\(task.title) · \(Int((task.progress * 100).rounded()))%")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundColor(BilineTheme.paperWhite)
                            Button("回工作台查看") {
                                state.selectedSection = .studio
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(BilineTheme.warmGoldDim)
                            .controlSize(.mini)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(BilineTheme.panelBg)
                        .overlay(Capsule().stroke(BilineTheme.warmGold.opacity(0.55), lineWidth: 1))
                        .clipShape(Capsule())
                        .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
                        .padding(.bottom, 14)
                    }

                    if let toast = state.toastMessage {
                        Text(toast)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(BilineTheme.paperWhite)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(BilineTheme.panelBg)
                            .overlay(Capsule().stroke(BilineTheme.warmGold.opacity(0.55), lineWidth: 1))
                            .clipShape(Capsule())
                            .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
                            .padding(.bottom, 16)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
                Divider().background(BilineTheme.border)
                workspacePages
            }
            .background(BilineTheme.canvasBg)

            // Full-Canvas Cinema Zoomed Inspection Overlay (Shift+F / P / Double-Click Video)
            if state.showCinemaPreview {
                CinemaZoomPreviewOverlay()
                    .environmentObject(state)
                    .environment(\.colorScheme, .dark)
                    .transition(.opacity.combined(with: .scale(scale: 0.985)))
                    .zIndex(50)
            }

            // Global Drag-and-Drop Visual Overlay (Supports Single & Multi-Video Concurrent Window Launch)
            if isGlobalDropTargeted {
                ZStack {
                    Color.black.opacity(0.42)
                    VStack(spacing: 12) {
                        ZStack {
                            Circle()
                                .fill(BilineTheme.warmGold.opacity(0.18))
                                .frame(width: 64, height: 64)
                            Image(systemName: "film.stack.fill")
                                .font(.system(size: 28, weight: .semibold))
                                .foregroundColor(BilineTheme.warmGold)
                        }
                        Text("松手即可一键导入视频或字幕")
                            .font(.system(size: 18, weight: .bold))
                            .foregroundColor(.white)
                        Text(state.isWelcomeSampleProject && !state.hasActiveRunningTask
                             ? "支持同时拖入多条 MP4 / MOV / MKV 视频（自动为每条开启独立并发窗口）或 SRT / ASS 字幕"
                             : "当前窗口不受干扰 · 拖入的新视频将自动在新独立窗口打开，支持多片并行转写 / 翻译 / 烧录")
                            .font(.system(size: 12.5))
                            .foregroundColor(.white.opacity(0.82))
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 460)
                    }
                    .padding(.horizontal, 36)
                    .padding(.vertical, 28)
                    .background(Color(hex: "#18171C").opacity(0.94))
                    .overlay(
                        RoundedRectangle(cornerRadius: 18)
                            .strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [8, 6]))
                            .foregroundColor(BilineTheme.warmGold)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 18))
                    .shadow(color: .black.opacity(0.4), radius: 24, y: 8)
                }
                .allowsHitTesting(false)
                .transition(.opacity)
                .zIndex(80)
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            WorkspaceProtectionBar().environmentObject(state)
        }
        .background(IntroAuditionHost(audition: state.introAudition).frame(width:0,height:0))
        .background(DaVinciHotkeyHost(state: state).frame(width: 0, height: 0))
        .onDrop(of: [.fileURL], isTargeted: $isGlobalDropTargeted) { providers in
            handleGlobalFileDrop(providers)
        }
        .sheet(isPresented: $state.showImportSheet) {
            ImportWizardSheet()
                .environmentObject(state)
                .preferredColorScheme(state.preferredSwiftUIScheme)
        }
        .sheet(isPresented: $state.showTranscribeSheet) {
            TranscribeSheet()
                .environmentObject(state)
                .preferredColorScheme(state.preferredSwiftUIScheme)
        }
        .sheet(isPresented: $state.showTranslateSheet) {
            TranslateAndPolishSheet()
                .environmentObject(state)
                .preferredColorScheme(state.preferredSwiftUIScheme)
        }
        .sheet(isPresented: $state.showExportSheet, onDismiss: { state.prefersCaptionExport = false }) {
            ExportBurnSheet()
                .environmentObject(state)
                .preferredColorScheme(state.preferredSwiftUIScheme)
        }
        .onChange(of: state.showSettingsSheet) { _, shouldOpen in
            if shouldOpen {
                state.openSettings()
            }
        }
        .sheet(item: $state.pendingCostGate) { gate in
            CostGateSheet(gate: gate) {
                state.pendingCostGate = nil
            }
            .preferredColorScheme(state.preferredSwiftUIScheme)
        }
    }

    private func handleGlobalFileDrop(_ providers: [NSItemProvider]) -> Bool {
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
            guard !collected.isEmpty else { return }
            await state.handleDroppedFileURLs(collected) { newProjectId in
                openWindow(id: "workspace", value: WorkspaceTarget(projectID: newProjectId))
            }
        }
        return true
    }

    // MARK: Single-row workflow toolbar

    private var topUnifiedToolbar: some View {
        GeometryReader { proxy in
            toolbarContent(compact: proxy.size.width < 1_250)
                .frame(width: proxy.size.width, height: 44)
        }
        .frame(height: 44)
        .background(BilineTheme.panelBg)
    }

    private func toolbarContent(compact: Bool) -> some View {
        let hasProject = state.activeProject != nil
        let hasVideo = state.activeProject?.videoPath != nil
        let hasCues = !state.cues.isEmpty
        let translatedCount = state.translatedCueCount
        let untranslatedCount = state.untranslatedCueIndices.count
        let needTranscribe = hasVideo && !hasCues
        let needTranslate = hasCues && untranslatedCount > 0
        let allTranslated = hasCues && untranslatedCount == 0
        let isTranscribing = state.liveTask?.phase == .running && state.liveTask?.kind == .transcribe
        let isTranslating = state.liveTask?.phase == .running && state.liveTask?.kind == .translate
        let isPolishing = state.liveTask?.phase == .running && state.liveTask?.kind == .editorial
        let isBurning = state.liveTask?.phase == .running && state.liveTask?.kind == .burn
        let polishedCount = state.polishedCueCount

        return HStack(spacing: compact ? 6 : 10) {
            // Left: Brand Mark + Active Project Title & Clean Translation Metric
            Button {
                state.selectedRecordsTab = .library
                state.selectedSection = .records
            } label: {
                HStack(spacing: 9) {
                    RoundedRectangle(cornerRadius: 7)
                        .fill(Color(hex: "#1E1D24"))
                        .frame(width: 28, height: 28)
                        .overlay(
                            VStack(spacing: 2.5) {
                                Capsule().fill(Color(hex: "#F6C95E")).frame(width: 14, height: 3)
                                Capsule().fill(Color(hex: "#F4F2EC")).frame(width: 10, height: 2.2)
                            }
                        )
                    VStack(alignment: .leading, spacing: 1.5) {
                        Text(state.activeProject?.title ?? "Biline · 字轨")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(BilineTheme.paperWhite)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: compact ? 182 : 222, alignment: .leading)
                        if let p = state.activeProject {
                            HStack(spacing: 5) {
                                Text(verbatim: "\(p.width)×\(p.height)")
                                    .foregroundColor(BilineTheme.textMuted)
                                Text(String(format: "%.2f fps",p.fps))
                                    .foregroundColor(BilineTheme.textSecondary)
                                if hasCues {
                                    Text("·").foregroundColor(BilineTheme.textMuted)
                                    Text("已译 \(translatedCount)/\(state.cues.count)")
                                        .foregroundColor(allTranslated ? BilineTheme.green : (translatedCount > 0 ? BilineTheme.warmGold : BilineTheme.textMuted))
                                } else {
                                    Text("· 待转写").foregroundColor(BilineTheme.textMuted)
                                }
                            }
                            .font(.system(size: compact ? 9.5 : 10.5, design: .monospaced))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        }
                    }
                }
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .help("查看或切换历史工程（也可直接拖入视频到任意区域）")

            if let activeProj = state.activeProject, !state.isWelcomeSampleProject {
                Menu {
                    if let srcDir = state.activeProjectSourceDirectoryLabel(activeProj) {
                        Text("所在目录：\(srcDir)")
                    }
                    Text("工作区模式：\(state.settings.workspaceStorageMode.title)")
                    Divider()
                    Button {
                        state.revealProjectFolderSmart(activeProj)
                    } label: {
                        Label("在访达中打开工程文件夹", systemImage: "folder")
                    }
                    Button {
                        state.revealProjectWorkspaceInFinder(activeProj)
                    } label: {
                        Label("打开临时缓存工作区 (Biline_Work)", systemImage: "tray.full")
                    }
                    Button {
                        state.copyProjectSourcePath(activeProj)
                    } label: {
                        Label("复制原视频路径", systemImage: "doc.on.doc")
                    }
                    Divider()
                    Menu("工作区存放位置") {
                        ForEach(WorkspaceStorageMode.allCases) { mode in
                            Button {
                                state.setWorkspaceStorageMode(mode)
                            } label: {
                                HStack {
                                    Text(mode.title)
                                    if state.settings.workspaceStorageMode == mode {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                        Divider()
                        Button("选择自定义工作区文件夹…") {
                            state.chooseCustomWorkspaceRoot()
                        }
                    }
                    Button {
                        state.openSettings(tab: .apiAndModels)
                    } label: {
                        Label("前往工作区与路径设置…", systemImage: "gearshape")
                    }
                } label: {
                    Image(systemName: "folder")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(BilineTheme.textSecondary)
                        .frame(width: 26, height: 26)
                        .background(BilineTheme.cardBg, in: RoundedRectangle(cornerRadius: 6))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .focusEffectDisabled()
                .help("打开工程所在访达文件夹，或设置工作区存放路径（支持与原视频同目录）")
            }

            Button { state.toggleSubtitleIndex() } label: {
                HStack(spacing: 5) {
                    Image(systemName: "sidebar.left")
                    if !compact { Text("字幕索引") }
                }
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(state.editLayout.indexVisible ? BilineTheme.warmGold : BilineTheme.textSecondary)
                .padding(.horizontal, 8)
                .frame(height: 26)
                .background(state.editLayout.indexVisible ? BilineTheme.cardSelectedBg : BilineTheme.cardBg,
                            in: RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .accessibilityLabel(state.editLayout.indexVisible ? "收起字幕索引" : "展开字幕索引")
            .help("展开或收起字幕索引（⇧⌘L）")
            Spacer(minLength: 4)

            // Guided Sequential Creation Steps: ① 转写 › ② 翻译审校 › ③ 样式 › (④ 导出)
            if hasProject {
                let isTranslatingOrPolishing = isTranslating || isPolishing
                let step1Next = needTranscribe
                let step2Next = !needTranscribe && needTranslate
                let step3Next = allTranslated && !state.showStyleInspector
                let translatePolishBadge: String? = {
                    if untranslatedCount > 0 { return step2Next ? "下一步 · \(untranslatedCount)" : "\(untranslatedCount)" }
                    if polishedCount > 0 { return "已审" }
                    return nil
                }()
                HStack(spacing: 3) {
                    workflowPill(
                        title: compact ? "① 转写" : "① 转写",
                        systemImage: hasCues ? "checkmark.circle.fill" : "waveform",
                        iconTint: hasCues ? BilineTheme.green : (step1Next ? Color(hex: "#191510") : BilineTheme.textSecondary),
                        isHighlighted: step1Next || isTranscribing,
                        isPrimaryNextStep: step1Next && !isTranscribing,
                        isRunning: isTranscribing,
                        badge: step1Next ? "下一步" : nil,
                        disabled: !hasVideo
                    ) {
                        state.selectedSection = .studio
                        state.openTranscribeFlow()
                    }
                    .help("第 1 步 · 语音转文字：支持 Gemini / OpenAI API（自动对轴）或本机离线转写")

                    Image(systemName: "chevron.right")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundColor(BilineTheme.textMuted.opacity(0.65))

                    workflowPill(
                        title: compact ? "② 翻译审校" : "② 翻译审校 ⌘T",
                        systemImage: allTranslated ? "checkmark.circle.fill" : "sparkles",
                        iconTint: allTranslated ? BilineTheme.green : (step2Next ? Color(hex: "#191510") : BilineTheme.textSecondary),
                        isHighlighted: step2Next || isTranslatingOrPolishing,
                        isPrimaryNextStep: step2Next && !isTranslatingOrPolishing,
                        isRunning: isTranslatingOrPolishing,
                        badge: translatePolishBadge,
                        disabled: !hasCues
                    ) {
                        state.selectedSection = .studio
                        state.openTranslateSheet()
                    }
                    .help("第 2 步 · 翻译与智能审校：对轴完成后点这里生成中文双语并顺排语序（⌘T）")

                    Image(systemName: "chevron.right")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundColor(BilineTheme.textMuted.opacity(0.65))

                    workflowPill(
                        title: compact ? "③ 样式" : "③ 样式 ⌘Y",
                        systemImage: "textformat.size",
                        iconTint: state.showStyleInspector ? BilineTheme.warmGold : (step3Next ? BilineTheme.warmGold : BilineTheme.paperWhite.opacity(0.85)),
                        isHighlighted: state.showStyleInspector || step3Next,
                        isPrimaryNextStep: false,
                        isRunning: false,
                        badge: state.showStyleInspector ? "开" : (step3Next ? "调排版" : nil),
                        disabled: false
                    ) {
                        state.selectedSection = .studio
                        withAnimation(.easeInOut(duration: 0.18)) {
                            state.showStyleInspector.toggle()
                        }
                    }
                    .help("第 3 步 · 样式与字号排版：展开右侧样式检视器，也可按 P 放大后直接调样式（⌘Y）")
                }
                .padding(3)
                .background(BilineTheme.cardBg)
                .overlay(Capsule().stroke(BilineTheme.border, lineWidth: 1))
                .clipShape(Capsule())
            }

            Spacer(minLength: 8)

            // Right: Compact Multi-Pack Glossary Menu + New Window + Theme + Import + Prominent Primary Export CTA
            if let project = state.activeProject {
                let allIds = state.glossaryPacks.map(\.id)
                let chosenSet = GlossaryPack.selectedPackIds(from: project.selectedGlossaryPackId, allPackIds: allIds)
                Menu {
                    Button {
                        state.setActiveProjectGlossaryPack(GlossaryPack.allPacksId)
                    } label: {
                        HStack {
                            Text("全部词库（默认 · 共 \(state.glossary.count) 条）")
                            if project.selectedGlossaryPackId == GlossaryPack.allPacksId {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                    Divider()
                    Section("多选联合参考（点击勾选/取消）") {
                        ForEach(state.glossaryPacks) { pack in
                            let cnt = state.glossary.filter { $0.packId == pack.id }.count
                            Button {
                                state.toggleActiveProjectGlossaryPack(pack.id)
                            } label: {
                                HStack {
                                    Text("\(pack.name)（\(cnt) 条）")
                                    if chosenSet.contains(pack.id) {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    }
                    Divider()
                    Button {
                        state.setActiveProjectGlossaryPack(GlossaryPack.noPackId)
                    } label: {
                        HStack {
                            Text("不使用词库")
                            if project.selectedGlossaryPackId == GlossaryPack.noPackId {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                    Divider()
                    Button("管理 / 导入术语词库…") {
                        state.selectedSection = .glossary
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "book.closed")
                            .font(.system(size: 11))
                            .foregroundColor(BilineTheme.warmGold)
                        Text(compactGlossaryLabel(for: project.selectedGlossaryPackId))
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundColor(BilineTheme.textSecondary)
                            .lineLimit(1)
                            .frame(maxWidth: 96, alignment: .leading)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(BilineTheme.cardBg)
                    .overlay(Capsule().stroke(BilineTheme.borderSubtle, lineWidth: 1))
                    .clipShape(Capsule())
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("当前术语词库（支持多选联合参考）：\(state.glossaryPackName(for: project.selectedGlossaryPackId))")
            }

            // New Concurrent Window Button (⇧⌘N)
            Button {
                openWindow(id: "workspace", value: WorkspaceTarget())
            } label: {
                Image(systemName: "macwindow.badge.plus")
                    .font(.system(size: 12.5))
                    .foregroundColor(BilineTheme.textSecondary)
                    .frame(width: 28, height: 26)
                    .background(BilineTheme.cardBg)
                    .overlay(Circle().stroke(BilineTheme.borderSubtle, lineWidth: 1))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .help("新建独立工作窗口，支持多条视频同时并行转写、翻译与烧录（⇧⌘N）")

            // Icon-Only Clean Appearance Switcher
            Menu {
                ForEach(AppAppearanceMode.allCases, id: \.self) { mode in
                    Button {
                        state.setAppearanceMode(mode)
                    } label: {
                        HStack {
                            Text(mode.label)
                            if state.settings.appearanceMode == mode {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                Image(systemName: state.settings.appearanceMode.systemImage)
                    .font(.system(size: 12.5))
                    .foregroundColor(BilineTheme.textSecondary)
                    .frame(width: 28, height: 26)
                    .background(BilineTheme.cardBg)
                    .overlay(Circle().stroke(BilineTheme.borderSubtle, lineWidth: 1))
                    .clipShape(Circle())
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("外观模式：\(state.settings.appearanceMode.label)（点击切换浅色 / 深色 / 跟随系统）")

            Button {
                state.showImportSheet = true
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                    Text("导入")
                        .font(.system(size: 12, weight: .medium))
                }
                .foregroundColor(BilineTheme.paperWhite)
                .padding(.horizontal, 10)
                .padding(.vertical, 5.5)
                .background(BilineTheme.cardBg)
                .overlay(Capsule().stroke(BilineTheme.border, lineWidth: 1))
                .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .help("导入本地视频、字幕或 YouTube 链接（⌘N），或直接将视频拖进窗口任意位置")

            // Prominent Primary Export & Burn CTA
            Button {
                state.showExportSheet = true
            } label: {
                HStack(spacing: 5) {
                    if isBurning {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(.white)
                    } else {
                        Image(systemName: "square.and.arrow.up.fill")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    Text(isBurning ? "烧录中…" : (compact ? "导出 / 烧录" : "导出 / 烧录 ⌘E"))
                        .font(.system(size: 12, weight: .semibold))
                }
                .foregroundColor(.white)
                .padding(.horizontal, 13)
                .padding(.vertical, 6)
                .background(
                    LinearGradient(
                        colors: hasProject
                            ? [BilineTheme.warmGoldDim, BilineTheme.warmGoldDim.opacity(0.86)]
                            : [BilineTheme.textMuted.opacity(0.45), BilineTheme.textMuted.opacity(0.35)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .overlay(Capsule().stroke(Color.white.opacity(hasProject ? 0.18 : 0.0), lineWidth: 0.5))
                .clipShape(Capsule())
                .shadow(color: hasProject ? BilineTheme.warmGoldDim.opacity(0.28) : .clear, radius: 5, y: 2)
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .disabled(!hasProject)
            .help("导出 ASS / SRT / VTT 字幕，或 Apple Silicon 硬件烧录达芬奇全兼容成片（⌘E）")
        }
        .lineLimit(1)
        .padding(.horizontal, compact ? 10 : 15)
        .frame(height: 44)
        .focusEffectDisabled()
    }

    private func workflowPill(
        title: String,
        systemImage: String,
        iconTint: Color,
        isHighlighted: Bool,
        isPrimaryNextStep: Bool = false,
        isRunning: Bool,
        badge: String?,
        disabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if isRunning {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Image(systemName: systemImage)
                        .font(.system(size: 11, weight: isPrimaryNextStep ? .bold : .medium))
                        .foregroundColor(disabled ? BilineTheme.textMuted.opacity(0.5) : iconTint)
                }
                Text(title)
                    .font(.system(size: 12, weight: (isPrimaryNextStep || isHighlighted) ? .semibold : .medium))
                    .foregroundColor(
                        disabled ? BilineTheme.textMuted.opacity(0.5)
                        : (isPrimaryNextStep ? Color(hex: "#191510") : (isHighlighted ? BilineTheme.paperWhite : BilineTheme.textSecondary))
                    )
                if let badge {
                    Text(badge)
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundColor(isPrimaryNextStep ? Color(hex: "#191510") : BilineTheme.warmGold)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(isPrimaryNextStep ? Color.black.opacity(0.12) : BilineTheme.warmGold.opacity(0.14))
                        .clipShape(Capsule())
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4.5)
            .background(
                Group {
                    if isPrimaryNextStep {
                        LinearGradient(
                            colors: [Color(hex: "#F6C95E"), Color(hex: "#DFAA3C")],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    } else if isHighlighted {
                        BilineTheme.panelBg
                    } else {
                        Color.clear
                    }
                }
            )
            .overlay(
                Capsule()
                    .stroke(isPrimaryNextStep ? Color.white.opacity(0.25) : (isHighlighted ? BilineTheme.warmGold.opacity(0.52) : Color.clear), lineWidth: 1)
            )
            .clipShape(Capsule())
            .shadow(color: isPrimaryNextStep ? BilineTheme.warmGold.opacity(0.28) : (isHighlighted ? Color.black.opacity(0.06) : .clear), radius: isPrimaryNextStep ? 4 : 3, y: 1)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .disabled(disabled)
    }

    private func compactGlossaryLabel(for packId: String) -> String {
        if packId == GlossaryPack.noPackId { return "无词库" }
        if packId == GlossaryPack.allPacksId { return "全部词库" }
        if packId.hasPrefix(GlossaryPack.multiPrefix) {
            let count = GlossaryPack.selectedPackIds(from: packId, allPackIds: state.glossaryPacks.map(\.id)).count
            return count > 0 ? "已选 \(count) 个词库" : "全部词库"
        }
        return state.glossaryPacks.first(where: { $0.id == packId })?.name ?? "词库"
    }

    // MARK: Centered page bar (Unified Frosted Optical Glass Dock + Draggable Sliding Lens)

    private var workspacePages: some View {
        let isDark = colorScheme == .dark
        let trackShape = Capsule(style: .continuous)

        return ZStack {
            BilineOpticalSlidingLensBar(
                options: SidebarSection.allCases,
                selection: $state.selectedSection,
                cornerRadius: 15,
                spacing: 4,
                accent: BilineTheme.warmGold,
                commitsLiveWhileDragging: true,
                onBeforeSwitch: {
                    if let owner = state.workspaceHost?.window { state.studioFocus.resign(in: owner) }
                }
            ) { section, isSelected, isHovering in
                HStack(spacing: 5.5) {
                    Image(systemName: section.systemImage)
                        .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                    Text(section.title)
                        .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                        .lineLimit(1)
                    if section == .glossary {
                        Text("\(state.glossary.count)")
                            .font(.system(size: 10, weight: .semibold).monospacedDigit())
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(
                                isSelected
                                    ? BilineTheme.warmGold.opacity(isDark ? 0.24 : 0.18)
                                    : BilineTheme.textMuted.opacity(0.16)
                            )
                            .clipShape(Capsule())
                    }
                    if section == .studio, let task = state.liveTask, task.phase != .completed {
                        Circle()
                            .fill(task.phase == .failed ? BilineTheme.red : BilineTheme.warmGold)
                            .frame(width: 6, height: 6)
                    }
                }
                .foregroundStyle(
                    isSelected
                        ? (isDark ? Color.white : Color(hex: "#1C1610"))
                        : (isHovering ? BilineTheme.paperWhite : BilineTheme.textSecondary)
                )
            }
            .frame(width: 452, height: 30)
            .padding(3)
            .background {
                trackShape.fill(
                    LinearGradient(
                        colors: isDark
                            ? [Color(hex: "#211F27").opacity(0.94), Color(hex: "#18171E").opacity(0.96)]
                            : [Color(hex: "#EAE4D8").opacity(0.95), Color(hex: "#E2DACB").opacity(0.95)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            }
            .overlay(
                trackShape.strokeBorder(
                    LinearGradient(
                        colors: isDark
                            ? [Color.white.opacity(0.18), BilineTheme.warmGold.opacity(0.24), Color.white.opacity(0.08)]
                            : [Color.white.opacity(0.95), BilineTheme.border.opacity(0.92), BilineTheme.warmGold.opacity(0.22)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.9
                )
            )
            .shadow(color: Color.black.opacity(isDark ? 0.28 : 0.07), radius: 10, y: 2)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 46)
        .overlay(alignment: .trailing) {
            HStack(spacing: 8) {
                if let project = state.activeProject {
                    Text(compactGlossaryLabel(for: project.selectedGlossaryPackId)).lineLimit(1)
                }
                if state.isTemporarySession {
                    #if BILINE_OFFLINE_TESTS
                    Label("离线", systemImage: "network.slash")
                    #else
                    Text("临时会话")
                    #endif
                }
            }
            .font(.system(size: 10.5))
            .foregroundStyle(BilineTheme.textMuted)
            .frame(maxWidth: 216, alignment: .trailing)
            .padding(.horizontal, 16)
            .allowsHitTesting(false)
        }
        .background {
            LinearGradient(
                colors: isDark
                    ? [Color(hex: "#1B1920"), Color(hex: "#15141A")]
                    : [Color(hex: "#F7F4ED"), Color(hex: "#F1ECE2")],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        .overlay(alignment: .top) {
            Rectangle()
                .fill(
                    LinearGradient(
                        colors: [
                            Color.clear,
                            BilineTheme.warmGold.opacity(isDark ? 0.26 : 0.22),
                            BilineTheme.teal.opacity(isDark ? 0.18 : 0.14),
                            Color.clear,
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                )
                .frame(height: 0.8)
        }
    }

    @ViewBuilder
    private var contentRouter: some View {
        switch state.selectedSection {
        case .studio:
            StudioWorkspaceView()
        case .glossary:
            GlossaryStudioView()
        case .records:
            RecordsHubView()
        case .settings:
            SettingsPageView()
        }
    }
}
