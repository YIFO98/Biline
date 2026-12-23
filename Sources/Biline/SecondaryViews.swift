import SwiftUI
import AppKit
import UniformTypeIdentifiers
import BilineCore

// MARK: - Unified Records Hub (Project History + Local Cache Cleanup + Task Queue + Usage Ledger)

struct RecordsHubView: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("", selection: $state.selectedRecordsTab) {
                    ForEach(RecordsTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 280)

                Spacer()

                Text(String(format: "本月实花 $%.4f · 缓存省 $%.4f", state.monthSpendUSD, state.totalSavedByCacheUSD))
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundColor(BilineTheme.textSecondary)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            .background(BilineTheme.panelBg)

            Divider().background(BilineTheme.border)

            switch state.selectedRecordsTab {
            case .library:
                ProjectLibraryView()
            case .queue:
                QueueView()
            case .ledger:
                LedgerView()
            }
        }
        .background(BilineTheme.canvasBg)
    }
}

// MARK: - Project History & Local History File Cleanup

struct ProjectLibraryView: View {
    @EnvironmentObject var state: AppState
    @Environment(\.openWindow) private var openWindow
    @State private var isDropTargeted = false
    @State private var historySearch = ""
    @State private var showClearAllSheet = false
    @State private var alsoTrashLocalFiles = false

    private var filteredProjects: [BilineProject] {
        let q = historySearch.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty { return state.projects }
        return state.projects.filter {
            $0.title.localizedCaseInsensitiveContains(q) || ($0.videoPath ?? "").localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        let totalCacheBytes = state.totalManagedWorkBytes()
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("工程历史与本地缓存管理")
                            .font(.system(size: 20, weight: .bold))
                            .foregroundColor(BilineTheme.paperWhite)
                        Text("拖入视频或字幕导入后直接进入一体式工作台；可随时清空历史记录或将 Biline 内部工作缓存移入废纸篓（绝不删原视频）。")
                            .font(.system(size: 12))
                            .foregroundColor(BilineTheme.textSecondary)
                    }
                    Spacer()

                    if !state.projects.isEmpty {
                        Button(role: .destructive) {
                            alsoTrashLocalFiles = false
                            showClearAllSheet = true
                        } label: {
                            Label("清空全部历史…", systemImage: "trash")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                    }

                    Button {
                        state.showImportSheet = true
                    } label: {
                        Label("新建 / 导入素材", systemImage: "plus.circle.fill")
                            .font(.system(size: 12.5, weight: .semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(BilineTheme.warmGoldDim)
                }

                // Drag & Drop Quick Ingest Card
                VStack(spacing: 8) {
                    Image(systemName: "arrow.down.doc.fill")
                        .font(.system(size: 24))
                        .foregroundColor(isDropTargeted ? BilineTheme.warmGold : BilineTheme.textSecondary)
                    Text("将 MP4 / MOV / MKV 视频，或同名字幕 SRT / VTT / ASS 拖到这里")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(BilineTheme.paperWhite)
                    Text("导入后直接进入一体式工作台，可自由选择语音转写、词库翻译、样式排版与硬字幕烧录")
                        .font(.system(size: 11.5))
                        .foregroundColor(BilineTheme.textMuted)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 20)
                .background(isDropTargeted ? BilineTheme.warmGold.opacity(0.10) : BilineTheme.panelBg)
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [6, 5]))
                        .foregroundColor(isDropTargeted ? BilineTheme.warmGold : BilineTheme.border)
                )
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .onTapGesture { state.showImportSheet = true }
                .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                    handleFileDrop(providers)
                }

                // Search + Storage Summary Row
                HStack(spacing: 10) {
                    Text("历史工程（\(filteredProjects.count)/\(state.projects.count)）")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(BilineTheme.paperWhite)

                    PillBadge(
                        text: "Biline 内部工作缓存：\(AppState.formatBytes(totalCacheBytes))",
                        color: totalCacheBytes > 0 ? BilineTheme.teal : BilineTheme.textMuted
                    )

                    Spacer()

                    HStack(spacing: 5) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 11))
                            .foregroundColor(BilineTheme.textMuted)
                        TextField("搜索历史工程…", text: $historySearch)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12))
                            .foregroundColor(BilineTheme.paperWhite)
                        if !historySearch.isEmpty {
                            Button { historySearch = "" } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 10.5))
                                    .foregroundColor(BilineTheme.textMuted)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(BilineTheme.panelBg)
                    .overlay(RoundedRectangle(cornerRadius: 7).stroke(BilineTheme.borderSubtle, lineWidth: 1))
                    .frame(width: 220)
                }

                if filteredProjects.isEmpty {
                    Text(state.projects.isEmpty ? "暂无历史工程，点击右上「新建 / 导入素材」开始。" : "未找到匹配「\(historySearch)」的工程。")
                        .font(.system(size: 13))
                        .foregroundColor(BilineTheme.textMuted)
                        .padding(.vertical, 20)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 340), spacing: 12)], spacing: 12) {
                        ForEach(filteredProjects) { project in
                            projectCard(project)
                        }
                    }
                }
            }
            .padding(20)
        }
        .background(BilineTheme.canvasBg)
        .sheet(isPresented: $showClearAllSheet) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 8) {
                    Image(systemName: "trash.circle.fill")
                        .font(.system(size: 22))
                        .foregroundColor(BilineTheme.red)
                    Text("清空全部工程历史记录")
                        .font(.system(size: 15.5, weight: .bold))
                        .foregroundColor(BilineTheme.paperWhite)
                }

                Text("将清空当前全部 \(state.projects.count) 个工程的字幕记录与关联任务。你的原始桌面/本地视频文件绝对不会被删除。")
                    .font(.system(size: 12.5))
                    .foregroundColor(BilineTheme.textSecondary)

                Toggle(isOn: $alsoTrashLocalFiles) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("同时将 Biline 本地工作缓存移入废纸篓（\(AppState.formatBytes(totalCacheBytes))）")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(BilineTheme.paperWhite)
                        Text("仅清理 Application Support/Biline/Work 下的音频切片、临时提取轨道与下载副本，走废纸篓可恢复。")
                            .font(.system(size: 11))
                            .foregroundColor(BilineTheme.textMuted)
                    }
                }
                .padding(10)
                .background(BilineTheme.panelBg)
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(BilineTheme.borderSubtle, lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 8))

                HStack {
                    Spacer()
                    Button("取消") { showClearAllSheet = false }
                        .buttonStyle(.bordered)
                    Button("确认清空", role: .destructive) {
                        showClearAllSheet = false
                        state.clearAllProjects(trashLocalFiles: alsoTrashLocalFiles)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(BilineTheme.red)
                }
            }
            .padding(20)
            .frame(width: 470)
            .background(BilineTheme.canvasBg)
            .preferredColorScheme(state.preferredSwiftUIScheme)
        }
    }

    private func projectCard(_ project: BilineProject) -> some View {
        let isActive = state.activeProject?.id == project.id
        let cacheBytes = state.projectLocalFilesBytes(for: project.id)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(project.title)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(BilineTheme.paperWhite)
                        .lineLimit(2)
                    Text("\(project.width)×\(project.height) · \(Int(project.fps.rounded()))fps · \(PacificTime.formatTimecode(ms: Int(project.durationSeconds * 1000)))")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(BilineTheme.textMuted)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 4) {
                    PillBadge(
                        text: project.sourceKind == "youtube" ? "YouTube" : "本地视频",
                        color: project.sourceKind == "youtube" ? BilineTheme.red : BilineTheme.teal
                    )
                    if cacheBytes > 0 {
                        PillBadge(text: "缓存 \(AppState.formatBytes(cacheBytes))", color: BilineTheme.warmGold)
                    }
                }
            }

            HStack(spacing: 5) {
                ForEach(PipelineStage.allCases, id: \.self) { st in
                    let act = project.plan[st]
                    Text(st.title)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(stageColor(act))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(stageColor(act).opacity(0.13))
                        .clipShape(Capsule())
                }
            }

            HStack(spacing: 6) {
                Text("更新于 \(PacificTime.shortTimestamp(project.updatedAt))")
                    .font(.system(size: 10.5))
                    .foregroundColor(BilineTheme.textMuted)
                Spacer()
                Button(isActive ? "进入工作台" : "打开") {
                    guard state.openProject(project) else { return }
                    state.selectedSection = .studio
                }
                .buttonStyle(.borderedProminent)
                .tint(isActive ? BilineTheme.warmGoldDim : BilineTheme.cardElevated)
                .controlSize(.small)

                Button {
                    openWindow(id: "workspace", value: WorkspaceTarget(projectID: project.id))
                } label: {
                    Image(systemName: "macwindow.badge.plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("在新的独立窗口中打开该工程（可与当前窗口同时并行转写/翻译/烧录）")

                if cacheBytes > 0 {
                    Button {
                        _ = state.trashProjectLocalFiles(for: project)
                    } label: {
                        Image(systemName: "sparkles.rectangle.stack")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("仅清理该工程的 Biline 本地缓存文件（移入废纸篓，保留工程记录与原视频）")
                }

                Menu {
                    Button("仅移除历史记录（保留本地缓存）") {
                        state.deleteProject(project, trashLocalFiles: false)
                    }
                    Button("移除记录 + 本地缓存移入废纸篓（不删原视频）", role: .destructive) {
                        state.deleteProject(project, trashLocalFiles: true)
                    }
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 11.5))
                        .foregroundColor(BilineTheme.textSecondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                        .background(BilineTheme.cardBg)
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(BilineTheme.borderSubtle, lineWidth: 1))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("移除工程记录或清理本地缓存")
            }
        }
        .padding(14)
        .background(isActive ? BilineTheme.cardSelectedBg : BilineTheme.panelBg)
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(isActive ? BilineTheme.warmGold.opacity(0.7) : BilineTheme.border, lineWidth: isActive ? 1.5 : 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private func stageColor(_ action: StageAction) -> Color {
        switch action {
        case .completed: return BilineTheme.green
        case .skipped: return BilineTheme.teal
        case .running: return BilineTheme.warmGold
        case .failed: return BilineTheme.red
        case .pending: return BilineTheme.textMuted
        }
    }

    private func handleFileDrop(_ providers: [NSItemProvider]) -> Bool {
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
}

// MARK: - Import & Smart-Skip Wizard Sheet

struct ImportWizardSheet: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var mode: String = "local"
    @State private var youtubeURL: String = ""
    @State private var selectedVideoURL: URL?
    @State private var selectedSubURL: URL?
    @State private var probe: MediaProbeResult?
    @State private var plan: PipelinePlan?
    @State private var probeError: String?
    @State private var isProbing = false
    @State private var probeGeneration = UUID()
    @State private var autoTranscribe = false
    @State private var autoTranslate = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("导入视频或字幕，进入一体式工作台")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundColor(BilineTheme.paperWhite)
                    Text("导入后默认直接进入工作台，由你自由选择何时语音转写、选用词库双语翻译、调样式与烧录。")
                        .font(.system(size: 12))
                        .foregroundColor(BilineTheme.textSecondary)
                }
                Spacer()
                Button("关闭") { dismiss() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }

            Picker("导入来源", selection: $mode) {
                Text("本地视频 / 字幕").tag("local")
                #if !BILINE_OFFLINE_TESTS
                Text("YouTube 链接（免费探测）").tag("youtube")
                #endif
            }
            .pickerStyle(.segmented)

            if mode == "local" {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("视频文件（支持 MP4 / MOV / MKV / M4V）")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundColor(BilineTheme.paperWhite)
                            Text(selectedVideoURL?.path ?? "未选择视频（如仅精校字幕可留空）")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(BilineTheme.textMuted)
                                .lineLimit(1)
                        }
                        Spacer()
                        Button("选择视频…") { pickVideoFile() }
                            .buttonStyle(.bordered)
                    }
                    .padding(10)
                    .background(BilineTheme.cardBg)
                    .clipShape(RoundedRectangle(cornerRadius: 8))

                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("外挂字幕（可选，自动搜索同名 SRT/VTT/ASS）")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundColor(BilineTheme.paperWhite)
                            Text(selectedSubURL?.path ?? "自动识别视频同目录同名字幕，也可手动指定")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(BilineTheme.textMuted)
                                .lineLimit(1)
                        }
                        Spacer()
                        Button("选择字幕…") { pickSubtitleFile() }
                            .buttonStyle(.bordered)
                    }
                    .padding(10)
                    .background(BilineTheme.cardBg)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        TextField("粘贴 YouTube 视频链接（https://www.youtube.com/watch?v=...）", text: $youtubeURL)
                            .textFieldStyle(.roundedBorder)
                        Button {
                            Task { await probeYouTube() }
                        } label: {
                            if isProbing {
                                ProgressView().controlSize(.small)
                            } else {
                                Text("免费探测轨道")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(BilineTheme.warmGoldDim)
                        .disabled(youtubeURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isProbing)
                    }
                    if !state.hasYtdlp {
                        Text("提示：本机未检测到 yt-dlp。可在「设置」指定路径，或在终端执行 brew install yt-dlp。")
                            .font(.system(size: 11))
                            .foregroundColor(BilineTheme.warmGold)
                    }
                }
            }

            if let err = probeError {
                Text(err)
                    .font(.system(size: 11.5))
                    .foregroundColor(BilineTheme.red)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(BilineTheme.red.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            }

            if let probe, let plan {
                VStack(alignment: .leading, spacing: 10) {
                    if let inspection = probe.inspection { SourceCheckRow(report:inspection) }
                    HStack {
                        Text("探测结果：\(probe.title)")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(BilineTheme.paperWhite)
                            .lineLimit(1)
                        Spacer()
                        PillBadge(text: "\(probe.width)×\(probe.height) · \(Int(probe.fps.rounded()))fps", color: BilineTheme.teal)
                    }

                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(PipelineStage.allCases, id: \.self) { st in
                            HStack(spacing: 8) {
                                Text("\(st.stepNumber). \(st.title)")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundColor(BilineTheme.paperWhite)
                                    .frame(width: 96, alignment: .leading)
                                switch plan[st] {
                                case .skipped(let reason):
                                    PillBadge(text: "自动跳过", color: BilineTheme.teal)
                                    Text(reason)
                                        .font(.system(size: 11.5))
                                        .foregroundColor(BilineTheme.teal)
                                        .lineLimit(1)
                                default:
                                    PillBadge(text: "工作台触发", color: BilineTheme.warmGold)
                                    Text(st == .transcribe ? "进入工作台后自由选引擎与词库" : "进入工作台后一步操作")
                                        .font(.system(size: 11.5))
                                        .foregroundColor(BilineTheme.textSecondary)
                                }
                                Spacer()
                            }
                        }
                    }

                    Divider().background(BilineTheme.border)

                    HStack(spacing: 16) {
                        Toggle("导入后立即弹出转写确认", isOn: $autoTranscribe)
                            .font(.system(size: 12))
                        Toggle("完成后弹出翻译确认", isOn: $autoTranslate)
                            .font(.system(size: 12))
                    }
                }
                .padding(12)
                .background(BilineTheme.panelBg)
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(BilineTheme.border, lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }

            Spacer()

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .buttonStyle(.bordered)
                Button(probe?.inspection?.canBurn == false ? "导入工程 · 暂不可烧录" : "导入并进入一体式工作台") {
                    guard let p = probe, let pl = plan else { return }
                    dismiss()
                    Task {
                        await state.createProjectFromProbe(
                            probe: p,
                            plan: pl,
                            autoRunTranscription: autoTranscribe,
                            autoRunTranslation: autoTranslate
                        )
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(BilineTheme.warmGoldDim)
                .disabled(probe == nil || isProbing)
            }
        }
        .padding(20)
        .frame(width: 660, height: 600)
        .background(BilineTheme.canvasBg)
        .onChange(of: mode) { _, newMode in
            probeGeneration = UUID()
            probe = nil
            plan = nil
            probeError = nil
            isProbing = false
            if newMode == "local" { Task { await probeLocal() } }
        }
    }

    private func pickVideoFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie, .mpeg4Movie, .quickTimeMovie]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            selectedVideoURL = url
            Task { await probeLocal() }
        }
    }

    private func pickSubtitleFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "srt") ?? .plainText, UTType(filenameExtension: "ass") ?? .plainText, UTType(filenameExtension: "vtt") ?? .plainText]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            selectedSubURL = url
            Task { await probeLocal() }
        }
    }

    private func probeLocal() async {
        let request = UUID()
        probeGeneration = request
        isProbing = true
        probe = nil
        plan = nil
        defer { if request == probeGeneration { isProbing = false } }
        probeError = nil
        if let vURL = selectedVideoURL {
            do {
                let p = try await MediaProbeService.probeLocalVideo(videoURL: vURL, externalSubtitleURL: selectedSubURL)
                guard request == probeGeneration, mode == "local", vURL == selectedVideoURL else { return }
                self.probe = p
                self.plan = SmartSkipPlanner.makePlan(for: p)
            } catch {
                guard request == probeGeneration else { return }
                self.probeError = error.localizedDescription
            }
        } else if let sURL = selectedSubURL {
            do {
                let parsed = try SubtitleCodec.parse(fileURL: sURL)
                let p = MediaProbeResult(
                    sourceKind: "local",
                    title: sURL.deletingPathExtension().lastPathComponent,
                    externalSubtitlePath: sURL.path,
                    detectedSubtitleIsBilingual: parsed.isFullyBilingual
                )
                self.probe = p
                self.plan = SmartSkipPlanner.makePlan(for: p)
            } catch {
                self.probeError = error.localizedDescription
            }
        }
    }

    private func probeYouTube() async {
        let request = UUID()
        probeGeneration = request
        isProbing = true
        probe = nil
        plan = nil
        probeError = nil
        do {
            let p = try await YouTubeService.probeURL(youtubeURL.trimmingCharacters(in: .whitespacesAndNewlines), ytdlpPath: state.settings.ytdlpPath)
            guard request == probeGeneration, mode == "youtube" else { return }
            self.probe = p
            self.plan = SmartSkipPlanner.makePlan(for: p)
        } catch {
            guard request == probeGeneration else { return }
            self.probeError = error.localizedDescription
        }
        isProbing = false
    }
}

