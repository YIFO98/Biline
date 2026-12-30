import SwiftUI
import AppKit
import BilineCore

// MARK: - Standalone Full-Page Settings Workbench (Lyris-Inspired Frosted Glass + Sliding Optical Lens)

struct SettingsPageView: View {
    @EnvironmentObject var state: AppState
    @ObservedObject private var updater = UpdateController.shared
    @Environment(\.colorScheme) private var colorScheme

    @State private var openAIKeyInput = ""
    @State private var geminiKeyInput = ""
    @State private var baseURLDraft = ""
    @State private var monthlyBudgetDraft: Double = 10.0
    @State private var autoConfirmDraft: Double = 0.05
    @State private var hasOpenAIKey = false
    @State private var hasGeminiKey = false
    @State private var showAlternateModels = false
    @State private var showCustomUpdateSource = false
    @State private var confirmClearAICache = false
    @State private var showAllPendingReceipts = false
    @State private var managedWorkBytes: Int64 = 0
    @State private var inactiveWorkBytes: Int64 = 0

    private struct OpenAIEndpointPreset: Identifiable {
        let id: String
        let name: String
        let url: String
    }

    private let endpointPresets: [OpenAIEndpointPreset] = [
        .init(id: "openai", name: "OpenAI 官方", url: "https://api.openai.com/v1"),
        .init(id: "deepseek", name: "DeepSeek", url: "https://api.deepseek.com/v1"),
        .init(id: "openrouter", name: "OpenRouter", url: "https://openrouter.ai/api/v1"),
        .init(id: "ollama", name: "本机 Ollama", url: "http://127.0.0.1:11434/v1"),
    ]

