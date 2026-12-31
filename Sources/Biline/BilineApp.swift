import SwiftUI
import AppKit
import UniformTypeIdentifiers
import BilineCore

// MARK: - Focused Window AppState Key (Enables Independent Multi-Window Menu Commands)

private struct ActiveAppStateKey: FocusedValueKey {
    typealias Value = AppState
}

private struct CanUndoSubtitleKey: FocusedValueKey {
    typealias Value = Bool
}

extension FocusedValues {
    var canUndoSubtitle: Bool? {
        get { self[CanUndoSubtitleKey.self] }
        set { self[CanUndoSubtitleKey.self] = newValue }
    }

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

    func applicationDidBecomeActive(_ notification: Notification) {
        UpdateController.shared.scheduleForegroundCheckIfDue()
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
        if unresolved { lines.append("有修改尚未保存，请先另存或导出。") }
        if temporary { lines.append("临时工程和词库会丢失，请先导出字幕和术语。") }
        warning.informativeText = lines.joined(separator: "\n")
        warning.addButton(withTitle: "返回应用")
        warning.addButton(withTitle: "仍然退出")
        return warning.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
    }
}

@main
enum BilineEntryPoint {
    @MainActor
    static func main() {
        if CommandLine.arguments.dropFirst().contains(BurnEncodingSession.workerFlag) {
            BurnEncodingSession.runWorker()
        }
        BilineApp.main()
    }
}

struct BilineApp: App {
    @NSApplicationDelegateAdaptor(BilineAppDelegate.self) var appDelegate
    @FocusedValue(\.activeAppState) private var focusedState
    @FocusedValue(\.canUndoSubtitle) private var canUndoSubtitle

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
            BilineMenuCommands(focusedState: focusedState, canUndoSubtitle: canUndoSubtitle == true)
        }
    }
}

struct BilineMenuCommands: Commands {
    let focusedState: AppState?
    let canUndoSubtitle: Bool
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("导入素材…") {
                focusedState?.showImportSheet = true
            }
            .keyboardShortcut("n", modifiers: .command)