// MARK: - Dedicated Multi-Pack Glossary Studio (Create / Import CSV·TXT·JSON / Bulk Paste / Export)

struct GlossaryStudioView: View {
    @EnvironmentObject var state: AppState

    @State private var showNewPackForm = false
    @State private var newPackName = ""
    @State private var newPackNotes = ""

    @State private var editingPack: GlossaryPack?
    @State private var editPackName = ""
    @State private var editPackNotes = ""

    @State private var showBulkPasteSheet = false
    @State private var bulkPasteText = ""

    @State private var searchQuery = ""
    @State private var newSourceTerm = ""
    @State private var newTargetTerm = ""
    @State private var newPolicy: GlossaryPolicy = .forceTranslate
    @State private var newCaseSensitive = false
    @State private var newNotes = ""

    private var selectedPack: GlossaryPack {
        state.glossaryPacks.first(where: { $0.id == state.selectedGlossaryPackIdInEditor })
            ?? state.glossaryPacks.first
            ?? GlossaryPack.defaultPack
    }

    private var entriesInSelectedPack: [GlossaryEntry] {
        let base = state.glossary.filter { $0.packId == selectedPack.id }
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return base }
        return base.filter {
            $0.sourceTerm.localizedCaseInsensitiveContains(q)
                || $0.targetTerm.localizedCaseInsensitiveContains(q)
                || $0.notes.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        HSplitView {
            // Left Pane: Named Glossary Packs
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("术语词库 (\(state.glossaryPacks.count))")
                        .font(.system(size: 13.5, weight: .bold))
                        .foregroundColor(BilineTheme.paperWhite)
                    Spacer()
                    Button {
                        showNewPackForm.toggle()
                    } label: {
                        Label("新建词库", systemImage: "plus")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(BilineTheme.warmGoldDim)
                    .controlSize(.small)
                }
                .padding(12)
                .background(BilineTheme.panelBg)

                Divider().background(BilineTheme.border)

                if showNewPackForm {
                    VStack(alignment: .leading, spacing: 7) {
                        TextField("新词库名称（如：动漫术语 / AI 工具）", text: $newPackName)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12))
                        TextField("用途备注（可选）", text: $newPackNotes)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11.5))
                        HStack {
                            Button("取消") {
                                showNewPackForm = false
                                newPackName = ""
                                newPackNotes = ""
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            Spacer()
                            Button("创建") {
                                state.createGlossaryPack(name: newPackName, notes: newPackNotes)
                                newPackName = ""
                                newPackNotes = ""
                                showNewPackForm = false
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(BilineTheme.warmGoldDim)
                            .controlSize(.small)
                            .disabled(newPackName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                    .padding(10)
                    .background(BilineTheme.warmGold.opacity(0.08))
                    Divider().background(BilineTheme.border)
                }

                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(state.glossaryPacks) { pack in
                            let isSelected = pack.id == selectedPack.id
                            let isProjectActive = state.activeProject?.selectedGlossaryPackId == pack.id
                            let count = state.glossary.filter { $0.packId == pack.id }.count

                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    Image(systemName: pack.isBuiltIn ? "book.closed.fill" : "folder.fill")
                                        .font(.system(size: 11.5))
                                        .foregroundColor(isSelected ? BilineTheme.warmGold : BilineTheme.teal)
                                    Text(pack.name)
                                        .font(.system(size: 12.5, weight: .semibold))
                                        .foregroundColor(BilineTheme.paperWhite)
                                        .lineLimit(1)
                                    Spacer()
                                    Text("\(count)")
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundColor(BilineTheme.textSecondary)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1)
                                        .background(BilineTheme.canvasBg)
                                        .clipShape(Capsule())
                                }
                                if !pack.notes.isEmpty {
                                    Text(pack.notes)
                                        .font(.system(size: 10.5))
                                        .foregroundColor(BilineTheme.textMuted)
                                        .lineLimit(1)
                                }
                                HStack(spacing: 6) {
                                    if isProjectActive {
                                        PillBadge(text: "当前工程在用", color: BilineTheme.green)
                                    }
                                    Spacer()
                                    Button {
                                        editingPack = pack
                                        editPackName = pack.name
                                        editPackNotes = pack.notes
                                    } label: {
                                        Image(systemName: "pencil")
                                            .font(.system(size: 10.5))
                                            .foregroundColor(BilineTheme.textMuted)
                                    }
                                    .buttonStyle(.plain)
                                    .help("编辑词库名称与备注")

                                    if !pack.isBuiltIn {
                                        Button(role: .destructive) {
                                            state.deleteGlossaryPack(id: pack.id)
                                        } label: {
                                            Image(systemName: "trash")
                                                .font(.system(size: 10.5))
                                                .foregroundColor(BilineTheme.textMuted)
                                        }
                                        .buttonStyle(.plain)
                                        .help("删除此词库")
                                    }
                                }
                            }
                            .padding(10)
                            .background(isSelected ? BilineTheme.cardSelectedBg : BilineTheme.panelBg)
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .stroke(isSelected ? BilineTheme.warmGold.opacity(0.75) : BilineTheme.borderSubtle, lineWidth: isSelected ? 1.5 : 1)
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .contentShape(Rectangle())
                            .onTapGesture {
                                state.selectedGlossaryPackIdInEditor = pack.id
                            }
                        }
                    }
                    .padding(10)
                }

                Divider().background(BilineTheme.border)

                if state.activeProject != nil {
                    VStack(spacing: 6) {
                        Button {
                            state.setActiveProjectGlossaryPack(selectedPack.id)
                            state.showToast("当前工程已切换词库：\(selectedPack.name)")
                        } label: {
                            Label("设为当前工程专用词库", systemImage: "checkmark.circle")
                                .font(.system(size: 11.5, weight: .medium))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    .padding(10)
                    .background(BilineTheme.panelBg)
                }
            }
            .frame(minWidth: 230, idealWidth: 255, maxWidth: 300)
            .background(BilineTheme.canvasBg)

            // Right Pane: Selected Pack Terms + Import / Paste / Export / Add
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(selectedPack.name)
                            .font(.system(size: 16, weight: .bold))
                            .foregroundColor(BilineTheme.paperWhite)
                        Text(selectedPack.notes.isEmpty ? "翻译和语音转写时可在面板中自由指定此词库（共 \(state.glossary.filter { $0.packId == selectedPack.id }.count) 条）" : "\(selectedPack.notes) · 共 \(state.glossary.filter { $0.packId == selectedPack.id }.count) 条")
                            .font(.system(size: 11.5))
                            .foregroundColor(BilineTheme.textSecondary)
                    }
                    Spacer()

                    Menu {
                        Button("导入本地术语文件 (CSV / TSV / TXT / JSON)…") {
                            pickAndImportGlossaryFile()
                        }
                        Button("从 Subtitle Edit 导入词库…") {
                            importSubtitleEditGlossaryFlow()
                        }
                        Divider()
                        Button("补充内置开源基础词库（AI / 影视 / 达芬奇）") {
                            _ = state.restorePublicStarterGlossaries()
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "square.and.arrow.down")
                                .font(.system(size: 11, weight: .semibold))
                            Text("导入词库")
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(BilineTheme.warmGoldDim)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("支持导入 CSV / TSV / TXT / JSON、直接导入 Subtitle Edit 词库，或一键补充内置开源基础词库")

                    Button {
                        bulkPasteText = ""
                        showBulkPasteSheet = true
                    } label: {
                        Label("批量粘贴", systemImage: "doc.on.clipboard")
                            .font(.system(size: 11.5))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Menu {
                        Button("导出当前词库为 CSV（Excel / 飞书 / Notion 通用）") {
                            pickAndExportGlossary(format: "csv")
                        }
                        Button("导出当前词库为 JSON（完整保留策略与备注）") {
                            pickAndExportGlossary(format: "json")
                        }
                        Divider()
                        Button("导出公开脱敏基础词库 · CSV（适合上传 GitHub）") {
                            pickAndExportPublicStarterGlossary(format: "csv")
                        }
                        Button("导出公开脱敏基础词库 · JSON（适合上传 GitHub）") {
                            pickAndExportPublicStarterGlossary(format: "json")
                        }
                    } label: {
                        Label("导出", systemImage: "square.and.arrow.up")
                            .font(.system(size: 11.5))
                            .foregroundColor(BilineTheme.paperWhite)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(BilineTheme.cardBg)
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(BilineTheme.borderSubtle, lineWidth: 1))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
                .padding(14)
                .background(BilineTheme.panelBg)

                Divider().background(BilineTheme.border)

                VStack(alignment: .leading, spacing: 12) {
                    if state.qcSummary.glossaryAffectedCount > 0 {
                        HStack(spacing: 10) {
                            Image(systemName: "text.badge.checkmark")
                                .foregroundColor(BilineTheme.purple)
                            Text("当前工程有 \(state.qcSummary.glossaryAffectedCount) 句命中了最新修改的术语，可直接局部重译这几句。")
                                .font(.system(size: 12))
                                .foregroundColor(BilineTheme.paperWhite)
                            Spacer()
                            Button("仅重译受影响 \(state.qcSummary.glossaryAffectedCount) 句") {
                                state.retranslateGlossaryAffectedCues()
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(BilineTheme.purple)
                            .controlSize(.small)
                        }
                        .padding(10)
                        .background(BilineTheme.purple.opacity(0.12))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    }

                    // Add Single Entry Card
                    VStack(spacing: 8) {
                        HStack(spacing: 8) {
                            TextField("原文术语（如 Kling 4.5 / Itokiri）", text: $newSourceTerm)
                                .textFieldStyle(.roundedBorder)
                            TextField("中文译法（留空默认保留原词）", text: $newTargetTerm)
                                .textFieldStyle(.roundedBorder)
                            TextField("备注（可选）", text: $newNotes)
                                .textFieldStyle(.roundedBorder)
                                .frame(maxWidth: 180)
                        }
                        HStack(spacing: 10) {
                            Picker("策略", selection: $newPolicy) {
                                ForEach(GlossaryPolicy.allCases, id: \.self) { p in
                                    Text(p.label).tag(p)
                                }
                            }
                            .frame(width: 170)

                            Toggle("区分大小写", isOn: $newCaseSensitive)
                                .font(.system(size: 11.5))

                            Spacer()

                            Button("添加到「\(selectedPack.name)」") {
                                let src = newSourceTerm.trimmingCharacters(in: .whitespacesAndNewlines)
                                let tgt = newTargetTerm.trimmingCharacters(in: .whitespacesAndNewlines)
                                guard !src.isEmpty else { return }
                                let finalTgt = tgt.isEmpty ? src : tgt
                                let finalPolicy: GlossaryPolicy = tgt.isEmpty ? .keepOriginal : newPolicy
                                let entry = GlossaryEntry(
                                    packId: selectedPack.id,
                                    sourceTerm: src,
                                    targetTerm: finalTgt,
                                    policy: finalPolicy,
                                    scope: .global,
                                    caseSensitive: newCaseSensitive,
                                    notes: newNotes.trimmingCharacters(in: .whitespacesAndNewlines)
                                )
                                state.addOrUpdateGlossary(entry)
                                newSourceTerm = ""
                                newTargetTerm = ""
                                newNotes = ""
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(BilineTheme.warmGoldDim)
                            .controlSize(.small)
                            .disabled(newSourceTerm.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                    .padding(12)
                    .background(BilineTheme.panelBg)
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(BilineTheme.border, lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 10))

                    // Search Bar
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 11))
                            .foregroundColor(BilineTheme.textMuted)
                        TextField("在「\(selectedPack.name)」中搜索术语…", text: $searchQuery)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12))
                            .foregroundColor(BilineTheme.paperWhite)
                        if !searchQuery.isEmpty {
                            Button { searchQuery = "" } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 11))
                                    .foregroundColor(BilineTheme.textMuted)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(BilineTheme.panelBg)
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(BilineTheme.borderSubtle, lineWidth: 1))

                    if entriesInSelectedPack.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "tray")
                                .font(.system(size: 24))
                                .foregroundColor(BilineTheme.textMuted)
                            Text("当前词库暂无匹配术语")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundColor(BilineTheme.paperWhite)
                            Text("可在上方手动添加，或点击右上「导入文件…」（支持 CSV / TSV / TXT / JSON）与「批量粘贴」。")
                                .font(.system(size: 11.5))
                                .foregroundColor(BilineTheme.textMuted)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ScrollView {
                            LazyVStack(spacing: 6) {
                                ForEach(entriesInSelectedPack) { entry in
                                    HStack(spacing: 10) {
                                        VStack(alignment: .leading, spacing: 2) {
                                            HStack(spacing: 6) {
                                                Text(entry.sourceTerm)
                                                    .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                                                    .foregroundColor(BilineTheme.paperWhite)
                                                Text("→")
                                                    .foregroundColor(BilineTheme.textMuted)
                                                Text(entry.targetTerm)
                                                    .font(.system(size: 12.5, weight: .semibold))
                                                    .foregroundColor(BilineTheme.warmGold)
                                            }
                                            if !entry.notes.isEmpty {
                                                Text(entry.notes)
                                                    .font(.system(size: 10.5))
                                                    .foregroundColor(BilineTheme.textMuted)
                                            }
                                        }
                                        Spacer()
                                        PillBadge(text: entry.policy.label, color: entry.policy == .keepOriginal ? BilineTheme.teal : BilineTheme.warmGold)
                                        if entry.caseSensitive {
                                            PillBadge(text: "区分大小写", color: BilineTheme.textSecondary)
                                        }
                                        Button(role: .destructive) {
                                            state.deleteGlossary(entry)
                                        } label: {
                                            Image(systemName: "trash")
                                                .font(.system(size: 12))
                                        }
                                        .buttonStyle(.plain)
                                        .foregroundColor(BilineTheme.textMuted)
                                    }
                                    .padding(10)
                                    .background(BilineTheme.panelBg)
                                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(BilineTheme.borderSubtle, lineWidth: 1))
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                }
                            }
                        }
                    }
                }
                .padding(14)
            }
            .frame(minWidth: 460)
            .background(BilineTheme.canvasBg)
        }
        .sheet(isPresented: $showBulkPasteSheet) {
            VStack(alignment: .leading, spacing: 12) {
                Text("批量粘贴导入到「\(selectedPack.name)」")
                    .font(.system(size: 15.5, weight: .bold))
                    .foregroundColor(BilineTheme.paperWhite)
                Text("每行一条，支持 `原文, 译文` / `原文 => 译文` / `原文=译文` / `Tab 分隔`；只写一列则自动设为「保留原词」。")
                    .font(.system(size: 11.5))
                    .foregroundColor(BilineTheme.textSecondary)

                TextEditor(text: $bulkPasteText)
                    .font(.system(size: 12, design: .monospaced))
                    .frame(height: 210)
                    .padding(6)
                    .background(BilineTheme.panelBg)
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(BilineTheme.border, lineWidth: 1))

                HStack {
                    Button("填入示例") {
                        bulkPasteText = """
                        Kling 4.5, 可灵 4.5, force, AI 视频生成模型
                        Higgsfield, Higgsfield, keep, 平台专名
                        Itokiri => Itokiri
                        DaVinci Resolve = 达芬奇
                        """
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    Spacer()
                    Button("取消") { showBulkPasteSheet = false }
                        .buttonStyle(.bordered)
                    Button("解析并导入") {
                        let count = state.importGlossaryText(bulkPasteText, filename: "批量粘贴", intoPackId: selectedPack.id)
                        if count > 0 { showBulkPasteSheet = false }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(BilineTheme.warmGoldDim)
                    .disabled(bulkPasteText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(20)
            .frame(width: 540)
            .background(BilineTheme.canvasBg)
            .preferredColorScheme(state.preferredSwiftUIScheme)
        }
        .sheet(item: $editingPack) { pack in
            VStack(alignment: .leading, spacing: 12) {
                Text("编辑词库信息")
                    .font(.system(size: 15.5, weight: .bold))
                    .foregroundColor(BilineTheme.paperWhite)
                TextField("词库名称", text: $editPackName)
                    .textFieldStyle(.roundedBorder)
                TextField("备注", text: $editPackNotes)
                    .textFieldStyle(.roundedBorder)
                HStack {
                    Spacer()
                    Button("取消") { editingPack = nil }
                        .buttonStyle(.bordered)
                    Button("保存") {
                        state.renameGlossaryPack(id: pack.id, name: editPackName, notes: editPackNotes)
                        editingPack = nil
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(BilineTheme.warmGoldDim)
                    .disabled(editPackName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(20)
            .frame(width: 400)
            .background(BilineTheme.canvasBg)
            .preferredColorScheme(state.preferredSwiftUIScheme)
        }
    }

    private func pickAndImportGlossaryFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [
            .commaSeparatedText,
            .tabSeparatedText,
            .plainText,
            .json,
        ]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            _ = state.importGlossaryFile(url: url, intoPackId: selectedPack.id)
        }
    }

    private func importSubtitleEditGlossaryFlow() {
        if let autoURL = DefaultGlossaries.defaultSubtitleEditSettingsURL() {
            _ = state.importFromSubtitleEdit(url: autoURL, intoPackId: selectedPack.id)
            return
        }
        let panel = NSOpenPanel()
        panel.title = "选择 Subtitle Edit 的 Settings.json"
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            _ = state.importFromSubtitleEdit(url: url, intoPackId: selectedPack.id)
        }
    }

    private func pickAndExportPublicStarterGlossary(format: String) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = format == "json" ? [.json] : [.commaSeparatedText]
        panel.nameFieldStringValue = "biline-starter-glossary.\(format)"
        if panel.runModal() == .OK, let url = panel.url {
            _ = state.exportPublicSanitizedGlossary(to: url, format: format)
        }
    }

    private func pickAndExportGlossary(format: String) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = format == "json" ? [.json] : [.commaSeparatedText]
        let safe = selectedPack.name.replacingOccurrences(of: "/", with: "_")
        panel.nameFieldStringValue = "\(safe).\(format)"
        if panel.runModal() == .OK, let url = panel.url {
            _ = state.exportGlossaryPack(packId: selectedPack.id, to: url, format: format)
        }
    }
}

// MARK: - Unified Modular Translation & Editorial Polish Studio Sheet (Apple-Pro Minimal Surface)

struct TranslateAndPolishSheet: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss

    private enum UnifiedScope: String, CaseIterable, Identifiable {
        case smartPrimary
        case selectedCues
        case customRange
        case allCues

        var id: String { rawValue }

        func label(for mode: StudioTranslationMode) -> String {
            switch self {
            case .smartPrimary: return mode == .polishExisting ? "已译句" : "未译句"
            case .selectedCues: return "已多选"
            case .customRange: return "指定片段"
            case .allCues: return "全片"
            }
        }
    }

    @State private var mode: StudioTranslationMode = .translateAndPolish
    @State private var selectedStyle: EditorialPolishStyle = .cinemaFlow
    @State private var selectedProvider: TranslationProvider = .gemini
    @State private var selectedModelId: String = "gemini-4-neon"
    @State private var selectedGlossaryPackId: String = GlossaryPack.allPacksId
    @State private var scope: UnifiedScope = .smartPrimary
    @State private var rangeByTime: Bool = false
    @State private var startCueNum: Int = 1
    @State private var endCueNum: Int = 50
    @State private var startTimeText: String = "00:00"
    @State private var endTimeText: String = "02:00"
    @State private var strictSingleLine: Bool = true
    @State private var fixObviousASRTypos: Bool = true
    @State private var forceBypassCache: Bool = false
    @State private var videoSummaryDraft: String = ""

    private var usesEditorialPipeline: Bool {
        mode == .translateAndPolish || mode == .polishExisting
    }

    private func parseTimecodeMs(_ raw: String) -> Int? {
        PacificTime.parseTimecodeMs(raw)
    }

    private func currentModels(for provider: TranslationProvider, mode targetMode: StudioTranslationMode) -> [DiscoveredModel] {
        if targetMode == .fastTranslate {
            return state.availableTranslationModels(for: provider).map { m in
                var copy = m
                copy.displayName = state.cleanModelDisplayName(m.displayName, badge: m.isRecommended ? "推荐" : nil)
                return copy
            }
        } else {
            return state.availableEditorialModels(for: provider)
        }
    }

    private func syncModelSelection(for provider: TranslationProvider, mode targetMode: StudioTranslationMode) {
        let avail = currentModels(for: provider, mode: targetMode)
        let saved: String
        if targetMode == .fastTranslate {
            saved = (provider == .openAI) ? state.settings.defaultOpenAIModel : state.settings.defaultGeminiModel
        } else {
            saved = (provider == .openAI) ? state.settings.editorialOpenAIModel : state.settings.editorialGeminiModel
        }
        if avail.contains(where: { $0.id == saved }) {
            selectedModelId = saved
        } else {
            selectedModelId = avail.first(where: \.isRecommended)?.id ?? avail.first?.id ?? saved
        }
    }

    private func resolvedTargetIndices() -> [Int] {
        mode.eligibleIndices(requestedIndices(), in: state.cues)
    }

    private func requestedIndices() -> [Int] {
        guard !state.cues.isEmpty else { return [] }
        switch scope {
        case .smartPrimary:
            return mode == .polishExisting ? state.translatedCueIndices : state.untranslatedCueIndices
        case .selectedCues:
            return state.selectedCueIndicesSorted
        case .customRange:
            if rangeByTime {
                guard let s = parseTimecodeMs(startTimeText), let e = parseTimecodeMs(endTimeText), e >= s else { return [] }
                return state.cues.indices.filter { idx in
                    let mid = (state.cues[idx].startMs + state.cues[idx].endMs) / 2
                    return mid >= s && mid <= e
                }
            } else {
                let lo = max(1, min(state.cues.count, startCueNum)) - 1
                let hi = max(lo, min(state.cues.count, endCueNum) - 1)
                return Array(lo...hi)
            }
        case .allCues:
            return Array(state.cues.indices)
        }
    }

    private var primaryActionTitle: String {
        let n = resolvedTargetIndices().count
        switch mode {
        case .translateAndPolish: return "开始边译边审（\(n) 句）"
        case .fastTranslate: return forceBypassCache ? "开始强制直译（\(n) 句）" : "开始快速直译（\(n) 句）"
        case .polishExisting: return "开始智能审校（\(n) 句）"
        }
    }

    var body: some View {
        let models = currentModels(for: selectedProvider, mode: mode)
        let hasKey = state.keyStore.hasKey(for: selectedProvider)
        let targetIndices = resolvedTargetIndices()
        let chosenGlossary = state.glossaryEntries(forPackId: selectedGlossaryPackId, projectId: state.activeProject?.id)
        let maxZh = state.activeProject?.customStyle.maxChineseCharsPerLine ?? 20
        let maxSrc = state.activeProject?.customStyle.maxSourceCharsPerLine ?? 46

        let estimate: CostEstimate? = {
            guard let project = state.activeProject, !targetIndices.isEmpty else { return nil }
            let summaryText = videoSummaryDraft
            if usesEditorialPipeline {
                return state.editorialPipeline.estimateCost(
                    cues: state.cues,
                    indicesToPolish: targetIndices,
                    videoSummary: summaryText.isEmpty ? project.title : summaryText,
                    glossary: chosenGlossary,
                    provider: selectedProvider,
                    modelId: selectedModelId,
                    style: selectedStyle,
                    fixObviousASRTypos: fixObviousASRTypos,
                    maxZhChars: maxZh,
                    windowSize: 32,
                    forceBypassCache: forceBypassCache
                )
            } else {
                return state.translationPipeline.estimateCost(
                    cues: state.cues,
                    indicesToTranslate: targetIndices,
                    videoSummary: TranslationPipeline.effectiveSummary(summaryText, title: project.title),
                    glossary: chosenGlossary,
                    provider: selectedProvider,
                    modelId: selectedModelId,
                    targetLanguage: project.targetLanguage,
                    maxZhChars: maxZh,
                    chunkSize: state.settings.chunkSizeCues,
                    forceBypassCache: forceBypassCache
                )
            }
        }()

        VStack(alignment: .leading, spacing: 14) {
            // Clean Header (Zero Colored Pills, Zero Blue-Focus Close Button)
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("翻译与智能审校")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(BilineTheme.paperWhite)
                    Text("自由选择处理板块与模型 · 时间轴入出点 100% 锁定 · 支持单句一键还原")
                        .font(.system(size: 11.5))
                        .foregroundColor(BilineTheme.textSecondary)
                }
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(BilineTheme.textSecondary)
                        .frame(width: 24, height: 24)
                        .background(BilineTheme.panelBg)
                        .overlay(Circle().stroke(BilineTheme.borderSubtle, lineWidth: 0.5))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .help("关闭面板")
            }

            // Block 1: Modular Mode Selector (3 Equal-Height Clean Cards)
            VStack(alignment: .leading, spacing: 6) {
                Text("处理模式")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(BilineTheme.textSecondary)

                HStack(alignment: .top, spacing: 8) {
                    ForEach(StudioTranslationMode.allCases) { item in
                        let isSelected = (mode == item)
                        Button {
                            mode = item
                            let nextProv: TranslationProvider = (item == .fastTranslate)
                                ? (state.activeProject?.activeProvider ?? state.settings.defaultProvider)
                                : state.settings.editorialProvider
                            selectedProvider = nextProv
                            syncModelSelection(for: nextProv, mode: item)
                            if item == .polishExisting {
                                scope = state.translatedCueCount > 0 ? .smartPrimary : .allCues
                            } else if !state.selectedCueIds.isEmpty {
                                scope = .selectedCues
                            } else if !state.untranslatedCueIndices.isEmpty {
                                scope = .smartPrimary
                            } else {
                                scope = .allCues
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                HStack(spacing: 6) {
                                    Text(item.title)
                                        .font(.system(size: 12.5, weight: .semibold))
                                        .foregroundColor(BilineTheme.paperWhite)
                                    if let badge = item.badge {
                                        Text(badge)
                                            .font(.system(size: 9.5, weight: .medium))
                                            .foregroundColor(isSelected ? BilineTheme.warmGold : BilineTheme.textMuted)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1.5)
                                            .background(isSelected ? BilineTheme.warmGold.opacity(0.14) : BilineTheme.borderSubtle.opacity(0.55))
                                            .clipShape(RoundedRectangle(cornerRadius: 4))
                                    }
                                    Spacer(minLength: 0)
                                }
                                Text(item.detail)
                                    .font(.system(size: 11))
                                    .foregroundColor(BilineTheme.textSecondary)
                                    .lineSpacing(2)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .multilineTextAlignment(.leading)
                            }
                            .padding(.horizontal, 11)
                            .padding(.vertical, 10)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                            .background(isSelected ? BilineTheme.warmGold.opacity(0.08) : BilineTheme.panelBg)
                            .overlay(
                                RoundedRectangle(cornerRadius: 9)
                                    .stroke(isSelected ? BilineTheme.warmGold.opacity(0.75) : BilineTheme.border, lineWidth: isSelected ? 1.2 : 0.5)
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 9))
                        }
                        .buttonStyle(.plain)
                        .focusEffectDisabled()
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }

            // Block 2: Editorial Style Cards (Shown in Translate+Polish & Polish-Existing Modes)
            if usesEditorialPipeline {
                VStack(alignment: .leading, spacing: 6) {
                    Text("文风与语序")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(BilineTheme.textSecondary)

                    HStack(alignment: .top, spacing: 8) {
                        ForEach(EditorialPolishStyle.allCases) { st in
                            let isSelected = (selectedStyle == st)
                            Button {
                                selectedStyle = st
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 5) {
                                        Text(st.title)
                                            .font(.system(size: 12, weight: .semibold))
                                            .foregroundColor(BilineTheme.paperWhite)
                                        if let tag = st.shortTag {
                                            Text(tag)
                                                .font(.system(size: 9.5, weight: .medium))
                                                .foregroundColor(isSelected ? BilineTheme.warmGold : BilineTheme.textMuted)
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(isSelected ? BilineTheme.warmGold.opacity(0.14) : BilineTheme.borderSubtle.opacity(0.5))
                                                .clipShape(RoundedRectangle(cornerRadius: 4))
                                        }
                                        Spacer(minLength: 0)
                                    }
                                    Text(st.detail)
                                        .font(.system(size: 10.5))
                                        .foregroundColor(BilineTheme.textSecondary)
                                        .lineSpacing(1.8)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .multilineTextAlignment(.leading)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8.5)
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                                .background(isSelected ? BilineTheme.warmGold.opacity(0.07) : BilineTheme.panelBg)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8.5)
                                        .stroke(isSelected ? BilineTheme.warmGold.opacity(0.70) : BilineTheme.border, lineWidth: isSelected ? 1.1 : 0.5)
                                )
                                .clipShape(RoundedRectangle(cornerRadius: 8.5))
                            }
                            .buttonStyle(.plain)
                            .focusEffectDisabled()
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
            }

            // Block 3: ONE Unified macOS Settings-Style Grouped Card (Hairline Inset Dividers)
            VStack(spacing: 0) {
                // Row 1: Engine + Model
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        Text("引擎模型")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(BilineTheme.paperWhite)
                            .frame(width: 58, alignment: .leading)

                        Picker("", selection: $selectedProvider) {
                            ForEach(TranslationProvider.allCases, id: \.self) { p in
                                Text(p.displayName).tag(p)
                            }
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 184)
                        .onChange(of: selectedProvider) { _, newProv in
                            syncModelSelection(for: newProv, mode: mode)
                        }

                        Picker("", selection: $selectedModelId) {
                            ForEach(models) { m in
                                Text(m.displayName).tag(m.id)
                            }
                        }
                        .labelsHidden()
                        .frame(maxWidth: .infinity)

                        Button {
                            Task {
                                await state.refreshAvailableModels(for: selectedProvider)
                                let refreshed = currentModels(for: selectedProvider, mode: mode)
                                if let rec = refreshed.first(where: \.isRecommended) {
                                    selectedModelId = rec.id
                                } else if !refreshed.contains(where: { $0.id == selectedModelId }), let first = refreshed.first {
                                    selectedModelId = first.id
                                }
                            }
                        } label: {
                            Group {
                                if state.isDiscoveringModels {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Image(systemName: "arrow.clockwise")
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundColor(hasKey ? BilineTheme.textSecondary : BilineTheme.textMuted)
                                }
                            }
                            .frame(width: 24, height: 22)
                            .background(BilineTheme.canvasBg.opacity(0.6))
                            .overlay(RoundedRectangle(cornerRadius: 5).stroke(BilineTheme.borderSubtle, lineWidth: 0.5))
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                        }
                        .buttonStyle(.plain)
                        .focusEffectDisabled()
                        .disabled(state.isDiscoveringModels || !hasKey)
                        .help("从官方 API 实时刷新当前 Key 可用的最新模型列表（$0.00 只读）")
                    }

                    HStack(spacing: 8) {
                        Spacer().frame(width: 58)
                        if !hasKey {
                            HStack(spacing: 5) {
                                Image(systemName: "key.fill")
                                    .font(.system(size: 10))
                                    .foregroundColor(BilineTheme.red)
                                Text("未保存 \(selectedProvider.displayName) API Key")
                                    .font(.system(size: 11))
                                    .foregroundColor(BilineTheme.red)
                                Button("去设置") {
                                    dismiss()
                                    state.showSettingsSheet = true
                                }
                                .buttonStyle(.plain)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundColor(BilineTheme.warmGold)
                            }
                        } else if let picked = models.first(where: { $0.id == selectedModelId }), !picked.tierNote.isEmpty {
                            Text(picked.tierNote)
                                .font(.system(size: 11))
                                .foregroundColor(BilineTheme.textSecondary)
                                .lineLimit(1)
                        }
                        Spacer()
                    }
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 10)

                Divider().opacity(0.5).padding(.leading, 13)

                // Row 2: Scope Selector
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 10) {
                        Text("处理范围")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(BilineTheme.paperWhite)
                            .frame(width: 58, alignment: .leading)

                        Picker("", selection: $scope) {
                            ForEach(UnifiedScope.allCases) { sc in
                                Text(sc.label(for: mode)).tag(sc)
                            }
                        }
                        .pickerStyle(.segmented)

                        Text("共 \(state.cues.count) · 已译 \(state.translatedCueCount)")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundColor(BilineTheme.textMuted)
                            .fixedSize()
                    }

                    if scope == .customRange {
                        HStack(spacing: 8) {
                            Spacer().frame(width: 58)
                            Picker("", selection: $rangeByTime) {
                                Text("句号 #").tag(false)
                                Text("时间").tag(true)
                            }
                            .pickerStyle(.segmented)
                            .frame(width: 112)

                            if rangeByTime {
                                TextField("00:00", text: $startTimeText)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .frame(width: 66)
                                Text("→").foregroundColor(BilineTheme.textMuted)
                                TextField("02:00", text: $endTimeText)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .frame(width: 66)
                                Button("片头 2 分") {
                                    startTimeText = "00:00"
                                    endTimeText = "02:00"
                                }
                                .buttonStyle(.bordered).controlSize(.mini)
                            } else {
                                TextField("1", value: $startCueNum, format: .number)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .frame(width: 56)
                                Text("→").foregroundColor(BilineTheme.textMuted)
                                TextField("50", value: $endCueNum, format: .number)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .frame(width: 56)
                                Button("片头 #1→#50") {
                                    startCueNum = 1
                                    endCueNum = min(state.cues.count, 50)
                                }
                                .buttonStyle(.bordered).controlSize(.mini)
                                if let cur = state.selectedCue {
                                    Button("当前句 ±15") {
                                        startCueNum = max(1, cur.index - 15)
                                        endCueNum = min(state.cues.count, cur.index + 15)
                                    }
                                    .buttonStyle(.bordered).controlSize(.mini)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                    } else if scope == .smartPrimary && mode == .polishExisting && state.translatedCueCount == 0 {
                        HStack(spacing: 8) {
                            Spacer().frame(width: 58)
                            Text("当前还没有已译句，推荐使用「边译边审」一步翻译并顺排。")
                                .font(.system(size: 11))
                                .foregroundColor(BilineTheme.warmGold)
                            Button("切到边译边审") {
                                mode = .translateAndPolish
                                scope = state.untranslatedCueIndices.isEmpty ? .allCues : .smartPrimary
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(BilineTheme.warmGold)
                            Spacer()
                        }
                    } else if scope == .selectedCues && state.selectedCueIds.isEmpty {
                        HStack(spacing: 8) {
                            Spacer().frame(width: 58)
                            Text("当前尚未多选字幕：可先在左侧点「多选」勾选片段，或切到「\(UnifiedScope.smartPrimary.label(for: mode)) / 指定片段」。")
                                .font(.system(size: 11))
                                .foregroundColor(BilineTheme.textSecondary)
                            Spacer()
                        }
                    }
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 10)

                Divider().opacity(0.5).padding(.leading, 13)

                // Row 3: Glossary + Optional Context Summary
                VStack(spacing: 7) {
                    HStack(spacing: 10) {
                        Text("术语词库")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(BilineTheme.paperWhite)
                            .frame(width: 58, alignment: .leading)

                        Picker("", selection: $selectedGlossaryPackId) {
                            Text("全部词库（共 \(state.glossary.count) 条）").tag(GlossaryPack.allPacksId)
                            ForEach(state.glossaryPacks) { pack in
                                let cnt = state.glossary.filter { $0.packId == pack.id }.count
                                Text("\(pack.name)（\(cnt) 条）").tag(pack.id)
                            }
                            Text("不使用词库").tag(GlossaryPack.noPackId)
                        }
                        .labelsHidden()

                        Button("管理") {
                            dismiss()
                            state.selectedSection = .glossary
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(BilineTheme.textSecondary)
                    }

                    HStack(spacing: 10) {
                        Text("片源语境")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(BilineTheme.textSecondary)
                            .frame(width: 58, alignment: .leading)

                        TextField("选填：例如 AI 动画幕后教程，片头含日语台词，口语紧凑…", text: $videoSummaryDraft)
                            .textFieldStyle(.plain)
                            .font(.system(size: 11.5))
                            .foregroundColor(BilineTheme.paperWhite)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(BilineTheme.canvasBg.opacity(0.75))
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(BilineTheme.borderSubtle, lineWidth: 0.5))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 10)

                Divider().opacity(0.5).padding(.leading, 13)

                // Row 4: Native macOS Trailing Switches (Zero Blue Checkboxes!)
                VStack(spacing: 8) {
                    HStack(alignment: .center, spacing: 10) {
                        VStack(alignment: .leading, spacing: 1.5) {
                            Text("严格单行护航（中文一行、英文一行）")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundColor(BilineTheme.paperWhite)
                            Text("翻译前自动拆分超过 \(maxSrc) 字符的长英文槽，并严控中文在 \(maxZh) 字单行内不折行")
                                .font(.system(size: 10.5))
                                .foregroundColor(BilineTheme.textSecondary)
                        }
                        Spacer()
                        Toggle("", isOn: $strictSingleLine)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .tint(BilineTheme.warmGoldDim)
                    }

                    if usesEditorialPipeline {
                        HStack(alignment: .center, spacing: 10) {
                            VStack(alignment: .leading, spacing: 1.5) {
                                Text("顺手修正明显听写错词")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundColor(BilineTheme.paperWhite)
                                Text("如 chachapiti → ChatGPT、Klingon → Kling，绝不改正常台词")
                                    .font(.system(size: 10.5))
                                    .foregroundColor(BilineTheme.textSecondary)
                            }
                            Spacer()
                            Toggle("", isOn: $fixObviousASRTypos)
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.small)
                                .tint(BilineTheme.warmGoldDim)
                        }
                    }

                    HStack(alignment: .center, spacing: 10) {
                        Text("忽略本地缓存，强制重新运行")
                            .font(.system(size: 11.5))
                            .foregroundColor(forceBypassCache ? BilineTheme.warmGold : BilineTheme.textSecondary)
                        Spacer()
                        Toggle("", isOn: $forceBypassCache)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .tint(BilineTheme.warmGoldDim)
                    }
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 10)
            }
            .background(BilineTheme.panelBg)
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(BilineTheme.border, lineWidth: 0.5))
            .clipShape(RoundedRectangle(cornerRadius: 10))

            // Calm Hairline Footer Bar (NO 3rd Heavy Box, NO Teal Clashes)
            Divider().opacity(0.6)

            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2.5) {
                    if let est = estimate {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(est.estimatedCostUSD > 0 ? String(format: "预估 ~$%.4f", est.estimatedCostUSD) : "$0.00（缓存复用）")
                                .font(.system(size: 14.5, weight: .semibold, design: .monospaced))
                                .foregroundColor(est.estimatedCostUSD > 0 ? BilineTheme.warmGold : BilineTheme.green)
                            Text("· \(est.totalCues) 句 / \(est.totalChunks) 段")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(BilineTheme.textSecondary)
                            if est.savedByCacheUSD > 0 && !forceBypassCache {
                                Text(String(format: "· 缓存省 $%.4f", est.savedByCacheUSD))
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundColor(BilineTheme.green)
                            }
                        }
                    } else {
                        Text("当前范围内暂无待处理字幕")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(BilineTheme.textMuted)
                    }
                    Text(usesEditorialPipeline
                         ? "时间轴 100% 锁定 · 中文 ≤\(maxZh) 字单行 · 保留原译可撤回"
                         : "按块保存进度 · 续作时复用匹配缓存")
                        .font(.system(size: 10.5))
                        .foregroundColor(BilineTheme.textMuted)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                if state.polishedCueCount > 0 {
                    Button("撤回审校 (\(state.polishedCueCount))") {
                        state.revertAllPolishedCues()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                }

                Button("取消") { dismiss() }
                    .buttonStyle(.bordered)

                Button(primaryActionTitle) {
                    if var p = state.activeProject {
                        p.videoSummary = videoSummaryDraft
                        p.selectedGlossaryPackId = selectedGlossaryPackId
                        state.activeProject = p
                        guard state.persistActiveProject() else { return }
                    }
                    var updatedSettings = state.settings
                    updatedSettings.strictSingleLineGuard = strictSingleLine
                    updatedSettings.defaultStudioTranslationMode = mode
                    state.settings = updatedSettings
                    try? state.store.saveSettings(updatedSettings)

                    let indices = targetIndices
                    let prov = selectedProvider
                    let model = selectedModelId
                    let style = selectedStyle
                    let fixASR = fixObviousASRTypos
                    let packId = selectedGlossaryPackId
                    let bypass = forceBypassCache
                    let chosenMode = mode
                    dismiss()

                    if chosenMode == .fastTranslate {
                        state.requestTranslationWithCostGate(
                            indices: indices,
                            providerOverride: prov,
                            modelOverride: model,
                            glossaryPackIdOverride: packId,
                            forceBypassCache: bypass,
                            skipCostGate: true,
                            approvedEstimate: estimate,
                            title: bypass ? "强制直译 \(indices.count) 句" : "快速直译 \(indices.count) 句"
                        )
                    } else {
                        state.requestEditorialPolish(
                            indices: indices,
                            providerOverride: prov,
                            modelOverride: model,
                            styleOverride: style,
                            fixObviousASRTypos: fixASR,
                            glossaryPackIdOverride: packId,
                            forceBypassCache: bypass,
                            skipCostGate: true,
                            approvedEstimate: estimate,
                            onlyExisting: chosenMode == .polishExisting,
                            title: chosenMode == .translateAndPolish
                                ? "边译边审 \(indices.count) 句（\(style.title)）"
                                : "智能审校 \(indices.count) 句（\(style.title)）"
                        )
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(BilineTheme.warmGoldDim)
                .disabled(targetIndices.isEmpty || (!hasKey && estimate?.cuesToTranslate != 0))
            }
        }
        .padding(20)
        .frame(width: 648)
        .background(BilineTheme.canvasBg)
        .onAppear {
            mode = state.studioTranslationInitialMode
            selectedStyle = state.settings.editorialPolishStyle
            strictSingleLine = state.settings.strictSingleLineGuard
            forceBypassCache = state.translateSheetForceRetranslate

            if mode == .fastTranslate {
                selectedProvider = state.activeProject?.activeProvider ?? state.settings.defaultProvider
            } else {
                selectedProvider = state.settings.editorialProvider
            }
            syncModelSelection(for: selectedProvider, mode: mode)

            if let p = state.activeProject {
                selectedGlossaryPackId = p.selectedGlossaryPackId
                videoSummaryDraft = p.videoSummary
            }
            switch state.translateSheetInitialScope {
            case .untranslatedOnly:
                if mode != .polishExisting && state.untranslatedCueIndices.isEmpty && !state.cues.isEmpty {
                    scope = .allCues
                } else {
                    scope = .smartPrimary
                }
            case .selectedCues: scope = .selectedCues
            case .customRange: scope = .customRange
            case .allCues: scope = .allCues
            }
            startCueNum = 1
            endCueNum = min(max(1, state.cues.count), 50)
        }
    }
}