    var body: some View {
        ZStack {
            ambientStudioBackdrop

            VStack(spacing: 0) {
                // Top Glass Header with Lyris-Style Dynamic Optical Sliding Lens Bar
                VStack(spacing: 14) {
                    HStack(alignment: .center, spacing: 14) {
                        HStack(spacing: 8) {
                            Text("Biline 字轨 · 设置")
                                .font(.system(size: 21, weight: .bold))
                                .foregroundColor(BilineTheme.paperWhite)
                            PillBadge(text: "自动保存", color: BilineTheme.teal)
                            BilineInfoTip(text: "默认直连你的 Gemini 或 OpenAI API 自动识别最新模型，同时开放兼容接口；所有修改即时生效。")
                        }
                        Spacer()
                        Button {
                            state.selectedSection = .studio
                        } label: {
                            Label("返回工作台", systemImage: "arrow.uturn.backward")
                                .font(.system(size: 14.5, weight: .semibold))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                        .focusEffectDisabled()
                    }
                    .frame(maxWidth: 840)

                    BilineSlidingLensTabBar(
                        options: SettingsPageTab.allCases,
                        selection: $state.selectedSettingsTab
                    )
                    .frame(maxWidth: 840)
                }
                .padding(.horizontal, 28)
                .padding(.top, 18)
                .padding(.bottom, 14)
                .frame(maxWidth: .infinity)
                .background(headerGlassFill)
                .overlay(alignment: .bottom) {
                    Rectangle()
                        .fill(BilineTheme.border.opacity(0.85))
                        .frame(height: 0.5)
                }

                // Scrollable Spacious Centered Content Column
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        switch state.selectedSettingsTab {
                        case .apiAndModels:
                            apiAndModelsTab
                        case .billingAndCache:
                            billingAndCacheTab
                        case .appearanceAndTools:
                            appearanceAndToolsTab
                        case .updatesAndAbout:
                            updatesAndAboutTab
                        }
                    }
                    .frame(maxWidth: 840, alignment: .leading)
                    .padding(.horizontal, 28)
                    .padding(.vertical, 24)
                    .frame(maxWidth: .infinity)
                }
            }
        }
        .onAppear {
            syncLocalDrafts()
        }
        .onChange(of: state.selectedSettingsTab) { _, newTab in
            if newTab == .billingAndCache || newTab == .apiAndModels {
                refreshWorkCacheBytes()
            }
        }
        .alert("确认清空 AI 去重缓存？", isPresented: $confirmClearAICache) {
            Button("取消", role: .cancel) {}
            Button("确认清空", role: .destructive) {
                state.clearAllCaches()
            }
        } message: {
            Text("将清空 \(state.cacheStats.translationChunks) 个翻译块与 \(state.cacheStats.asrChunks) 个转写块缓存。不会删除任何已保存工程的字幕，也不会触碰原视频；仅下次对完全相同的片段重新转写或翻译时会重新请求 API。")
        }
    }

    // MARK: - Ambient Studio Backdrop & Frosted Glass Surfaces

    private var ambientStudioBackdrop: some View {
        ZStack {
            BilineTheme.canvasBg
            RadialGradient(
                colors: [
                    BilineTheme.warmGold.opacity(colorScheme == .dark ? 0.10 : 0.08),
                    Color.clear,
                ],
                center: UnitPoint(x: 0.14, y: 0.06),
                startRadius: 20,
                endRadius: 540
            )
            RadialGradient(
                colors: [
                    BilineTheme.teal.opacity(colorScheme == .dark ? 0.08 : 0.06),
                    Color.clear,
                ],
                center: UnitPoint(x: 0.88, y: 0.18),
                startRadius: 20,
                endRadius: 500
            )
        }
        .ignoresSafeArea()
    }

    private var headerGlassFill: some View {
        LinearGradient(
            colors: colorScheme == .dark
                ? [Color(hex: "#1B1920"), Color(hex: "#16151B")]
                : [Color(hex: "#FAF8F3"), Color(hex: "#F4F0E7")],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    // MARK: - Tab 1: Quick Start (3-Step Setup Checklist → ① API Keys → ② Paths → ③ Models)

    @ViewBuilder
    private var apiAndModelsTab: some View {
        // Quick Start 3-Step Readiness Strip
        let hasAnyKey = hasGeminiKey || hasOpenAIKey
        let modelsReady = state.settings.modelsLastSyncedAt != nil || state.settings.transcriptionEngine == .localWhisper
        BilineGlassCard {
            VStack(alignment: .leading, spacing: 11) {
                HStack(alignment: .center, spacing: 10) {
                    Image(systemName: hasAnyKey ? "checkmark.seal.fill" : "bolt.circle.fill")
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundColor(hasAnyKey ? BilineTheme.green : BilineTheme.warmGold)
                    HStack(spacing: 6) {
                        Text(hasAnyKey ? "基础配置已就绪" : "快速开始 · 30 秒配好开用")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundColor(BilineTheme.paperWhite)
                        BilineInfoTip(text: "按顺序填好 ① API 密钥、② 文件存放与导出路径、③ 默认模型即可。支持 Gemini / OpenAI 官方及第三方开放接口。")
                    }
                    Spacer()
                    if hasAnyKey {
                        Button {
                            state.selectedSection = .studio
                        } label: {
                            Label("回工作台做片", systemImage: "arrow.right.circle.fill")
                                .font(.system(size: 13.5, weight: .semibold))
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(BilineTheme.warmGoldDim)
                        .controlSize(.small)
                        .focusEffectDisabled()
                    }
                }

                HStack(spacing: 8) {
                    quickStartStepPill(
                        step: "①",
                        title: "API 密钥",
                        status: hasAnyKey ? "已填写" : "待填写",
                        done: hasAnyKey
                    )
                    quickStartStepPill(
                        step: "②",
                        title: "工作区与导出路径",
                        status: state.settings.workspaceStorageMode.title,
                        done: true
                    )
                    quickStartStepPill(
                        step: "③",
                        title: "默认模型",
                        status: modelsReady ? "已同步推荐" : "可一键推荐",
                        done: modelsReady
                    )
                    Spacer(minLength: 0)
                }
            }
        }

        // Step 1: API Keys + Open Compatible Endpoint
        #if BILINE_OFFLINE_TESTS
        BilineGlassCard(title: "① API 密钥与开放接口", subtitle: "离线验收保护模式") {
            HStack(spacing: 10) {
                Image(systemName: "network.slash")
                    .font(.system(size: 16))
                    .foregroundColor(BilineTheme.warmGold)
                Text("当前为离线验收包，已关闭联网、钥匙串读写与外部模型探测。正式版在此保存 Gemini / OpenAI 密钥并支持自定义 OpenAI 兼容接口地址。")
                    .font(.system(size: 13.5))
                    .foregroundColor(BilineTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        #else
        BilineGlassCard(
            title: "① API 密钥与开放接口",
            subtitle: "必填其一即可用云端转写与翻译；密钥仅存本机 macOS 钥匙串，绝不写入工程或上传第三方"
        ) {
            VStack(alignment: .leading, spacing: 16) {
                apiKeyRow(
                    title: "Gemini API Key",
                    recommendedTag: "推荐",
                    isRecommendedHighlight: true,
                    isStored: hasGeminiKey,
                    consoleLabel: "获取 Key ↗",
                    consoleURL: "https://aistudio.google.com/apikey",
                    input: $geminiKeyInput,
                    onSave: {
                        let trimmed = geminiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
                        try? state.keyStore.saveKey(trimmed, for: .gemini)
                        geminiKeyInput = ""
                        hasGeminiKey = true
                        state.showToast("Gemini Key 已存入钥匙串，正在自动探测最新可用模型…")
                        Task { await state.refreshAvailableModels(for: .gemini) }
                    },
                    onDelete: {
                        try? state.keyStore.deleteKey(for: .gemini)
                        hasGeminiKey = false
                        state.showToast("已从钥匙串移除 Gemini Key")
                    }
                )

                Divider().opacity(0.45)

                apiKeyRow(
                    title: "OpenAI / 兼容接口",
                    recommendedTag: "支持第三方",
                    isRecommendedHighlight: false,
                    isStored: hasOpenAIKey,
                    consoleLabel: "获取 Key ↗",
                    consoleURL: "https://platform.openai.com/api-keys",
                    input: $openAIKeyInput,
                    onSave: {
                        let trimmed = openAIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
                        try? state.keyStore.saveKey(trimmed, for: .openAI)
                        openAIKeyInput = ""
                        hasOpenAIKey = true
                        state.showToast("API Key 已存入钥匙串，正在自动探测可用模型…")
                        Task { await state.refreshAvailableModels(for: .openAI) }
                    },
                    onDelete: {
                        try? state.keyStore.deleteKey(for: .openAI)
                        hasOpenAIKey = false
                        state.showToast("已从钥匙串移除 OpenAI / 兼容接口 Key")
                    }
                )

                Divider().opacity(0.45)

                // OpenAI-Compatible Open Endpoint Configuration
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Text("开放接口地址")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(BilineTheme.paperWhite)
                        PillBadge(
                            text: isCustomBaseURL ? "自定义" : "OpenAI 官方",
                            color: isCustomBaseURL ? BilineTheme.teal : BilineTheme.textMuted
                        )
                        BilineInfoTip(text: "OpenAI 兼容 Base URL，支持切换 DeepSeek、OpenRouter 或本机 Ollama。")
                        Spacer()
                    }

                    HStack(spacing: 8) {
                        TextField("https://api.openai.com/v1", text: $baseURLDraft)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 13.5, design: .monospaced))
                        Button("应用地址") {
                            applyBaseURL(baseURLDraft)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                        .disabled(baseURLDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || baseURLDraft.trimmingCharacters(in: .whitespacesAndNewlines) == state.settings.openAIBaseURL)
                    }

                    HStack(spacing: 6) {
                        Text("快捷预设：")
                            .font(.system(size: 13))
                            .foregroundColor(BilineTheme.textMuted)
                        ForEach(endpointPresets) { preset in
                            let isCurrent = state.settings.openAIBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")) == preset.url.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
                            Button(preset.name) {
                                baseURLDraft = preset.url
                                applyBaseURL(preset.url)
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 13, weight: isCurrent ? .semibold : .medium))
                            .foregroundColor(isCurrent ? BilineTheme.warmGold : BilineTheme.textSecondary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 3.5)
                            .background(isCurrent ? BilineTheme.warmGold.opacity(0.14) : BilineTheme.cardBg.opacity(0.8))
                            .overlay(
                                Capsule().stroke(isCurrent ? BilineTheme.warmGold.opacity(0.55) : BilineTheme.borderSubtle, lineWidth: 0.8)
                            )
                            .clipShape(Capsule())
                            .focusEffectDisabled()
                        }
                        Spacer()
                    }
                }

                Divider().opacity(0.45)

                // Model Auto-Discovery Status Bar
                HStack(spacing: 12) {
                    HStack(spacing: 8) {
                        Text("已探测模型：Gemini \(state.settings.discoveredGeminiModels.count) · OpenAI \(state.settings.discoveredOpenAIModels.count)")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundColor(BilineTheme.paperWhite)
                        if let synced = state.settings.modelsLastSyncedAt {
                            Text("· \(PacificTime.shortTimestamp(synced))")
                                .font(.system(size: 13))
                                .foregroundColor(BilineTheme.textMuted)
                        }
                    }
                    Spacer()
                    Button {
                        Task { await state.refreshAvailableModels() }
                    } label: {
                        if state.isDiscoveringModels {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text("探测中…")
                            }
                        } else {
                            Label("刷新模型", systemImage: "arrow.clockwise")
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(state.isDiscoveringModels || (!hasOpenAIKey && !hasGeminiKey))
                }
            }
        }
        #endif

        // Step 2: Workspace & Default Export Path (Right Below API Keys in Quick Start!)
        BilineGlassCard(
            title: "② 工作区与导出路径",
            subtitle: "所有中间文件均与原视频隔离，绝不误删原片"
        ) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .center, spacing: 8) {
                    Text("工程工作区")
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundColor(BilineTheme.paperWhite)
                    BilineInfoTip(text: "存放转写分块、对轴锚点等临时文件。选「与原视频同目录」最方便访达查看。")
                    Spacer()
                    Button {
                        state.revealWorkspaceRootInFinder()
                    } label: {
                        Label("在访达中打开", systemImage: "folder")
                            .font(.system(size: 13, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                }

                HStack(spacing: 10) {
                    ForEach(WorkspaceStorageMode.allCases) { mode in
                        let isSelected = state.settings.workspaceStorageMode == mode
                        Button {
                            state.setWorkspaceStorageMode(mode)
                            refreshWorkCacheBytes()
                        } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 6) {
                                    Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                                        .font(.system(size: 13))
                                        .foregroundColor(isSelected ? BilineTheme.warmGold : BilineTheme.textMuted)
                                    Text(mode.title)
                                        .font(.system(size: 13.5, weight: isSelected ? .semibold : .medium))
                                        .foregroundColor(BilineTheme.paperWhite)
                                        .lineLimit(1)
                                    if mode.isRecommended {
                                        PillBadge(text: "推荐", color: BilineTheme.green)
                                    }
                                    Spacer(minLength: 0)
                                }
                                Text(mode.detail)
                                    .font(.system(size: 12.5))
                                    .foregroundColor(BilineTheme.textSecondary)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 11)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(isSelected ? BilineTheme.warmGold.opacity(0.10) : BilineTheme.cardBg.opacity(0.55))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .stroke(isSelected ? BilineTheme.warmGold.opacity(0.75) : BilineTheme.borderSubtle, lineWidth: isSelected ? 1.3 : 0.7)
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .focusEffectDisabled()
                        .disabled(state.hasActiveRunningTask)
                    }
                }

                if state.settings.workspaceStorageMode != .alongsideSourceVideo {
                    HStack(spacing: 8) {
                        Image(systemName: "externaldrive.fill")
                            .font(.system(size: 12))
                            .foregroundColor(BilineTheme.warmGold)
                        Text(state.workRoot.path)
                            .font(.system(size: 12.5, design: .monospaced))
                            .foregroundColor(BilineTheme.paperWhite)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                        Spacer()
                        if state.settings.workspaceStorageMode == .customFolder {
                            Button("更改…") {
                                state.chooseCustomWorkspaceRoot()
                                refreshWorkCacheBytes()
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(BilineTheme.warmGoldDim)
                            .controlSize(.small)
                            .disabled(state.hasActiveRunningTask)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(BilineTheme.cardBg.opacity(0.65))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }

                if inactiveWorkBytes > 0 {
                    HStack(spacing: 10) {
                        Image(systemName: "trash.circle.fill")
                            .font(.system(size: 14))
                            .foregroundColor(BilineTheme.red)
                        Text("旧工作区残留 \(AppState.formatBytes(inactiveWorkBytes)) 缓存")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundColor(BilineTheme.red)
                        Spacer()
                        Button {
                            state.trashInactiveWorkCaches()
                            refreshWorkCacheBytes()
                        } label: {
                            Label("移入废纸篓", systemImage: "trash")
                                .font(.system(size: 12.5, weight: .semibold))
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(BilineTheme.red)
                        .controlSize(.small)
                        .disabled(state.hasActiveRunningTask)
                    }
                    .padding(10)
                    .background(BilineTheme.red.opacity(0.08))
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .stroke(BilineTheme.red.opacity(0.4), lineWidth: 0.8)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                }

                Divider().opacity(0.45)

                // User-Configurable Biline Trash Directory (Two-Step Safe Deletion)
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text("回收站存放位置")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundColor(BilineTheme.paperWhite)
                            BilineInfoTip(text: "删除历史工程、批量组合或替换后的原视频会先暂存到这里，二次确认后才彻底清理。")
                        }
                        Text(state.displayTrashRootPath)
                            .font(.system(size: 12.5, design: .monospaced))
                            .foregroundColor(BilineTheme.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer()
                    HStack(spacing: 6) {
                        Button("默认目录") {
                            state.setTrashStorageMode(.appDefault)
                        }
                        .buttonStyle(.bordered)
                        .tint(state.settings.trashStorageMode == .appDefault ? BilineTheme.green : nil)
                        .controlSize(.regular)

                        Button("自选位置…") {
                            state.chooseCustomTrashRoot()
                        }
                        .buttonStyle(.bordered)
                        .tint(state.settings.trashStorageMode == .customFolder ? BilineTheme.warmGoldDim : nil)
                        .controlSize(.regular)

                        Button {
                            state.revealTrashRootInFinder()
                        } label: {
                            Image(systemName: "folder")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                        .help("在访达中打开回收站目录")
                    }
                }

                Divider().opacity(0.45)

                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("默认导出目录")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(BilineTheme.paperWhite)
                        if state.settings.defaultExportDirMode == "custom" && !state.settings.customExportDirPath.isEmpty {
                            Text(state.settings.customExportDirPath)
                                .font(.system(size: 12.5, design: .monospaced))
                                .foregroundColor(BilineTheme.textSecondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    Spacer()
                    HStack(spacing: 6) {
                        exportModeChip("原片目录", mode: "source")
                        exportModeChip("桌面", mode: "desktop")
                        Button("自选固定…") {
                            let panel = NSOpenPanel()
                            panel.canChooseFiles = false
                            panel.canChooseDirectories = true
                            panel.canCreateDirectories = true
                            panel.prompt = "设为默认导出目录"
                            if panel.runModal() == .OK, let dir = panel.url {
                                state.saveDefaultExportDirectory(mode: "custom", customPath: dir.path)
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

                HStack(alignment: .center, spacing: 8) {
                    Text("导出时弹窗选路径")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundColor(BilineTheme.paperWhite)
                    BilineInfoTip(text: "开启后每次点导出都会弹出系统保存框，方便临时指定目录或改名。")
                    Spacer()
                    Toggle("", isOn: binding(\.askExportLocationOnSave))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .tint(BilineTheme.warmGoldDim)
                }
            }
        }

        // Step 3: Clean 3-Step Pipeline Default Model Chooser
        BilineGlassCard {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .center) {
                    HStack(spacing: 6) {
                        Text("③ 默认模型")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundColor(BilineTheme.paperWhite)
                        BilineInfoTip(text: "按工作顺序展示当前启用引擎的模型，不确定选哪个点右侧一键套用最新推荐。")
                    }
                    Spacer()
                    Button {
                        state.applyRecommendedLatestModels()
                    } label: {
                        Label("一键选用最新推荐", systemImage: "sparkles")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(BilineTheme.green)
                    .focusEffectDisabled()
                }

                // Step 1: Speech-to-Text
                pipelineStepBlock(
                    stepNumber: "01",
                    title: "语音转写",
                    accent: BilineTheme.warmGold
                ) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 12) {
                            Text("转写引擎")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundColor(BilineTheme.paperWhite)
                                .frame(width: 92, alignment: .leading)
                            Picker("", selection: binding(\.transcriptionEngine)) {
                                ForEach(TranscriptionEngine.allCases, id: \.self) { eng in
                                    Text(eng.displayName).tag(eng)
                                }
                            }
                            .labelsHidden()
                        }

                        if state.settings.transcriptionEngine == .geminiAPI {
                            let models = state.availableASRModels(for: .geminiAPI)
                            modelPickerRow(
                                label: "选用模型",
                                selection: binding(\.geminiASRModel),
                                models: models
                            )
                        } else if state.settings.transcriptionEngine == .openAIWhisper {
                            let models = state.availableASRModels(for: .openAIWhisper)
                            modelPickerRow(
                                label: "选用模型",
                                selection: binding(\.openAIASRModel),
                                models: models
                            )
                        } else {
                            HStack(spacing: 8) {
                                Image(systemName: "desktopcomputer")
                                    .foregroundColor(BilineTheme.green)
                                Text("本机离线转写 · 免费 $0")
                                    .font(.system(size: 13.5, weight: .medium))
                                    .foregroundColor(BilineTheme.green)
                            }
                            .padding(.leading, 104)
                        }
                    }
                }

                // Step 2: Bilingual Translation
                pipelineStepBlock(
                    stepNumber: "02",
                    title: "双语翻译",
                    accent: BilineTheme.teal
                ) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 12) {
                            Text("翻译服务商")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundColor(BilineTheme.paperWhite)
                                .frame(width: 92, alignment: .leading)
                            Picker("", selection: binding(\.defaultProvider)) {
                                ForEach(TranslationProvider.allCases, id: \.self) { p in
                                    Text(p.displayName).tag(p)
                                }
                            }
                            .pickerStyle(.segmented)
                            .frame(width: 240)
                            Spacer()
                        }

                        if state.settings.defaultProvider == .openAI {
                            modelPickerRow(
                                label: "翻译模型",
                                selection: binding(\.defaultOpenAIModel),
                                models: state.availableTranslationModels(for: .openAI)
                            )
                        } else {
                            modelPickerRow(
                                label: "翻译模型",
                                selection: binding(\.defaultGeminiModel),
                                models: state.availableTranslationModels(for: .gemini)
                            )
                        }
                    }
                }

                // Step 3: Contextual Editorial Polish
                pipelineStepBlock(
                    stepNumber: "03",
                    title: "智能审校",
                    accent: BilineTheme.purple
                ) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 12) {
                            Text("审校服务商")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundColor(BilineTheme.paperWhite)
                                .frame(width: 92, alignment: .leading)
                            Picker("", selection: binding(\.editorialProvider)) {
                                ForEach(TranslationProvider.allCases, id: \.self) { p in
                                    Text(p.displayName).tag(p)
                                }
                            }
                            .pickerStyle(.segmented)
                            .frame(width: 240)
                            Spacer()
                        }

                        if state.settings.editorialProvider == .openAI {
                            modelPickerRow(
                                label: "审校模型",
                                selection: binding(\.editorialOpenAIModel),
                                models: state.availableEditorialModels(for: .openAI)
                            )
                        } else {
                            modelPickerRow(
                                label: "审校模型",
                                selection: binding(\.editorialGeminiModel),
                                models: state.availableEditorialModels(for: .gemini)
                            )
                        }
                    }
                }

                // Chinese Direct & Auto T2S Defaults (v0.2 D4/D5)
                Divider().opacity(0.45)

                HStack(spacing: 20) {
                    Toggle(isOn: binding(\.autoDetectChineseDirectMode)) {
                        HStack(spacing: 4) {
                            Text("中文片自动直出")
                                .font(.system(size: 13.5, weight: .medium))
                            BilineInfoTip(text: "识别到中文原片（如抖音口播）时自动跳过翻译并切单轨中文字幕。")
                        }
                    }
                    .toggleStyle(.checkbox)

                    Toggle(isOn: binding(\.autoConvertTraditionalToSimplified)) {
                        HStack(spacing: 4) {
                            Text("本地转写繁转简")
                                .font(.system(size: 13.5, weight: .medium))
                            BilineInfoTip(text: "使用本地 Whisper 或 Apple 离线转写中文时自动将繁体转为简体。")
                        }
                    }
                    .toggleStyle(.checkbox)
                    Spacer()
                }

                // Optional Disclosure for Alternate Provider Backup Models
                DisclosureGroup(isExpanded: $showAlternateModels) {
                    VStack(alignment: .leading, spacing: 12) {
                        if state.settings.defaultProvider == .gemini {
                            modelPickerRow(
                                label: "OpenAI 翻译",
                                selection: binding(\.defaultOpenAIModel),
                                models: state.availableTranslationModels(for: .openAI)
                            )
                        } else {
                            modelPickerRow(
                                label: "Gemini 翻译",
                                selection: binding(\.defaultGeminiModel),
                                models: state.availableTranslationModels(for: .gemini)
                            )
                        }

                        if state.settings.editorialProvider == .gemini {
                            modelPickerRow(
                                label: "OpenAI 审校",
                                selection: binding(\.editorialOpenAIModel),
                                models: state.availableEditorialModels(for: .openAI)
                            )
                        } else {
                            modelPickerRow(
                                label: "Gemini 审校",
                                selection: binding(\.editorialGeminiModel),
                                models: state.availableEditorialModels(for: .gemini)
                            )
                        }

                        if state.settings.transcriptionEngine != .geminiAPI {
                            modelPickerRow(
                                label: "Gemini 转写",
                                selection: binding(\.geminiASRModel),
                                models: state.availableASRModels(for: .geminiAPI)
                            )
                        }
                        if state.settings.transcriptionEngine != .openAIWhisper {
                            modelPickerRow(
                                label: "OpenAI 转写",
                                selection: binding(\.openAIASRModel),
                                models: state.availableASRModels(for: .openAIWhisper)
                            )
                        }
                    }
                    .padding(.top, 8)
                } label: {
                    Text("备用服务商模型")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundColor(BilineTheme.textSecondary)
                }
            }
        }
    }

    // MARK: - Tab 2: Billing Mode, Plain-Language Budget & Cache Cleanup

    @ViewBuilder
    private var billingAndCacheTab: some View {
        // Card 1: Billing Mode & Monthly Usage
        BilineGlassCard(
            title: "计费模式与本月用量",
            subtitle: "直连你的 API 账号按量实付，Biline 零抽成、无订阅；所有本机剪辑、样式精校与硬字幕烧录永久免费"
        ) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    glassMetricTile(
                        title: "本月已记账实花",
                        value: String(format: "$%.4f", state.monthSpendUSD),
                        note: String(format: "月度预警上限 $%.2f", state.settings.monthlyBudgetLimitUSD),
                        accent: BilineTheme.warmGold
                    )
                    glassMetricTile(
                        title: "块级缓存累计省下",
                        value: String(format: "$%.4f", state.totalSavedByCacheUSD),
                        note: "已复用译块 \(state.cacheStats.translationChunks) · 听块 \(state.cacheStats.asrChunks)",
                        accent: BilineTheme.green
                    )
                    glassMetricTile(
                        title: "本机离线免费转写",
                        value: String(format: "%.1f 分钟", state.totalLocalAudioSeconds / 60.0),
                        note: "Apple Silicon $0.00",
                        accent: BilineTheme.teal
                    )
                }

                // Budget utilization progress bar (confirmed spend + active/unresolved holds)
                let limit = max(0.01, state.settings.monthlyBudgetLimitUSD)
                let committedSpend = state.monthSpendUSD + state.heldMonthBudgetUSD
                let ratio = min(1.0, max(0.0, committedSpend / limit))
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text("本月预算进度")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundColor(BilineTheme.paperWhite)
                        if state.heldMonthBudgetUSD > 0.000001 {
                            PillBadge(
                                text: String(format: "含待核/运行预留 $%.4f", state.heldMonthBudgetUSD),
                                color: BilineTheme.warmGold
                            )
                        }
                        Spacer()
                        Text(String(format: "剩余额度 $%.2f USD（已占 %.0f%%）", max(0, limit - committedSpend), ratio * 100))
                            .font(.system(size: 13.5, design: .monospaced))
                            .foregroundColor(ratio > 0.85 ? BilineTheme.red : BilineTheme.textSecondary)
                    }
                    ProgressView(value: ratio)
                        .tint(ratio > 0.85 ? BilineTheme.red : BilineTheme.warmGold)
                }

                let pendingReceipts = state.pendingBudgetReceipts
                if !pendingReceipts.isEmpty {
                    let visibleReceipts = showAllPendingReceipts
                        ? pendingReceipts
                        : Array(pendingReceipts.prefix(6))
                    VStack(alignment: .leading, spacing: 7) {
                        HStack(spacing: 6) {
                            Image(systemName: "clock.badge.exclamationmark")
                                .font(.system(size: 12.5))
                                .foregroundColor(BilineTheme.warmGold)
                            Text("超时 / 中断待核回执（共 \(pendingReceipts.count) 笔 · 已暂占安全预算防重复扣费）")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundColor(BilineTheme.paperWhite)
                            Spacer()
                            if pendingReceipts.count > 6 {
                                Button(showAllPendingReceipts ? "收起至前 6 笔" : "展开全部 (\(pendingReceipts.count) 笔)") {
                                    showAllPendingReceipts.toggle()
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }
                        }
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 7) {
                                ForEach(visibleReceipts) { item in
                                    HStack(spacing: 8) {
                                        Text("\(item.provider) · \(item.modelId)")
                                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                                            .foregroundColor(BilineTheme.paperWhite)
                                        Text(String(format: "预留 $%.4f", item.reservedUSD))
                                            .font(.system(size: 11.5, design: .monospaced))
                                            .foregroundColor(BilineTheme.warmGold)
                                        if !item.detail.isEmpty {
                                            Text(item.detail)
                                                .font(.system(size: 11))
                                                .foregroundColor(BilineTheme.textMuted)
                                                .lineLimit(1)
                                        }
                                        Spacer()
                                        Button("核实未扣费 · 释放") {
                                            state.reconcilePendingBudgetReceipt(item, didCharge: false)
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.mini)
                                        Button("核实已扣费 · 入账") {
                                            state.reconcilePendingBudgetReceipt(item, didCharge: true)
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .tint(BilineTheme.warmGoldDim)
                                        .controlSize(.mini)
                                    }
                                }
                            }
                        }
                        .frame(maxHeight: showAllPendingReceipts ? 240 : 185)
                    }
                    .padding(10)
                    .background(BilineTheme.cardBg)
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(BilineTheme.warmGold.opacity(0.45), lineWidth: 0.8))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }

                Divider().opacity(0.45)

                VStack(alignment: .leading, spacing: 10) {
                    Text("启动前展示逐项预估，跑完按真实 Token 记账；账户余额与礼金以官方页为准。")
                        .font(.system(size: 13))
                        .foregroundColor(BilineTheme.textSecondary)

                    HStack(spacing: 10) {
                        Button {
                            if let url = URL(string: "https://platform.openai.com/settings/organization/billing/overview") {
                                NSWorkspace.shared.open(url)
                            }
                        } label: {
                            Label("打开 OpenAI 官方账单 ↗", systemImage: "arrow.up.right.square")
                                .font(.system(size: 14, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                        .disabled(updater.isOfflineBuild)

                        Button {
                            let custom = state.settings.customGeminiBillingURL.trimmingCharacters(in: .whitespacesAndNewlines)
                            let target = (!custom.isEmpty && (custom.hasPrefix("https://") || custom.hasPrefix("http://")))
                                ? custom
                                : "https://aistudio.google.com/billing"
                            if let url = URL(string: target) {
                                NSWorkspace.shared.open(url)
                            }
                        } label: {
                            Label("打开 Google AI Studio 结算与礼金 ↗", systemImage: "arrow.up.right.square")
                                .font(.system(size: 14, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                        .disabled(updater.isOfflineBuild)

                        Spacer()

                        Button {
                            state.selectedRecordsTab = .ledger
                            state.selectedSection = .records
                        } label: {
                            Label("查看每笔 Token 明细", systemImage: "list.bullet.rectangle")
                                .font(.system(size: 14, weight: .semibold))
                        }
                        .buttonStyle(.plain)
                        .foregroundColor(BilineTheme.warmGold)
                        .focusEffectDisabled()
                    }

                    // Optional local-only custom Gemini billing deep-link (keeps personal billing account IDs out of source code!)
                    HStack(spacing: 8) {
                        Text("Gemini 结算直达链接（可选，仅存本机）")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundColor(BilineTheme.textSecondary)
                        TextField("默认 https://aistudio.google.com/billing（可贴你的专属 ?billing=... 链接）", text: binding(\.customGeminiBillingURL))
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 13.5, design: .monospaced))
                        if !state.settings.customGeminiBillingURL.isEmpty {
                            Button("恢复默认") {
                                var updated = state.settings
                                updated.customGeminiBillingURL = ""
                                state.saveSettings(updated)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                    .padding(.top, 2)
                }
            }
        }

        // Card 2: Plain-Language Budget Guardrails & Chunk Size
        BilineGlassCard(
            title: "预算与分段",
            subtitle: "新手保持默认即可安心使用"
        ) {
            VStack(alignment: .leading, spacing: 16) {
                // Monthly limit
                HStack(alignment: .center, spacing: 16) {
                    HStack(spacing: 5) {
                        Text("月度费用预警上限")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(BilineTheme.paperWhite)
                        BilineInfoTip(text: "本月累计记账达到该上限时自动弹窗拦截，防止批量任务超支。")
                    }
                    Spacer()
                    HStack(spacing: 6) {
                        Text("$")
                            .font(.system(size: 14, weight: .semibold, design: .monospaced))
                            .foregroundColor(BilineTheme.warmGold)
                        TextField("10.0", value: $monthlyBudgetDraft, format: .number)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 14, design: .monospaced))
                            .frame(width: 86)
                            .onSubmit { commitBudgetDrafts() }
                        Button("应用") { commitBudgetDrafts() }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(abs(monthlyBudgetDraft - state.settings.monthlyBudgetLimitUSD) < 0.0001)
                    }
                }

                Divider().opacity(0.45)

                // Small auto-confirm threshold
                HStack(alignment: .center, spacing: 16) {
                    HStack(spacing: 5) {
                        Text("小额免确认阈值")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(BilineTheme.paperWhite)
                        BilineInfoTip(text: "只重译或微调少量句子、且预估花销低于该金额时直接开跑，省去重复点确认。")
                    }
                    Spacer()
                    HStack(spacing: 6) {
                        Text("$")
                            .font(.system(size: 14, weight: .semibold, design: .monospaced))
                            .foregroundColor(BilineTheme.warmGold)
                        TextField("0.05", value: $autoConfirmDraft, format: .number)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 14, design: .monospaced))
                            .frame(width: 86)
                            .onSubmit { commitBudgetDrafts() }
                        Button("应用") { commitBudgetDrafts() }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(abs(autoConfirmDraft - state.settings.autoConfirmThresholdUSD) < 0.0001)
                    }
                }

                Divider().opacity(0.45)

                // Plain-Language Chunk Size Setting
                HStack(alignment: .center, spacing: 16) {
                    HStack(spacing: 6) {
                        Text("单批翻译句数")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(BilineTheme.paperWhite)
                        PillBadge(text: "推荐 25 句", color: BilineTheme.green)
                        BilineInfoTip(text: "长视频会自动按批分段发给 AI 并即时落盘。默认 25 句最均衡。")
                    }
                    Spacer()
                    HStack(spacing: 10) {
                        Text("每批 \(state.settings.chunkSizeCues) 句")
                            .font(.system(size: 14, weight: .bold, design: .monospaced))
                            .foregroundColor(BilineTheme.warmGold)
                            .frame(minWidth: 74, alignment: .trailing)
                        Stepper("", value: binding(\.chunkSizeCues), in: 10...50, step: 5)
                            .labelsHidden()
                    }
                }
            }
        }

        // Card 3: One-Click Safe Cache Cleanup
        BilineGlassCard(
            title: "缓存清理",
            subtitle: "清理一律移入废纸篓，绝不触碰原视频与已保存字幕"
        ) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .center, spacing: 12) {
                    HStack(spacing: 8) {
                        Text("临时工作缓存")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(BilineTheme.paperWhite)
                        PillBadge(text: AppState.formatBytes(managedWorkBytes), color: managedWorkBytes > 0 ? BilineTheme.warmGold : BilineTheme.textMuted)
                        BilineInfoTip(text: "音频提取与中间文件（\(state.settings.workspaceStorageMode.title)）。移入废纸篓随时可还原。")
                    }
                    Spacer()
                    Button("改路径") {
                        state.selectedSettingsTab = .apiAndModels
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(BilineTheme.warmGold)
                    .focusEffectDisabled()

                    Button(role: .destructive) {
                        state.trashAllSafeWorkCaches()
                        refreshWorkCacheBytes()
                    } label: {
                        Label("移入废纸篓", systemImage: "trash")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(managedWorkBytes > 0 ? BilineTheme.red : BilineTheme.textMuted)
                    }
                    .buttonStyle(.bordered)
                    .disabled(managedWorkBytes == 0 || state.hasActiveRunningTask)
                }

                Divider().opacity(0.45)

                let totalCachedChunks = state.cacheStats.translationChunks + state.cacheStats.asrChunks
                HStack(alignment: .center, spacing: 12) {
                    HStack(spacing: 8) {
                        Text("AI 去重缓存")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(BilineTheme.paperWhite)
                        PillBadge(text: "译块 \(state.cacheStats.translationChunks) · 听块 \(state.cacheStats.asrChunks)", color: BilineTheme.teal)
                        BilineInfoTip(text: "相同音频或台词二次处理免费复用（$0）。清空后不影响现有工程，仅下次重跑同片段会重新调用 API。")
                    }
                    Spacer()
                    Button(role: .destructive) {
                        confirmClearAICache = true
                    } label: {
                        Label("清空 AI 缓存…", systemImage: "eraser")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(totalCachedChunks > 0 ? BilineTheme.red : BilineTheme.textMuted)
                    }
                    .buttonStyle(.bordered)
                    .disabled(totalCachedChunks == 0 || state.hasActiveRunningTask)
                }
            }
        }
    }

    private func quickStartStepPill(step: String, title: String, status: String, done: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: done ? "checkmark.circle.fill" : "circle.dashed")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundColor(done ? BilineTheme.green : BilineTheme.warmGold)
            Text("\(step) \(title)")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(BilineTheme.paperWhite)
            Text(status)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundColor(done ? BilineTheme.green : BilineTheme.warmGold)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background((done ? BilineTheme.green : BilineTheme.warmGold).opacity(0.10))
        .overlay(
            Capsule().stroke((done ? BilineTheme.green : BilineTheme.warmGold).opacity(0.4), lineWidth: 0.7)
        )
        .clipShape(Capsule())
    }

    private func exportModeChip(_ title: String, mode: String) -> some View {
        let active = state.settings.defaultExportDirMode == mode
        return Button {
            state.saveDefaultExportDirectory(mode: mode)
        } label: {
            Text(title)
                .font(.system(size: 13, weight: active ? .semibold : .medium))
                .foregroundColor(active ? BilineTheme.warmGold : BilineTheme.textSecondary)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(active ? BilineTheme.warmGold.opacity(0.14) : BilineTheme.cardBg)
                .overlay(Capsule().stroke(active ? BilineTheme.warmGold.opacity(0.65) : BilineTheme.borderSubtle, lineWidth: 0.8))
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
    }

    // MARK: - Tab 3: Appearance & Local Apple Silicon Toolchain

    @ViewBuilder
    private var appearanceAndToolsTab: some View {
        // Card 1: Theme Visual Selector
        BilineGlassCard(
            title: "界面外观主题",
            subtitle: "全局实时同步所有窗口与顶部系统菜单栏，视频监视器画布始终保持影院级纯黑防偏色"
        ) {
            HStack(spacing: 12) {
                ForEach(AppAppearanceMode.allCases, id: \.self) { mode in
                    let isSelected = state.settings.appearanceMode == mode
                    Button {
                        state.setAppearanceMode(mode)
                    } label: {
                        VStack(alignment: .leading, spacing: 10) {
                            themeSwatchPreview(for: mode)
                                .frame(height: 54)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .stroke(BilineTheme.borderSubtle, lineWidth: 0.7)
                                )
                            HStack(spacing: 6) {
                                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 13))
                                    .foregroundColor(isSelected ? BilineTheme.warmGold : BilineTheme.textMuted)
                                Text(mode.label)
                                    .font(.system(size: 14, weight: isSelected ? .semibold : .medium))
                                    .foregroundColor(BilineTheme.paperWhite)
                            }
                        }
                        .padding(11)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(isSelected ? BilineTheme.warmGold.opacity(0.10) : BilineTheme.cardBg.opacity(0.55))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(isSelected ? BilineTheme.warmGold.opacity(0.75) : BilineTheme.borderSubtle, lineWidth: isSelected ? 1.4 : 0.7)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                }
            }
        }

        // Card 2: Code Signing & Keychain Stability
        #if !BILINE_OFFLINE_TESTS
        BilineGlassCard(
            title: "应用代码签名与钥匙串授权",
            subtitle: "使用稳定的签名身份，可避免每次版本更新后反复弹出钥匙串密码框"
        ) {
            let signingInfo = CodeSigningInspector.inspectCurrentApp()
            HStack(spacing: 12) {
                Image(systemName: signingInfo.isStableForKeychain ? "checkmark.shield.fill" : "exclamationmark.shield.fill")
                    .font(.system(size: 20))
                    .foregroundColor(signingInfo.isStableForKeychain ? BilineTheme.green : BilineTheme.warmGold)
                VStack(alignment: .leading, spacing: 3) {
                    Text(signingInfo.kind.displayTitle)
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundColor(BilineTheme.paperWhite)
                    Text(signingInfo.kind.plainSummary)
                        .font(.system(size: 13.5))
                        .foregroundColor(BilineTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                if !signingInfo.isStableForKeychain {
                    Button("复制本地签名命令") {
                        let appPath = Bundle.main.bundleURL.path
                        let cmd = "bash scripts/sign-app.sh --create-cert \"\(appPath)\""
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(cmd, forType: .string)
                        state.showToast("已复制本地签名命令。")
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        #endif

        // Card 3: Apple Silicon Toolchain Diagnostics
        BilineGlassCard(
            title: "本机 Apple Silicon 工具链体检",
            subtitle: "核心烧录、字幕导出与苹果离线语音全部内置免依赖；仅选配项按需安装"
        ) {
            VStack(alignment: .leading, spacing: 11) {
                diagRow("原生 CoreText + VideoToolbox 硬件烧录", ok: true, note: "内置免依赖（HEVC / H.264 / ProRes + 音频直通）")
                diagRow(
                    "whisper-cli (Metal GPU 离线转写)",
                    ok: state.hasWhisperCLI && !state.discoveredWhisperModels.isEmpty,
                    optional: true,
                    note: state.discoveredWhisperModels.first.map { "已发现模型：\($0.lastPathComponent)" } ?? (state.hasWhisperCLI ? "已装 CLI，可下方指定 ggml 模型" : "可选 · 离线 Whisper 需要")
                )
                diagRow("Apple 原生离线语音 (Speech)", ok: true, note: "已内置作为免费回退方案")
                diagRow("yt-dlp (可选 · 仅直接粘贴 YouTube 链接时需要)", ok: state.hasYtdlp, optional: true, note: state.hasYtdlp ? "已就绪" : "未安装（本地拖视频完全不受影响）")
                diagRow("ffmpeg (内嵌软字幕提取)", ok: state.hasFFmpeg, optional: true, note: state.ffmpegHasLibass ? "含 libass 滤镜" : (state.hasFFmpeg ? "已就绪（默认走原生烧录）" : "未安装"))

                Divider().opacity(0.45).padding(.vertical, 2)

                // One-Click Local Whisper Model Manager (v0.2 D5)
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Text("本地 Whisper 模型一键管理（$0 离线 · 自动繁转简）")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(BilineTheme.paperWhite)
                        BilineInfoTip(text: "下载到 ~/Library/Application Support/Biline/models/，无需手找文件；支持随时移入废纸篓释放空间。")
                        Spacer()
                        if let status = state.whisperDownloadStatus {
                            Text(status)
                                .font(.system(size: 12.5, design: .monospaced))
                                .foregroundColor(BilineTheme.warmGold)
                                .lineLimit(1)
                        }
                    }

                    if state.downloadingWhisperModelId != nil {
                        HStack(spacing: 10) {
                            ProgressView(value: state.whisperDownloadProgress)
                                .tint(BilineTheme.warmGold)
                            Button("取消下载") { state.cancelWhisperModelDownload() }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                        }
                    }

                    ForEach(WhisperModelOption.catalog) { option in
                        let installed = WhisperModelManager.installedURL(for: option, discovered: state.discoveredWhisperModels)
                        let isDownloadingThis = state.downloadingWhisperModelId == option.id
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(option.displayName)
                                        .font(.system(size: 13.5, weight: .medium))
                                        .foregroundColor(BilineTheme.paperWhite)
                                    if let badge = option.badge {
                                        PillBadge(text: badge, color: badge == "推荐" ? BilineTheme.green : BilineTheme.teal)
                                    }
                                    Text(option.sizeLabel)
                                        .font(.system(size: 12.5, design: .monospaced))
                                        .foregroundColor(BilineTheme.textMuted)
                                }
                                Text(option.summary)
                                    .font(.system(size: 12.5))
                                    .foregroundColor(BilineTheme.textSecondary)
                            }
                            Spacer()
                            if let url = installed {
                                PillBadge(text: "已就绪", color: BilineTheme.green)
                                Button {
                                    state.trashWhisperModel(at: url)
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.system(size: 11))
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .help("移入废纸篓释放空间")
                            } else {
                                Button(isDownloadingThis ? "下载中…" : "一键下载") {
                                    state.downloadWhisperModel(option)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(state.downloadingWhisperModelId != nil || updater.isOfflineBuild)
                            }
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 8)
                        .background(BilineTheme.cardBg.opacity(0.55))
                        .overlay(RoundedRectangle(cornerRadius: 9).stroke(BilineTheme.borderSubtle, lineWidth: 0.7))
                        .clipShape(RoundedRectangle(cornerRadius: 9))
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 5) {
                        Text("自定义 Whisper 模型路径")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundColor(BilineTheme.textSecondary)
                        BilineInfoTip(text: "留空自动探测 Biline / Subtitle Edit / MacWhisper / Homebrew 目录，也可手动指定已有 ggml .bin 文件。")
                    }
                    HStack(spacing: 8) {
                        TextField("留空自动探测", text: binding(\.whisperModelPath))
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 13.5))
                        Button("选择…") {
                            let p = NSOpenPanel()
                            p.canChooseFiles = true
                            p.canChooseDirectories = true
                            if p.runModal() == .OK, let u = p.url {
                                var updated = state.settings
                                updated.whisperModelPath = u.path
                                state.saveSettings(updated)
                                state.showToast("已更新 Whisper 模型路径")
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
        }
    }

    // MARK: - Tab 4: Updates & About

    @ViewBuilder
    private var updatesAndAboutTab: some View {
        // Card 1: Ed25519 Signed Remote Updater
        BilineGlassCard(
            title: "软件更新（直连官网与 GitHub Releases）",
            subtitle: "所有更新包均经 Ed25519 数字签名与 SHA-256 双重校验，安全一键升级"
        ) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 8) {
                            Text("当前版本 v\(updater.currentVersion) (Build \(updater.currentBuild))")
                                .font(.system(size: 14, weight: .bold))
                                .foregroundColor(BilineTheme.paperWhite)
                            if updater.isOfflineBuild {
                                PillBadge(text: "离线验收已禁用", color: BilineTheme.textMuted)
                            } else if updater.verifiesSignatures {
                                PillBadge(text: "Ed25519 + SHA-256", color: BilineTheme.green)
                            } else {
                                PillBadge(text: "GitHub SHA-256", color: BilineTheme.warmGold)
                            }
                        }
                        if !updater.isOfflineBuild, let last = updater.lastCheckedAt {
                            Text("上次检查：\(last.formatted(date: .abbreviated, time: .shortened))")
                                .font(.system(size: 13.5))
                                .foregroundColor(BilineTheme.textMuted)
                        }
                    }
                    Spacer()
                    Button(updater.isBusy ? "检查中…" : "立即检查更新") {
                        updater.checkNow()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(BilineTheme.warmGoldDim)
                    .disabled(updater.isOfflineBuild || updater.isBusy)
                }

                if updater.isOfflineBuild {
                    Text("离线验收包不联网检查更新；正式发布版支持从 biline.duyifo.com 与 GitHub Releases 验签检查并一键升级。")
                        .font(.system(size: 13.5))
                        .foregroundColor(BilineTheme.textMuted)
                } else {
                    Divider().opacity(0.45)

                    HStack(spacing: 20) {
                        Toggle("启动时自动检查更新", isOn: $updater.autoCheck)
                            .toggleStyle(.checkbox)
                            .font(.system(size: 13.5))
                            .help("启动与切回前台时静默检查（10 分钟防抖）；发现新版本只在右上角亮起提示胶囊，不弹窗打断剪辑")
                        Toggle("接收测试版（Beta）", isOn: $updater.includeBeta)
                            .toggleStyle(.checkbox)
                            .font(.system(size: 13.5))
                        Spacer()
                        Button(showCustomUpdateSource ? "收起自定义源" : "自定义更新镜像") {
                            showCustomUpdateSource.toggle()
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 13.5))
                        .foregroundColor(BilineTheme.textSecondary)
                        .focusEffectDisabled()
                    }

                    updateStatusBlock

                    if showCustomUpdateSource {
                        HStack(spacing: 8) {
                            TextField("自定义更新源（留空默认 biline.duyifo.com + GitHub）", text: $updater.customBaseURL)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 13.5))
                            if !updater.customBaseURL.isEmpty {
                                Button("恢复默认") { updater.customBaseURL = "" }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                            }
                        }
                    }
                }
            }
        }

        // Card 2: About Biline
        BilineGlassCard {
            HStack(alignment: .center, spacing: 16) {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color(hex: "#26211B"), Color(hex: "#15120F")],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 56, height: 56)
                    .overlay(
                        VStack(spacing: 4.5) {
                            Capsule().fill(Color(hex: "#F6C95E")).frame(width: 28, height: 5.5)
                            Capsule().fill(Color(hex: "#F4F2EC")).frame(width: 20, height: 4)
                        }
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(BilineTheme.warmGold.opacity(0.35), lineWidth: 1)
                    )

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text("Biline · 字轨")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundColor(BilineTheme.paperWhite)
                        PillBadge(text: "MIT 开源免费", color: BilineTheme.warmGold)
                    }
                    Text("专为 Apple Silicon Mac 创作者打造的原生双语字幕工作台——达芬奇风格剪辑页、多引擎转写审校、水平位置五处同步与 VideoToolbox 硬件直出。")
                        .font(.system(size: 13.5))
                        .foregroundColor(BilineTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 14) {
                        Button("官方网站 biline.duyifo.com ↗") {
                            if let url = URL(string: "https://biline.duyifo.com") { NSWorkspace.shared.open(url) }
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundColor(BilineTheme.warmGold)
                        .disabled(updater.isOfflineBuild)

                        Button("GitHub 开源仓库 ↗") {
                            if let url = URL(string: "https://github.com/YIFO98/Biline") { NSWorkspace.shared.open(url) }
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundColor(BilineTheme.teal)
                        .disabled(updater.isOfflineBuild)

                        Button("更新日志 ↗") {
                            if let url = URL(string: "https://github.com/YIFO98/Biline/releases") { NSWorkspace.shared.open(url) }
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundColor(BilineTheme.textSecondary)
                        .disabled(updater.isOfflineBuild)
                    }
                    .padding(.top, 2)
                }
                Spacer()
            }
        }
    }

    // MARK: - Reusable Glass Subcomponents

    private func apiKeyRow(
        title: String,
        recommendedTag: String,
        isRecommendedHighlight: Bool = false,
        isStored: Bool,
        consoleLabel: String,
        consoleURL: String,
        input: Binding<String>,
        onSave: @escaping () -> Void,
        onDelete: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(BilineTheme.paperWhite)
                PillBadge(text: isStored ? "已就绪" : "未配置", color: isStored ? BilineTheme.green : BilineTheme.textMuted)
                if isRecommendedHighlight {
                    PillBadge(text: recommendedTag, color: BilineTheme.green)
                } else if !recommendedTag.isEmpty {
                    Text(recommendedTag)
                        .font(.system(size: 12.5))
                        .foregroundColor(BilineTheme.textMuted)
                }
                Spacer()
                Button(consoleLabel) {
                    if let url = URL(string: consoleURL) { NSWorkspace.shared.open(url) }
                }
                .buttonStyle(.plain)
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(BilineTheme.warmGold)
                .focusEffectDisabled()

                if isStored {
                    Button("移除", role: .destructive, action: onDelete)
                        .buttonStyle(.plain)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(BilineTheme.red)
                        .focusEffectDisabled()
                }
            }
            HStack(spacing: 8) {
                SecureField("粘贴 API Key…", text: input)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 13.5))
                Button("存入", action: onSave)
                    .buttonStyle(.bordered)
                    .disabled(input.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private func pipelineStepBlock<Content: View>(
        stepNumber: String,
        title: String,
        accent: Color,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 8) {
                Text(stepNumber)
                    .font(.system(size: 12.5, weight: .bold, design: .monospaced))
                    .foregroundColor(accent)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(accent.opacity(0.15))
                    .clipShape(Capsule())
                Text(title)
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundColor(BilineTheme.paperWhite)
            }
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(BilineTheme.cardBg.opacity(colorScheme == .dark ? 0.55 : 0.62))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .stroke(BilineTheme.borderSubtle, lineWidth: 0.8)
        )
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
    }

    private func modelPickerRow(label: String, selection: Binding<String>, models: [DiscoveredModel]) -> some View {
        let note = models.first(where: { $0.id == selection.wrappedValue })?.tierNote ?? ""
        return HStack(spacing: 12) {
            Text(label)
                .font(.system(size: 14, weight: .medium))
                .foregroundColor(BilineTheme.paperWhite)
                .frame(width: 92, alignment: .leading)
            Picker("", selection: selection) {
                ForEach(models) { m in
                    Text(m.displayName).tag(m.id)
                }
            }
            .labelsHidden()
            if !note.isEmpty {
                BilineInfoTip(text: note)
            }
        }
    }

    private func glassMetricTile(title: String, value: String, note: String, accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.system(size: 13.5, weight: .medium))
                .foregroundColor(BilineTheme.textSecondary)
            Text(value)
                .font(.system(size: 21, weight: .bold, design: .monospaced))
                .foregroundColor(accent)
            Text(note)
                .font(.system(size: 13))
                .foregroundColor(BilineTheme.textMuted)
                .lineLimit(1)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(BilineTheme.cardBg.opacity(colorScheme == .dark ? 0.58 : 0.65))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(accent.opacity(0.24), lineWidth: 0.9)
        )
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    @ViewBuilder
    private func themeSwatchPreview(for mode: AppAppearanceMode) -> some View {
        switch mode {
        case .light:
            ZStack(alignment: .bottomLeading) {
                Color(hex: "#F5F3EE")
                VStack(alignment: .leading, spacing: 4) {
                    RoundedRectangle(cornerRadius: 3).fill(Color(hex: "#121216")).frame(height: 22)
                    HStack(spacing: 4) {
                        Capsule().fill(Color(hex: "#A96A0B")).frame(width: 28, height: 5)
                        Capsule().fill(Color(hex: "#DCD6CA")).frame(width: 44, height: 5)
                    }
                }
                .padding(7)
            }
        case .dark:
            ZStack(alignment: .bottomLeading) {
                Color(hex: "#16161A")
                VStack(alignment: .leading, spacing: 4) {
                    RoundedRectangle(cornerRadius: 3).fill(Color(hex: "#0C0C10")).frame(height: 22)
                    HStack(spacing: 4) {
                        Capsule().fill(Color(hex: "#F6C95E")).frame(width: 28, height: 5)
                        Capsule().fill(Color(hex: "#32323D")).frame(width: 44, height: 5)
                    }
                }
                .padding(7)
            }
        case .system:
            HStack(spacing: 0) {
                Color(hex: "#F5F3EE")
                Color(hex: "#16161A")
            }
            .overlay(
                Capsule()
                    .fill(LinearGradient(colors: [Color(hex: "#F6CE69"), Color(hex: "#D79836")], startPoint: .leading, endPoint: .trailing))
                    .frame(width: 42, height: 6)
            )
        }
    }

    private func diagRow(_ title: String, ok: Bool, optional: Bool = false, note: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: ok ? "checkmark.circle.fill" : (optional ? "minus.circle.fill" : "exclamationmark.circle.fill"))
                .font(.system(size: 14))
                .foregroundColor(ok ? BilineTheme.green : (optional ? BilineTheme.textMuted : BilineTheme.warmGold))
            Text(title)
                .font(.system(size: 14, weight: .medium))
                .foregroundColor(BilineTheme.paperWhite)
            Spacer()
            Text(note)
                .font(.system(size: 13.5))
                .foregroundColor(BilineTheme.textSecondary)
        }
    }

    @ViewBuilder
    private var updateStatusBlock: some View {
        switch updater.state {
        case .idle, .offlineDisabled:
            EmptyView()
        case .checking:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在检查 biline.duyifo.com 与 GitHub Releases…")
                    .font(.system(size: 13.5))
                    .foregroundColor(BilineTheme.textSecondary)
            }
        case .upToDate:
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundColor(BilineTheme.green)
                Text("已是最新版本（v\(updater.currentVersion)）。")
                    .font(.system(size: 13.5))
                    .foregroundColor(BilineTheme.paperWhite)
            }
        case .available(let release):
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.down.circle.fill")
                        .foregroundColor(BilineTheme.warmGold)
                    Text("发现新版本 v\(release.version)")
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundColor(BilineTheme.paperWhite)
                    if release.size > 0 {
                        Text(ByteCountFormatter.string(fromByteCount: Int64(release.size), countStyle: .file))
                            .font(.system(size: 13))
                            .foregroundColor(BilineTheme.textMuted)
                    }
                    Spacer()
                    Button("跳过") { updater.skipCurrentRelease() }
                        .buttonStyle(.bordered)
                    Button("完整日志") { updater.openUpdateSheet() }
                        .buttonStyle(.bordered)
                    Button("下载并安装") { updater.downloadAndInstall(runInBackground: false) }
                        .buttonStyle(.borderedProminent)
                        .tint(BilineTheme.warmGoldDim)
                }
                if !release.displayNotes.isEmpty {
                    Text(release.displayNotes)
                        .font(.system(size: 13.5))
                        .foregroundColor(BilineTheme.textSecondary)
                        .lineLimit(8)
                }
            }
            .padding(12)
            .background(BilineTheme.cardBg.opacity(0.7))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        case .downloading(let progress):
            HStack(spacing: 10) {
                ProgressView(value: progress)
                    .frame(maxWidth: 320)
                Text("下载中 \(Int(progress * 100))%…")
                    .font(.system(size: 13.5))
                    .foregroundColor(BilineTheme.textSecondary)
                Spacer()
                Button("取消") { updater.cancelDownload() }
                    .buttonStyle(.bordered)
            }
        case .installing:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在校验 Ed25519 签名与 SHA-256 并准备替换重启…")
                    .font(.system(size: 13.5))
                    .foregroundColor(BilineTheme.warmGold)
            }
        case .installedInFinder(let url):
            Text("更新包已校验解压至访达（\(url.lastPathComponent)），请保存未提交草稿后手动替换 /Applications/Biline.app。")
                .font(.system(size: 13.5))
                .foregroundColor(BilineTheme.warmGold)
        case .failed(let message):
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundColor(BilineTheme.red)
                Text(message)
                    .font(.system(size: 13.5))
                    .foregroundColor(BilineTheme.red)
                    .lineLimit(3)
            }
        }
    }

    // MARK: - Bindings & Helpers

    private var isCustomBaseURL: Bool {
        let normalized = state.settings.openAIBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        return !normalized.isEmpty && normalized != "https://api.openai.com/v1"
    }

    private func binding<T: Equatable>(_ keyPath: WritableKeyPath<AppSettings, T>) -> Binding<T> {
        Binding(
            get: { state.settings[keyPath: keyPath] },
            set: { newValue in
                guard state.settings[keyPath: keyPath] != newValue else { return }
                var updated = state.settings
                updated[keyPath: keyPath] = newValue
                state.saveSettings(updated)
            }
        )
    }

    private func syncLocalDrafts() {
        baseURLDraft = state.settings.openAIBaseURL
        monthlyBudgetDraft = state.settings.monthlyBudgetLimitUSD
        autoConfirmDraft = state.settings.autoConfirmThresholdUSD
        #if !BILINE_OFFLINE_TESTS
        hasOpenAIKey = state.keyStore.hasKey(for: .openAI)
        hasGeminiKey = state.keyStore.hasKey(for: .gemini)
        #endif
        refreshWorkCacheBytes()
    }

    private func refreshWorkCacheBytes() {
        #if BILINE_OFFLINE_TESTS
        managedWorkBytes = 0
        inactiveWorkBytes = 0
        #else
        managedWorkBytes = state.totalManagedWorkBytes()
        inactiveWorkBytes = state.inactiveWorkCacheBytes()
        #endif
    }

    private func applyBaseURL(_ raw: String) {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, URL(string: cleaned) != nil else {
            state.showToast("接口地址格式无效，请输入 http:// 或 https:// 开头的完整地址")
            return
        }
        var updated = state.settings
        updated.openAIBaseURL = cleaned
        state.saveSettings(updated)
        state.showToast("已更新开放接口地址：\(cleaned)")
        #if !BILINE_OFFLINE_TESTS
        if hasOpenAIKey {
            Task { await state.refreshAvailableModels(for: .openAI) }
        }
        #endif
    }

    private func commitBudgetDrafts() {
        var updated = state.settings
        updated.monthlyBudgetLimitUSD = max(0.5, monthlyBudgetDraft)
        updated.autoConfirmThresholdUSD = max(0.0, autoConfirmDraft)
        monthlyBudgetDraft = updated.monthlyBudgetLimitUSD
        autoConfirmDraft = updated.autoConfirmThresholdUSD
        state.saveSettings(updated)
        state.showToast("预算阈值已保存")
    }
}