            Button("新建独立窗口") {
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
                UpdateController.shared.checkNow(presentSheetIfAvailable: true)
            }
        }
        CommandMenu("视图与外观") {
            Button("返回上一页") { _ = focusedState?.navigateBack() }
                .keyboardShortcut("[", modifiers: .command)
            Button("前进下一页") { _ = focusedState?.navigateForward() }
                .keyboardShortcut("]", modifiers: .command)
            Divider()
            Button("切换字幕索引") { focusedState?.toggleSubtitleIndex() }
                .keyboardShortcut("l", modifiers: [.command, .shift])
            Divider()
            ForEach(AppAppearanceMode.allCases, id: \.self) { mode in
                Button("外观：\(mode.label)") {
                    AppState.setApplicationAppearance(mode, in: .sharedAppStore)
                }
            }
            Divider()
            Button("放大查阅 (⇧F / P)") {
                focusedState?.toggleCinemaPreview()
            }
        }
        CommandMenu("字幕精校") {
            Button("播放 / 暂停 (Space)") { focusedState?.togglePlayPause() }
                .keyboardShortcut("k", modifiers: .command)
            Button("静音 / 取消静音") { focusedState?.toggleMute() }
                .keyboardShortcut("m", modifiers: [.command, .shift])
            Button("循环当前句") { focusedState?.loopActiveCue.toggle() }
                .keyboardShortcut("l", modifiers: .command)
            Divider()
            Button("设为入点 (Q / [)") {
                guard focusedState?.canTriggerStudioMenuEdit == true else { return }
                focusedState?.setActiveCueStartToPlayhead()
            }
            Button("设为出点 (W / ])") {
                guard focusedState?.canTriggerStudioMenuEdit == true else { return }
                focusedState?.setActiveCueEndToPlayhead()
            }
            Button("拆分字幕 (C / ⌘B)") {
                guard focusedState?.canTriggerStudioMenuEdit == true else { return }
                focusedState?.splitCueAtPlayheadOrSelected()
            }
                .keyboardShortcut("b", modifiers: .command)
            Button("与下一句合并") {
                guard focusedState?.canTriggerStudioMenuEdit == true else { return }
                focusedState?.mergeSelectedWithNext()
            }
                .keyboardShortcut("m", modifiers: .command)
            Button("切换磁吸 (N)") { focusedState?.toggleMagneticSnap() }
            Button("显示全片 (⇧Z)") { focusedState?.requestTimelineZoomFit() }
            Button("波形对齐") {
                guard focusedState?.canTriggerStudioMenuEdit == true else { return }
                focusedState?.snapAllCuesToWaveform()
            }
            Divider()
            Button("查漏补转…") { focusedState?.openGapRescueSheet() }
                .keyboardShortcut("g", modifiers: [.command, .shift])
            Button("碎句合并…") { focusedState?.openSmartMergeSheet() }
                .keyboardShortcut("m", modifiers: [.command, .option])
            Button("撤销字幕操作") { _ = focusedState?.undoSubtitleFromMenu() }
                .keyboardShortcut("z", modifiers: .command)
                .disabled(!canUndoSubtitle)
            Button("局部复审…") { focusedState?.openPendingDeltaPolishSheet() }
                .keyboardShortcut("d", modifiers: [.command, .shift])
            Divider()
            Button("仅重译当前句") {
                guard focusedState?.canTriggerStudioMenuEdit == true else { return }
                focusedState?.retranslateSelectedCueOnly()
            }
                .keyboardShortcut("r", modifiers: [.command, .shift])
            Button("翻译与审校…") { focusedState?.openTranslateSheet() }
                .keyboardShortcut("t", modifiers: .command)
            Button("仅审校译文…") { focusedState?.openEditorialSheet() }
                .keyboardShortcut("p", modifiers: [.command, .shift])
            Button("样式排版") {
                focusedState?.selectedSection = .studio
                focusedState?.showStyleInspector.toggle()
            }
            .keyboardShortcut("y", modifiers: .command)
            Button("导出与烧录…") { focusedState?.showExportSheet = true }
                .keyboardShortcut("e", modifiers: .command)
        }
    }
}