// MARK: - Apple-Pro Unified Export & DaVinci-Ready Hardware Burn-in Sheet

struct ExportBurnSheet: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss

    private enum DeliverableTab: String, CaseIterable, Identifiable {
        case videoBurn = "硬字幕成片烧录"
        case subtitlesOnly = "仅导出字幕 ($0)"
        case both = "字幕 + 成片一起出"
        var id: String { rawValue }
    }

    private enum QualityTier: Double, CaseIterable, Identifiable {
        case compact = 0.68
        case transparent = 1.0
        case mastering = 1.35

        var id: Double { rawValue }

        var title: String {
            switch self {
            case .compact: return "省空间"
            case .transparent: return "标准（推荐）"
            case .mastering: return "极清母带"
            }
        }
    }

    @State private var exportError: String?
    @State private var acceptedSDR = false
    @StateObject private var widths = ExportWidthReview()
    @State private var overflowAction: OverflowAction?
    private enum OverflowAction: String, Identifiable {
        case export, saveAs
        var id: String { rawValue }
    }

    private var widthInputs: WidthInputs? {
        guard let project = state.activeProject else { return nil }
        return WidthInputs(project:project, cues:state.cues, mode:exportMode,
                           media:state.inspection, burnsVideo:activeTab != .subtitlesOnly)
    }

    private var delivery: WidthDelivery? { widths.reviewed(widthInputs) }

    private func tryExport(_ action: OverflowAction) {
        guard let delivery else { return }
        let positionedASS = includeASS && (widthInputs?.placement.offset ?? 0) != 0
        if delivery.remaining > 0 && (activeTab != .subtitlesOnly || positionedASS) {
            overflowAction = action
            return
        }
        exportReviewed(action)
    }

    private func exportReviewed(_ action: OverflowAction) {
        guard delivery != nil, !state.isBusy, activeTab == .subtitlesOnly || state.saveProblem == nil else { return }
        switch action {
        case .export: executePrimaryExport()
        case .saveAs: pickSavePanelAndBurn()
        }
    }

    private var consent: SDRConsent? { acceptedSDR ? state.inspection?.consent : nil }
    private var sourceAllowsBurn: Bool {
        guard let report = state.inspection, report.canBurn else { return false }
        return !report.signal.requiresSDRConsent || acceptedSDR
    }

    private func checkSource() throws {
        guard let path = state.activeProject?.videoPath, let report = state.inspection else {
            throw MediaPreflightError.sourceChanged
        }
        try report.validate(for:URL(fileURLWithPath:path), consent:consent)
    }
    @State private var activeTab: DeliverableTab = .videoBurn
    @State private var baseFileName: String = ""
    @State private var outputDir: URL = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first!
    @State private var exportMode: SubtitleExportMode = .bilingual
    @State private var includeASS: Bool = true
    @State private var includeSRT: Bool = true
    @State private var includeVTT: Bool = false
    @State private var deliveryPreset: BurnDeliveryPreset = .universalMP4
    @State private var qualityTier: QualityTier = .transparent
    @State private var normalizeAudioForNLE: Bool = true
    @State private var showAdvancedOptions: Bool = false
    @State private var revealInFinder: Bool = true

    private var burnOptions: BurnCustomOptions {
        var options = BurnCustomOptions(bitrateMultiplier: qualityTier.rawValue, normalizeAudioForNLE: normalizeAudioForNLE)
        options.fitCueIDs = delivery?.fitIDs
        return options
    }

    private func pstDateTag() -> String {
        let fmt = DateFormatter()
        fmt.timeZone = TimeZone(identifier: "America/Los_Angeles") ?? TimeZone(secondsFromGMT: -28800)!
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyMMdd"
        return fmt.string(from: Date())
    }

    private var sanitizedBase: String {
        let raw = baseFileName.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = state.activeProject?.title ?? "Biline_Output"
        return (raw.isEmpty ? fallback : raw)
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "-")
    }

    private var videoOutputFileName: String {
        let ext = deliveryPreset.fileExtension
        let core = sanitizedBase
        if core.lowercased().hasSuffix(".\(ext)") {
            return core
        }
        if core.lowercased().hasSuffix(".mp4") || core.lowercased().hasSuffix(".mov") {
            return String(core.dropLast(4)) + ".\(ext)"
        }
        return "\(core)_硬字幕.\(ext)"
    }

    private var subtitleFileNames: [String] {
        [
            includeASS ? "\(sanitizedBase).ass" : nil,
            includeSRT ? "\(sanitizedBase).srt" : nil,
            includeVTT ? "\(sanitizedBase).vtt" : nil,
        ].compactMap { $0 }
    }

    private var sourceVideoFolder: URL? {
        guard let vPath = state.activeProject?.videoPath, FileManager.default.fileExists(atPath: vPath) else { return nil }
        return URL(fileURLWithPath: vPath).deletingLastPathComponent()
    }

    private var desktopFolder: URL {
        FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first!
    }

    private var abbreviatedOutputDirPath: String {
        let full = outputDir.path
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if full == desktopFolder.path { return "桌面 (~/Desktop)" }
        if let src = sourceVideoFolder, full == src.path { return "原片所在目录（\(src.lastPathComponent)）" }
        if full.hasPrefix(home) {
            return "~" + full.dropFirst(home.count)
        }
        return full
    }

    private var burnEstimate: BurnTimeEstimate? {
        guard let p = state.activeProject else { return nil }
        let dur = max(1.0, p.durationSeconds > 0 ? p.durationSeconds : Double(state.mediaDurationMs) / 1000.0)
        return SubtitleBurner.estimateBurn(
            width: p.width,
            height: p.height,
            fps: p.fps,
            durationSeconds: dur,
            preset: deliveryPreset,
            options: burnOptions
        )
    }

    private var targetBitrateMbpsText: String {
        guard let p = state.activeProject else { return "" }
        let bps = SubtitleBurner.recommendedVideoBitrateBps(
            width: p.width,
            height: p.height,
            fps: p.fps,
            codec: deliveryPreset.codec,
            bitrateMultiplier: qualityTier.rawValue
        )
        return String(format: "~%.0f Mbps", bps / 1_000_000.0)
    }

    var body: some View {
        let hasVideo = state.activeProject?.videoPath.map { FileManager.default.fileExists(atPath: $0) } ?? false
        let style = state.activeProject?.customStyle ?? .warmAmberDefault
        let includesVideo = (activeTab == .videoBurn || activeTab == .both)
        let includesSubs = (activeTab == .subtitlesOnly || activeTab == .both)
        let canExecute: Bool = {
            if state.cues.isEmpty || state.isBusy || delivery == nil { return false }
            if includesVideo && (!hasVideo || !sourceAllowsBurn || state.saveProblem != nil) { return false }
            if includesSubs && subtitleFileNames.isEmpty { return false }
            return true
        }()

        VStack(alignment: .leading, spacing: 15) {
            // 1. Clean Header + Frameless Circular Close (Zero Focus Ring)
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("导出成片与字幕")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundColor(BilineTheme.paperWhite)
                    Text("硬字幕输出为 SDR Rec.709。试读只检查开头，不保证整段或剪辑软件兼容。")
                        .font(.system(size: 11.5))
                        .foregroundColor(BilineTheme.textSecondary)
                }
                Spacer()
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(BilineTheme.textSecondary)
                        .frame(width: 26, height: 26)
                        .background(BilineTheme.cardBg)
                        .overlay(Circle().stroke(BilineTheme.borderSubtle, lineWidth: 0.5))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .keyboardShortcut(.cancelAction)
            }

            // 2. Top Segmented Mode Switcher
            if state.saveProblem == nil {
                Picker("", selection: $activeTab) {
                    ForEach(DeliverableTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .controlSize(.regular)
            } else {
                Text("正在导出本窗草稿。另存为新工程后可继续烧录。")
                    .font(.callout).foregroundStyle(.secondary)
            }

            ScrollView(.vertical) {
                VStack(alignment:.leading, spacing:13) {
                    if includesVideo && hasVideo {
                        ExportSourceCheck(accepted:$acceptedSDR).environmentObject(state)
                    }
                    WidthCheckRow(review:widths)
                    // 3. Prominent Output Destination & Naming Card (Impossible to Miss Folder!)
                    VStack(spacing: 0) {
                        // Row A: Output Folder Destination with Instant Chips
                        HStack(spacing: 10) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 7)
                                    .fill(BilineTheme.warmGold.opacity(0.14))
                                    .frame(width: 30, height: 30)
                                Image(systemName: "folder.fill")
                                    .font(.system(size: 13.5))
                                    .foregroundColor(BilineTheme.warmGold)
                            }

                            VStack(alignment: .leading, spacing: 2) {
                                Text("保存目录")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundColor(BilineTheme.textMuted)
                                Text(abbreviatedOutputDirPath)
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundColor(BilineTheme.paperWhite)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .help(outputDir.path)
                            }

                            Spacer(minLength: 8)

                            HStack(spacing: 5) {
                                if let srcDir = sourceVideoFolder {
                                    dirQuickChip("原片目录", isActive: outputDir.path == srcDir.path) {
                                        outputDir = srcDir
                                    }
                                }
                                dirQuickChip("桌面", isActive: outputDir.path == desktopFolder.path) {
                                    outputDir = desktopFolder
                                }
                                Button("选择目录…") { pickOutputDirectory() }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                Button {
                                    NSWorkspace.shared.open(outputDir)
                                } label: {
                                    Image(systemName: "arrow.up.forward.square")
                                        .font(.system(size: 11.5))
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .help("在访达中打开当前输出目录")
                            }
                        }
                        .padding(.horizontal, 13)
                        .padding(.vertical, 10)

                        Divider().opacity(0.5).padding(.leading, 13)

                        // Row B: Full-Width Unclipped File Naming + Suffix Chips
                        VStack(alignment: .leading, spacing: 7) {
                            HStack(spacing: 10) {
                                Text("文件命名")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundColor(BilineTheme.paperWhite)
                                    .frame(width: 58, alignment: .leading)

                                TextField("输入导出文件基础名…", text: $baseFileName)
                                    .textFieldStyle(.plain)
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundColor(BilineTheme.paperWhite)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 5.5)
                                    .background(BilineTheme.canvasBg)
                                    .overlay(RoundedRectangle(cornerRadius: 7).stroke(BilineTheme.border, lineWidth: 0.7))
                                    .clipShape(RoundedRectangle(cornerRadius: 7))
                            }

                            HStack(spacing: 6) {
                                Spacer().frame(width: 58)
                                suffixChip("恢复原片名") {
                                    baseFileName = (state.activeProject?.title ?? "Biline_Output")
                                        .replacingOccurrences(of: "/", with: "_")
                                        .replacingOccurrences(of: ":", with: "-")
                                }
                                suffixChip("+ _双语") {
                                    if !baseFileName.hasSuffix("_双语") { baseFileName += "_双语" }
                                }
                                suffixChip("+ _中文字幕") {
                                    if !baseFileName.hasSuffix("_中文字幕") { baseFileName += "_中文字幕" }
                                }
                                suffixChip("+ _\(pstDateTag())") {
                                    let tag = "_\(pstDateTag())"
                                    if !baseFileName.hasSuffix(tag) { baseFileName += tag }
                                }
                                Spacer()
                            }
                        }
                        .padding(.horizontal, 13)
                        .padding(.vertical, 10)

                        Divider().opacity(0.5).padding(.leading, 13)

                        // Row C: Language Mode + Reveal in Finder Switch
                        HStack(spacing: 10) {
                            Text("导出语言")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundColor(BilineTheme.paperWhite)
                                .frame(width: 58, alignment: .leading)

                            Picker("", selection: $exportMode) {
                                ForEach(SubtitleExportMode.allCases, id: \.self) { m in
                                    Text(m.label).tag(m)
                                }
                            }
                            .pickerStyle(.segmented)
                            .controlSize(.small)
                            .frame(maxWidth: 330)

                            Spacer()

                            HStack(spacing: 6) {
                                Text("完成后访达定位")
                                    .font(.system(size: 11.5))
                                    .foregroundColor(BilineTheme.textSecondary)
                                Toggle("", isOn: $revealInFinder)
                                    .labelsHidden()
                                    .toggleStyle(.switch)
                                    .controlSize(.small)
                                    .tint(BilineTheme.warmGoldDim)
                            }
                        }
                        .padding(.horizontal, 13)
                        .padding(.vertical, 9)
                    }
                    .background(BilineTheme.panelBg)
                    .overlay(RoundedRectangle(cornerRadius: 11).stroke(BilineTheme.border, lineWidth: 0.7))
                    .clipShape(RoundedRectangle(cornerRadius: 11))

                    // 4. Video Burn Delivery Presets + Quality/Time Telemetry + Collapsible Advanced
                    if includesVideo {
                        VStack(alignment: .leading, spacing: 10) {
                            // 3 Equal-Height Delivery Preset Cards
                            HStack(spacing: 9) {
                                ForEach(BurnDeliveryPreset.allCases) { preset in
                                    deliveryPresetCard(preset)
                                }
                            }

                            // Live Estimate & Visual Quality Telemetry Strip
                            HStack(spacing: 12) {
                                if let est = burnEstimate {
                                    telemetryCell(
                                        icon: "clock.fill",
                                        label: "预计烧录耗时",
                                        value: est.formattedDurationRange,
                                        accent: BilineTheme.warmGold
                                    )
                                    Divider().frame(height: 24).opacity(0.5)
                                    telemetryCell(
                                        icon: "internaldrive.fill",
                                        label: "按目标码率估算",
                                        value: est.formattedFileSize,
                                        accent: BilineTheme.paperWhite
                                    )
                                    Divider().frame(height: 24).opacity(0.5)
                                    telemetryCell(
                                        icon: "sparkles.tv.fill",
                                        label: "视频目标码率",
                                        value: deliveryPreset == .resolveProResMOV ? "ProRes 422 LT" : "\(targetBitrateMbpsText) · Rec.709",
                                        accent: BilineTheme.green
                                    )
                                }
                                Spacer()
                                Button {
                                    dismiss()
                                    state.selectedSection = .studio
                                    state.showStyleInspector = true
                                } label: {
                                    HStack(spacing: 4) {
                                        Circle()
                                            .fill(Color(hex: style.chineseTop.colorHex))
                                            .frame(width: 8, height: 8)
                                        Text("调样式")
                                            .font(.system(size: 11.5, weight: .medium))
                                    }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .help("当前样式：\(style.name)（中文 \(style.chineseTop.colorHex) · 原文 \(style.originalBottom.colorHex)）")
                            }
                            .padding(.horizontal, 13)
                            .padding(.vertical, 10)
                            .background(BilineTheme.panelBg)
                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(BilineTheme.borderSubtle, lineWidth: 0.7))
                            .clipShape(RoundedRectangle(cornerRadius: 10))

                            // Collapsible Advanced Quality & NLE Compatibility Controls
                            VStack(alignment: .leading, spacing: 0) {
                                Button {
                                    withAnimation(.easeInOut(duration: 0.16)) {
                                        showAdvancedOptions.toggle()
                                    }
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: showAdvancedOptions ? "chevron.down" : "chevron.right")
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundColor(BilineTheme.textSecondary)
                                        Text("高级画质与达芬奇兼容设置")
                                            .font(.system(size: 11.5, weight: .medium))
                                            .foregroundColor(BilineTheme.textSecondary)
                                        Spacer()
                                        Text(deliveryPreset == .resolveProResMOV
                                             ? "ProRes 422 LT + 48kHz PCM"
                                             : "\(qualityTier.title) · \(normalizeAudioForNLE ? "48kHz AAC 达芬奇兼容" : "原音轨直通")")
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .foregroundColor(BilineTheme.textMuted)
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .focusEffectDisabled()

                                if showAdvancedOptions {
                                    Divider().opacity(0.5)
                                    VStack(alignment: .leading, spacing: 10) {
                                        if deliveryPreset != .resolveProResMOV {
                                            HStack(spacing: 10) {
                                                VStack(alignment: .leading, spacing: 1.5) {
                                                    Text("画质码率档位")
                                                        .font(.system(size: 12, weight: .medium))
                                                        .foregroundColor(BilineTheme.paperWhite)
                                                    Text("自动按 4K/2K/1080p 分辨率抬高码率下限，杜绝 AV1 原片烧录变糊")
                                                        .font(.system(size: 10.5))
                                                        .foregroundColor(BilineTheme.textMuted)
                                                }
                                                Spacer()
                                                Picker("", selection: $qualityTier) {
                                                    ForEach(QualityTier.allCases) { tier in
                                                        Text(tier.title).tag(tier)
                                                    }
                                                }
                                                .pickerStyle(.segmented)
                                                .controlSize(.small)
                                                .frame(width: 240)
                                            }
                                        }

                                        HStack(spacing: 10) {
                                            VStack(alignment: .leading, spacing: 1.5) {
                                                Text("达芬奇音频标准化（48kHz 立体声）")
                                                    .font(.system(size: 12, weight: .medium))
                                                    .foregroundColor(BilineTheme.paperWhite)
                                                Text("将 Opus 或非标准音轨统一重编码为 48kHz AAC/PCM + 固定帧间隔，解决拖不进达芬奇问题")
                                                    .font(.system(size: 10.5))
                                                    .foregroundColor(BilineTheme.textMuted)
                                            }
                                            Spacer()
                                            Toggle("", isOn: $normalizeAudioForNLE)
                                                .labelsHidden()
                                                .toggleStyle(.switch)
                                                .controlSize(.small)
                                                .tint(BilineTheme.warmGoldDim)
                                                .disabled(deliveryPreset == .resolveProResMOV)
                                        }
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 10)
                                }
                            }
                            .background(BilineTheme.panelBg)
                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(BilineTheme.borderSubtle, lineWidth: 0.7))
                            .clipShape(RoundedRectangle(cornerRadius: 10))

                            if !hasVideo {
                                HStack(spacing: 6) {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .font(.system(size: 11.5))
                                        .foregroundColor(BilineTheme.red)
                                    Text("当前工程尚未绑定本地视频源，请先导入视频，或切到「仅导出字幕 ($0)」。")
                                        .font(.system(size: 11.5))
                                        .foregroundColor(BilineTheme.red)
                                }
                            }
                        }
                    }

                    // 5. Subtitle Format Picker (When Exporting Subtitles)
                    if includesSubs {
                        HStack(spacing: 9) {
                            subFormatToggleCard(
                                title: "ASS 特效字幕",
                                detail: "保留暖黄/白字/描边与位置",
                                isOn: $includeASS
                            )
                            subFormatToggleCard(
                                title: "SRT 通用字幕",
                                detail: "达芬奇 / 剪映 / YouTube 通用",
                                isOn: $includeSRT
                            )
                            subFormatToggleCard(
                                title: "VTT 网页字幕",
                                detail: "HTML5 网页与海外平台",
                                isOn: $includeVTT
                            )
                        }
                    }

                }
                .padding(.trailing, 5)
            }
            .frame(height: min(455, max(290, (NSScreen.main?.visibleFrame.height ?? 800) - 290)))

            // 6. Calm Hairline Footer with Output Preview & Single Warm-Gold CTA
            Divider().opacity(0.6)

            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2.5) {
                    Text("将生成文件")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(BilineTheme.textMuted)
                    let outputs: [String] = (includesSubs ? subtitleFileNames : []) + (includesVideo ? [videoOutputFileName] : [])
                    Text(outputs.isEmpty ? "请至少选择一项输出" : outputs.joined(separator: "  ·  "))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(outputs.isEmpty ? BilineTheme.red : BilineTheme.paperWhite)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if includesVideo {
                    Button("另存为…") {
                        tryExport(.saveAs)
                    }
                    .buttonStyle(.bordered)
                    .disabled(!hasVideo || !sourceAllowsBurn || state.cues.isEmpty || delivery == nil || state.isBusy)
                }

                Button("取消") { dismiss() }
                    .buttonStyle(.bordered)

                Button {
                    tryExport(.export)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: includesVideo ? "flame.fill" : "arrow.down.doc.fill")
                            .font(.system(size: 11.5, weight: .semibold))
                        Text(primaryButtonTitle)
                            .font(.system(size: 12.5, weight: .semibold))
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(BilineTheme.warmGoldDim)
                .disabled(!canExecute)
            }
        }
        .padding(22)
        .frame(width: 710)
        .background(BilineTheme.canvasBg)
        .task(id:widthInputs) { await widths.scan(widthInputs) }
        .alert(item:$overflowAction) { action in
            Alert(title:Text("仍有 \(delivery?.remaining ?? 0) 句越过安全区"),
                  message:Text((widthInputs?.placement.offset ?? 0) != 0
                        ? "当前水平偏移可能让字幕部分或全部移出画面。可回到样式检视器的“版面安全”，将 X 归零后再导出。"
                        : "可能出现字幕裁切。可返回逐句预览，或保留当前排版继续。"),
                  primaryButton:.cancel(Text("返回检查")),
                  secondaryButton:.default(Text("仍然导出")) { exportReviewed(action) })
        }
        .onChange(of: state.inspection?.stamp) { _,_ in acceptedSDR = false }
        .onChange(of: state.saveProblem) { _,problem in
            if problem != nil { activeTab = .subtitlesOnly }
        }
        .onChange(of: activeTab) { _,_ in acceptedSDR = false }
        .onChange(of: deliveryPreset) { _,_ in acceptedSDR = false }
        .alert("无法导出", isPresented: Binding(
            get: { exportError != nil }, set: { if !$0 { exportError = nil } }
        )) {
            Button("好", role: .cancel) { exportError = nil }
        } message: {
            Text(exportError ?? "")
        }
        .onAppear {
            let base = (state.activeProject?.title ?? "Biline_Output")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: ":", with: "-")
            baseFileName = base + ((state.prefersCaptionExport || state.saveProblem != nil) ? "_字幕副本" : "")
            if let srcDir = sourceVideoFolder {
                outputDir = srcDir
            } else {
                outputDir = desktopFolder
            }
            deliveryPreset = BurnDeliveryPreset.fromLegacyCodecString(state.settings.defaultBurnCodec)
            if state.activeProject?.videoPath == nil || state.prefersCaptionExport || state.saveProblem != nil {
                activeTab = .subtitlesOnly
            }
        }
    }

    private var primaryButtonTitle: String {
        switch activeTab {
        case .subtitlesOnly:
            return "立即导出字幕（\(delivery?.cues.count ?? state.cues.count) 句 · $0）"
        case .videoBurn:
            if let est = burnEstimate {
                return "开始硬件烧录 · \(est.formattedDurationRange)"
            }
            return "开始硬件烧录"
        case .both:
            if let est = burnEstimate {
                return "导出字幕并烧录 · \(est.formattedDurationRange)"
            }
            return "导出字幕并烧录"
        }
    }

    private func deliveryPresetCard(_ preset: BurnDeliveryPreset) -> some View {
        let selected = (deliveryPreset == preset)
        return Button {
            withAnimation(.easeInOut(duration: 0.14)) {
                deliveryPreset = preset
            }
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 5) {
                    Text(preset.title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(selected ? BilineTheme.warmGold : BilineTheme.paperWhite)
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    Text(preset.badge)
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundColor(selected ? BilineTheme.warmGold : BilineTheme.textSecondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(selected ? BilineTheme.warmGold.opacity(0.16) : BilineTheme.canvasBg)
                        .clipShape(Capsule())
                }
                Text(preset.subtitle)
                    .font(.system(size: 10.5))
                    .foregroundColor(BilineTheme.textSecondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)
            }
            .padding(11)
            .frame(maxWidth: .infinity, minHeight: 76, alignment: .topLeading)
            .background(selected ? BilineTheme.warmGold.opacity(0.09) : BilineTheme.panelBg)
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(selected ? BilineTheme.warmGold : BilineTheme.border, lineWidth: selected ? 1.5 : 0.7)
            )
            .clipShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
    }

    private func subFormatToggleCard(title: String, detail: String, isOn: Binding<Bool>) -> some View {
        Button {
            isOn.wrappedValue.toggle()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: isOn.wrappedValue ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 14))
                    .foregroundColor(isOn.wrappedValue ? BilineTheme.warmGold : BilineTheme.textMuted)
                VStack(alignment: .leading, spacing: 1.5) {
                    Text(title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(BilineTheme.paperWhite)
                    Text(detail)
                        .font(.system(size: 10))
                        .foregroundColor(BilineTheme.textMuted)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isOn.wrappedValue ? BilineTheme.warmGold.opacity(0.09) : BilineTheme.panelBg)
            .overlay(
                RoundedRectangle(cornerRadius: 9)
                    .stroke(isOn.wrappedValue ? BilineTheme.warmGold.opacity(0.7) : BilineTheme.borderSubtle, lineWidth: isOn.wrappedValue ? 1.2 : 0.7)
            )
            .clipShape(RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
    }

    private func telemetryCell(icon: String, label: String, value: String, accent: Color) -> some View {
        HStack(spacing: 7) {
            Image(systemName: icon)
                .font(.system(size: 12))
                .foregroundColor(accent)
            VStack(alignment: .leading, spacing: 1.5) {
                Text(label)
                    .font(.system(size: 10))
                    .foregroundColor(BilineTheme.textMuted)
                Text(value)
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundColor(accent)
            }
        }
    }

    private func dirQuickChip(_ title: String, isActive: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: isActive ? .semibold : .medium))
                .foregroundColor(isActive ? BilineTheme.warmGold : BilineTheme.textSecondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(isActive ? BilineTheme.warmGold.opacity(0.14) : BilineTheme.cardBg)
                .overlay(Capsule().stroke(isActive ? BilineTheme.warmGold.opacity(0.6) : BilineTheme.borderSubtle, lineWidth: 0.8))
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
    }

    private func suffixChip(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundColor(BilineTheme.textSecondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(BilineTheme.cardBg)
                .overlay(Capsule().stroke(BilineTheme.borderSubtle, lineWidth: 0.7))
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
    }

    private func executePrimaryExport() {
        guard let delivery else { return }
        let dir = outputDir
        let base = sanitizedBase
        let mode = exportMode
        let preset = deliveryPreset
        let opts = burnOptions
        let rev = revealInFinder
        let videoURL = dir.appendingPathComponent(videoOutputFileName)

        do {
            if activeTab == .videoBurn || activeTab == .both {
                try checkSource()
                _ = try ExportDestination(url: videoURL, protecting: state.protectedSourceURLs)
            }
            if activeTab == .subtitlesOnly || activeTab == .both {
                _ = try state.exportSubtitles(
                    to: dir,
                    baseName: base,
                    includeASS: includeASS,
                    includeSRT: includeSRT,
                    includeVTT: includeVTT,
                    mode: mode,
                    reviewedCues: delivery.cues,
                    revealInFinder: activeTab == .subtitlesOnly ? rev : false
                )
            }
        } catch {
            exportError = error.localizedDescription
            return
        }
        if activeTab == .videoBurn || activeTab == .both {
            dismiss()
            state.startBurnHardSubtitles(
                to: videoURL,
                mode: mode,
                preset: preset,
                options: opts,
                sdrConsent: consent,
                reviewedCues: delivery.cues,
                revealInFinder: rev
            )
        } else {
            dismiss()
        }
    }

    private func pickOutputDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = outputDir
        panel.prompt = "选择输出目录"
        if panel.runModal() == .OK, let dir = panel.url {
            outputDir = dir
        }
    }

    private func pickSavePanelAndBurn() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = (deliveryPreset == .resolveProResMOV) ? [.quickTimeMovie] : [.mpeg4Movie]
        panel.directoryURL = outputDir
        panel.nameFieldStringValue = videoOutputFileName
        if panel.runModal() == .OK, let outURL = panel.url {
            guard let delivery else { return }
            do {
                try checkSource()
                _ = try ExportDestination(url:outURL, protecting:state.protectedSourceURLs)
            } catch {
                exportError = error.localizedDescription
                return
            }
            let m = exportMode
            let p = deliveryPreset
            let opts = burnOptions
            let rev = revealInFinder
            dismiss()
            state.startBurnHardSubtitles(to: outURL, mode: m, preset: p, options: opts, sdrConsent: consent, reviewedCues: delivery.cues, revealInFinder: rev)
        }
    }
}