// MARK: - Translucent Frosted Glass Card Surface (Lyris-Inspired Specular Rim)

private struct BilineGlassCard<Content: View>: View {
    var title: String? = nil
    var subtitle: String? = nil
    @ViewBuilder let content: () -> Content
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 15, style: .continuous)
        VStack(alignment: .leading, spacing: 14) {
            if let title {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.system(size: 16, weight: .bold))
                        .foregroundColor(BilineTheme.paperWhite)
                    if let subtitle, !subtitle.isEmpty {
                        BilineInfoTip(text: subtitle)
                    }
                    Spacer(minLength: 0)
                }
            }
            content()
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            ZStack {
                shape.fill(
                    LinearGradient(
                        colors: colorScheme == .dark
                            ? [Color(hex: "#212028").opacity(0.95), Color(hex: "#1B1A21").opacity(0.97)]
                            : [Color.white.opacity(0.94), Color(hex: "#FCFBF8").opacity(0.92)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                shape.inset(by: 0.5)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(colorScheme == .dark ? 0.05 : 0.65),
                                Color.clear,
                            ],
                            startPoint: .top,
                            endPoint: .center
                        )
                    )
            }
        }
        .overlay(
            shape.strokeBorder(
                LinearGradient(
                    colors: colorScheme == .dark
                        ? [Color.white.opacity(0.18), BilineTheme.warmGold.opacity(0.16), Color.white.opacity(0.06)]
                        : [Color.white.opacity(0.92), BilineTheme.border.opacity(0.9), BilineTheme.warmGold.opacity(0.18)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                lineWidth: 0.9
            )
        )
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.24 : 0.05), radius: 14, y: 5)
    }
}