/// Each window owns an independent AppState (isolated AVPlayer, activeProject, cues, runningTaskHandle & liveTask)
/// while sharing one thread-safe WAL SQLiteStore and cross-window live sync notifications.
struct WorkspaceWindowRoot: View {
    @StateObject private var state: AppState
    @ObservedObject private var updater = UpdateController.shared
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
            // The reference stays the same on deletion. Publish the availability
            // separately so the menu updates before the next key or focus change.
            .focusedSceneValue(\.canUndoSubtitle,
                state.canUndoCueBatchOperation && !state.isBusy && state.saveProblem == nil
                    && state.isStudioInteractionActive && !updater.showUpdateSheet)
            .preferredColorScheme(state.preferredSwiftUIScheme)
            .frame(minWidth: 1080, minHeight: 700)
            .navigationTitle(windowTitle)
            .protectingDraft(state.protectsDraft)
            .onAppear {
                WorkspaceExitGuard.shared.register(state)
                AppState.applyAppearance(state.settings.appearanceMode)
            }
            .onDisappear {
                state.stopWorkspaceChecks()
                WorkspaceExitGuard.shared.unregister(state)
            }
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
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .otherMouseDown, .otherMouseUp]) { [weak self] event in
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

            // Mouse side buttons (Button 4 = Back, Button 5 = Forward) work globally across every page
            if event.type == .otherMouseDown {
                if event.buttonNumber == 3 || event.buttonNumber == 4 {
                    return nil
                }
                return event
            }
            if event.type == .otherMouseUp {
                if event.buttonNumber == 3 {
                    Task { @MainActor in _ = state.navigateBack() }
                    return nil
                }
                if event.buttonNumber == 4 {
                    Task { @MainActor in _ = state.navigateForward() }
                    return nil
                }
                return event
            }

            // Suppress accidental blue focus ring on topbar menus/buttons whenever user clicks or switches views
            if event.type == .leftMouseDown {
                WorkspaceAnchor.suppressNonTextFocusRings(in: hostWindow)
                if state.selectedSection == .studio || state.showCinemaPreview {
                    state.studioFocus.click(in: hostWindow, at: event.locationInWindow, cinema: state.showCinemaPreview)
                }
                return event
            }

            // Global Cmd+[ / Cmd+] page navigation back & forward (even outside Studio)
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if event.type == .keyDown && mods == .command {
                let rawChar = event.charactersIgnoringModifiers?.lowercased() ?? ""
                if rawChar == "[" && !StudioFocus.editing(hostWindow.firstResponder) {
                    Task { @MainActor in _ = state.navigateBack() }
                    return nil
                }
                if rawChar == "]" && !StudioFocus.editing(hostWindow.firstResponder) {
                    Task { @MainActor in _ = state.navigateForward() }
                    return nil
                }
            }

            guard state.selectedSection == .studio || state.showCinemaPreview else { return event }
            switch state.studioFocus.route(in: hostWindow, key: event.keyCode, modifiers: mods,
                                            repeating: event.isARepeat) {
            case .consumed: return nil
            case .editor: return event
            case .shortcuts: break
            }
            if mods == .command, event.charactersIgnoringModifiers?.lowercased() == "z",
               state.canUndoCueBatchOperation, !state.showCinemaPreview {
                if !event.isARepeat { state.undoLastCueBatchOperation() }
                return nil
            }
            if event.keyCode == 51, mods == .command, !state.showCinemaPreview {
                if !event.isARepeat { state.deleteCues(ids: state.visibleDeletionIDs) }
                return nil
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
    @ObservedObject private var updater = UpdateController.shared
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
                        Text("单条进工作台，多条进批量队列。")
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
        .sheet(isPresented: $state.showGapRescueSheet) {
            GapRescueSheet()
                .environmentObject(state)
                .preferredColorScheme(state.preferredSwiftUIScheme)
        }
        .sheet(isPresented: $state.showSmartMergeSheet) {
            SmartMergeReviewSheet()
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
        .sheet(isPresented: $updater.showUpdateSheet) {
            UpdateReleaseSheet(updater: updater) {
                updater.showUpdateSheet = false
                state.openSettings(tab: .updatesAndAbout)
            }
            .preferredColorScheme(state.preferredSwiftUIScheme)
        }
        .onChange(of: updater.upToDateFeedbackNonce) { _, _ in
            state.showToast("当前已是最新版本 v\(updater.currentVersion)")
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
            await state.handleDroppedFileURLs(collected, allowAutoNewWindow: false) { newProjectId in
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
        let isChineseDirect = state.isChineseDirectMode
        let translatedCount = state.translatedCueCount
        let untranslatedCount = state.untranslatedCueIndices.count
        let needTranscribe = hasVideo && !hasCues
        let needTranslate = !isChineseDirect && hasCues && untranslatedCount > 0
        let allTranslated = hasCues && translatedCount == state.cues.count
        let isTranscribing = state.liveTask?.phase == .running && state.liveTask?.kind == .transcribe
        let isTranslating = state.liveTask?.phase == .running && state.liveTask?.kind == .translate
        let isPolishing = state.liveTask?.phase == .running && state.liveTask?.kind == .editorial
        let isBurning = state.liveTask?.phase == .running && state.liveTask?.kind == .burn
        let polishedCount = state.polishedCueCount

        return HStack(spacing: compact ? 8 : 12) {
            // Group 1 (Left): Brand + Calm Project Menu (Specs, Folder & Mode Switch Tucked Cleanly Inside)
            Menu {
                if let p = state.activeProject {
                    Text(String(format: "规格：%d×%d · %.2f fps · %d 句", p.width, p.height, p.fps, state.cues.count))
                    if let srcDir = state.activeProjectSourceDirectoryLabel(p) {
                        Text("目录：\(srcDir)")
                    }
                    Divider()
                    Menu("出片模式：\(p.workflowMode.label)") {
                        ForEach(ProjectWorkflowMode.allCases) { mode in
                            Button {
                                state.setWorkflowMode(mode)
                            } label: {
                                HStack {
                                    Text("\(mode.label)（\(mode.summary)）")
                                    if p.workflowMode == mode { Image(systemName: "checkmark") }
                                }
                            }
                        }
                    }
                    if !state.isWelcomeSampleProject {
                        Divider()
                        Button {
                            state.revealProjectFolderSmart(p)
                        } label: {
                            Label("工程文件夹", systemImage: "folder")
                        }
                        Button {
                            state.revealProjectWorkspaceInFinder(p)
                        } label: {
                            Label("缓存文件夹", systemImage: "tray.full")
                        }
                        Button {
                            state.copyProjectSourcePath(p)
                        } label: {
                            Label("复制原片路径", systemImage: "doc.on.doc")
                        }
                    }
                    Divider()
                }
                Button {
                    state.selectedRecordsTab = .library
                    state.selectedSection = .records
                } label: {
                    Label("历史工程…", systemImage: "clock.arrow.circlepath")
                }
                Button {
                    state.selectedRecordsTab = .batch
                    state.selectedSection = .records
                } label: {
                    Label("批量流水线…", systemImage: "square.stack.3d.up")
                }
            } label: {
                HStack(spacing: 8) {
                    RoundedRectangle(cornerRadius: 7)
                        .fill(Color(hex: "#1E1D24"))
                        .frame(width: 26, height: 26)
                        .overlay(
                            VStack(spacing: 2.5) {
                                Capsule().fill(Color(hex: "#F6C95E")).frame(width: 13, height: 2.8)
                                Capsule().fill(Color(hex: "#F4F2EC")).frame(width: 9, height: 2.0)
                            }
                        )
                    Text(state.activeProject?.title ?? "Biline · 字轨")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(BilineTheme.paperWhite)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: compact ? 160 : 210, alignment: .leading)
                    if let p = state.activeProject {
                        Text(isChineseDirect ? "中文直出" : (hasCues ? "\(translatedCount)/\(state.cues.count)" : "待转写"))
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundColor(isChineseDirect ? BilineTheme.teal : (allTranslated ? BilineTheme.green : BilineTheme.textMuted))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background((isChineseDirect ? BilineTheme.teal : BilineTheme.textMuted).opacity(0.12))
                            .clipShape(Capsule())
                            .help(String(format: "%d×%d · %.2f fps", p.width, p.height, p.fps))
                    }
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundColor(BilineTheme.textMuted)
                }
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .focusEffectDisabled()
            .help("查看视频、切换模式或打开历史工程")

            // Group 2: Subtitle Index Toggle (⇧⌘L)
            Button { state.toggleSubtitleIndex() } label: {
                HStack(spacing: 4) {
                    Image(systemName: "sidebar.left")
                    if !compact { Text("字幕") }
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
            .help("展开或收起左侧字幕索引（⇧⌘L）")

            Spacer(minLength: 4)

            // Group 3 (Center): Calm Sequential Creation Steps (Auto-adapts for Chinese-Direct Mode!)
            if hasProject {
                let isTranslatingOrPolishing = isTranslating || isPolishing
                let step1Next = needTranscribe
                let step2Next = !needTranscribe && needTranslate
                let step3Next = allTranslated && !state.showStyleInspector
                let translatePolishBadge: String? = {
                    if isChineseDirect { return polishedCount > 0 ? "已轻校" : nil }
                    if untranslatedCount > 0 { return step2Next ? "\(untranslatedCount)" : "\(untranslatedCount)" }
                    if polishedCount > 0 { return "已审" }
                    return nil
                }()
                HStack(spacing: 3) {
                    workflowPill(
                        title: "1 转写",
                        systemImage: hasCues ? "checkmark.circle.fill" : "waveform",
                        iconTint: hasCues ? BilineTheme.green : (step1Next ? Color(hex: "#191510") : BilineTheme.textSecondary),
                        isHighlighted: step1Next || isTranscribing,
                        isPrimaryNextStep: step1Next && !isTranscribing,
                        isRunning: isTranscribing,
                        badge: nil,
                        disabled: !hasVideo
                    ) {
                        state.selectedSection = .studio
                        state.openTranscribeFlow()
                    }
                    .help("语音转文字：支持云端 API 或本机离线 Whisper")

                    Image(systemName: "chevron.right")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundColor(BilineTheme.textMuted.opacity(0.6))

                    if isChineseDirect {
                        workflowPill(
                            title: "错字轻校",
                            systemImage: polishedCount > 0 ? "checkmark.circle.fill" : "wand.and.stars",
                            iconTint: polishedCount > 0 ? BilineTheme.green : BilineTheme.teal,
                            isHighlighted: isPolishing,
                            isPrimaryNextStep: false,
                            isRunning: isPolishing,
                            badge: translatePolishBadge,
                            disabled: !hasCues
                        ) {
                            state.selectedSection = .studio
                            state.openEditorialSheet()
                        }
                        .help("中文直出跳过翻译，可校对错字和标点")
                    } else {
                        workflowPill(
                            title: "2 翻译",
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
                        .help("翻译与智能审校（⌘T）")
                    }

                    Image(systemName: "chevron.right")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundColor(BilineTheme.textMuted.opacity(0.6))

                    workflowPill(
                        title: isChineseDirect ? "2 样式" : "3 样式",
                        systemImage: "textformat.size",
                        iconTint: state.showStyleInspector ? BilineTheme.warmGold : (step3Next ? BilineTheme.warmGold : BilineTheme.paperWhite.opacity(0.85)),
                        isHighlighted: state.showStyleInspector || step3Next,
                        isPrimaryNextStep: false,
                        isRunning: false,
                        badge: state.showStyleInspector ? "开" : nil,
                        disabled: false
                    ) {
                        state.selectedSection = .studio
                        withAnimation(.easeInOut(duration: 0.18)) {
                            state.showStyleInspector.toggle()
                        }
                    }
                    .help("样式与字号排版（⌘Y）")
                }
                .padding(3)
                .background(BilineTheme.cardBg)
                .overlay(Capsule().stroke(BilineTheme.border, lineWidth: 1))
                .clipShape(Capsule())
            }

            Spacer(minLength: 8)

            // Non-intrusive top-right update indicator (never pops uninvited modal during editing!)
            topBarUpdateBadge

            // Group 4 + 5 (Right): Calm Import + Primary Warm-Gold Export CTA (Demoted New-Window/Theme/Glossary clutter)
            Button {
                state.showImportSheet = true
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "plus")
                        .font(.system(size: 12, weight: .semibold))
                    Text("导入")
                        .font(.system(size: 13, weight: .semibold))
                }
                .foregroundColor(BilineTheme.paperWhite)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(BilineTheme.cardBg)
                .overlay(Capsule().stroke(BilineTheme.border, lineWidth: 1))
                .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .help("导入视频、字幕或 YouTube 链接 · ⌘N")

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
                            .font(.system(size: 12, weight: .semibold))
                    }
                    Text(isBurning ? "烧录中…" : "导出")
                        .font(.system(size: 13, weight: .bold))
                }
                .foregroundColor(.white)
                .padding(.horizontal, 14)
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
            .help("导出字幕、逐字稿或硬件烧录成片（⌘E）")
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

    @ViewBuilder
    private var topBarUpdateBadge: some View {
        let isDark = colorScheme == .dark
        switch updater.state {
        case .available(let release) where !updater.isSkipped(release):
            Button {
                updater.openUpdateSheet()
            } label: {
                HStack(spacing: 5.5) {
                    Circle()
                        .fill(Color(hex: "#E5484D"))
                        .frame(width: 6.5, height: 6.5)
                    Image(systemName: "sparkles")
                        .font(.system(size: 11, weight: .bold))
                    Text("v\(release.version) 可更新")
                        .font(.system(size: 12.5, weight: .bold))
                }
                .foregroundColor(isDark ? Color(hex: "#F8D578") : Color(hex: "#8A4700"))
                .padding(.horizontal, 11)
                .padding(.vertical, 5.5)
                .background(
                    LinearGradient(
                        colors: isDark
                            ? [Color(hex: "#F6C95E").opacity(0.24), Color(hex: "#D99B26").opacity(0.16)]
                            : [Color(hex: "#FDE7B2").opacity(0.92), Color(hex: "#F7D382").opacity(0.84)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .overlay(
                    Capsule().stroke(
                        isDark ? Color(hex: "#F6C95E").opacity(0.75) : Color(hex: "#C97A16").opacity(0.68),
                        lineWidth: 1.0
                    )
                )
                .clipShape(Capsule())
                .shadow(color: Color(hex: "#C97A16").opacity(isDark ? 0.22 : 0.16), radius: 4, y: 1)
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .help("查看 v\(release.version) 更新说明")

        case .downloading(let progress):
            Button {
                updater.openUpdateSheet()
            } label: {
                HStack(spacing: 5) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("更新中 \(Int((progress * 100).rounded()))%")
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                }
                .foregroundColor(BilineTheme.warmGold)
                .padding(.horizontal, 10)
                .padding(.vertical, 5.5)
                .background(BilineTheme.warmGold.opacity(0.12))
                .overlay(Capsule().stroke(BilineTheme.warmGold.opacity(0.45), lineWidth: 0.8))
                .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .help("更新下载中，点此查看或取消")

        case .installing:
            HStack(spacing: 5) {
                ProgressView()
                    .controlSize(.mini)
                Text("验签安装中…")
                    .font(.system(size: 12, weight: .semibold))
            }
            .foregroundColor(BilineTheme.warmGold)
            .padding(.horizontal, 10)
            .padding(.vertical, 5.5)
            .background(BilineTheme.warmGold.opacity(0.12))
            .clipShape(Capsule())

        case .installedInFinder(let url):
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 11.5))
                    Text("更新包已就绪")
                        .font(.system(size: 12, weight: .semibold))
                }
                .foregroundColor(BilineTheme.green)
                .padding(.horizontal, 10)
                .padding(.vertical, 5.5)
                .background(BilineTheme.green.opacity(0.14))
                .overlay(Capsule().stroke(BilineTheme.green.opacity(0.45), lineWidth: 0.8))
                .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .help("已在访达就绪，点击定位更新后的 Biline.app")

        default:
            EmptyView()
        }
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
                HStack(spacing: 6) {
                    Image(systemName: section.systemImage)
                        .font(.system(size: 13.5, weight: isSelected ? .bold : .medium))
                    Text(section.title)
                        .font(.system(size: 13.5, weight: isSelected ? .bold : .semibold))
                        .lineLimit(1)
                    if section == .glossary {
                        Text("\(state.glossary.count)")
                            .font(.system(size: 11, weight: .semibold).monospacedDigit())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(
                                isSelected
                                    ? BilineTheme.warmGold.opacity(isDark ? 0.24 : 0.18)
                                    : BilineTheme.textMuted.opacity(0.16)
                            )
                            .clipShape(Capsule())
                    }
                    if section == .records && !BatchPipelineStore.shared.items.isEmpty {
                        Text("\(BatchPipelineStore.shared.items.count)")
                            .font(.system(size: 11, weight: .bold).monospacedDigit())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(
                                BatchPipelineStore.shared.isRunning
                                    ? BilineTheme.warmGold.opacity(0.32)
                                    : BilineTheme.textMuted.opacity(0.18)
                            )
                            .clipShape(Capsule())
                    }
                    if section == .studio, let task = state.liveTask, task.phase != .completed {
                        Circle()
                            .fill(task.phase == .failed ? BilineTheme.red : BilineTheme.warmGold)
                            .frame(width: 6.5, height: 6.5)
                    }
                    if section == .settings && updater.unskippedAvailableRelease != nil {
                        Circle()
                            .fill(Color(hex: "#E5484D"))
                            .frame(width: 7.5, height: 7.5)
                            .overlay(
                                Circle()
                                    .stroke(isDark ? Color(hex: "#1C1A22") : Color(hex: "#F5F0E6"), lineWidth: 1.2)
                            )
                    }
                }
                .foregroundStyle(
                    isSelected
                        ? (isDark ? Color.white : Color(hex: "#1C1610"))
                        : (isHovering ? BilineTheme.paperWhite : BilineTheme.textSecondary)
                )
            }
            .frame(width: 520, height: 35)
            .padding(3.5)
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
        .frame(height: 52)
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
            .font(.system(size: 12))
            .foregroundStyle(BilineTheme.textSecondary)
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

// MARK: - Non-Intrusive Update Release Notes & Background Update Sheet

private struct UpdateReleaseSheet: View {
    @ObservedObject var updater: UpdateController
    let onOpenSettings: () -> Void
    @Environment(\.dismiss) private var dismiss

    private var activeRelease: UpdateRelease? {
        if case .available(let r) = updater.state { return r }
        return updater.pendingRelease
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Header
            HStack(alignment: .center, spacing: 14) {
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color(hex: "#26211B"), Color(hex: "#15120F")],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 48, height: 48)
                    .overlay(
                        VStack(spacing: 4) {
                            Capsule().fill(Color(hex: "#F6C95E")).frame(width: 24, height: 4.5)
                            Capsule().fill(Color(hex: "#F4F2EC")).frame(width: 17, height: 3.5)
                        }
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                            .stroke(BilineTheme.warmGold.opacity(0.45), lineWidth: 1)
                    )

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(activeRelease.map { "发现新版本 v\($0.version)" } ?? "Biline · 字轨软件更新")
                            .font(.system(size: 17, weight: .bold))
                            .foregroundColor(BilineTheme.paperWhite)
                        if updater.verifiesSignatures {
                            PillBadge(text: "Ed25519 + SHA-256", color: BilineTheme.green)
                        }
                    }
                    HStack(spacing: 8) {
                        Text("当前版本 v\(updater.currentVersion)")
                            .font(.system(size: 12.5))
                            .foregroundColor(BilineTheme.textSecondary)
                        if let rel = activeRelease, rel.size > 0 {
                            Text("·")
                                .foregroundColor(BilineTheme.textMuted)
                            Text("安装包 \(ByteCountFormatter.string(fromByteCount: Int64(rel.size), countStyle: .file))")
                                .font(.system(size: 12.5))
                                .foregroundColor(BilineTheme.textSecondary)
                        }
                    }
                }
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(BilineTheme.textSecondary)
                        .frame(width: 26, height: 26)
                        .background(BilineTheme.cardBg)
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
            }

            // Release Notes Card
            if let rel = activeRelease {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("本版更新内容")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(BilineTheme.warmGold)
                        Spacer()
                        Button("查看发布页 ↗") {
                            if let url = URL(string: "https://github.com/YIFO98/Biline/releases/tag/v\(rel.version)") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(BilineTheme.teal)
                        .focusEffectDisabled()
                    }

                    ScrollView {
                        VStack(alignment: .leading, spacing: 7) {
                            let lines = rel.displayNotes
                                .split(separator: "\n", omittingEmptySubsequences: false)
                                .map(String.init)
                            if lines.allSatisfy({ $0.trimmingCharacters(in: .whitespaces).isEmpty }) {
                                Text("包含功能升级与体验优化，建议更新。")
                                    .font(.system(size: 13))
                                    .foregroundColor(BilineTheme.textSecondary)
                            } else {
                                ForEach(Array(lines.enumerated()), id: \.offset) { _, rawLine in
                                    let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
                                    if trimmed.isEmpty {
                                        Spacer().frame(height: 2)
                                    } else if trimmed.hasPrefix("![") || trimmed.hasPrefix("|") {
                                        EmptyView()
                                    } else if trimmed.hasPrefix("## ") || trimmed.hasPrefix("### ") {
                                        Text(trimmed.replacingOccurrences(of: "### ", with: "").replacingOccurrences(of: "## ", with: ""))
                                            .font(.system(size: 13.5, weight: .bold))
                                            .foregroundColor(BilineTheme.paperWhite)
                                            .padding(.top, 4)
                                    } else if trimmed.hasPrefix("# ") {
                                        EmptyView()
                                    } else {
                                        Text(Self.renderInlineMarkdown(trimmed))
                                            .font(.system(size: 13))
                                            .foregroundColor(BilineTheme.paperWhite.opacity(0.92))
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                    }
                    .frame(height: 240)
                    .background(BilineTheme.panelBg)
                    .overlay(RoundedRectangle(cornerRadius: 11).stroke(BilineTheme.borderSubtle, lineWidth: 0.9))
                    .clipShape(RoundedRectangle(cornerRadius: 11))
                }
            }

            // Live Progress / Status Strip
            switch updater.state {
            case .downloading(let progress):
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("正在后台下载更新包…")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(BilineTheme.paperWhite)
                        Spacer()
                        Text("\(Int((progress * 100).rounded()))%")
                            .font(.system(size: 13, weight: .bold, design: .monospaced))
                            .foregroundColor(BilineTheme.warmGold)
                    }
                    ProgressView(value: progress)
                        .tint(BilineTheme.warmGold)
                    Text("关闭后可在右上角看进度。")
                        .font(.system(size: 11.5))
                        .foregroundColor(BilineTheme.textMuted)
                }
                .padding(12)
                .background(BilineTheme.warmGold.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 10))

            case .installing:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在校验 Ed25519 签名与 SHA-256 并平滑替换重启…")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(BilineTheme.warmGold)
                }
                .padding(10)

            case .failed(let msg):
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(BilineTheme.red)
                    Text(msg)
                        .font(.system(size: 12.5))
                        .foregroundColor(BilineTheme.red)
                }

            default:
                EmptyView()
            }

            Divider().background(BilineTheme.borderSubtle)

            // Footer Actions
            HStack(spacing: 10) {
                if case .downloading = updater.state {
                    Button("取消下载", role: .destructive) {
                        updater.cancelDownload()
                    }
                    .buttonStyle(.bordered)
                    Spacer()
                    Button("后台继续下载") {
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(BilineTheme.warmGoldDim)
                } else {
                    Button("跳过此版本") {
                        updater.skipCurrentRelease()
                        dismiss()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12.5))
                    .foregroundColor(BilineTheme.textMuted)
                    .focusEffectDisabled()

                    Button("更新与关于") {
                        onOpenSettings()
                    }
                    .buttonStyle(.bordered)

                    Spacer()

                    Button("稍后提醒") {
                        dismiss()
                    }
                    .buttonStyle(.bordered)

                    Button {
                        updater.downloadAndInstall(runInBackground: true)
                    } label: {
                        Label("下载并更新", systemImage: "arrow.down.circle.fill")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(BilineTheme.warmGoldDim)
                    .disabled(updater.isBusy || activeRelease == nil)
                }
            }
        }
        .padding(22)
        .frame(width: 560)
        .background(BilineTheme.canvasBg)
    }

    private static func renderInlineMarkdown(_ line: String) -> AttributedString {
        if let attr = try? AttributedString(markdown: line) {
            return attr
        }
        return AttributedString(line)
    }
}