// MARK: - Task Queue & Checkpoint Resume (with Clear Completed / Clear All)

struct QueueView: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("后台任务队列与断点续作")
                            .font(.system(size: 18, weight: .bold))
                            .foregroundColor(BilineTheme.paperWhite)
                        Text("相同输入可复用已保存的结果。断网时未收到回执的请求仍可能计费，强制重跑会跳过缓存。")
                            .font(.system(size: 12))
                            .foregroundColor(BilineTheme.textSecondary)
                    }
                    Spacer()

                    if !state.jobs.isEmpty {
                        Button("清空已完成") {
                            state.clearCompletedJobs()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button("清空全部队列", role: .destructive) {
                            state.clearAllJobs()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

                if state.jobs.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "checkmark.seal")
                            .font(.system(size: 28))
                            .foregroundColor(BilineTheme.teal)
                        Text("当前没有排队或历史任务")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundColor(BilineTheme.paperWhite)
                        Text("在工作台发起语音转写、双语翻译或硬件烧录后，任务进度与续作入口会实时显示在这里。")
                            .font(.system(size: 12))
                            .foregroundColor(BilineTheme.textMuted)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(36)
                    .background(BilineTheme.panelBg)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                } else {
                    ForEach(state.jobs) { job in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text(job.projectTitle)
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .foregroundColor(BilineTheme.paperWhite)
                                PillBadge(text: job.status.label, color: statusColor(job.status))
                                Spacer()
                                Text(PacificTime.shortTimestamp(job.updatedAt))
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundColor(BilineTheme.textMuted)
                                if job.status != .running {
                                    Button {
                                        state.deleteJob(job)
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.system(size: 10.5))
                                            .foregroundColor(BilineTheme.textMuted)
                                    }
                                    .buttonStyle(.plain)
                                    .help("删除此条任务记录")
                                }
                            }

                            ProgressView(value: job.progress)
                                .tint(statusColor(job.status))

                            HStack {
                                Text(job.detailMessage)
                                    .font(.system(size: 11.5))
                                    .foregroundColor(BilineTheme.textSecondary)
                                Spacer()
                                if job.totalChunks > 0 {
                                    Text("块进度 \(job.completedChunks)/\(job.totalChunks)")
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundColor(BilineTheme.teal)
                                }
                                if job.status == .pausedResumable {
                                    Button("打开工程核对进度") {
                                        if let p = state.projects.first(where: { $0.id == job.projectId }) {
                                            guard state.openProject(p) else { return }
                                            state.selectedSection = .studio
                                            if job.kind == "translate" {
                                                state.openTranslateSheet(scope: .untranslatedOnly, forceRetranslate: false)
                                            } else if job.kind == "transcribe" {
                                                state.openTranscribeFlow()
                                            }
                                        }
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .tint(BilineTheme.warmGoldDim)
                                    .controlSize(.small)
                                }
                            }

                            if let err = job.errorMessage {
                                Text(err)
                                    .font(.system(size: 11))
                                    .foregroundColor(BilineTheme.red)
                            }
                        }
                        .padding(12)
                        .background(BilineTheme.panelBg)
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(BilineTheme.border, lineWidth: 1))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                }
            }
            .padding(20)
        }
        .background(BilineTheme.canvasBg)
    }

    private func statusColor(_ s: JobStatus) -> Color {
        switch s {
        case .completed: return BilineTheme.green
        case .running: return BilineTheme.warmGold
        case .pausedResumable: return BilineTheme.red
        case .queued, .cancelled: return BilineTheme.textMuted
        }
    }
}