// MARK: - Lyris-Inspired Interactive Draggable Optical Sliding Lens Tab Bar

private struct BilineSlidingLensTabBar: View {
    let options: [SettingsPageTab]
    @Binding var selection: SettingsPageTab
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let trackShape = RoundedRectangle(cornerRadius: 13, style: .continuous)
        BilineOpticalSlidingLensBar(
            options: options,
            selection: $selection,
            cornerRadius: 10,
            spacing: 6,
            accent: BilineTheme.warmGold,
            commitsLiveWhileDragging: false
        ) { tab, isSelected, isHovering in
            HStack(spacing: 7) {
                Image(systemName: tab.systemImage)
                    .font(.system(size: 14.5, weight: isSelected ? .bold : .medium))
                Text(tab.title)
                    .font(.system(size: 14, weight: isSelected ? .bold : .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(
                isSelected
                    ? (colorScheme == .dark ? Color.white : Color(hex: "#1C1610"))
                    : (isHovering ? BilineTheme.paperWhite : BilineTheme.textSecondary)
            )
        }
        .frame(height: 42)
        .padding(4)
        .background {
            trackShape.fill(
                LinearGradient(
                    colors: colorScheme == .dark
                        ? [Color(hex: "#222029"), Color(hex: "#1B1A22")]
                        : [Color(hex: "#ECE7DC"), Color(hex: "#E5DFD2")],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
        }
        .overlay(
            trackShape.strokeBorder(
                colorScheme == .dark ? Color.white.opacity(0.11) : BilineTheme.border.opacity(0.9),
                lineWidth: 0.8
            )
        )
    }
}