// MARK: - Usage Ledger, Cache Cleanup & Redacted Run Logs

struct LedgerView: View {
    @EnvironmentObject var state: AppState
    @State private var confirmClearCaches = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("费用账本、缓存复用统计与脱敏日志")
                            .font(.system(size: 18, weight: .bold))
                            .foregroundColor(BilineTheme.paperWhite)
                        Text("所有 API Key 在落盘和复制前强制脱敏；时间一律按美西太平洋时间（PST/PDT）记录。")
                            .font(.system(size: 12))
                            .foregroundColor(BilineTheme.textSecondary)
                    }
                    Spacer()

                    HStack(spacing: 8) {
                        Button("清空日志") { state.clearLogs() }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(state.logs.isEmpty)

                        Button("清空账单") { state.clearUsageRecords() }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(state.usageRecords.isEmpty)

                        Button("清空缓存 (\(state.cacheStats.translationChunks + state.cacheStats.asrChunks))", role: .destructive) {
                            confirmClearCaches = true
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(state.cacheStats.translationChunks + state.cacheStats.asrChunks == 0)

                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(state.exportRedactedDiagnosticsLog(), forType: .string)
                            state.showToast("已复制脱敏运行日志到剪贴板")
                        } label: {
                            Label("复制日志", systemImage: "doc.on.doc")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

                // 4 KPI Cards
                HStack(spacing: 12) {
                    kpiCard(title: "本月云端实花", value: String(format: "$%.4f", state.monthSpendUSD), sub: String(format: "月度上限 $%.2f", state.settings.monthlyBudgetLimitUSD), accent: BilineTheme.warmGold)
                    kpiCard(title: "缓存累计省下", value: String(format: "$%.4f", state.totalSavedByCacheUSD), sub: "译块 \(state.cacheStats.translationChunks) · 听块 \(state.cacheStats.asrChunks)", accent: BilineTheme.green)
                    kpiCard(title: "本地离线转写", value: String(format: "%.1f 分钟", state.totalLocalAudioSeconds / 60.0), sub: "Apple Silicon $0.00", accent: BilineTheme.teal)
                    kpiCard(title: "预算安全余量", value: String(format: "$%.2f", max(0, state.settings.monthlyBudgetLimitUSD - state.monthSpendUSD)), sub: "超限自动熔断防失控", accent: BilineTheme.paperWhite)
                }

                // Usage Records
                VStack(alignment: .leading, spacing: 8) {
                    Text("明细账单（最近 \(state.usageRecords.count) 条）")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(BilineTheme.paperWhite)

                    if state.usageRecords.isEmpty {
                        Text("尚无真实 API 扣费记录。所有离线转写、样式精校、ASS/SRT/VTT 导出与原生硬字幕烧录均为 $0.00。")
                            .font(.system(size: 12))
                            .foregroundColor(BilineTheme.textMuted)
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(BilineTheme.panelBg)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    } else {
                        ForEach(state.usageRecords.prefix(40)) { r in
                            HStack(spacing: 10) {
                                Text(PacificTime.shortTimestamp(r.createdAt))
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundColor(BilineTheme.textMuted)
                                    .frame(width: 120, alignment: .leading)
                                Text(r.projectTitle)
                                    .font(.system(size: 12))
                                    .foregroundColor(BilineTheme.paperWhite)
                                    .lineLimit(1)
                                Spacer()
                                PillBadge(text: "\(r.provider):\(r.modelId)", color: BilineTheme.teal)
                                Text("in \(r.inputTokens) / out \(r.outputTokens)")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundColor(BilineTheme.textSecondary)
                                Text(String(format: "$%.4f", r.costUSD))
                                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                    .foregroundColor(BilineTheme.warmGold)
                                    .frame(width: 68, alignment: .trailing)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(BilineTheme.panelBg)
                            .clipShape(RoundedRectangle(cornerRadius: 7))
                        }
                    }
                }

                // Redacted Run Logs Console
                VStack(alignment: .leading, spacing: 8) {
                    Text("运行记录（自动脱敏 · 最近 \(state.logs.count) 条）")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(BilineTheme.paperWhite)

                    if state.logs.isEmpty {
                        Text("暂无运行记录。")
                            .font(.system(size: 12))
                            .foregroundColor(BilineTheme.textMuted)
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(BilineTheme.panelBg)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    } else {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(state.logs.prefix(60)) { entry in
                                HStack(alignment: .top, spacing: 8) {
                                    Text(PacificTime.shortTimestamp(entry.createdAt))
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundColor(BilineTheme.textMuted)
                                    Text("[\(entry.tag)]")
                                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                        .foregroundColor(logColor(entry.level))
                                        .frame(width: 78, alignment: .leading)
                                    Text(entry.message)
                                        .font(.system(size: 11.5, design: .monospaced))
                                        .foregroundColor(BilineTheme.paperWhite.opacity(0.9))
                                        .textSelection(.enabled)
                                    Spacer()
                                }
                            }
                        }
                        .padding(12)
                        .background(BilineTheme.cardBg)
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(BilineTheme.border, lineWidth: 1))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                }
            }
            .padding(20)
        }
        .background(BilineTheme.canvasBg)
        .alert("确认清空本地翻译与转写缓存？", isPresented: $confirmClearCaches) {
            Button("取消", role: .cancel) {}
            Button("确认清空", role: .destructive) {
                state.clearAllCaches()
            }
        } message: {
            Text("将清空 \(state.cacheStats.translationChunks) 个翻译块缓存与 \(state.cacheStats.asrChunks) 个语音转写块缓存。不影响当前工程已保存的字幕，但下次对相同片段重新翻译或转写时将重新调用 API。")
        }
    }

    private func kpiCard(title: String, value: String, sub: String, accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 11)).foregroundColor(BilineTheme.textSecondary)
            Text(value).font(.system(size: 20, weight: .bold, design: .monospaced)).foregroundColor(accent)
            Text(sub).font(.system(size: 10.5)).foregroundColor(BilineTheme.textMuted)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(BilineTheme.panelBg)
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(BilineTheme.border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private func logColor(_ level: LogLevel) -> Color {
        switch level {
        case .success: return BilineTheme.green
        case .warning: return BilineTheme.warmGold
        case .error: return BilineTheme.red
        case .info: return BilineTheme.teal
        }
    }
}

// MARK: - Pre-Call Cost Gate Confirmation Modal

struct CostGateSheet: View {
    let gate: PendingCostGate
    let onDismiss: () -> Void

    var body: some View {
        let est = gate.estimate
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Image(systemName: "shield.checkered")
                    .font(.system(size: 20))
                    .foregroundColor(BilineTheme.warmGold)
                VStack(alignment: .leading, spacing: 2) {
                    Text("调用前核对费用与缓存")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundColor(BilineTheme.paperWhite)
                    Text(gate.title)
                        .font(.system(size: 12))
                        .foregroundColor(BilineTheme.textSecondary)
                }
                Spacer()
            }

            VStack(spacing: 8) {
                row("调用引擎与模型", "\(est.provider.displayName) · \(est.modelId)")
                row("待译句数 / 缓存命中", "\(est.cuesToTranslate) 句待译 · \(est.cachedCues) 句复用本地缓存（$0）")
                row("分块统计", "共 \(est.totalChunks) 块 · 其中 \(est.cachedChunks) 块直接命中缓存")
                row("预估 Token 用量", "输入 ~\(est.estimatedInputTokens) / 输出 ~\(est.estimatedOutputTokens)")
                Divider().background(BilineTheme.border)
                HStack {
                    Text("本次预估花费")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(BilineTheme.paperWhite)
                    Spacer()
                    Text(String(format: "$%.4f USD", est.estimatedCostUSD))
                        .font(.system(size: 18, weight: .bold, design: .monospaced))
                        .foregroundColor(BilineTheme.warmGold)
                }
                if est.savedByCacheUSD > 0 {
                    HStack {
                        Text("已通过块级缓存为你省下")
                            .font(.system(size: 11.5))
                            .foregroundColor(BilineTheme.green)
                        Spacer()
                        Text(String(format: "-$%.4f USD", est.savedByCacheUSD))
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .foregroundColor(BilineTheme.green)
                    }
                }
            }
            .padding(12)
            .background(BilineTheme.panelBg)
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(BilineTheme.border, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 10))

            Text("续作会复用已保存且输入一致的结果。服务端已处理但本机未收到的请求，重试可能再次计费。")
                .font(.system(size: 11))
                .foregroundColor(BilineTheme.textMuted)

            HStack {
                Spacer()
                Button("取消") { onDismiss() }
                    .buttonStyle(.bordered)
                Button("确认并开始翻译") {
                    let action = gate.onConfirm
                    onDismiss()
                    action()
                }
                .buttonStyle(.borderedProminent)
                .tint(BilineTheme.warmGoldDim)
            }
        }
        .padding(20)
        .frame(width: 480)
        .background(BilineTheme.canvasBg)
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack {
            Text(k).font(.system(size: 12)).foregroundColor(BilineTheme.textSecondary)
            Spacer()
            Text(v).font(.system(size: 12, weight: .medium, design: .monospaced)).foregroundColor(BilineTheme.paperWhite)
        }
    }
}

// MARK: - Settings Sheet (Auto Model Discovery on Key Save + Dynamic Pickers + Guardrails)

struct SettingsSheet: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var updater = UpdateController.shared

    @State private var draftSettings: AppSettings = AppSettings()
    @State private var openAIKeyInput = ""
    @State private var geminiKeyInput = ""
    @State private var hasOpenAIKey = false
    @State private var hasGeminiKey = false
    @State private var showCustomUpdateSource = false

    var body: some View {
        let openAITransModels = state.availableTranslationModels(for: .openAI)
        let geminiTransModels = state.availableTranslationModels(for: .gemini)
        let openAIEditorialModels = state.availableEditorialModels(for: .openAI)
        let geminiEditorialModels = state.availableEditorialModels(for: .gemini)
        let geminiASRModels = state.availableASRModels(for: .geminiAPI)
        let openAIASRModels = state.availableASRModels(for: .openAIWhisper)

        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Biline 字轨 · 引擎、钥匙串与模型自动识别")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundColor(BilineTheme.paperWhite)
                Spacer()
                Button("关闭") { dismiss() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    // Appearance Mode (System / Light / Dark)
                    GroupBox("外观主题") {
                        HStack {
                            Text("界面外观")
                                .font(.system(size: 12))
                                .foregroundColor(BilineTheme.paperWhite)
                            Spacer()
                            Picker("", selection: Binding(
                                get: { state.settings.appearanceMode },
                                set: { state.setAppearanceMode($0) }
                            )) {
                                ForEach(AppAppearanceMode.allCases, id: \.self) { m in
                                    Text(m.label).tag(m)
                                }
                            }
                            .pickerStyle(.segmented)
                            .frame(width: 220)
                        }
                        .padding(8)
                    }

                    // Remote Software Update (Ed25519 + SHA-256, biline.duyifo.com + GitHub Releases)
                    updateSection

                    #if BILINE_OFFLINE_TESTS
                    Text("离线验收 · 已关闭网络、钥匙串及个人词库自动读取。请勿填写真实密钥。")
                        .foregroundStyle(.secondary)
                    #else
                    // Keychain API Keys + Live Auto Model Discovery
                    GroupBox("云端 API 密钥与自动识别可用模型（仅存 macOS Keychain，查询模型 $0.00）") {
                        VStack(alignment: .leading, spacing: 10) {
                            keyRow(
                                label: "OpenAI API Key",
                                isStored: hasOpenAIKey,
                                input: $openAIKeyInput,
                                onSave: {
                                    let trimmed = openAIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
                                    try? state.keyStore.saveKey(trimmed, for: .openAI)
                                    openAIKeyInput = ""
                                    hasOpenAIKey = true
                                    state.showToast("OpenAI Key 已存入钥匙串，正在自动识别可用模型…")
                                    Task {
                                        await state.refreshAvailableModels(for: .openAI)
                                        draftSettings.discoveredOpenAIModels = state.settings.discoveredOpenAIModels
                                        draftSettings.defaultOpenAIModel = state.settings.defaultOpenAIModel
                                        draftSettings.editorialOpenAIModel = state.settings.editorialOpenAIModel
                                        draftSettings.modelsLastSyncedAt = state.settings.modelsLastSyncedAt
                                    }
                                },
                                onDelete: {
                                    try? state.keyStore.deleteKey(for: .openAI)
                                    hasOpenAIKey = false
                                }
                            )
                            keyRow(
                                label: "Gemini API Key",
                                isStored: hasGeminiKey,
                                input: $geminiKeyInput,
                                onSave: {
                                    let trimmed = geminiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
                                    try? state.keyStore.saveKey(trimmed, for: .gemini)
                                    geminiKeyInput = ""
                                    hasGeminiKey = true
                                    state.showToast("Gemini Key 已存入钥匙串，正在自动识别可用模型…")
                                    Task {
                                        await state.refreshAvailableModels(for: .gemini)
                                        draftSettings.discoveredGeminiModels = state.settings.discoveredGeminiModels
                                        draftSettings.defaultGeminiModel = state.settings.defaultGeminiModel
                                        draftSettings.editorialGeminiModel = state.settings.editorialGeminiModel
                                        draftSettings.geminiASRModel = state.settings.geminiASRModel
                                        draftSettings.modelsLastSyncedAt = state.settings.modelsLastSyncedAt
                                    }
                                },
                                onDelete: {
                                    try? state.keyStore.deleteKey(for: .gemini)
                                    hasGeminiKey = false
                                }
                            )

                            Divider().background(BilineTheme.borderSubtle)

                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("已自动识别模型：OpenAI \(state.settings.discoveredOpenAIModels.count) 个 · Gemini \(state.settings.discoveredGeminiModels.count) 个")
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundColor(BilineTheme.paperWhite)
                                    if let synced = state.settings.modelsLastSyncedAt {
                                        Text("上次同步：\(PacificTime.shortTimestamp(synced))（转写与翻译面板均可直接选用）")
                                            .font(.system(size: 10.5))
                                            .foregroundColor(BilineTheme.textMuted)
                                    } else {
                                        Text("填入 Key 后自动探测，也可点右侧按钮立即拉取账号可用模型（$0.00）。")
                                            .font(.system(size: 10.5))
                                            .foregroundColor(BilineTheme.textMuted)
                                    }
                                }
                                Spacer()
                                Button {
                                    Task {
                                        await state.refreshAvailableModels()
                                        draftSettings.discoveredOpenAIModels = state.settings.discoveredOpenAIModels
                                        draftSettings.discoveredGeminiModels = state.settings.discoveredGeminiModels
                                        draftSettings.defaultOpenAIModel = state.settings.defaultOpenAIModel
                                        draftSettings.defaultGeminiModel = state.settings.defaultGeminiModel
                                        draftSettings.editorialOpenAIModel = state.settings.editorialOpenAIModel
                                        draftSettings.editorialGeminiModel = state.settings.editorialGeminiModel
                                        draftSettings.geminiASRModel = state.settings.geminiASRModel
                                        draftSettings.openAIASRModel = state.settings.openAIASRModel
                                        draftSettings.modelsLastSyncedAt = state.settings.modelsLastSyncedAt
                                    }
                                } label: {
                                    if state.isDiscoveringModels {
                                        ProgressView().controlSize(.small)
                                    } else {
                                        Label("刷新可用模型", systemImage: "arrow.clockwise")
                                            .font(.system(size: 11.5))
                                    }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(state.isDiscoveringModels || (!hasOpenAIKey && !hasGeminiKey))
                            }

                            Divider().background(BilineTheme.borderSubtle)

                            let signingInfo = CodeSigningInspector.inspectCurrentApp()
                            HStack(spacing: 8) {
                                Image(systemName: signingInfo.isStableForKeychain ? "checkmark.shield.fill" : "exclamationmark.shield.fill")
                                    .font(.system(size: 13))
                                    .foregroundColor(signingInfo.isStableForKeychain ? BilineTheme.green : BilineTheme.warmGold)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("应用代码签名：\(signingInfo.kind.displayTitle)")
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundColor(BilineTheme.paperWhite)
                                    Text(signingInfo.kind.plainSummary)
                                        .font(.system(size: 10.5))
                                        .foregroundColor(BilineTheme.textMuted)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                Spacer()
                                if !signingInfo.isStableForKeychain {
                                    Button("复制签名命令") {
                                        let appPath = Bundle.main.bundleURL.path
                                        let cmd = "bash scripts/sign-app.sh --create-cert \"\(appPath)\""
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(cmd, forType: .string)
                                        state.showToast("已复制本地签名命令。旧条目仍可能需要授权。")
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                            }
                        }
                        .padding(8)
                    }

                    #endif
                    // Dynamic Default Models for Translation & ASR
                    GroupBox("默认翻译模型与语音转写模型（按版本从新到旧排序 · 不确定就选带「推荐」的）") {
                        VStack(alignment: .leading, spacing: 9) {
                            HStack {
                                Text("默认翻译引擎").font(.system(size: 12)).frame(width: 112, alignment: .leading)
                                Picker("", selection: $draftSettings.defaultProvider) {
                                    ForEach(TranslationProvider.allCases, id: \.self) { p in
                                        Text(p.displayName).tag(p)
                                    }
                                }
                                .pickerStyle(.segmented)
                                .frame(width: 220)
                                Spacer()
                                Button {
                                    state.applyRecommendedLatestModels()
                                    draftSettings.defaultOpenAIModel = state.settings.defaultOpenAIModel
                                    draftSettings.defaultGeminiModel = state.settings.defaultGeminiModel
                                    draftSettings.editorialOpenAIModel = state.settings.editorialOpenAIModel
                                    draftSettings.editorialGeminiModel = state.settings.editorialGeminiModel
                                    draftSettings.geminiASRModel = state.settings.geminiASRModel
                                    draftSettings.openAIASRModel = state.settings.openAIASRModel
                                } label: {
                                    Label("一键选用最新推荐", systemImage: "sparkles")
                                        .font(.system(size: 11, weight: .semibold))
                                }
                                .buttonStyle(.bordered)
                                .tint(BilineTheme.warmGoldDim)
                                .controlSize(.small)
                                .help("自动将 OpenAI / Gemini 的翻译与转写默认模型全部切到当前账号最新推荐版")
                            }

                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text("OpenAI 翻译模型").font(.system(size: 12)).frame(width: 112, alignment: .leading)
                                    Picker("", selection: $draftSettings.defaultOpenAIModel) {
                                        ForEach(openAITransModels) { m in
                                            Text(m.displayName).tag(m.id)
                                        }
                                    }
                                    .labelsHidden()
                                }
                                if let note = openAITransModels.first(where: { $0.id == draftSettings.defaultOpenAIModel })?.tierNote, !note.isEmpty {
                                    Text(note)
                                        .font(.system(size: 10.5))
                                        .foregroundColor(BilineTheme.textMuted)
                                        .padding(.leading, 116)
                                }
                            }

                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text("Gemini 翻译模型").font(.system(size: 12)).frame(width: 112, alignment: .leading)
                                    Picker("", selection: $draftSettings.defaultGeminiModel) {
                                        ForEach(geminiTransModels) { m in
                                            Text(m.displayName).tag(m.id)
                                        }
                                    }
                                    .labelsHidden()
                                }
                                if let note = geminiTransModels.first(where: { $0.id == draftSettings.defaultGeminiModel })?.tierNote, !note.isEmpty {
                                    Text(note)
                                        .font(.system(size: 10.5))
                                        .foregroundColor(BilineTheme.textMuted)
                                        .padding(.leading, 116)
                                }
                            }

                            Divider().background(BilineTheme.borderSubtle)

                            HStack {
                                Text("默认审校引擎").font(.system(size: 12)).frame(width: 112, alignment: .leading)
                                Picker("", selection: $draftSettings.editorialProvider) {
                                    ForEach(TranslationProvider.allCases, id: \.self) { p in
                                        Text(p.displayName).tag(p)
                                    }
                                }
                                .pickerStyle(.segmented)
                                .frame(width: 220)
                                Spacer()
                                Text("独立分析模型 · 锁时间轴重排")
                                    .font(.system(size: 10.5))
                                    .foregroundColor(BilineTheme.teal)
                            }

                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text("OpenAI 审校模型").font(.system(size: 12)).frame(width: 112, alignment: .leading)
                                    Picker("", selection: $draftSettings.editorialOpenAIModel) {
                                        ForEach(openAIEditorialModels) { m in
                                            Text(m.displayName).tag(m.id)
                                        }
                                    }
                                    .labelsHidden()
                                }
                                if let note = openAIEditorialModels.first(where: { $0.id == draftSettings.editorialOpenAIModel })?.tierNote, !note.isEmpty {
                                    Text(note)
                                        .font(.system(size: 10.5))
                                        .foregroundColor(BilineTheme.textMuted)
                                        .padding(.leading, 116)
                                }
                            }

                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text("Gemini 审校模型").font(.system(size: 12)).frame(width: 112, alignment: .leading)
                                    Picker("", selection: $draftSettings.editorialGeminiModel) {
                                        ForEach(geminiEditorialModels) { m in
                                            Text(m.displayName).tag(m.id)
                                        }
                                    }
                                    .labelsHidden()
                                }
                                if let note = geminiEditorialModels.first(where: { $0.id == draftSettings.editorialGeminiModel })?.tierNote, !note.isEmpty {
                                    Text(note)
                                        .font(.system(size: 10.5))
                                        .foregroundColor(BilineTheme.textMuted)
                                        .padding(.leading, 116)
                                }
                            }

                            Divider().background(BilineTheme.borderSubtle)

                            HStack {
                                Text("默认转写引擎").font(.system(size: 12)).frame(width: 112, alignment: .leading)
                                Picker("", selection: $draftSettings.transcriptionEngine) {
                                    ForEach(TranscriptionEngine.allCases, id: \.self) { eng in
                                        Text(eng.displayName).tag(eng)
                                    }
                                }
                                .labelsHidden()
                            }

                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text("Gemini 转写模型").font(.system(size: 12)).frame(width: 112, alignment: .leading)
                                    Picker("", selection: $draftSettings.geminiASRModel) {
                                        ForEach(geminiASRModels) { m in
                                            Text(m.displayName).tag(m.id)
                                        }
                                    }
                                    .labelsHidden()
                                }
                                if let note = geminiASRModels.first(where: { $0.id == draftSettings.geminiASRModel })?.tierNote, !note.isEmpty {
                                    Text(note)
                                        .font(.system(size: 10.5))
                                        .foregroundColor(BilineTheme.textMuted)
                                        .padding(.leading, 116)
                                }
                            }

                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text("OpenAI 转写模型").font(.system(size: 12)).frame(width: 112, alignment: .leading)
                                    Picker("", selection: $draftSettings.openAIASRModel) {
                                        ForEach(openAIASRModels) { m in
                                            Text(m.displayName).tag(m.id)
                                        }
                                    }
                                    .labelsHidden()
                                }
                                if let note = openAIASRModels.first(where: { $0.id == draftSettings.openAIASRModel })?.tierNote, !note.isEmpty {
                                    Text(note)
                                        .font(.system(size: 10.5))
                                        .foregroundColor(BilineTheme.textMuted)
                                        .padding(.leading, 116)
                                }
                            }
                        }
                        .padding(8)
                    }

                    // Local Apple Silicon Environment Diagnostics
                    GroupBox("本机 Apple Silicon 工具链体检") {
                        VStack(alignment: .leading, spacing: 8) {
                            diagRow("原生 CoreText + VideoToolbox 硬件烧录", ok: true, note: "内置免依赖（HEVC/H.264 + 音频直通）")
                            diagRow(
                                "whisper-cli (Metal GPU 离线转写)",
                                ok: state.hasWhisperCLI && !state.discoveredWhisperModels.isEmpty,
                                note: state.discoveredWhisperModels.first.map { "已发现模型：\($0.lastPathComponent)" } ?? (state.hasWhisperCLI ? "已装 CLI，未发现 Whisper 模型" : "未找到 whisper-cli")
                            )
                            diagRow("Apple 原生离线语音 (Speech)", ok: true, note: "已内置作为免模型回退方案")
                            diagRow("yt-dlp (YouTube 免费探测与断点续传)", ok: state.hasYtdlp, note: state.hasYtdlp ? "已就绪" : "未安装（brew install yt-dlp）")
                            diagRow("ffmpeg (内嵌软字幕提取)", ok: state.hasFFmpeg, note: state.ffmpegHasLibass ? "含 libass 滤镜" : "已就绪（默认走原生烧录）")

                            HStack(spacing: 8) {
                                TextField("Whisper ggml 模型文件或目录路径（留空自动探测）", text: $draftSettings.whisperModelPath)
                                    .textFieldStyle(.roundedBorder)
                                Button("选择模型…") {
                                    let p = NSOpenPanel()
                                    p.canChooseFiles = true
                                    p.canChooseDirectories = true
                                    if p.runModal() == .OK, let u = p.url {
                                        draftSettings.whisperModelPath = u.path
                                    }
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                        .padding(8)
                    }

                    // Budget & Chunk Guardrails
                    GroupBox("缓存、预算与确认") {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("按已记账金额检查月预算 (USD)").font(.system(size: 12))
                                Spacer()
                                TextField("10.0", value: $draftSettings.monthlyBudgetLimitUSD, format: .number)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 90)
                            }
                            HStack {
                                Text("选区小额免确认阈值 (USD)").font(.system(size: 12))
                                Spacer()
                                TextField("0.05", value: $draftSettings.autoConfirmThresholdUSD, format: .number)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 90)
                            }
                            Stepper("翻译滑窗分块大小：每块 \(draftSettings.chunkSizeCues) 句", value: $draftSettings.chunkSizeCues, in: 10...50, step: 5)
                                .font(.system(size: 12))
                        }
                        .padding(8)
                    }
                }
            }

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .buttonStyle(.bordered)
                Button("保存设置") {
                    // The system menu can change the theme while this sheet is open.
                    var updated = draftSettings
                    updated.appearanceMode = state.settings.appearanceMode
                    state.saveSettings(updated)
                    state.showToast("设置已保存")
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .tint(BilineTheme.warmGoldDim)
            }
        }
        .padding(20)
        .frame(width: 630, height: 600)
        .background(BilineTheme.canvasBg)
        .onAppear {
            draftSettings = state.settings
            hasOpenAIKey = state.keyStore.hasKey(for: .openAI)
            hasGeminiKey = state.keyStore.hasKey(for: .gemini)
        }
    }

    private func keyRow(label: String, isStored: Bool, input: Binding<String>, onSave: @escaping () -> Void, onDelete: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(label).font(.system(size: 12, weight: .semibold)).foregroundColor(BilineTheme.paperWhite)
                PillBadge(text: isStored ? "已存入钥匙串" : "未配置", color: isStored ? BilineTheme.green : BilineTheme.textMuted)
                Spacer()
                if isStored {
                    Button("移除", role: .destructive, action: onDelete)
                        .buttonStyle(.plain)
                        .font(.system(size: 11))
                        .foregroundColor(BilineTheme.red)
                }
            }
            HStack(spacing: 8) {
                SecureField("粘贴新 Key（保存后不回显并自动探测模型）", text: input)
                    .textFieldStyle(.roundedBorder)
                Button("存入并识别模型", action: onSave)
                    .buttonStyle(.bordered)
                    .disabled(input.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private func diagRow(_ title: String, ok: Bool, note: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundColor(ok ? BilineTheme.green : BilineTheme.warmGold)
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(BilineTheme.paperWhite)
            Spacer()
            Text(note)
                .font(.system(size: 11))
                .foregroundColor(BilineTheme.textSecondary)
        }
    }

    @ViewBuilder
    private var updateSection: some View {
        GroupBox("软件更新（直连官网与 GitHub Releases）") {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 8) {
                    Text("当前版本 v\(updater.currentVersion) (\(updater.currentBuild))")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(BilineTheme.paperWhite)
                    if updater.isOfflineBuild {
                        PillBadge(text: "离线验收已禁用", color: BilineTheme.textMuted)
                    } else if updater.verifiesSignatures {
                        PillBadge(text: "Ed25519 + SHA-256", color: BilineTheme.green)
                    } else {
                        PillBadge(text: "GitHub 官方 SHA-256", color: BilineTheme.warmGold)
                    }
                    Spacer()
                    Button("官网") {
                        if let url = URL(string: "https://biline.duyifo.com") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11))
                    .foregroundColor(BilineTheme.warmGold)
                    .disabled(updater.isOfflineBuild)

                    Button(updater.isBusy ? "处理中…" : "检查更新") {
                        updater.checkNow()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(updater.isOfflineBuild || updater.isBusy)
                }

                if updater.isOfflineBuild {
                    Text("离线验收包不联网检查更新；正式发布版支持从 biline.duyifo.com 与 GitHub Releases 验签检查并一键升级。")
                        .font(.system(size: 11))
                        .foregroundColor(BilineTheme.textMuted)
                } else {
                    HStack(spacing: 16) {
                        Toggle("启动时自动检查（每 24 小时一次）", isOn: $updater.autoCheck)
                            .toggleStyle(.checkbox)
                            .font(.system(size: 11.5))
                        Toggle("接收测试版（Beta）", isOn: $updater.includeBeta)
                            .toggleStyle(.checkbox)
                            .font(.system(size: 11.5))
                        Spacer()
                        Button(showCustomUpdateSource ? "收起镜像" : "自定义源") {
                            showCustomUpdateSource.toggle()
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11))
                        .foregroundColor(BilineTheme.textSecondary)
                    }

                    updateStatusView

                    if showCustomUpdateSource {
                        HStack(spacing: 8) {
                            TextField("自定义更新源（留空默认 biline.duyifo.com + GitHub）", text: $updater.customBaseURL)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 11))
                            if !updater.customBaseURL.isEmpty {
                                Button("恢复默认") { updater.customBaseURL = "" }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                            }
                        }
                    }
                }
            }
            .padding(8)
        }
    }

    @ViewBuilder
    private var updateStatusView: some View {
        switch updater.state {
        case .idle:
            if let last = updater.lastCheckedAt {
                Text("上次检查：\(last.formatted(date: .abbreviated, time: .shortened))")
                    .font(.system(size: 11))
                    .foregroundColor(BilineTheme.textMuted)
            }
        case .checking:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("正在检查 biline.duyifo.com 与 GitHub Releases…")
                    .font(.system(size: 11.5))
                    .foregroundColor(BilineTheme.textSecondary)
            }
        case .upToDate:
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundColor(BilineTheme.green)
                Text("已是最新版本（v\(updater.currentVersion)）。")
                    .font(.system(size: 11.5))
                    .foregroundColor(BilineTheme.paperWhite)
            }
        case .available(let release):
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.down.circle.fill")
                        .foregroundColor(BilineTheme.warmGold)
                    Text("发现新版本 v\(release.version)")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(BilineTheme.paperWhite)
                    if release.size > 0 {
                        Text(ByteCountFormatter.string(fromByteCount: Int64(release.size), countStyle: .file))
                            .font(.system(size: 11))
                            .foregroundColor(BilineTheme.textMuted)
                    }
                    Spacer()
                    Button("跳过") { updater.skipCurrentRelease() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    Button("下载并安装") { updater.downloadAndInstall() }
                        .buttonStyle(.borderedProminent)
                        .tint(BilineTheme.warmGoldDim)
                        .controlSize(.small)
                }
                if !release.displayNotes.isEmpty {
                    Text(release.displayNotes)
                        .font(.system(size: 11))
                        .foregroundColor(BilineTheme.textSecondary)
                        .lineLimit(4)
                }
            }
            .padding(8)
            .background(BilineTheme.cardBg)
            .clipShape(RoundedRectangle(cornerRadius: 8))
        case .downloading(let progress):
            HStack(spacing: 8) {
                ProgressView(value: progress)
                    .frame(maxWidth: 260)
                Text("下载中 \(Int(progress * 100))%…")
                    .font(.system(size: 11.5))
                    .foregroundColor(BilineTheme.textSecondary)
                Spacer()
                Button("取消") { updater.cancelDownload() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        case .installing:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("正在校验签名与 SHA-256 并准备替换重启…")
                    .font(.system(size: 11.5))
                    .foregroundColor(BilineTheme.warmGold)
            }
        case .installedInFinder(let url):
            Text("更新包已校验解压至访达（\(url.lastPathComponent)），请保存未提交草稿后手动替换 /Applications/Biline.app。")
                .font(.system(size: 11))
                .foregroundColor(BilineTheme.warmGold)
        case .failed(let message):
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundColor(BilineTheme.red)
                Text(message)
                    .font(.system(size: 11))
                    .foregroundColor(BilineTheme.red)
                    .lineLimit(3)
            }
        case .offlineDisabled:
            EmptyView()
        }
    }
}

// MARK: - Cloud (Gemini / OpenAI Auto-Discovered Models) + Local Speech-to-Text Sheet

struct TranscribeSheet: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var selectedEngine: TranscriptionEngine = .geminiAPI
    @State private var selectedModelId: String = "gemini-3.8-flash"
    @State private var selectedGlossaryPackId: String = GlossaryPack.allPacksId
    @State private var selectedLanguage: String = "auto"
    @State private var autoRescueIntroGap: Bool = true
    // A local run must never inherit permission to upload audio from a cloud run.
    @State private var allowCloudIntroForLocal = false
    @State private var isRangeMode: Bool = false
    @State private var rangeStartText: String = "00:00"
    @State private var rangeEndText: String = "00:16"

    private let languageOptions: [(code: String, label: String)] = [
        ("auto", "自动识别（多语种混剪）"),
        ("en", "英语 (English)"),
        ("ja", "日语 (日本語)"),
        ("zh", "中文 (普通话)"),
        ("ko", "韩语 (한국어)"),
    ]

    private func parseTimecodeMs(_ raw: String) -> Int? {
        PacificTime.parseTimecodeMs(raw)
    }

    private func formatMMSS(_ ms: Int) -> String {
        let totalSec = max(0.0, Double(ms) / 1000.0)
        let m = Int(totalSec) / 60
        let s = totalSec - Double(m * 60)
        if abs(s - s.rounded()) < 0.05 {
            return String(format: "%02d:%02d", m, Int(s.rounded()))
        }
        return String(format: "%02d:%04.1f", m, s)
    }

    var body: some View {
        let totalDurSec = max(1.0, state.activeProject?.durationSeconds ?? Double(state.mediaDurationMs) / 1000.0)
        let totalDurMs = Int((totalDurSec * 1000.0).rounded())
        let parsedRange: (startMs: Int, endMs: Int)? = {
            guard isRangeMode else { return nil }
            guard let s = parseTimecodeMs(rangeStartText), let e = parseTimecodeMs(rangeEndText), e > s + 300 else { return nil }
            guard s < totalDurMs, min(totalDurMs, e) > s + 300 else { return nil }
            return (s, min(totalDurMs, e))
        }()
        let effectiveDurSec = parsedRange.map { max(1.0, Double($0.endMs - $0.startMs) / 1000.0) } ?? totalDurSec
        let previewSettings: AppSettings = {
            var s = state.settings
            if selectedEngine == .geminiAPI { s.geminiASRModel = selectedModelId }
            if selectedEngine == .openAIWhisper { s.openAIASRModel = selectedModelId }
            return s
        }()
        let estimate = TranscriptionService.estimateCost(durationSeconds: effectiveDurSec, engine: selectedEngine, settings: previewSettings)
        let localRescue = selectedEngine == .localWhisper && !isRangeMode && allowCloudIntroForLocal
        let mayRescue = localRescue || (selectedEngine == .openAIWhisper && !isRangeMode && autoRescueIntroGap)
        let rescueSeconds = min(45.0, effectiveDurSec)
        let rescueEstimate = mayRescue ? [TranscriptionEngine.geminiAPI, .openAIWhisper].reduce(0.0) { amount, engine in
            amount + TranscriptionService.estimateCost(durationSeconds: rescueSeconds, engine: engine, settings: previewSettings).estimatedCostUSD
        } : 0
        let missingKey: TranslationProvider? = {
            guard let req = selectedEngine.requiredProvider else { return nil }
            return state.keyStore.hasKey(for: req) ? nil : req
        }()
        let introGapMs: Int? = {
            guard let first = state.cues.first, first.startMs >= 2500 else { return nil }
            return first.startMs
        }()
        let asrModels = state.availableASRModels(for: selectedEngine)
        let chosenGlossaryCount = state.glossaryEntries(forPackId: selectedGlossaryPackId, projectId: state.activeProject?.id).count

        VStack(alignment: .leading, spacing: 13) {
            // Calm Header (Frameless X Close, Zero Blue Focus Box)
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("语音转写设置")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(BilineTheme.paperWhite)
                    Text("OpenAI 按停顿切块并在本机对轴。发现片头缺口时，先试听再决定是否补听。")
                        .font(.system(size: 11.5))
                        .foregroundColor(BilineTheme.textSecondary)
                }
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(BilineTheme.textSecondary)
                        .frame(width: 24, height: 24)
                        .background(BilineTheme.panelBg)
                        .overlay(Circle().stroke(BilineTheme.borderSubtle, lineWidth: 0.5))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .help("关闭面板")
            }

            // Engine Selector (Clean Surface List — Zero Green Pill Noise)
            VStack(spacing: 6) {
                ForEach(TranscriptionEngine.allCases, id: \.self) { eng in
                    let isOn = selectedEngine == eng
                    let hasKey = eng.requiredProvider.map { state.keyStore.hasKey(for: $0) } ?? true
                    Button {
                        selectedEngine = eng
                        let avail = state.availableASRModels(for: eng)
                        if eng == .geminiAPI {
                            selectedModelId = avail.contains(where: { $0.id == state.settings.geminiASRModel }) ? state.settings.geminiASRModel : (avail.first?.id ?? "gemini-3.8-flash")
                        } else if eng == .openAIWhisper {
                            selectedModelId = avail.contains(where: { $0.id == state.settings.openAIASRModel }) ? state.settings.openAIASRModel : (avail.first?.id ?? "whisper-1")
                        }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: isOn ? "largecircle.fill.circle" : "circle")
                                .font(.system(size: 13.5))
                                .foregroundColor(isOn ? BilineTheme.warmGold : BilineTheme.textMuted)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(eng.displayName)
                                        .font(.system(size: 12.5, weight: .semibold))
                                        .foregroundColor(BilineTheme.paperWhite)
                                    if eng.isCloudAPI && !hasKey {
                                        Text("未填 Key")
                                            .font(.system(size: 10, weight: .medium))
                                            .foregroundColor(BilineTheme.red)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(BilineTheme.red.opacity(0.12))
                                            .clipShape(RoundedRectangle(cornerRadius: 4))
                                    }
                                }
                                Text(eng.pricingNote)
                                    .font(.system(size: 11))
                                    .foregroundColor(BilineTheme.textSecondary)
                            }
                            Spacer()
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 8.5)
                        .background(isOn ? BilineTheme.warmGold.opacity(0.08) : BilineTheme.panelBg)
                        .overlay(
                            RoundedRectangle(cornerRadius: 9)
                                .stroke(isOn ? BilineTheme.warmGold.opacity(0.75) : BilineTheme.border, lineWidth: isOn ? 1.2 : 0.5)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 9))
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                }
            }

            // Unified Grouped Configuration Card
            VStack(spacing: 0) {
                if selectedEngine.isCloudAPI && !asrModels.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 8) {
                            Text("转写模型")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundColor(BilineTheme.paperWhite)
                                .frame(width: 58, alignment: .leading)
                            Picker("", selection: $selectedModelId) {
                                ForEach(asrModels) { m in
                                    Text(m.displayName).tag(m.id)
                                }
                            }
                            .labelsHidden()

                            Button {
                                guard let prov = selectedEngine.requiredProvider else { return }
                                Task {
                                    await state.refreshAvailableModels(for: prov)
                                    let avail = state.availableASRModels(for: selectedEngine)
                                    if let rec = avail.first(where: { $0.isRecommended }) {
                                        selectedModelId = rec.id
                                    } else if !avail.contains(where: { $0.id == selectedModelId }), let first = avail.first {
                                        selectedModelId = first.id
                                    }
                                }
                            } label: {
                                Group {
                                    if state.isDiscoveringModels {
                                        ProgressView().controlSize(.small)
                                    } else {
                                        Image(systemName: "arrow.clockwise")
                                            .font(.system(size: 11.5, weight: .medium))
                                            .foregroundColor(BilineTheme.textSecondary)
                                    }
                                }
                                .frame(width: 24, height: 22)
                                .background(BilineTheme.canvasBg.opacity(0.6))
                                .overlay(RoundedRectangle(cornerRadius: 5).stroke(BilineTheme.borderSubtle, lineWidth: 0.5))
                                .clipShape(RoundedRectangle(cornerRadius: 5))
                            }
                            .buttonStyle(.plain)
                            .focusEffectDisabled()
                            .disabled(state.isDiscoveringModels || missingKey != nil)
                            .help("刷新官方最新转写模型列表（$0.00 只读）")
                        }
                        if let note = asrModels.first(where: { $0.id == selectedModelId })?.tierNote, !note.isEmpty {
                            HStack(spacing: 8) {
                                Spacer().frame(width: 58)
                                Text(note)
                                    .font(.system(size: 10.5))
                                    .foregroundColor(BilineTheme.textSecondary)
                                Spacer()
                            }
                        }
                    }
                    .padding(.horizontal, 13)
                    .padding(.vertical, 10)

                    Divider().opacity(0.5).padding(.leading, 13)
                }

                // Glossary & Language Row
                HStack(spacing: 10) {
                    Text("词库语言")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(BilineTheme.paperWhite)
                        .frame(width: 58, alignment: .leading)
                    Picker("", selection: $selectedGlossaryPackId) {
                        Text("全部词库（\(state.glossary.count) 条）").tag(GlossaryPack.allPacksId)
                        ForEach(state.glossaryPacks) { pack in
                            let cnt = state.glossary.filter { $0.packId == pack.id }.count
                            Text("\(pack.name)（\(cnt) 条）").tag(pack.id)
                        }
                        Text("不使用词库").tag(GlossaryPack.noPackId)
                    }
                    .labelsHidden()

                    Picker("", selection: $selectedLanguage) {
                        ForEach(languageOptions, id: \.code) { opt in
                            Text(opt.label).tag(opt.code)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 174)
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 10)

                Divider().opacity(0.5).padding(.leading, 13)

                // Scope Row (Crisp Non-Clipped Segmented Control)
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        Text("转写范围")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(BilineTheme.paperWhite)
                            .frame(width: 58, alignment: .leading)
                        Picker("", selection: $isRangeMode) {
                            Text("整片转写").tag(false)
                            Text("补转区间").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 210)
                        Spacer()
                        Text(isRangeMode
                             ? "区间 \(PacificTime.formatTimecode(ms: Int(effectiveDurSec * 1000)))"
                             : "全片 \(PacificTime.formatTimecode(ms: Int(totalDurSec * 1000)))")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(BilineTheme.textMuted)
                    }

                    if isRangeMode {
                        HStack(spacing: 8) {
                            Spacer().frame(width: 58)
                            TextField("00:00", text: $rangeStartText)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 11.5, design: .monospaced))
                                .frame(width: 68)
                            Text("→").foregroundColor(BilineTheme.textMuted)
                            TextField("00:16", text: $rangeEndText)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 11.5, design: .monospaced))
                                .frame(width: 68)

                            if let gap = introGapMs {
                                Button("片头 00:00→\(formatMMSS(gap))") {
                                    rangeStartText = "00:00"
                                    rangeEndText = formatMMSS(gap)
                                    selectedEngine = .geminiAPI
                                    selectedModelId = state.settings.geminiASRModel
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                                .tint(BilineTheme.warmGoldDim)
                            }

                            Button("播放头 ±15s") {
                                let s = max(0, state.currentTimeMs - 15_000)
                                let e = min(totalDurMs, state.currentTimeMs + 15_000)
                                rangeStartText = formatMMSS(s)
                                rangeEndText = formatMMSS(e)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            Spacer()
                        }
                    } else if let gap = introGapMs {
                        HStack(spacing: 8) {
                            Spacer().frame(width: 58)
                            Text("当前片头 00:00→\(formatMMSS(gap)) 无字幕（常见于日语/混剪片头）")
                                .font(.system(size: 11))
                                .foregroundColor(BilineTheme.warmGold)
                            Spacer()
                            Button("只补转这段") {
                                isRangeMode = true
                                rangeStartText = "00:00"
                                rangeEndText = formatMMSS(gap)
                                selectedEngine = .geminiAPI
                                selectedModelId = state.settings.geminiASRModel
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(BilineTheme.warmGold)
                        }
                    }
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 10)

                if !isRangeMode && (selectedEngine == .openAIWhisper || selectedEngine == .localWhisper) {
                    Divider().opacity(0.5).padding(.leading, 13)
                    HStack(alignment: .center, spacing: 10) {
                        VStack(alignment: .leading, spacing: 1.5) {
                            Text("片头缺口先试听再确认（云端补听可能额外计费）")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundColor(BilineTheme.paperWhite)
                            Text("最长 45 秒。先在本机试听。每次发送及切换服务商都需再次确认。")
                                .font(.system(size: 10.5))
                                .foregroundColor(BilineTheme.textSecondary)
                        }
                        Spacer()
                        Toggle("", isOn: selectedEngine == .localWhisper ? $allowCloudIntroForLocal : $autoRescueIntroGap)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .tint(BilineTheme.warmGoldDim)
                    }
                    .padding(.horizontal, 13)
                    .padding(.vertical, 10)
                }
            }
            .background(BilineTheme.panelBg)
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(BilineTheme.border, lineWidth: 0.5))
            .clipShape(RoundedRectangle(cornerRadius: 10))

            if let missingKey {
                HStack(spacing: 8) {
                    Image(systemName: "key.fill").foregroundColor(BilineTheme.red)
                    Text("尚未保存 \(missingKey.displayName) API Key，请先在「设置」中存入钥匙串。")
                        .font(.system(size: 11.5))
                        .foregroundColor(BilineTheme.red)
                    Spacer()
                    Button("打开设置") {
                        dismiss()
                        state.showSettingsSheet = true
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            // Calm Hairline Footer Bar
            Divider().opacity(0.6)

            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2.5) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(mayRescue
                             ? String(format: "预估 $%.4f · 补听另估 $%.4f", estimate.estimatedCostUSD, rescueEstimate)
                             : (selectedEngine.isCloudAPI ? String(format: "预估 ~$%.4f", estimate.estimatedCostUSD) : "$0.00（本机离线）"))
                            .font(.system(size: 14.5, weight: .semibold, design: .monospaced))
                            .foregroundColor(selectedEngine.isCloudAPI || mayRescue ? BilineTheme.warmGold : BilineTheme.green)
                        Text("· \(estimate.modelId) · \(estimate.totalChunks) 块 · 词库 \(chosenGlossaryCount) 条")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundColor(BilineTheme.textSecondary)
                            .lineLimit(1)
                    }
                    Text(state.cues.isEmpty
                         ? "单行智能断句 · 按段复用匹配缓存"
                         : (isRangeMode ? "仅替换该时间段字幕，保留其余 \(state.cues.count) 句原文与译文不动" : "整片转写将替换当前 \(state.cues.count) 句原文"))
                        .font(.system(size: 10.5))
                        .foregroundColor(BilineTheme.textMuted)
                }
                Spacer(minLength: 8)
                Button("取消") { dismiss() }
                    .buttonStyle(.bordered)
                Button(isRangeMode ? "开始补转区间" : (localRescue ? "本机转写 · 补听前询问" : (selectedEngine.isCloudAPI ? "开始转写" : "开始离线转写"))) {
                    let eng = selectedEngine
                    let lang = selectedLanguage
                    let range = parsedRange
                    let model = eng.isCloudAPI ? selectedModelId : nil
                    let packId = selectedGlossaryPackId
                    let rescue = autoRescueIntroGap
                    dismiss()
                    state.startTranscriptionTask(
                        engine: eng,
                        language: lang,
                        force: true,
                        timeRangeMs: range,
                        modelOverride: model,
                        glossaryPackIdOverride: packId,
                        autoRescueIntroGapOverride: eng == .openAIWhisper ? rescue : nil,
                        allowCloudIntroForLocal: localRescue
                    )
                }
                .buttonStyle(.borderedProminent)
                .tint(BilineTheme.warmGoldDim)
                .disabled(missingKey != nil || state.activeProject?.videoPath == nil || (isRangeMode && parsedRange == nil))
            }
        }
        .padding(20)
        .frame(width: 636)
        .background(BilineTheme.canvasBg)
        .onAppear {
            selectedEngine = state.settings.transcriptionEngine
            autoRescueIntroGap = state.settings.autoRescueIntroGap
            if selectedEngine == .geminiAPI {
                selectedModelId = state.settings.geminiASRModel
            } else if selectedEngine == .openAIWhisper {
                selectedModelId = state.settings.openAIASRModel
            }
            selectedGlossaryPackId = state.activeProject?.selectedGlossaryPackId ?? GlossaryPack.allPacksId
            selectedLanguage = state.activeProject?.sourceLanguage ?? "auto"
            if let first = state.cues.first, first.startMs >= 2500 {
                rangeStartText = "00:00"
                rangeEndText = formatMMSS(first.startMs)
            } else {
                let s = max(0, state.currentTimeMs - 10_000)
                let e = min(totalDurMs, max(s + 15_000, state.currentTimeMs + 10_000))
                rangeStartText = formatMMSS(s)
                rangeEndText = formatMMSS(e)
            }
        }
    }
}
