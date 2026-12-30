import SwiftUI
import AppKit
import UniformTypeIdentifiers
import BilineCore

// MARK: - Unified Records Hub (Project History + Local Cache Cleanup + Task Queue + Usage Ledger)

struct RecordsHubView: View {
    @EnvironmentObject var state: AppState
    @ObservedObject private var batch = BatchPipelineStore.shared
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let trackShape = RoundedRectangle(cornerRadius: 12, style: .continuous)

        VStack(spacing: 0) {
            HStack(spacing: 14) {
                BilineOpticalSlidingLensBar(
                    options: RecordsTab.allCases,
                    selection: $state.selectedRecordsTab,
                    cornerRadius: 9,
                    spacing: 5,
                    accent: BilineTheme.warmGold,
                    commitsLiveWhileDragging: false
                ) { tab, isSelected, isHovering in
                    HStack(spacing: 6) {
                        Image(systemName: tab.systemImage)
                            .font(.system(size: 13.5, weight: isSelected ? .bold : .medium))
                        Text(tab.rawValue)
                            .font(.system(size: 13.5, weight: isSelected ? .bold : .semibold))
                            .lineLimit(1)
                        if tab == .batch && !batch.items.isEmpty {
                            Text("\(batch.items.count)")
                                .font(.system(size: 11, weight: .bold).monospacedDigit())
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(isSelected ? BilineTheme.warmGold.opacity(0.25) : BilineTheme.textMuted.opacity(0.18))
                                .clipShape(Capsule())
                        }
                        if tab == .library && !state.projects.isEmpty {
                            Text("\(state.projects.count)")
                                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(BilineTheme.textMuted.opacity(0.16))
                                .clipShape(Capsule())
                        }
                        if tab == .trash && !state.trashItems.isEmpty {
                            Text("\(state.trashItems.count)")
                                .font(.system(size: 11, weight: .bold).monospacedDigit())
                                .foregroundColor(BilineTheme.red)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(BilineTheme.red.opacity(0.16))
                                .clipShape(Capsule())
                        }
                    }
                    .foregroundStyle(
                        isSelected
                            ? (isDark ? Color.white : Color(hex: "#1C1610"))
                            : (isHovering ? BilineTheme.paperWhite : BilineTheme.textSecondary)
                    )
                }
                .frame(width: 560, height: 36)
                .padding(3.5)
                .background {
                    trackShape.fill(
                        LinearGradient(
                            colors: isDark
                                ? [Color(hex: "#23212A"), Color(hex: "#1B1A22")]
                                : [Color(hex: "#EAE4D8"), Color(hex: "#E2DACB")],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                }
                .overlay(
                    trackShape.strokeBorder(
                        isDark ? Color.white.opacity(0.14) : BilineTheme.border.opacity(0.95),
                        lineWidth: 0.9
                    )
                )

                Spacer()

                HStack(spacing: 8) {
                    Image(systemName: "creditcard.fill")
                        .font(.system(size: 12.5))
                        .foregroundColor(BilineTheme.warmGold)
                    Text(state.totalSavedByCacheUSD > 0.0001
                         ? String(format: "本月实花 $%.4f · 缓存省 $%.4f", state.monthSpendUSD, state.totalSavedByCacheUSD)
                         : String(format: "本月实花 $%.4f", state.monthSpendUSD))
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                        .foregroundColor(BilineTheme.paperWhite)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(BilineTheme.cardBg)
                .overlay(Capsule().stroke(BilineTheme.borderSubtle, lineWidth: 0.8))
                .clipShape(Capsule())
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            .background(BilineTheme.panelBg)

            Divider().background(BilineTheme.border)

            switch state.selectedRecordsTab {
            case .batch:
                BatchPipelineView()
            case .library:
                ProjectLibraryView()
            case .trash:
                TrashBinView()
            case .ledger:
                LedgerView()
            }
        }
        .background(BilineTheme.canvasBg)
    }
}

// MARK: - Project History & Local History File Cleanup

private struct HistoryCardFrameKey: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

struct ProjectLibraryView: View {
    @EnvironmentObject var state: AppState
    @Environment(\.openWindow) private var openWindow
    @State private var isDropTargeted = false
    @State private var historySearch = ""
    @State private var showClearAllSheet = false
    @State private var alsoTrashLocalFiles = false
    @State private var selectedEntryIds: Set<String> = []
    @State private var lastAnchorEntryId: String? = nil
    @State private var activePopoverId: String? = nil
    @State private var pendingPermanentWipe: (title: String, projects: [BilineProject], expectedRevisions: [UUID: Double])? = nil

    // Instant click + Finder-style marquee drag selection state (zero 300ms double-click delay)
    @State private var lastTapCardId: String? = nil
    @State private var lastTapDate: Date = .distantPast
    @State private var cardFrames: [String: CGRect] = [:]
    @State private var marqueeRect: CGRect? = nil
    @State private var isMarqueeDragging: Bool = false
    @State private var marqueeInitialSelection: Set<String> = []

    private enum HistoryDisplayEntry: Identifiable {
        case batchGroup(key: String, groupId: UUID, name: String, projects: [BilineProject])
        case single(BilineProject)

        var id: String {
            switch self {
            case .batchGroup(let key, _, _, _): return "group:\(key)"
            case .single(let p): return "single:\(p.id.uuidString)"
            }
        }

        var latestUpdatedAt: Date {
            switch self {
            case .batchGroup(_, _, _, let list): return list.map(\.updatedAt).max() ?? .distantPast
            case .single(let p): return p.updatedAt
            }
        }
    }

    private var filteredProjects: [BilineProject] {
        let q = historySearch.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty { return state.projects }
        return state.projects.filter {
            $0.title.localizedCaseInsensitiveContains(q)
                || ($0.batchGroupName ?? "").localizedCaseInsensitiveContains(q)
                || ($0.videoPath ?? "").localizedCaseInsensitiveContains(q)
        }
    }

    /// Groups batch-imported videos into clean folder-like Batch Group cards while keeping standalone imports individual.
    /// Also groups legacy same-folder bursts created within 3 minutes so existing batches immediately look tidy.
    private var displayEntries: [HistoryDisplayEntry] {
        var explicitBuckets: [UUID: [BilineProject]] = [:]
        var ungrouped: [BilineProject] = []

        for p in filteredProjects {
            if let gid = p.batchGroupId {
                explicitBuckets[gid, default: []].append(p)
            } else {
                ungrouped.append(p)
            }
        }

        var entries: [HistoryDisplayEntry] = []
        for (gid, members) in explicitBuckets {
            let sorted = members.sorted { $0.updatedAt > $1.updatedAt }
            if sorted.count >= 2 {
                let name = sorted.compactMap(\.batchGroupName).first { !$0.isEmpty }
                    ?? BilineProject.deriveBatchGroupName(from: sorted.compactMap(\.videoPath).map { URL(fileURLWithPath: $0) })
                entries.append(.batchGroup(key: gid.uuidString, groupId: gid, name: name, projects: sorted))
            } else if let only = sorted.first {
                entries.append(.single(only))
            }
        }

        // Legacy fallback: cluster 2+ ungrouped local videos from the same non-generic parent folder imported within 180s
        let genericDirs: Set<String> = ["/", "Desktop", "Downloads", "Documents", "Movies", "tmp", "private"]
        var folderBuckets: [String: [BilineProject]] = [:]
        var standalone: [BilineProject] = []
        for p in ungrouped {
            if let vPath = p.videoPath, !vPath.isEmpty {
                let parent = URL(fileURLWithPath: vPath).deletingLastPathComponent()
                if !genericDirs.contains(parent.lastPathComponent) {
                    folderBuckets[parent.path, default: []].append(p)
                    continue
                }
            }
            standalone.append(p)
        }

        for (folderPath, list) in folderBuckets {
            let byCreated = list.sorted { $0.createdAt < $1.createdAt }
            var cluster: [BilineProject] = []
            func flushCluster() {
                if cluster.count >= 2 {
                    let sorted = cluster.sorted { $0.updatedAt > $1.updatedAt }
                    let folderName = URL(fileURLWithPath: folderPath).lastPathComponent
                    let syntheticKey = "folder:\(folderPath):\(Int(cluster[0].createdAt.timeIntervalSince1970))"
                    entries.append(.batchGroup(key: syntheticKey, groupId: sorted[0].id, name: folderName, projects: sorted))
                } else {
                    standalone.append(contentsOf: cluster)
                }
                cluster = []
            }
            for item in byCreated {
                if let last = cluster.last, abs(item.createdAt.timeIntervalSince(last.createdAt)) <= 180 {
                    cluster.append(item)
                } else {
                    flushCluster()
                    cluster = [item]
                }
            }
            flushCluster()
        }

        for p in standalone {
            entries.append(.single(p))
        }
        return entries.sorted { $0.latestUpdatedAt > $1.latestUpdatedAt }
    }

    private var activeBatchGroupDetail: (key: String, groupId: UUID, name: String, projects: [BilineProject])? {
        guard let openedKey = state.openedBatchGroupKey else { return nil }
        for entry in displayEntries {
            if case .batchGroup(let key, let gid, let name, let members) = entry, key == openedKey {
                return (key, gid, name, members)
            }
        }
        return nil
    }

    var body: some View {
        let totalCacheBytes = state.totalManagedWorkBytes()
        GeometryReader { viewportGeo in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let detail = activeBatchGroupDetail {
                        batchGroupDetailView(
                            groupId: detail.groupId,
                            groupName: detail.name,
                            members: detail.projects,
                            viewportHeight: viewportGeo.size.height
                        )
                    } else {
                        historyOverviewContent(
                            totalCacheBytes: totalCacheBytes,
                            viewportHeight: viewportGeo.size.height
                        )
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, minHeight: viewportGeo.size.height, alignment: .topLeading)
            }
        }
        .background(BilineTheme.canvasBg)
        .onChange(of: state.openedBatchGroupKey) { _, _ in
            selectedEntryIds.removeAll()
            lastAnchorEntryId = nil
            activePopoverId = nil
            cardFrames = [:]
            marqueeRect = nil
            isMarqueeDragging = false
        }
        .sheet(isPresented: $showClearAllSheet) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 8) {
                    Image(systemName: "trash.circle.fill")
                        .font(.system(size: 22))
                        .foregroundColor(BilineTheme.red)
                    Text("将全部历史工程移入回收站")
                        .font(.system(size: 15.5, weight: .bold))
                        .foregroundColor(BilineTheme.paperWhite)
                }

                Text("将把当前全部 \(state.projects.count) 个工程的字幕记录先安全移入「回收站」（可随时一键还原，在回收站二次确认后才彻底清理）。原视频绝不会被删除。")
                    .font(.system(size: 12.5))
                    .foregroundColor(BilineTheme.textSecondary)

                Toggle(isOn: $alsoTrashLocalFiles) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("同时将内部工作缓存移入回收站（\(AppState.formatBytes(totalCacheBytes))）")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundColor(BilineTheme.paperWhite)
                        Text("仅搬移各工程 Biline_Work 临时切片到你指定的回收站目录，可随时还原，绝不碰原视频。")
                            .font(.system(size: 11.5))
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
                    Button("移入回收站", role: .destructive) {
                        showClearAllSheet = false
                        state.openedBatchGroupKey = nil
                        state.clearAllProjects(trashLocalFiles: alsoTrashLocalFiles)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(BilineTheme.red)
                }
            }
            .padding(20)
            .frame(width: 480)
            .background(BilineTheme.canvasBg)
            .preferredColorScheme(state.preferredSwiftUIScheme)
        }
        .sheet(isPresented: Binding(
            get: { pendingPermanentWipe != nil },
            set: { if !$0 { pendingPermanentWipe = nil } }
        )) {
            if let wipe = pendingPermanentWipe {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 9) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 22))
                            .foregroundColor(BilineTheme.red)
                        Text("风险确认：彻底删除记录")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundColor(BilineTheme.paperWhite)
                    }
                    Text("将跳过回收站，永久清除「\(wipe.title)」的字幕与历史记录（无法在软件内还原）；你的原始本地视频绝对不会被删除。")
                        .font(.system(size: 13))
                        .foregroundColor(BilineTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Spacer()
                        Button("取消") { pendingPermanentWipe = nil }
                            .buttonStyle(.bordered)
                        Button("确认彻底删除", role: .destructive) {
                            let target = wipe
                            pendingPermanentWipe = nil
                            selectedEntryIds.removeAll()
                            state.permanentlyWipeProjects(
                                target.projects,
                                label: target.title,
                                expectedRevisions: target.expectedRevisions
                            )
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(BilineTheme.red)
                    }
                }
                .padding(20)
                .frame(width: 460)
                .background(BilineTheme.canvasBg)
                .preferredColorScheme(state.preferredSwiftUIScheme)
            }
        }
    }

    @ViewBuilder
    private func historyOverviewContent(totalCacheBytes: Int64, viewportHeight: CGFloat) -> some View {
        HStack(alignment: .center, spacing: 12) {
            HStack(spacing: 6) {
                Text("历史记录")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundColor(BilineTheme.paperWhite)
                BilineInfoTip(text: "批量导入的视频会自动归入同一个「批量组合」卡片，点开可查看全部成员或一键整批载回流水线；删除的工程会先安全进入「回收站」。")
            }
            Spacer()

            if !state.projects.isEmpty {
                Button(role: .destructive) {
                    alsoTrashLocalFiles = false
                    showClearAllSheet = true
                } label: {
                    Label("全部移入回收站…", systemImage: "trash")
                        .font(.system(size: 13, weight: .semibold))
                }
                .buttonStyle(.bordered)
                .tint(BilineTheme.red)
                .controlSize(.regular)
            }

            warmGoldActionButton("新建 / 导入素材", icon: "plus.circle.fill") {
                state.showImportSheet = true
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { clearSelectionImmediately() }

        // Drag & Drop Quick Ingest Card
        HStack(spacing: 12) {
            Image(systemName: "arrow.down.doc.fill")
                .font(.system(size: 19))
                .foregroundColor(isDropTargeted ? BilineTheme.warmGold : BilineTheme.textSecondary)
            Text("将视频或字幕拖到这里（单条进工作台 · 多条自动编组并进入批量流水线）")
                .font(.system(size: 13.5, weight: .medium))
                .foregroundColor(BilineTheme.paperWhite)
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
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
            Text("历史工程（共 \(state.projects.count) 条 · \(displayEntries.count) 组/项）")
                .font(.system(size: 15, weight: .bold))
                .foregroundColor(BilineTheme.paperWhite)

            Menu {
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
                Button("前往工作区与路径设置…") {
                    state.openSettings(tab: .apiAndModels)
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "folder.badge.gearshape")
                        .font(.system(size: 11.5))
                    Text("工作区：\(state.settings.workspaceStorageMode.title)")
                        .font(.system(size: 12, weight: .semibold))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9.5, weight: .semibold))
                }
                .foregroundColor(BilineTheme.warmGold)
                .padding(.horizontal, 10)
                .padding(.vertical, 4.5)
                .background(BilineTheme.warmGold.opacity(0.13))
                .clipShape(Capsule())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("设置运行工程时工作区缓存的存放位置")

            PillBadge(
                text: "缓存 \(AppState.formatBytes(totalCacheBytes))",
                color: totalCacheBytes > 0 ? BilineTheme.teal : BilineTheme.textMuted
            )

            Spacer()

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12))
                    .foregroundColor(BilineTheme.textMuted)
                TextField("搜索历史工程或批量组合…", text: $historySearch)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .foregroundColor(BilineTheme.paperWhite)
                if !historySearch.isEmpty {
                    Button { historySearch = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11.5))
                            .foregroundColor(BilineTheme.textMuted)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(BilineTheme.panelBg)
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(BilineTheme.borderSubtle, lineWidth: 1))
            .frame(width: 240)
        }

        if displayEntries.isEmpty {
            HStack(spacing: 12) {
                Text(state.projects.isEmpty ? "暂无历史工程，点击右上「新建 / 导入素材」开始制作。" : "未找到匹配「\(historySearch)」的工程。")
                    .font(.system(size: 13))
                    .foregroundColor(BilineTheme.textMuted)
                if state.projects.isEmpty {
                    Button("恢复示例工程") {
                        state.restoreWelcomeSampleProject()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundColor(BilineTheme.textSecondary)
                    .focusEffectDisabled()
                }
            }
            .padding(.vertical, 20)
        } else {
            // Fixed-height selection strip (zero layout jump & zero animation lag when selecting/deselecting!)
            fixedSelectionActionStrip(
                selectedCount: selectedEntryIds.count,
                unitLabel: "项",
                idleHint: "单击选中 · 空白处左键拖拽可框选多条 · 双击卡片直接打开 · 点空白处取消选中",
                onLoadToBatch: nil,
                onMoveToTrash: { moveSelectedEntriesToTrash() }
            )

            marqueeSelectableGridCanvas(minHeight: max(360, viewportHeight - 250)) {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 340), spacing: 14, alignment: .top)], spacing: 14) {
                    ForEach(displayEntries) { entry in
                        switch entry {
                        case .batchGroup(let key, let gid, let name, let members):
                            batchGroupCard(entryId: entry.id, key: key, groupId: gid, groupName: name, members: members)
                                .background(cardFrameReporter(id: entry.id))
                        case .single(let project):
                            projectCard(project, entryId: entry.id)
                                .background(cardFrameReporter(id: entry.id))
                        }
                    }
                }
            }
        }
    }

    private func clearSelectionImmediately() {
        selectedEntryIds.removeAll()
        lastAnchorEntryId = nil
        activePopoverId = nil
    }

    private func cardFrameReporter(id: String) -> some View {
        GeometryReader { geo in
            Color.clear.preference(
                key: HistoryCardFrameKey.self,
                value: [id: geo.frame(in: .named("historyGridCanvas"))]
            )
        }
    }

    @ViewBuilder
    private func fixedSelectionActionStrip(
        selectedCount: Int,
        unitLabel: String,
        idleHint: String,
        onLoadToBatch: (() -> Void)?,
        onMoveToTrash: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 10) {
            if selectedCount > 0 {
                PillBadge(text: "已选 \(selectedCount) \(unitLabel)", color: BilineTheme.warmGold)
                Text("支持 ⇧ Shift 连选、⌘ 增减，或点击空白处取消选中")
                    .font(.system(size: 12))
                    .foregroundColor(BilineTheme.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Button("取消选中") {
                    clearSelectionImmediately()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                if let onLoadToBatch {
                    Button {
                        onLoadToBatch()
                    } label: {
                        Label("载入批量", systemImage: "square.stack.3d.up")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Button {
                    onMoveToTrash()
                } label: {
                    Label("移入回收站（推荐）", systemImage: "trash")
                        .font(.system(size: 12, weight: .semibold))
                }
                .buttonStyle(.bordered)
                .tint(BilineTheme.green)
                .controlSize(.small)
            } else {
                Image(systemName: "cursorarrow.and.square.on.square.dashed")
                    .font(.system(size: 12))
                    .foregroundColor(BilineTheme.textMuted)
                Text(idleHint)
                    .font(.system(size: 12))
                    .foregroundColor(BilineTheme.textMuted)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 36)
        .background(selectedCount > 0 ? BilineTheme.warmGold.opacity(0.09) : BilineTheme.panelBg.opacity(0.55))
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .stroke(selectedCount > 0 ? BilineTheme.warmGold.opacity(0.40) : BilineTheme.borderSubtle, lineWidth: 0.9)
        )
        .clipShape(RoundedRectangle(cornerRadius: 9))
    }

    @ViewBuilder
    private func marqueeSelectableGridCanvas<Content: View>(
        minHeight: CGFloat,
        @ViewBuilder content: () -> Content
    ) -> some View {
        ZStack(alignment: .topLeading) {
            // Blank canvas background: instant click-to-deselect + Finder-style left-drag marquee box select!
            Color.clear
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0, coordinateSpace: .named("historyGridCanvas"))
                        .onChanged { value in
                            let dx = value.location.x - value.startLocation.x
                            let dy = value.location.y - value.startLocation.y
                            if !isMarqueeDragging {
                                guard hypot(dx, dy) >= 4 else { return }
                                isMarqueeDragging = true
                                activePopoverId = nil
                                let flags = NSEvent.modifierFlags
                                marqueeInitialSelection = (flags.contains(.command) || flags.contains(.shift)) ? selectedEntryIds : []
                            }
                            let rect = CGRect(
                                x: min(value.startLocation.x, value.location.x),
                                y: min(value.startLocation.y, value.location.y),
                                width: abs(dx),
                                height: abs(dy)
                            )
                            marqueeRect = rect
                            let hits = cardFrames.compactMap { (id, frame) in
                                frame.intersects(rect) ? id : nil
                            }
                            selectedEntryIds = marqueeInitialSelection.union(hits)
                        }
                        .onEnded { value in
                            let dx = value.location.x - value.startLocation.x
                            let dy = value.location.y - value.startLocation.y
                            if !isMarqueeDragging && hypot(dx, dy) < 4 {
                                clearSelectionImmediately()
                            }
                            isMarqueeDragging = false
                            marqueeRect = nil
                            marqueeInitialSelection = []
                        }
                )

            content()

            if let rect = marqueeRect {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(BilineTheme.warmGold.opacity(0.14))
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .stroke(BilineTheme.warmGold, lineWidth: 1.2)
                    )
                    .frame(width: max(1, rect.width), height: max(1, rect.height))
                    .offset(x: rect.minX, y: rect.minY)
                    .allowsHitTesting(false)
            }
        }
        .frame(maxWidth: .infinity, minHeight: minHeight, alignment: .topLeading)
        .coordinateSpace(name: "historyGridCanvas")
        .onPreferenceChange(HistoryCardFrameKey.self) { frames in
            cardFrames = frames
        }
    }

    private func handleCardTap(entryId: String, orderedIds: [String], onDoubleClick: () -> Void) {
        activePopoverId = nil
        let now = Date()
        let clickCount = NSApp.currentEvent?.clickCount ?? 1
        let isDouble = clickCount >= 2
            || (lastTapCardId == entryId && now.timeIntervalSince(lastTapDate) <= NSEvent.doubleClickInterval)
        if isDouble {
            lastTapCardId = nil
            lastTapDate = .distantPast
            onDoubleClick()
            return
        }
        lastTapCardId = entryId
        lastTapDate = now
        handleEntryClick(entryId: entryId, orderedIds: orderedIds)
    }

    private func handleEntryClick(entryId: String, orderedIds: [String]) {
        let flags = NSEvent.modifierFlags
        if flags.contains(.shift), let anchor = lastAnchorEntryId,
           let a = orderedIds.firstIndex(of: anchor),
           let b = orderedIds.firstIndex(of: entryId) {
            let lo = min(a, b)
            let hi = max(a, b)
            for id in orderedIds[lo...hi] {
                selectedEntryIds.insert(id)
            }
            lastAnchorEntryId = entryId
        } else if flags.contains(.command) {
            if selectedEntryIds.contains(entryId) {
                selectedEntryIds.remove(entryId)
            } else {
                selectedEntryIds.insert(entryId)
            }
            lastAnchorEntryId = entryId
        } else {
            if selectedEntryIds == [entryId] {
                selectedEntryIds.removeAll()
                lastAnchorEntryId = nil
            } else {
                selectedEntryIds = [entryId]
                lastAnchorEntryId = entryId
            }
        }
    }

    private func moveSelectedEntriesToTrash() {
        let targets = displayEntries.filter { selectedEntryIds.contains($0.id) }
        selectedEntryIds.removeAll()
        lastAnchorEntryId = nil
        for entry in targets {
            switch entry {
            case .batchGroup(_, let gid, let name, let members):
                state.deleteBatchGroup(groupId: gid, groupName: name, memberProjects: members, trashLocalFiles: true)
            case .single(let p):
                state.deleteProject(p, trashLocalFiles: true)
            }
        }
    }

    private func batchGroupCard(entryId: String, key: String, groupId: UUID, groupName: String, members: [BilineProject]) -> some View {
        let totalDuration = members.reduce(0.0) { $0 + max(0, $1.durationSeconds) }
        let doneCount = members.filter { $0.plan[.exportBurn].isCompleted || $0.plan[.translate].isCompleted }.count
        let latest = members.map(\.updatedAt).max() ?? Date()
        let isSelected = selectedEntryIds.contains(entryId)
        let popoverKey = "group:\(key)"

        return VStack(alignment: .leading, spacing: 11) {
            HStack(alignment: .top, spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(BilineTheme.warmGold.opacity(0.15))
                        .frame(width: 36, height: 36)
                    Image(systemName: "square.stack.3d.up.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(BilineTheme.warmGold)
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(groupName)
                            .font(.system(size: 15, weight: .bold))
                            .foregroundColor(BilineTheme.paperWhite)
                            .lineLimit(1)
                        PillBadge(text: "批量组合 · \(members.count) 条", color: BilineTheme.warmGold)
                    }
                    Text("总时长 \(PacificTime.formatTimecode(ms: Int(totalDuration * 1000))) · 已完成 \(doneCount)/\(members.count)")
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundColor(BilineTheme.textSecondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
            }

            VStack(alignment: .leading, spacing: 4) {
                ForEach(members.prefix(3)) { p in
                    HStack(spacing: 6) {
                        Circle()
                            .fill(p.plan[.exportBurn].isCompleted ? BilineTheme.green : BilineTheme.warmGold.opacity(0.65))
                            .frame(width: 5.5, height: 5.5)
                        Text(p.title)
                            .font(.system(size: 12.5))
                            .foregroundColor(BilineTheme.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                if members.count > 3 {
                    Text("…还有 \(members.count - 3) 条视频")
                        .font(.system(size: 11.5))
                        .foregroundColor(BilineTheme.textMuted)
                        .padding(.leading, 11)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(BilineTheme.canvasBg.opacity(0.65))
            .clipShape(RoundedRectangle(cornerRadius: 8))

            Spacer(minLength: 0)

            HStack(spacing: 8) {
                warmGoldActionButton("进入组合 (\(members.count))", icon: "folder.fill", fontSize: 12.5) {
                    selectedEntryIds.removeAll()
                    lastAnchorEntryId = nil
                    state.openedBatchGroupKey = key
                }

                Button {
                    loadGroupIntoBatchPipeline(groupId: groupId, groupName: groupName, members: members)
                } label: {
                    Text("载入批量")
                        .font(.system(size: 12.5, weight: .medium))
                        .fixedSize(horizontal: true, vertical: false)
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)

                Spacer(minLength: 4)

                Text(compactCardTime(latest))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(BilineTheme.textMuted)
                    .fixedSize(horizontal: true, vertical: false)
                    .help("更新于 \(PacificTime.shortTimestamp(latest))")

                moreActionPopoverButton(popoverKey: popoverKey) {
                    VStack(alignment: .leading, spacing: 2) {
                        popoverActionRow("整批载入批量流水线", icon: "square.stack.3d.up") {
                            activePopoverId = nil
                            loadGroupIntoBatchPipeline(groupId: groupId, groupName: groupName, members: members)
                        }
                        if let first = members.first {
                            popoverActionRow("在访达中打开素材目录", icon: "folder") {
                                activePopoverId = nil
                                state.revealProjectFolderSmart(first)
                            }
                        }
                        Divider().padding(.vertical, 4)
                        popoverActionRow("整批移入回收站（推荐 · 可还原）", icon: "arrow.uturn.backward.circle.fill", tint: BilineTheme.green, weight: .semibold) {
                            activePopoverId = nil
                            state.deleteBatchGroup(groupId: groupId, groupName: groupName, memberProjects: members, trashLocalFiles: true)
                        }
                        popoverActionRow("彻底删除整批记录…", icon: "trash.fill", tint: BilineTheme.red, weight: .semibold) {
                            activePopoverId = nil
                            var revMap: [UUID: Double] = [:]
                            for m in members {
                                if let r = state.store.cueRevision(for: m.id) { revMap[m.id] = r }
                            }
                            pendingPermanentWipe = (title: "批量组合「\(groupName)」", projects: members, expectedRevisions: revMap)
                        }
                    }
                    .padding(8)
                    .frame(width: 248)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 214, maxHeight: .infinity, alignment: .topLeading)
        .background(isSelected ? BilineTheme.warmGold.opacity(0.09) : BilineTheme.panelBg)
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(isSelected ? BilineTheme.warmGold : BilineTheme.border, lineWidth: isSelected ? 1.8 : 1.0)
        )
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .contentShape(Rectangle())
        .onTapGesture {
            handleCardTap(entryId: entryId, orderedIds: displayEntries.map(\.id)) {
                state.openedBatchGroupKey = key
            }
        }
    }

    @ViewBuilder
    private func batchGroupDetailView(groupId: UUID, groupName: String, members: [BilineProject], viewportHeight: CGFloat) -> some View {
        let selectedMembers = members.filter { selectedEntryIds.contains("member:\($0.id.uuidString)") }

        HStack(spacing: 10) {
            Button {
                selectedEntryIds.removeAll()
                lastAnchorEntryId = nil
                state.openedBatchGroupKey = nil
            } label: {
                Label("返回历史记录", systemImage: "chevron.left")
                    .font(.system(size: 13, weight: .semibold))
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .help("返回历史记录总览（也支持鼠标侧键返回或 ⌘[）")

            HStack(spacing: 7) {
                Image(systemName: "square.stack.3d.up.fill")
                    .foregroundColor(BilineTheme.warmGold)
                Text("批量组合 · \(groupName)")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundColor(BilineTheme.paperWhite)
                PillBadge(text: "\(members.count) 条视频", color: BilineTheme.warmGold)
            }

            Spacer()

            warmGoldActionButton("整批载入批量流水线", icon: "play.square.stack") {
                loadGroupIntoBatchPipeline(groupId: groupId, groupName: groupName, members: members)
            }

            Button(role: .destructive) {
                selectedEntryIds.removeAll()
                lastAnchorEntryId = nil
                state.openedBatchGroupKey = nil
                state.deleteBatchGroup(groupId: groupId, groupName: groupName, memberProjects: members, trashLocalFiles: true)
            } label: {
                Label("整批移入回收站", systemImage: "trash")
                    .font(.system(size: 13, weight: .semibold))
            }
            .buttonStyle(.bordered)
            .tint(BilineTheme.red)
            .controlSize(.regular)
        }
        .contentShape(Rectangle())
        .onTapGesture { clearSelectionImmediately() }

        Divider().background(BilineTheme.borderSubtle)

        // Fixed-height selection bar (zero jump, zero lag)
        fixedSelectionActionStrip(
            selectedCount: selectedMembers.count,
            unitLabel: "条",
            idleHint: "单击选中 · 空白处左键拖拽框选 · 双击视频直接进工作台 · 鼠标侧键 / ⌘[ 返回上一页",
            onLoadToBatch: {
                let added = BatchPipelineStore.shared.enqueue(projects: selectedMembers, store: state.store)
                clearSelectionImmediately()
                state.selectedRecordsTab = .batch
                state.showToast(added > 0 ? "已将所选 \(added) 条视频加入批量流水线" : "所选视频已在批量队列中")
            },
            onMoveToTrash: {
                let toTrash = selectedMembers
                clearSelectionImmediately()
                for p in toTrash {
                    state.deleteProject(p, trashLocalFiles: true)
                }
            }
        )

        marqueeSelectableGridCanvas(minHeight: max(360, viewportHeight - 170)) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 340), spacing: 14, alignment: .top)], spacing: 14) {
                ForEach(members) { project in
                    let memberEntryId = "member:\(project.id.uuidString)"
                    projectCard(project, entryId: memberEntryId, siblingIds: members.map { "member:\($0.id.uuidString)" })
                        .background(cardFrameReporter(id: memberEntryId))
                }
            }
        }
    }

    private func loadGroupIntoBatchPipeline(groupId: UUID, groupName: String, members: [BilineProject]) {
        let batch = BatchPipelineStore.shared
        batch.activeBatchGroupId = groupId
        batch.activeBatchGroupName = groupName
        let added = batch.enqueue(projects: members, store: state.store)
        state.selectedRecordsTab = .batch
        state.showToast(added > 0 ? "已将「\(groupName)」中 \(added) 条视频载入批量流水线" : "该组合的视频已在批量队列中")
    }

    private func projectCard(_ project: BilineProject, entryId: String? = nil, siblingIds: [String]? = nil) -> some View {
        let isOpenInStudio = state.activeProject?.id == project.id
        let cardKey = entryId ?? "single:\(project.id.uuidString)"
        let isSelected = selectedEntryIds.contains(cardKey)
        let cacheBytes = state.projectLocalFilesBytes(for: project.id)
        let popoverKey = "proj:\(project.id.uuidString)"

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(project.title)
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundColor(BilineTheme.paperWhite)
                        .lineLimit(2)
                    Text("\(project.width)×\(project.height) · \(Int(project.fps.rounded()))fps · \(PacificTime.formatTimecode(ms: Int(project.durationSeconds * 1000)))")
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundColor(BilineTheme.textSecondary)
                        .lineLimit(1)
                    if let folderLabel = state.activeProjectSourceDirectoryLabel(project) {
                        HStack(spacing: 4) {
                            Image(systemName: "folder")
                                .font(.system(size: 11))
                            Text(folderLabel)
                                .font(.system(size: 12))
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .foregroundColor(BilineTheme.textMuted)
                    }
                }
                Spacer(minLength: 4)
                VStack(alignment: .trailing, spacing: 4) {
                    if isOpenInStudio {
                        HStack(spacing: 4) {
                            Circle().fill(BilineTheme.green).frame(width: 6, height: 6)
                            Text("工作台中")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundColor(BilineTheme.green)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(BilineTheme.green.opacity(0.13))
                        .clipShape(Capsule())
                    } else {
                        PillBadge(
                            text: project.sourceKind == "youtube" ? "YouTube" : "本地视频",
                            color: project.sourceKind == "youtube" ? BilineTheme.red : BilineTheme.teal
                        )
                    }
                    if cacheBytes > 0 {
                        PillBadge(text: "缓存 \(AppState.formatBytes(cacheBytes))", color: BilineTheme.warmGold)
                    }
                }
            }

            // Crisp Single-Line 2-Char Stage Pills (Guaranteed Never Wraps to 2 Lines!)
            HStack(spacing: 6) {
                ForEach(PipelineStage.allCases, id: \.self) { st in
                    let act = project.plan[st]
                    let col = stageColor(act)
                    HStack(spacing: 3) {
                        if act.isCompleted {
                            Image(systemName: "checkmark")
                                .font(.system(size: 9, weight: .bold))
                        }
                        Text(st.compactLabel)
                            .font(.system(size: 11.5, weight: act.isCompleted ? .semibold : .medium))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .foregroundColor(col)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(col.opacity(0.13))
                    .clipShape(Capsule())
                }
                Spacer(minLength: 0)
            }

            Spacer(minLength: 0)

            // Clean Full-Width Footer Bar — Zero Truncated Buttons, Every Card Has Crisp Warm-Gold 「进工作台」!
            HStack(spacing: 8) {
                warmGoldActionButton("进工作台", icon: "arrow.up.right.square", fontSize: 12.5) {
                    guard state.openProject(project) else { return }
                    state.selectedSection = .studio
                }

                Button {
                    state.revealProjectFolderSmart(project)
                } label: {
                    Label("访达", systemImage: "folder")
                        .font(.system(size: 12.5, weight: .medium))
                        .fixedSize(horizontal: true, vertical: false)
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .help("在访达中打开该视频所在文件夹")

                Spacer(minLength: 4)

                Text(compactCardTime(project.updatedAt))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(BilineTheme.textMuted)
                    .fixedSize(horizontal: true, vertical: false)
                    .help("更新于 \(PacificTime.shortTimestamp(project.updatedAt))")

                moreActionPopoverButton(popoverKey: popoverKey) {
                    VStack(alignment: .leading, spacing: 2) {
                        popoverActionRow("在新窗口独立打开", icon: "macwindow.badge.plus") {
                            activePopoverId = nil
                            openWindow(id: "workspace", value: WorkspaceTarget(projectID: project.id))
                        }
                        if project.videoPath != nil {
                            popoverActionRow("加入批量流水线", icon: "square.stack.3d.up") {
                                activePopoverId = nil
                                _ = BatchPipelineStore.shared.enqueue(projects: [project], store: state.store)
                                state.selectedRecordsTab = .batch
                                state.showToast("已将「\(project.title)」加入批量流水线")
                            }
                        }
                        if project.videoPath != nil || project.sourceSubtitlePath != nil {
                            popoverActionRow("复制原文件路径", icon: "doc.on.doc") {
                                activePopoverId = nil
                                state.copyProjectSourcePath(project)
                            }
                        }
                        Divider().padding(.vertical, 4)
                        popoverActionRow("移入回收站（推荐 · 可还原）", icon: "arrow.uturn.backward.circle.fill", tint: BilineTheme.green, weight: .semibold) {
                            activePopoverId = nil
                            state.deleteProject(project, trashLocalFiles: true)
                        }
                        popoverActionRow("彻底删除记录…", icon: "trash.fill", tint: BilineTheme.red, weight: .semibold) {
                            activePopoverId = nil
                            var revMap: [UUID: Double] = [:]
                            if let r = state.store.cueRevision(for: project.id) { revMap[project.id] = r }
                            pendingPermanentWipe = (title: project.title, projects: [project], expectedRevisions: revMap)
                        }
                    }
                    .padding(8)
                    .frame(width: 236)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 214, maxHeight: .infinity, alignment: .topLeading)
        .background(isSelected ? BilineTheme.warmGold.opacity(0.09) : BilineTheme.panelBg)
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(isSelected ? BilineTheme.warmGold : BilineTheme.border, lineWidth: isSelected ? 1.8 : 1.0)
        )
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .contentShape(Rectangle())
        .onTapGesture {
            handleCardTap(entryId: cardKey, orderedIds: siblingIds ?? displayEntries.map(\.id)) {
                guard state.openProject(project) else { return }
                state.selectedSection = .studio
            }
        }
    }

    private func warmGoldActionButton(
        _ title: String,
        icon: String,
        fontSize: CGFloat = 13,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: fontSize - 0.5, weight: .semibold))
                Text(title)
                    .font(.system(size: fontSize, weight: .semibold))
            }
            .foregroundColor(.white)
            .padding(.horizontal, 11)
            .padding(.vertical, 5.5)
            .background(
                LinearGradient(
                    colors: [BilineTheme.warmGold, BilineTheme.warmGoldDim],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .stroke(Color.white.opacity(0.22), lineWidth: 0.7)
            )
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .shadow(color: BilineTheme.warmGoldDim.opacity(0.24), radius: 2, y: 1)
            .fixedSize(horizontal: true, vertical: false)
        }
        .buttonStyle(.plain)
    }

    private func compactCardTime(_ date: Date) -> String {
        let full = PacificTime.shortTimestamp(date)
        return full.replacingOccurrences(of: " PST", with: "")
            .replacingOccurrences(of: " PDT", with: "")
    }

    private func moreActionPopoverButton<Content: View>(
        popoverKey: String,
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        Button {
            activePopoverId = (activePopoverId == popoverKey) ? nil : popoverKey
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(BilineTheme.textSecondary)
                .frame(width: 28, height: 26)
                .background(BilineTheme.cardBg)
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(BilineTheme.border, lineWidth: 0.9))
                .clipShape(RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .help("更多操作")
        .popover(
            isPresented: Binding(
                get: { activePopoverId == popoverKey },
                set: { if !$0 && activePopoverId == popoverKey { activePopoverId = nil } }
            ),
            arrowEdge: .bottom
        ) {
            content()
                .background(BilineTheme.panelBg)
                .preferredColorScheme(state.preferredSwiftUIScheme)
        }
    }

    private func popoverActionRow(
        _ title: String,
        icon: String,
        tint: Color? = nil,
        weight: Font.Weight = .medium,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(tint ?? BilineTheme.textSecondary)
                    .frame(width: 18)
                Text(title)
                    .font(.system(size: 13, weight: weight))
                    .foregroundColor(tint ?? BilineTheme.paperWhite)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color.primary.opacity(0.001))
            .contentShape(Rectangle())
            .clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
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
            await state.handleDroppedFileURLs(collected, allowAutoNewWindow: false) { newProjectId in
                openWindow(id: "workspace", value: WorkspaceTarget(projectID: newProjectId))
            }
        }
        return true
    }
}

// MARK: - Biline Two-Step Safe Trash Bin View (Restore or Step-2 Confirmed Permanent Delete + Custom Path)

struct TrashBinView: View {
    @EnvironmentObject var state: AppState
    @State private var itemPendingPermanentDelete: BilineTrashItem? = nil
    @State private var showEmptyConfirmSheet = false
    @State private var confirmedEmptyTrashIds: Set<UUID> = []

    var body: some View {
        let totalBytes = state.trashItems.reduce(Int64(0)) { $0 + $1.totalFileBytes }

        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                // Header
                HStack(alignment: .center, spacing: 12) {
                    HStack(spacing: 7) {
                        Text("回收站")
                            .font(.system(size: 18, weight: .bold))
                            .foregroundColor(BilineTheme.paperWhite)
                        if !state.trashItems.isEmpty {
                            PillBadge(text: "\(state.trashItems.count) 项待确认", color: BilineTheme.red)
                        }
                        BilineInfoTip(text: "两步防误删保护：删除的历史工程、批量组合或替换后的原视频会先安全暂存在这里；随时可「还原」，只有在这里二次确认「彻底删除」后才会清理。")
                    }
                    Spacer()

                    if !state.trashItems.isEmpty {
                        Button {
                            state.restoreAllTrashItems()
                        } label: {
                            Label("全部还原", systemImage: "arrow.uturn.backward.circle")
                                .font(.system(size: 13, weight: .semibold))
                        }
                        .buttonStyle(.bordered)
                        .tint(BilineTheme.green)
                        .controlSize(.regular)

                        Button(role: .destructive) {
                            confirmedEmptyTrashIds = Set(state.trashItems.map(\.id))
                            showEmptyConfirmSheet = true
                        } label: {
                            Label("清空回收站…", systemImage: "trash.fill")
                                .font(.system(size: 13, weight: .semibold))
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(BilineTheme.red)
                        .controlSize(.regular)
                    }
                }

                // Configurable Trash Directory Card
                HStack(spacing: 10) {
                    Image(systemName: "externaldrive.badge.checkmark")
                        .font(.system(size: 15))
                        .foregroundColor(BilineTheme.warmGold)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text("回收站存放位置")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(BilineTheme.paperWhite)
                            PillBadge(
                                text: state.settings.trashStorageMode == .customFolder ? "自定义路径" : "默认路径",
                                color: state.settings.trashStorageMode == .customFolder ? BilineTheme.green : BilineTheme.textMuted
                            )
                            if totalBytes > 0 {
                                PillBadge(text: "占用 \(AppState.formatBytes(totalBytes))", color: BilineTheme.warmGold)
                            }
                        }
                        Text(state.displayTrashRootPath)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundColor(BilineTheme.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }
                    Spacer()

                    Button("更改位置…") {
                        state.chooseCustomTrashRoot()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)

                    if state.settings.trashStorageMode == .customFolder {
                        Button("恢复默认") {
                            state.setTrashStorageMode(.appDefault)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                    }

                    Button {
                        state.revealTrashRootInFinder()
                    } label: {
                        Label("访达打开", systemImage: "folder")
                            .font(.system(size: 12.5, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                }
                .padding(14)
                .background(BilineTheme.panelBg)
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(BilineTheme.border, lineWidth: 0.9))
                .clipShape(RoundedRectangle(cornerRadius: 12))

                if state.trashItems.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "checkmark.shield.fill")
                            .font(.system(size: 32))
                            .foregroundColor(BilineTheme.green.opacity(0.85))
                        Text("回收站是空的")
                            .font(.system(size: 15.5, weight: .bold))
                            .foregroundColor(BilineTheme.paperWhite)
                        Text("以后删除历史工程、批量组合，或在烧录时选择替换原视频，都会先安全进入这里，不怕误删。")
                            .font(.system(size: 13))
                            .foregroundColor(BilineTheme.textSecondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 54)
                    .background(BilineTheme.panelBg.opacity(0.6))
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(BilineTheme.borderSubtle, lineWidth: 0.8))
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                } else {
                    VStack(spacing: 10) {
                        ForEach(state.trashItems) { item in
                            trashItemRow(item)
                        }
                    }
                }
            }
            .padding(20)
        }
        .background(BilineTheme.canvasBg)
        .sheet(item: $itemPendingPermanentDelete) { item in
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 9) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 22))
                        .foregroundColor(BilineTheme.red)
                    Text("第二步确认：彻底删除")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundColor(BilineTheme.paperWhite)
                }

                Text("确认彻底删除「\(item.title)」吗？\n软件内的历史记录与字幕快照将被永久清除，不再可从 Biline 回收站还原；暂存的实体文件会交由 macOS 系统废纸篓兜底。")
                    .font(.system(size: 13))
                    .foregroundColor(BilineTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack {
                    Spacer()
                    Button("取消") { itemPendingPermanentDelete = nil }
                        .buttonStyle(.bordered)
                    Button("确认彻底删除", role: .destructive) {
                        let target = item
                        itemPendingPermanentDelete = nil
                        state.permanentlyDeleteTrashItem(target)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(BilineTheme.red)
                }
            }
            .padding(20)
            .frame(width: 460)
            .background(BilineTheme.canvasBg)
            .preferredColorScheme(state.preferredSwiftUIScheme)
        }
        .sheet(isPresented: $showEmptyConfirmSheet) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 9) {
                    Image(systemName: "trash.circle.fill")
                        .font(.system(size: 22))
                        .foregroundColor(BilineTheme.red)
                    Text("第二步确认：清空整个回收站")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundColor(BilineTheme.paperWhite)
                }

                Text("将永久清除回收站内全部 \(state.trashItems.count) 项记录（无法再从软件内一键还原）。暂存于回收站文件夹中的实体文件将统一移交 macOS 系统废纸篓。")
                    .font(.system(size: 13))
                    .foregroundColor(BilineTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack {
                    Spacer()
                    Button("取消") { showEmptyConfirmSheet = false }
                        .buttonStyle(.bordered)
                    Button("确认彻底清空", role: .destructive) {
                        let expected = confirmedEmptyTrashIds
                        showEmptyConfirmSheet = false
                        confirmedEmptyTrashIds = []
                        state.emptyBilineTrash(expectedIds: expected.isEmpty ? nil : expected)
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

    private func trashItemRow(_ item: BilineTrashItem) -> some View {
        let badgeColor: Color = {
            switch item.kind {
            case .batchGroup: return BilineTheme.warmGold
            case .project: return BilineTheme.teal
            case .sourceVideo: return BilineTheme.red
            }
        }()

        return HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 8)
                    .fill(badgeColor.opacity(0.14))
                    .frame(width: 36, height: 36)
                Image(systemName: item.kind == .batchGroup ? "square.stack.3d.up.fill" : (item.kind == .sourceVideo ? "film.fill" : "doc.text.fill"))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(badgeColor)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 7) {
                    Text(item.title)
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundColor(BilineTheme.paperWhite)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    PillBadge(text: item.kind.label, color: badgeColor)
                }
                HStack(spacing: 8) {
                    if !item.detail.isEmpty {
                        Text(item.detail)
                            .font(.system(size: 12.5))
                            .foregroundColor(BilineTheme.textSecondary)
                    }
                    Text("移入于 \(PacificTime.shortTimestamp(item.deletedAt))")
                        .font(.system(size: 12))
                        .foregroundColor(BilineTheme.textMuted)
                }
            }
            Spacer()

            let hasLiveIdConflict = item.projects.contains { proj in
                state.projects.contains(where: { $0.id == proj.id })
            }
            if hasLiveIdConflict {
                Button {
                    state.restoreTrashItemAsCopy(item)
                } label: {
                    Label("另存副本还原", systemImage: "doc.on.doc")
                        .font(.system(size: 13, weight: .semibold))
                }
                .buttonStyle(.bordered)
                .tint(BilineTheme.warmGold)
                .controlSize(.regular)
            }

            Button {
                state.restoreTrashItem(item)
            } label: {
                Label("还原", systemImage: "arrow.uturn.backward")
                    .font(.system(size: 13, weight: .semibold))
            }
            .buttonStyle(.bordered)
            .tint(BilineTheme.green)
            .controlSize(.regular)

            Button(role: .destructive) {
                itemPendingPermanentDelete = item
            } label: {
                Label("彻底删除…", systemImage: "trash")
                    .font(.system(size: 13, weight: .semibold))
            }
            .buttonStyle(.bordered)
            .tint(BilineTheme.red)
            .controlSize(.regular)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(BilineTheme.panelBg)
        .overlay(RoundedRectangle(cornerRadius: 11).stroke(BilineTheme.border, lineWidth: 0.9))
        .clipShape(RoundedRectangle(cornerRadius: 11))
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
            case .smartPrimary:
                switch mode {
                case .polishExisting: return "已译句"
                case .pendingDeltaReview: return "待补译/复审"
                case .translateAndPolish, .fastTranslate: return "未译句"
                }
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
    @State private var targetLanguageChoice: TranslationTargetLanguage = .zhHans
    @State private var customTargetLanguageDraft: String = ""

    private var targetLanguage: String {
        if targetLanguageChoice == .custom {
            let trimmed = customTargetLanguageDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? TranslationTargetLanguage.en.rawValue : trimmed
        }
        return targetLanguageChoice.rawValue
    }

    private var usesEditorialPipeline: Bool {
        mode == .translateAndPolish || mode == .pendingDeltaReview || mode == .polishExisting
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
            switch mode {
            case .polishExisting: return state.translatedCueIndices
            case .pendingDeltaReview: return state.pendingDeltaReviewIndices
            case .translateAndPolish, .fastTranslate: return state.untranslatedCueIndices
            }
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
        case .pendingDeltaReview: return "开始局部补译复审（\(n) 句）"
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
            let persistedTerms = TaskLifecycleGuards.storedGlossarySignature(
                store: state.store, pack: selectedGlossaryPackId, projectId: project.id)
            let preSplitSourceIds = targetIndices.compactMap { state.cues.indices.contains($0) ? state.cues[$0].id : nil }
            if usesEditorialPipeline {
                let language = selectedStyle == .chineseTypoFix ? "zh-Hans" : targetLanguage
                let allowResplit = (mode != .pendingDeltaReview)
                let preview = state.previewSingleLineSelection(
                    indices: targetIndices,
                    strictSingleLine: allowResplit && strictSingleLine
                )
                let previewIndices = preview.indices ?? targetIndices
                return state.editorialPipeline.estimateCost(
                    cues: preview.cues,
                    indicesToPolish: previewIndices,
                    videoSummary: summaryText.isEmpty ? project.title : summaryText,
                    glossary: chosenGlossary,
                    provider: selectedProvider,
                    modelId: selectedModelId,
                    style: selectedStyle,
                    fixObviousASRTypos: fixObviousASRTypos,
                    targetLanguage: language,
                    maxZhChars: TranslationTargetLanguage.isCJKCompact(forCode: language) ? maxZh : maxSrc,
                    maxSourceChars: maxSrc,
                    windowSize: 32,
                    forceBypassCache: forceBypassCache
                ).withApprovalContext(
                    projectId: project.id,
                    cueRevision: state.cueRevision,
                    sourceCueIds: preSplitSourceIds,
                    storedGlossaryFingerprint: persistedTerms
                )
            } else {
                let preview = state.previewSingleLineSelection(
                    indices: targetIndices,
                    strictSingleLine: strictSingleLine
                )
                let previewIndices = (preview.indices ?? targetIndices).filter {
                    preview.cues.indices.contains($0) && !preview.cues[$0].isProtectedFromAutomatedOverwrite
                }
                return state.translationPipeline.estimateCost(
                    cues: preview.cues,
                    indicesToTranslate: previewIndices,
                    videoSummary: TranslationPipeline.effectiveSummary(summaryText, title: project.title),
                    glossary: chosenGlossary,
                    provider: selectedProvider,
                    modelId: selectedModelId,
                    targetLanguage: targetLanguage,
                    maxZhChars: TranslationTargetLanguage.isCJKCompact(forCode: targetLanguage) ? maxZh : maxSrc,
                    maxSourceChars: maxSrc,
                    chunkSize: state.settings.chunkSizeCues,
                    forceBypassCache: forceBypassCache
                ).withApprovalContext(
                    projectId: project.id,
                    cueRevision: state.cueRevision,
                    sourceCueIds: preSplitSourceIds,
                    storedGlossaryFingerprint: persistedTerms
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
                            if item == .pendingDeltaReview {
                                scope = .smartPrimary
                            } else if item == .polishExisting {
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
                // Row 0: Target Language (15 World Languages + Custom Free-Form Language!)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        Text("翻译成")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundColor(BilineTheme.paperWhite)
                            .frame(width: 58, alignment: .leading)

                        Picker("", selection: $targetLanguageChoice) {
                            ForEach(TranslationTargetLanguage.translationTargets) { lang in
                                Text(lang.displayName).tag(lang)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 148)

                        if targetLanguageChoice == .custom {
                            TextField("输入任意语言（如：粤语、荷兰语、Hindi）", text: $customTargetLanguageDraft)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12))
                        } else {
                            Text("译文写入译文轨 · 原文保留在原文轨（样式中可自由切换上下顺序）")
                                .font(.system(size: 11))
                                .foregroundColor(BilineTheme.textSecondary)
                                .lineLimit(1)
                        }

                        Spacer()
                    }
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 9)

                Divider().opacity(0.5).padding(.leading, 13)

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
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        Text("翻译范围")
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

                    if mode == .pendingDeltaReview {
                        let untransInTarget = targetIndices.filter { state.cues[$0].effectiveReviewState == .untranslated }.count
                        let modInTarget = targetIndices.count - untransInTarget
                        HStack(spacing: 8) {
                            Spacer().frame(width: 58)
                            Text("精准局部计费：新增未译 \(untransInTarget) 句 + 已改待审 \(modInTarget) 句 · 原已审 \(state.polishedCueCount) 句与人工确认 \(state.humanConfirmedCueCount) 句免审 $0（前后邻句仅只读参考）")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundColor(BilineTheme.teal)
                            Spacer()
                        }
                    } else if scope != .customRange && !(scope == .smartPrimary && mode == .polishExisting && state.translatedCueCount == 0) && !(scope == .selectedCues && state.selectedCueIds.isEmpty) {
                        HStack(spacing: 8) {
                            Spacer().frame(width: 58)
                            Text("决定只翻还没译的句、左侧多选的几句、指定时间段，或整片重翻")
                                .font(.system(size: 10.5))
                                .foregroundColor(BilineTheme.textMuted)
                            Spacer()
                        }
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

                        let allIds = state.glossaryPacks.map(\.id)
                        let chosenSet = GlossaryPack.selectedPackIds(from: selectedGlossaryPackId, allPackIds: allIds)
                        Menu {
                            Button {
                                selectedGlossaryPackId = GlossaryPack.allPacksId
                            } label: {
                                HStack {
                                    Text("全部词库（默认 · 共 \(state.glossary.count) 条）")
                                    if selectedGlossaryPackId == GlossaryPack.allPacksId {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                            Divider()
                            Section("可同时勾选多个词库联合参考") {
                                ForEach(state.glossaryPacks) { pack in
                                    let cnt = state.glossary.filter { $0.packId == pack.id }.count
                                    Button {
                                        selectedGlossaryPackId = GlossaryPack.toggling(pack.id, in: selectedGlossaryPackId, allPackIds: allIds)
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
                                selectedGlossaryPackId = GlossaryPack.noPackId
                            } label: {
                                HStack {
                                    Text("不使用词库")
                                    if selectedGlossaryPackId == GlossaryPack.noPackId {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Text(state.glossaryPackName(for: selectedGlossaryPackId))
                                    .font(.system(size: 12))
                                    .foregroundColor(BilineTheme.paperWhite)
                                    .lineLimit(1)
                                Spacer()
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundColor(BilineTheme.textMuted)
                            }
                            .padding(.horizontal, 9)
                            .frame(height: 25)
                            .background(BilineTheme.canvasBg.opacity(0.75))
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(BilineTheme.borderSubtle, lineWidth: 0.7))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .focusEffectDisabled()

                        Button("管理") {
                            dismiss()
                            state.selectedSection = .glossary
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(BilineTheme.textSecondary)
                    }

                    HStack(spacing: 10) {
                        Text("视频背景")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(BilineTheme.textSecondary)
                            .frame(width: 58, alignment: .leading)

                        TextField("选填：一句话说明片子主题（如：AI 工具评测、动漫幕后），帮 AI 拿准专名和口吻", text: $videoSummaryDraft)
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
                        VStack(alignment: .leading, spacing: 1.5) {
                            Text("忽略旧缓存，重新问 AI")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundColor(forceBypassCache ? BilineTheme.warmGold : BilineTheme.textSecondary)
                            Text("默认关：翻过的片段再点免费秒填（$0）；打开后会忽略旧结果重新调用 API 计费")
                                .font(.system(size: 10.5))
                                .foregroundColor(BilineTheme.textMuted)
                        }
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
                    let quotedEstimate = estimate
                    let preSaveMatchesQuote: Bool = {
                        guard let quoted = quotedEstimate else { return false }
                        let projOk = quoted.approvedProjectId == nil || quoted.approvedProjectId == state.activeProject?.id
                        let revOk = quoted.approvedCueRevision == nil || quoted.approvedCueRevision == state.cueRevision
                        return projOk && revOk
                    }()
                    guard preSaveMatchesQuote, let original = state.activeProject, state.refreshStudioProject() else {
                        state.showToast("工程已更新，请核对当前选区和报价。")
                        return
                    }
                    if var p = state.activeProject {
                        guard TaskLifecycleGuards.sameTextProject(original, p) else {
                            videoSummaryDraft = p.videoSummary
                            targetLanguageChoice = TranslationTargetLanguage.from(code: p.targetLanguage)
                            if targetLanguageChoice == .custom { customTargetLanguageDraft = p.targetLanguage }
                            selectedGlossaryPackId = p.selectedGlossaryPackId
                            state.showToast("工程输入已更新，请核对新报价。")
                            return
                        }
                        p.videoSummary = videoSummaryDraft
                        p.selectedGlossaryPackId = selectedGlossaryPackId
                        p.targetLanguage = targetLanguage
                        if TranslationPipeline.isEnglishTarget(targetLanguage) {
                            p.workflowMode = .bilingual
                            p.customStyle = SimplifiedChineseConverter.bilingualChineseEnglishStyle(from: p.customStyle)
                        }
                        state.activeProject = p
                        guard state.persistActiveProject(checkingTextInputs: true) else { return }
                    }
                    var updatedSettings = state.settings
                    updatedSettings.strictSingleLineGuard = strictSingleLine
                    updatedSettings.defaultStudioTranslationMode = mode
                    state.settings = updatedSettings
                    try? state.store.saveSettings(updatedSettings)

                    let approvedForDispatch: CostEstimate? = preSaveMatchesQuote
                        ? quotedEstimate?.updatingCueRevision(state.cueRevision)
                        : nil
                    let canSkipGate = (approvedForDispatch != nil)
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
                            skipCostGate: canSkipGate,
                            approvedEstimate: approvedForDispatch,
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
                            skipCostGate: canSkipGate,
                            approvedEstimate: approvedForDispatch,
                            onlyExisting: chosenMode == .polishExisting,
                            allowSourceResplit: chosenMode != .pendingDeltaReview,
                            isDeltaReviewScope: chosenMode == .pendingDeltaReview,
                            title: chosenMode == .translateAndPolish
                                ? "边译边审 \(indices.count) 句（\(style.title)）"
                                : (chosenMode == .pendingDeltaReview
                                    ? "局部补译复审 \(indices.count) 句（\(style.title)）"
                                    : "智能审校 \(indices.count) 句（\(style.title)）")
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
                let parsed = TranslationTargetLanguage.from(code: p.targetLanguage)
                if parsed == .custom {
                    targetLanguageChoice = .custom
                    customTargetLanguageDraft = p.targetLanguage
                } else if parsed != .none && parsed != .zhHans {
                    targetLanguageChoice = parsed
                } else if SimplifiedChineseConverter.isPredominantlyChinese(state.cues)
                    && state.cues.allSatisfy({ $0.targetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || $0.targetText == $0.sourceText }) {
                    targetLanguageChoice = .en
                } else {
                    targetLanguageChoice = .zhHans
                }
            }
            switch state.translateSheetInitialScope {
            case .untranslatedOnly:
                if mode == .pendingDeltaReview {
                    scope = .smartPrimary
                } else if mode != .polishExisting && state.untranslatedCueIndices.isEmpty && !state.cues.isEmpty {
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
        guard var project = state.activeProject else { return nil }
        if activeTab == .subtitlesOnly && !includeASS {
            // Text-only backups honour the explicit language selection.
            project.customStyle.chineseTop.enabled = true
            project.customStyle.originalBottom.enabled = true
        }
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
    @State private var includeASS: Bool = false
    @State private var includeSRT: Bool = true
    @State private var includeVTT: Bool = false
    @State private var includeTXT: Bool = false
    @State private var showMoreExportOptions: Bool = false
    @State private var deliveryPreset: BurnDeliveryPreset = .universalMP4
    @State private var qualityTier: QualityTier = .transparent
    @State private var normalizeAudioForNLE: Bool = true
    @State private var trashOriginalAfterBurn: Bool = false
    @State private var revealInFinder: Bool = true
    @State private var appliedHiggsfieldPreset: Bool = false
    @State private var selectedOcclusionCueID: UUID? = nil
    @State private var occlusionPreviewImage: CGImage? = nil
    @State private var occlusionPreviewUsedSource: Bool = true
    @State private var occlusionGraphicRisk: Bool = false
    @State private var occlusionGraphicScore: Double = 0.0
    @State private var occlusionSuggestedOffset1080: Double? = nil
    @State private var isRenderingOcclusionPreview: Bool = false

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
        HiggsfieldExportPreset.safeVideoFileName(
            stem: sanitizedBase,
            fileExtension: deliveryPreset.fileExtension,
            outputDir: outputDir,
            protectedSourceVideoPath: state.activeProject?.videoPath,
            preferredCollisionSuffix: appliedHiggsfieldPreset ? "_双语成片" : "_硬字幕"
        ).fileName
    }

    private var videoNameWasDisambiguated: Bool {
        HiggsfieldExportPreset.safeVideoFileName(
            stem: sanitizedBase,
            fileExtension: deliveryPreset.fileExtension,
            outputDir: outputDir,
            protectedSourceVideoPath: state.activeProject?.videoPath,
            preferredCollisionSuffix: appliedHiggsfieldPreset ? "_双语成片" : "_硬字幕"
        ).wasDisambiguated
    }

    private var selectedSubtitleExtensions: [String] {
        [
            includeASS ? "ass" : nil,
            includeSRT ? "srt" : nil,
            includeVTT ? "vtt" : nil,
            includeTXT ? "_逐字稿.txt" : nil,
        ].compactMap { $0 }
    }

    private var safeSubtitleBaseResult: (baseName: String, wasDisambiguated: Bool) {
        HiggsfieldExportPreset.safeSubtitleBaseName(
            stem: sanitizedBase,
            subtitleExtensions: selectedSubtitleExtensions,
            outputDir: outputDir,
            protectedSources: state.protectedSourceURLs
        )
    }

    private var subtitleFileNames: [String] {
        let base = safeSubtitleBaseResult.baseName
        return [
            includeASS ? "\(base).ass" : nil,
            includeSRT ? "\(base).srt" : nil,
            includeVTT ? "\(base).vtt" : nil,
            includeTXT ? "\(base)_逐字稿.txt" : nil,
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

    private var sourceFileBytes: Int64? {
        guard let vPath = state.activeProject?.videoPath,
              let attrs = try? FileManager.default.attributesOfItem(atPath: vPath),
              let sz = attrs[.size] as? NSNumber,
              sz.int64Value > 0 else { return nil }
        return sz.int64Value
    }

    private var sourceBitrateBps: Double? {
        guard let bytes = sourceFileBytes, let p = state.activeProject else { return nil }
        let dur = max(1.0, p.durationSeconds > 0 ? p.durationSeconds : Double(state.mediaDurationMs) / 1000.0)
        return (Double(bytes) * 8.0) / dur
    }

    private var burnEstimate: BurnTimeEstimate? {
        guard let p = state.activeProject else { return nil }
        let dur = max(1.0, p.durationSeconds > 0 ? p.durationSeconds : Double(state.mediaDurationMs) / 1000.0)
        return SubtitleBurner.estimateBurn(
            width: p.width,
            height: p.height,
            fps: p.fps,
            durationSeconds: dur,
            sourceBitrateBps: sourceBitrateBps,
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
            sourceBitrateBps: sourceBitrateBps,
            bitrateMultiplier: qualityTier.rawValue
        )
        return String(format: "~%.0f Mbps", bps / 1_000_000.0)
    }

    private var askLocationBinding: Binding<Bool> {
        Binding(
            get: { state.settings.askExportLocationOnSave },
            set: { val in
                var copy = state.settings
                copy.askExportLocationOnSave = val
                state.saveSettings(copy)
            }
        )
    }

    private var currentExportSelection: TaskLifecycleGuards.SubtitleDelivery {
        TaskLifecycleGuards.resolveDelivery(
            cues: delivery?.cues ?? state.cues, preset: state.activeProject?.customStyle ?? .warmAmberDefault,
            mode: exportMode, includesVideo: activeTab != .subtitlesOnly,
            includeASS: activeTab != .videoBurn && includeASS,
            mediaDurationSeconds: state.activeProject?.durationSeconds,
            mediaFPS: state.activeProject?.fps, media: state.inspection
        )
    }

    private var currentExportPlanValidation: TaskLifecycleGuards.ExportPlanValidation {
        let hasVideo = state.activeProject?.videoPath.map { FileManager.default.fileExists(atPath: $0) } ?? false
        let style = state.activeProject?.customStyle ?? .warmAmberDefault
        let includesVideo = (activeTab == .videoBurn || activeTab == .both)
        let includesSubs = (activeTab == .subtitlesOnly || activeTab == .both)
        return TaskLifecycleGuards.validateExportPlan(
            includesVideo: includesVideo,
            includesSubtitles: includesSubs,
            selectedSubtitleExtensions: selectedSubtitleExtensions,
            hasVideo: hasVideo,
            sourceAllowsBurn: sourceAllowsBurn,
            hasSaveProblem: state.saveProblem != nil,
            isBusy: state.isBusy,
            hasDelivery: delivery != nil,
            cues: delivery?.cues ?? state.cues,
            preset: style,
            mode: exportMode,
            mediaDurationSeconds: state.activeProject?.durationSeconds,
            mediaFPS: state.activeProject?.fps,
            media: state.inspection
        )
    }

    var body: some View {
        let hasVideo = state.activeProject?.videoPath.map { FileManager.default.fileExists(atPath: $0) } ?? false
        let style = state.activeProject?.customStyle ?? .warmAmberDefault
        let includesVideo = (activeTab == .videoBurn || activeTab == .both)
        let includesSubs = (activeTab == .subtitlesOnly || activeTab == .both)
        let planValidation = currentExportPlanValidation
        let selection = currentExportSelection
        let canExecute = planValidation.canExecute

        VStack(alignment: .leading, spacing: 15) {
            // 1. Clean Header + Quiet Info Tip + Frameless Close
            HStack(alignment: .center, spacing: 10) {
                HStack(spacing: 5) {
                    Text("导出成片与字幕")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundColor(BilineTheme.paperWhite)
                    BilineInfoTip(text: "硬字幕成片统一输出为达芬奇全兼容的 SDR Rec.709 规格；如原片为 HDR，下方会自动弹出色调确认。")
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
                    // Optional P2 Higgsfield Bilingual Master Quick Preset Bar (Opt-in ONLY: never mutates global presets or other projects!)
                    higgsfieldQuickPresetBar

                    if includesVideo && hasVideo {
                        ExportSourceCheck(accepted:$acceptedSDR).environmentObject(state)
                    }
                    WidthCheckRow(review: widths, selection: selection)
                    exportPreflightAndOcclusionCard(selection: selection, includesVideo: includesVideo, hasVideo: hasVideo)
                    // 3. Streamlined Output Destination & Naming Card (Remembers Default Path + Optional Save Dialog!)
                    VStack(spacing: 0) {
                        // Row A: Output Folder Destination with Remembered Default Modes
                        HStack(spacing: 10) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 7)
                                    .fill(BilineTheme.warmGold.opacity(0.14))
                                    .frame(width: 28, height: 28)
                                Image(systemName: "folder.fill")
                                    .font(.system(size: 13))
                                    .foregroundColor(BilineTheme.warmGold)
                            }

                            VStack(alignment: .leading, spacing: 2) {
                                Text("默认保存目录")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundColor(BilineTheme.textMuted)
                                Text(abbreviatedOutputDirPath)
                                    .font(.system(size: 12, weight: .semibold))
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
                                        state.saveDefaultExportDirectory(mode: "source")
                                    }
                                }
                                dirQuickChip("桌面", isActive: outputDir.path == desktopFolder.path) {
                                    outputDir = desktopFolder
                                    state.saveDefaultExportDirectory(mode: "desktop")
                                }
                                Button("自选默认…") { pickOutputDirectory() }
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
                        .padding(.vertical, 9)

                        Divider().opacity(0.5).padding(.leading, 13)

                        // Row B: Clean Single-Row File Naming + Optional HF【YYMMDD】 Stem Rule
                        HStack(spacing: 8) {
                            Text("文件命名")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundColor(BilineTheme.paperWhite)
                                .frame(width: 58, alignment: .leading)

                            TextField("输入导出文件基础名…", text: $baseFileName)
                                .textFieldStyle(.plain)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundColor(BilineTheme.paperWhite)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(BilineTheme.canvasBg)
                                .overlay(RoundedRectangle(cornerRadius: 7).stroke(BilineTheme.border, lineWidth: 0.7))
                                .clipShape(RoundedRectangle(cornerRadius: 7))

                            Button("HF【\(pstDateTag())】前缀") {
                                baseFileName = HiggsfieldExportPreset.suggestedFileStem(
                                    projectTitle: state.activeProject?.title ?? baseFileName
                                )
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .help("一键套用 HF【美西日期】命名主干，SRT 与 MP4 同主干并自动防覆盖原片")
                        }
                        .padding(.horizontal, 13)
                        .padding(.vertical, 8.5)
                    }
                    .background(BilineTheme.panelBg)
                    .overlay(RoundedRectangle(cornerRadius: 11).stroke(BilineTheme.border, lineWidth: 0.7))
                    .clipShape(RoundedRectangle(cornerRadius: 11))

                    // 4. Video Burn Delivery Presets + Clear Quality/Size Telemetry
                    if includesVideo {
                        VStack(alignment: .leading, spacing: 9) {
                            // 3 Equal-Height Delivery Preset Cards
                            HStack(spacing: 9) {
                                ForEach(BurnDeliveryPreset.allCases) { preset in
                                    deliveryPresetCard(preset)
                                }
                            }

                            // Compact 1-Row Telemetry Strip (Pro Codec/Audio Options Collapsed Below)
                            HStack(spacing: 12) {
                                if let est = burnEstimate {
                                    telemetryCell(
                                        icon: "clock.fill",
                                        label: "预计耗时",
                                        value: est.formattedDurationRange,
                                        accent: BilineTheme.warmGold
                                    )
                                    Divider().frame(height: 24).opacity(0.5)
                                    telemetryCell(
                                        icon: "internaldrive.fill",
                                        label: sourceFileBytes.map { "预计成片（原片 \(AppState.formatBytes($0))）" } ?? "预计成片",
                                        value: est.formattedFileSize,
                                        accent: BilineTheme.paperWhite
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
                                            .font(.system(size: 11, weight: .medium))
                                    }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .help("当前样式：\(style.name)")
                            }
                            .padding(.horizontal, 13)
                            .padding(.vertical, 9)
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

                    // 5. Compact 1-Row Subtitle Format Picker (Includes Plain-Text Transcript .txt!)
                    if includesSubs {
                        HStack(spacing: 8) {
                            Text("导出格式")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundColor(BilineTheme.paperWhite)
                                .frame(width: 58, alignment: .leading)
                            subFormatPill(title: "SRT 通用", isOn: $includeSRT)
                            subFormatPill(title: "ASS 样式", isOn: $includeASS)
                            subFormatPill(title: "TXT 逐字稿", isOn: $includeTXT)
                            subFormatPill(title: "VTT", isOn: $includeVTT)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 13)
                        .padding(.vertical, 9)
                        .background(BilineTheme.panelBg)
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(BilineTheme.borderSubtle, lineWidth: 0.7))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    }

                    // 6. Collapsible Pro Options (Language Track, Filename Suffix, Bitrate Tier, 48kHz NLE Audio, Save Prompt)
                    DisclosureGroup(isExpanded: $showMoreExportOptions) {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(spacing: 10) {
                                Text("字幕轨道")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundColor(BilineTheme.textSecondary)
                                    .frame(width: 60, alignment: .leading)
                                Picker("", selection: $exportMode) {
                                    ForEach(SubtitleExportMode.allCases, id: \.self) { m in
                                        Text(m.label).tag(m)
                                    }
                                }
                                .pickerStyle(.segmented)
                                .controlSize(.small)
                                .frame(maxWidth: 290)
                                Spacer()
                                Menu("加后缀") {
                                    Button("恢复原片名") {
                                        baseFileName = (state.activeProject?.title ?? "Biline_Output")
                                            .replacingOccurrences(of: "/", with: "_")
                                            .replacingOccurrences(of: ":", with: "-")
                                    }
                                    Divider()
                                    Button("+ _硬字幕") { if !baseFileName.hasSuffix("_硬字幕") { baseFileName += "_硬字幕" } }
                                    Button("+ _双语") { if !baseFileName.hasSuffix("_双语") { baseFileName += "_双语" } }
                                    Button("+ _中文字幕") { if !baseFileName.hasSuffix("_中文字幕") { baseFileName += "_中文字幕" } }
                                    Button("+ _\(pstDateTag())") {
                                        let tag = "_\(pstDateTag())"
                                        if !baseFileName.hasSuffix(tag) { baseFileName += tag }
                                    }
                                }
                                .controlSize(.small)
                                .fixedSize()
                            }

                            if includesVideo && deliveryPreset != .resolveProResMOV {
                                HStack(spacing: 10) {
                                    Text("码率档位")
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundColor(BilineTheme.textSecondary)
                                        .frame(width: 60, alignment: .leading)
                                    Picker("", selection: $qualityTier) {
                                        ForEach(QualityTier.allCases) { tier in
                                            Text(tier.title).tag(tier)
                                        }
                                    }
                                    .pickerStyle(.segmented)
                                    .controlSize(.small)
                                    .frame(width: 224)
                                    Text("\(targetBitrateMbpsText) · Rec.709")
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundColor(BilineTheme.textMuted)
                                    Spacer()
                                }
                            }

                            if let project = state.activeProject {
                                HStack(spacing: 10) {
                                    Text("字幕标点")
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundColor(BilineTheme.textSecondary)
                                        .frame(width: 60, alignment: .leading)
                                    Picker("", selection: Binding(
                                        get: { project.customStyle.punctuationStyle },
                                        set: { val in state.editStyle(for: project.id) { $0.punctuationStyle = val } }
                                    )) {
                                        ForEach(SubtitlePunctuationStyle.allCases) { p in
                                            Text(p.label).tag(p)
                                        }
                                    }
                                    .labelsHidden()
                                    .frame(width: 210)
                                    Spacer()
                                }
                            }

                            HStack(spacing: 16) {
                                if includesVideo {
                                    HStack(spacing: 4) {
                                        Toggle("烧完移原片进废纸篓（沿用原名）", isOn: $trashOriginalAfterBurn)
                                            .toggleStyle(.checkbox)
                                            .font(.system(size: 12.5, weight: trashOriginalAfterBurn ? .semibold : .regular))
                                            .foregroundColor(trashOriginalAfterBurn ? BilineTheme.red : BilineTheme.paperWhite)
                                        BilineInfoTip(text: "确认新成片完整无误后，才会将原视频安全移入废纸篓，并把成片改为原文件名。")
                                    }
                                }
                                if includesVideo && deliveryPreset != .resolveProResMOV {
                                    Toggle("达芬奇音频兼容 (48kHz AAC)", isOn: $normalizeAudioForNLE)
                                        .toggleStyle(.checkbox)
                                        .font(.system(size: 12))
                                }
                                Toggle("导出时弹窗选路径", isOn: askLocationBinding)
                                    .toggleStyle(.checkbox)
                                    .font(.system(size: 12))
                                Toggle("完成后在访达显示", isOn: $revealInFinder)
                                    .toggleStyle(.checkbox)
                                    .font(.system(size: 12))
                                Spacer()
                            }
                        }
                        .padding(.top, 8)
                    } label: {
                        Text("更多专业选项（轨道语言、快捷后缀、码率与 48kHz 音频）")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(BilineTheme.textSecondary)
                    }
                    .padding(.horizontal, 13)
                    .padding(.vertical, 9)
                    .background(BilineTheme.panelBg.opacity(0.65))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(BilineTheme.borderSubtle, lineWidth: 0.7))
                    .clipShape(RoundedRectangle(cornerRadius: 10))

                }
                .padding(.trailing, 5)
            }
            .frame(height: min(455, max(290, (NSScreen.main?.visibleFrame.height ?? 800) - 290)))

            // 6. Calm Hairline Footer with Output Preview & Single Warm-Gold CTA
            Divider().opacity(0.6)

            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2.5) {
                    HStack(spacing: 6) {
                        Text("将生成文件")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundColor(BilineTheme.textMuted)
                        if includesVideo && trashOriginalAfterBurn {
                            Text("（烧录校验后原片移入废纸篓，成片沿用原名）")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundColor(BilineTheme.red)
                        } else if includesVideo && videoNameWasDisambiguated {
                            Text("（与原片同名，自动追加后缀保护原片不覆盖）")
                                .font(.system(size: 11))
                                .foregroundColor(BilineTheme.warmGold)
                        }
                    }
                    let formats = SubtitleCodec.OutputFormat.selected(
                        ass: includesSubs && includeASS, srt: includesSubs && includeSRT,
                        vtt: includesSubs && includeVTT, txt: includesSubs && includeTXT
                    )
                    let deliverableDescriptors = selection.descriptors(
                        videoFileName: includesVideo ? videoOutputFileName : nil,
                        formats: formats, subtitleBaseName: safeSubtitleBaseResult.baseName
                    )
                    if let reason = planValidation.blockingReason {
                        Text(reason)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(BilineTheme.red)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    } else {
                        let summaryLine = deliverableDescriptors.map(\.summaryText).joined(separator: "  ·  ")
                        Text(deliverableDescriptors.isEmpty ? "请至少选择一项输出" : summaryLine)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundColor(deliverableDescriptors.isEmpty ? BilineTheme.red : BilineTheme.paperWhite)
                            .lineLimit(2)
                            .truncationMode(.middle)
                            .help(summaryLine)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if includesVideo && !state.settings.askExportLocationOnSave {
                    Button("另存为…") {
                        tryExport(.saveAs)
                    }
                    .buttonStyle(.bordered)
                    .help(selection.savePanelSummary)
                    .disabled(!canExecute)
                }

                Button("取消") { dismiss() }
                    .buttonStyle(.bordered)

                Button {
                    tryExport(state.settings.askExportLocationOnSave ? .saveAs : .export)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: includesVideo ? "flame.fill" : "arrow.down.doc.fill")
                            .font(.system(size: 11.5, weight: .semibold))
                        Text(primaryButtonTitle(for: selection))
                            .font(.system(size: 12.5, weight: .semibold))
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(BilineTheme.warmGoldDim)
                .help(selection.savePanelSummary)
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
            outputDir = state.defaultExportDirectory(for: state.activeProject)
            deliveryPreset = BurnDeliveryPreset.fromLegacyCodecString(state.settings.defaultBurnCodec)
            exportMode = state.isChineseDirectMode ? .chineseOnly : .bilingual
            if state.activeProject?.videoPath == nil || state.prefersCaptionExport || state.saveProblem != nil {
                activeTab = .subtitlesOnly
            }
        }
    }

    private func primaryButtonTitle(for selection: TaskLifecycleGuards.SubtitleDelivery) -> String {
        switch activeTab {
        case .subtitlesOnly:
            return selection.subtitleButtonTitle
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
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(preset == .universalMP4 ? BilineTheme.green : (selected ? BilineTheme.warmGold : BilineTheme.textSecondary))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(preset == .universalMP4 ? BilineTheme.green.opacity(0.14) : (selected ? BilineTheme.warmGold.opacity(0.16) : BilineTheme.canvasBg))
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

    private func subFormatPill(title: String, isOn: Binding<Bool>) -> some View {
        Button {
            isOn.wrappedValue.toggle()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: isOn.wrappedValue ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 12))
                    .foregroundColor(isOn.wrappedValue ? BilineTheme.warmGold : BilineTheme.textMuted)
                Text(title)
                    .font(.system(size: 11.5, weight: isOn.wrappedValue ? .semibold : .regular))
                    .foregroundColor(isOn.wrappedValue ? BilineTheme.paperWhite : BilineTheme.textSecondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(isOn.wrappedValue ? BilineTheme.warmGold.opacity(0.11) : BilineTheme.cardBg)
            .overlay(
                Capsule()
                    .stroke(isOn.wrappedValue ? BilineTheme.warmGold.opacity(0.7) : BilineTheme.borderSubtle, lineWidth: isOn.wrappedValue ? 1.1 : 0.7)
            )
            .clipShape(Capsule())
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

    // MARK: P2 Optional Higgsfield Bilingual Master Preset & Pre-Export Occlusion / Integrity Card

    private var higgsfieldQuickPresetBar: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles.tv.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(BilineTheme.warmGold)
                    Text("可选快捷交付：Higgsfield 双语成片预设")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(BilineTheme.paperWhite)
                    if appliedHiggsfieldPreset {
                        PillBadge(text: "已启用（仅当前工程）", color: BilineTheme.green)
                    }
                }
                Text("一键配齐：SRT 通用 + H.264 Rec.709 MP4（保持源片原生分辨率与帧率 · 48kHz 双声道 AAC · 暖黄简中在上 / 近白原文在下 · 保护原片不覆盖）")
                    .font(.system(size: 10.5))
                    .foregroundColor(BilineTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button(appliedHiggsfieldPreset ? "重新套用预设" : "一键套用") {
                applyHiggsfieldMasterExportPreset()
            }
            .buttonStyle(.borderedProminent)
            .tint(BilineTheme.warmGoldDim)
            .controlSize(.small)
            .disabled(state.saveProblem != nil)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(appliedHiggsfieldPreset ? BilineTheme.warmGold.opacity(0.11) : BilineTheme.panelBg)
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(appliedHiggsfieldPreset ? BilineTheme.warmGold : BilineTheme.borderSubtle, lineWidth: appliedHiggsfieldPreset ? 1.3 : 0.7)
        )
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private func applyHiggsfieldMasterExportPreset() {
        appliedHiggsfieldPreset = true
        activeTab = state.activeProject?.videoPath == nil ? .subtitlesOnly : .both
        includeSRT = true
        includeASS = false
        includeVTT = false
        includeTXT = false
        exportMode = .bilingual
        deliveryPreset = .universalMP4
        qualityTier = .transparent
        normalizeAudioForNLE = true
        trashOriginalAfterBurn = false
        if let srcDir = sourceVideoFolder {
            outputDir = srcDir
        }
        state.applyHiggsfieldProjectExportStyle()
    }

    @ViewBuilder
    private func exportPreflightAndOcclusionCard(
        selection: TaskLifecycleGuards.SubtitleDelivery, includesVideo: Bool, hasVideo: Bool
    ) -> some View {
        if let project = state.activeProject, !state.cues.isEmpty {
            let effectiveCues = delivery?.cues ?? state.cues
            let report = ExportPreflightInspector.evaluate(
                project: project,
                cues: effectiveCues,
                mode: exportMode,
                media: state.inspection,
                widthOverflowCount: delivery?.remaining ?? state.qcSummary.widthOverflowCount,
                trashOriginalAfterBurn: trashOriginalAfterBurn,
                delivery: selection
            )
            let navigableCues = selection.cues
            let defaultSample = report.samples.first(where: { $0.role == .tail }) ?? report.samples.last
            let activeCue: SubtitleCue? = {
                if let cid = selectedOcclusionCueID, let found = navigableCues.first(where: { $0.id == cid }) {
                    return found
                }
                return defaultSample?.cue ?? navigableCues.last
            }()
            let matchedSample = activeCue.flatMap { ac in report.samples.first(where: { $0.cue.id == ac.id }) }
            let effectiveDurMs = max(Int((project.durationSeconds * 1000.0).rounded()), navigableCues.last?.endMs ?? effectiveCues.last?.endMs ?? 0)
            let activeSample: OcclusionCheckpointSample? = activeCue.map { ac in
                if let matchedSample { return matchedSample }
                let isTailWin = effectiveDurMs > 0 && ac.endMs >= max(0, effectiveDurMs - 15_000)
                return OcclusionCheckpointSample(role: .checkpoint, cue: ac, isTailEndScreenWindow: isTailWin, customLabel: "第 #\(ac.index) 句")
            }
            let activeCueIndexInFilm = activeCue.flatMap { ac in navigableCues.firstIndex(where: { $0.id == ac.id }) }
            let sampleFits = activeSample.map { delivery?.fitIDs.contains($0.cue.id) ?? false } ?? false
            let styleDigest = String(describing: selection.renderingPreset)
            let cueDigest: String = {
                guard let c = activeSample?.cue else { return "none" }
                return "\(c.id.uuidString)|\(c.startMs)|\(c.endMs)|\(c.sourceText)|\(c.targetText)|\(c.verticalOffsetAt1080p.map { String(format: "%.2f", $0) } ?? "default")"
            }()
            let sourceDigest = "\(widthInputs?.source?.path ?? "nosrc")|\(String(describing: widthInputs?.sourceStamp))"
            let previewTriggerKey = "\(activeSample?.id ?? "none")|\(cueDigest)|\(sampleFits)|\(styleDigest)|\(sourceDigest)|\(exportMode.rawValue)"

            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 8) {
                    Image(systemName: report.hasBlockingTimelineIssue ? "exclamationmark.triangle.fill" : "checkmark.seal.fill")
                        .font(.system(size: 13))
                        .foregroundColor(report.hasBlockingTimelineIssue ? BilineTheme.warmGold : BilineTheme.green)
                    Text("导出前自动质检与全片多点原画大字遮挡巡检（共 \(navigableCues.count) 句可逐句翻检）")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(BilineTheme.paperWhite)
                    Spacer()
                    if report.overlapCount > 0 {
                        Button("一键修重叠 (\(report.overlapCount))") {
                            state.fixAllOverlaps()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(BilineTheme.green)
                        .controlSize(.mini)
                    }
                    if report.untranslatedCount > 0 || report.pendingReviewCount > 0 {
                        Button("去局部复审 (\(report.untranslatedCount + report.pendingReviewCount))") {
                            dismiss()
                            state.openPendingDeltaPolishSheet()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }

                // Compact Automated Checklist Pills
                HStack(spacing: 6) {
                    PillBadge(
                        text: "\(report.outputWidth)×\(report.outputHeight) · \(String(format: "%.0f", report.outputFPS))fps 原规格",
                        color: BilineTheme.teal
                    )
                    PillBadge(
                        text: report.isContinuousNumberingReady && report.overlapCount == 0
                            ? "编号连续 · 0 重叠"
                            : (report.emptyCueCount > 0
                                ? "已略过 \(report.emptyCueCount) 条未输出字幕"
                                : "重叠 \(report.overlapCount) 处"),
                        color: (report.overlapCount == 0 && report.emptyCueCount == 0) ? BilineTheme.green : BilineTheme.warmGold
                    )
                    PillBadge(
                        text: selection.displayTrackLabel,
                        color: BilineTheme.warmGold
                    )
                    PillBadge(
                        text: report.preservesOriginalSourceFile ? "保留原片不覆盖" : "烧完移原片入回收站",
                        color: report.preservesOriginalSourceFile ? BilineTheme.green : BilineTheme.red
                    )
                    Spacer(minLength: 0)
                }

                // Head / Mid / Tail End-Screen Occlusion Visual Check
                if !report.samples.isEmpty {
                    Divider().opacity(0.45)
                    HStack(alignment: .top, spacing: 11) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 8)
                                .fill(Color(hex: "#141418"))
                            if let cg = occlusionPreviewImage {
                                Image(decorative: cg, scale: 1.0)
                                    .resizable()
                                    .aspectRatio(contentMode: .fit)
                                    .clipShape(RoundedRectangle(cornerRadius: 7))
                                if !occlusionPreviewUsedSource {
                                    VStack {
                                        HStack {
                                            Text("无源帧 · 遮挡未验")
                                                .font(.system(size: 9.5, weight: .semibold))
                                                .foregroundColor(BilineTheme.warmGold)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(Color.black.opacity(0.68))
                                                .clipShape(Capsule())
                                            Spacer()
                                        }
                                        Spacer()
                                    }
                                    .padding(5)
                                }
                            } else if isRenderingOcclusionPreview {
                                ProgressView().controlSize(.small)
                            } else {
                                Text("抽帧预览就绪中…")
                                    .font(.system(size: 10.5))
                                    .foregroundColor(BilineTheme.textMuted)
                            }
                        }
                        .frame(width: 214, height: 122)
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(BilineTheme.borderSubtle, lineWidth: 0.8))

                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 5) {
                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: 5) {
                                        ForEach(report.samples) { sample in
                                            let on = activeSample?.cue.id == sample.cue.id
                                            Button {
                                                selectedOcclusionCueID = sample.cue.id
                                            } label: {
                                                Text(sample.displayTitle)
                                                    .font(.system(size: 10.5, weight: on ? .semibold : .medium))
                                                    .foregroundColor(on ? BilineTheme.warmGold : BilineTheme.textSecondary)
                                                    .padding(.horizontal, 7)
                                                    .padding(.vertical, 3)
                                                    .background(on ? BilineTheme.warmGold.opacity(0.16) : BilineTheme.cardBg)
                                                    .clipShape(Capsule())
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                }
                                if let pos = activeCueIndexInFilm, navigableCues.count > 1 {
                                    Button("‹ 上一句") {
                                        let prevPos = max(0, pos - 1)
                                        selectedOcclusionCueID = navigableCues[prevPos].id
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                    .disabled(pos == 0)

                                    Button("下一句 ›") {
                                        let nextPos = min(navigableCues.count - 1, pos + 1)
                                        selectedOcclusionCueID = navigableCues[nextPos].id
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                    .disabled(pos >= navigableCues.count - 1)
                                }
                            }

                            if let sample = activeSample {
                                HStack(spacing: 6) {
                                    Text("#\(sample.cue.index)  \(PacificTime.formatTimecode(ms: sample.cue.startMs)) → \(PacificTime.formatTimecode(ms: sample.cue.endMs))\(sample.isTailEndScreenWindow ? " · 片尾画面文字核对区" : "")")
                                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                        .foregroundColor(sample.isTailEndScreenWindow ? BilineTheme.warmGold : BilineTheme.paperWhite)
                                    if occlusionGraphicRisk {
                                        PillBadge(text: "检测到原画大字重叠风险", color: BilineTheme.red)
                                    } else if sample.cue.verticalOffsetAt1080p != nil {
                                        let effPx = Int((project.customStyle.bottomMarginAt1080p + (sample.cue.verticalOffsetAt1080p ?? 0)).rounded())
                                        PillBadge(text: "本句独立底距 \(effPx)px · 已避让", color: BilineTheme.green)
                                    }
                                }
                                let lines = SubtitleCodec.resolveVisibleTracks(
                                    for: sample.cue, preset: selection.renderingPreset, mode: exportMode
                                )
                                Text([lines.topText, lines.bottomText].filter { !$0.isEmpty }.joined(separator: "  |  "))
                                    .font(.system(size: 11))
                                    .foregroundColor(BilineTheme.textSecondary)
                                    .lineLimit(1)

                                // Per-cue targeted avoidance (moves ONLY this cue or syncs sibling end-card cues without shifting 400+ cues!)
                                HStack(spacing: 5) {
                                    Text("单句精准避让")
                                        .font(.system(size: 10.5))
                                        .foregroundColor(BilineTheme.textMuted)
                                    if let sug = occlusionSuggestedOffset1080 {
                                        let sugMargin = Int((project.customStyle.bottomMarginAt1080p + sug).rounded())
                                        Button("智能净空位 (\(sugMargin)px)") {
                                            var updated = sample.cue
                                            updated.verticalOffsetAt1080p = sug
                                            state.updateCue(updated)
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .tint(BilineTheme.warmGoldDim)
                                        .controlSize(.mini)
                                    }
                                    ForEach([(18.0, "本句贴底 18px"), (316.0, "本句越顶 316px")], id: \.0) { targetMargin, label in
                                        let desiredOffset = targetMargin - project.customStyle.bottomMarginAt1080p
                                        let isCurrent = sample.cue.verticalOffsetAt1080p.map { abs($0 - desiredOffset) < 2.0 } ?? false
                                        Button(label) {
                                            var updated = sample.cue
                                            updated.verticalOffsetAt1080p = desiredOffset
                                            state.updateCue(updated)
                                        }
                                        .buttonStyle(.bordered)
                                        .tint(isCurrent ? BilineTheme.warmGold : nil)
                                        .controlSize(.mini)
                                    }
                                    if let curOff = sample.cue.verticalOffsetAt1080p, sample.isTailEndScreenWindow {
                                        let unsyncedTailSiblings = ExportPreflightInspector.unsyncedTailSiblings(
                                            for: sample.cue,
                                            in: navigableCues,
                                            mode: exportMode,
                                            punctuation: project.customStyle.punctuationStyle,
                                            targetOffset1080: curOff,
                                            preset: selection.renderingPreset
                                        )
                                        if !unsyncedTailSiblings.isEmpty {
                                            Button("同步片尾相邻 \(unsyncedTailSiblings.count) 句") {
                                                for var sib in unsyncedTailSiblings {
                                                    sib.verticalOffsetAt1080p = curOff
                                                    state.updateCue(sib)
                                                }
                                            }
                                            .buttonStyle(.bordered)
                                            .tint(BilineTheme.teal)
                                            .controlSize(.mini)
                                        }
                                    }
                                    if sample.cue.verticalOffsetAt1080p != nil {
                                        Button("复位本句") {
                                            var updated = sample.cue
                                            updated.verticalOffsetAt1080p = nil
                                            state.updateCue(updated)
                                        }
                                        .buttonStyle(.plain)
                                        .font(.system(size: 10.5, weight: .medium))
                                        .foregroundColor(BilineTheme.textSecondary)
                                    }
                                    Spacer(minLength: 0)
                                }
                            }

                            HStack(spacing: 6) {
                                Text("全片底距（本工程）")
                                    .font(.system(size: 10.5))
                                    .foregroundColor(BilineTheme.textMuted)
                                ForEach([18.0, 48.0, 108.0, 316.0], id: \.self) { marginPx in
                                    let activeMargin = abs(project.customStyle.bottomMarginAt1080p - marginPx) < 3.0
                                    let label = marginPx < 30 ? "贴底 18px" : (marginPx < 70 ? "标准 48px" : (marginPx < 150 ? "中位 108px" : "高位 316px"))
                                    Button(label) {
                                        state.editStyle(for: project.id) {
                                            $0.bottomMarginAt1080p = marginPx
                                        }
                                    }
                                    .buttonStyle(.bordered)
                                    .tint(activeMargin ? BilineTheme.warmGold : nil)
                                    .controlSize(.mini)
                                }
                                if let sample = activeSample, includesVideo && hasVideo {
                                    Button("跳到此帧") {
                                        let targetMs = sample.cue.startMs + sample.cue.durationMs / 2
                                        let cid = sample.cue.id
                                        dismiss()
                                        state.selectedSection = .studio
                                        state.selectedCueId = cid
                                        state.seek(toMs: targetMs, fromCueSelection: true)
                                    }
                                    .buttonStyle(.plain)
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundColor(BilineTheme.teal)
                                }
                                Spacer()
                            }
                        }
                    }
                    .task(id: previewTriggerKey) {
                        guard let sample = activeSample, let input = widthInputs else {
                            occlusionPreviewImage = nil
                            occlusionPreviewUsedSource = false
                            occlusionGraphicRisk = false
                            occlusionGraphicScore = 0
                            occlusionSuggestedOffset1080 = nil
                            return
                        }
                        isRenderingOcclusionPreview = true
                        defer { isRenderingOcclusionPreview = false }
                        let fitSample = delivery?.fitIDs.contains(sample.cue.id) ?? false
                        do {
                            let rendered = try await WidthPreview.render(cue: sample.cue, input: input, fit: fitSample)
                            if !Task.isCancelled {
                                occlusionPreviewImage = rendered.image
                                occlusionPreviewUsedSource = rendered.usedSource
                                occlusionGraphicRisk = rendered.hasSourceGraphicOcclusionRisk
                                occlusionGraphicScore = rendered.sourceGraphicOcclusionScore
                                occlusionSuggestedOffset1080 = rendered.suggestedSafeVerticalOffsetAt1080p
                            }
                        } catch {
                            if !Task.isCancelled {
                                occlusionPreviewImage = nil
                                occlusionPreviewUsedSource = false
                                occlusionGraphicRisk = false
                                occlusionGraphicScore = 0
                                occlusionSuggestedOffset1080 = nil
                            }
                        }
                    }
                }
            }
            .padding(11)
            .background(BilineTheme.panelBg)
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(BilineTheme.borderSubtle, lineWidth: 0.8))
            .clipShape(RoundedRectangle(cornerRadius: 10))
        }
    }

    private func executePrimaryExport() {
        let validation = currentExportPlanValidation
        guard validation.canExecute else {
            exportError = validation.blockingReason ?? "当前导出配置无效"
            return
        }
        guard let delivery else { return }
        let dir = outputDir
        let subBase = safeSubtitleBaseResult.baseName
        let mode = exportMode
        let preset = deliveryPreset
        let opts = burnOptions
        let rev = revealInFinder
        let videoURL = dir.appendingPathComponent(videoOutputFileName)
        var stagedCompanions: [AppState.PreparedSubtitleFile] = []

        do {
            if activeTab == .videoBurn || activeTab == .both {
                try checkSource()
                _ = try ExportDestination(url: videoURL, protecting: state.protectedSourceURLs)
            }
            if activeTab == .subtitlesOnly {
                _ = try state.exportSubtitles(
                    to: dir,
                    baseName: subBase,
                    includeASS: includeASS,
                    includeSRT: includeSRT,
                    includeVTT: includeVTT,
                    includeTXT: includeTXT,
                    mode: mode,
                    reviewedCues: delivery.cues,
                    allowOverwrite: false,
                    revealInFinder: rev
                )
            } else if activeTab == .both {
                // Stage & validate companion subtitles FIRST; publish together with burned MP4 so burn failure never leaves half-sets (`P0-06`)!
                // Approved `#28` Option A: pass `includesVideo: true` so all companion SRT/VTT/TXT follow visible tracks.
                stagedCompanions = try state.prepareSubtitleDeliveries(
                    to: dir,
                    baseName: subBase,
                    includeASS: includeASS,
                    includeSRT: includeSRT,
                    includeVTT: includeVTT,
                    includeTXT: includeTXT,
                    includesVideo: true,
                    mode: mode,
                    reviewedCues: delivery.cues,
                    allowOverwrite: false
                )
            }
        } catch {
            exportError = error.localizedDescription
            return
        }
        if activeTab == .videoBurn || activeTab == .both {
            let trashOrig = trashOriginalAfterBurn
            let persistGlobal = !appliedHiggsfieldPreset
            dismiss()
            state.startBurnHardSubtitles(
                to: videoURL,
                mode: mode,
                preset: preset,
                options: opts,
                sdrConsent: consent,
                reviewedCues: delivery.cues,
                companionSubtitles: stagedCompanions,
                requiresCompanionSubtitles: activeTab == .both,
                persistDefaultCodec: persistGlobal,
                trashOriginalAfterBurn: trashOrig,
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
        panel.prompt = "设为默认输出目录"
        if panel.runModal() == .OK, let dir = panel.url {
            outputDir = dir
            state.saveDefaultExportDirectory(mode: "custom", customPath: dir.path)
        }
    }

    private func pickSavePanelAndBurn() {
        let validation = currentExportPlanValidation
        guard validation.canExecute else {
            exportError = validation.blockingReason ?? "当前导出配置无效"
            return
        }
        guard let delivery else { return }
        if activeTab == .subtitlesOnly {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.directoryURL = outputDir
            panel.message = currentExportSelection.savePanelSummary
            panel.prompt = "导出字幕到此文件夹"
            if panel.runModal() == .OK, let dir = panel.url {
                outputDir = dir
                let safeBase = HiggsfieldExportPreset.safeSubtitleBaseName(
                    stem: sanitizedBase,
                    subtitleExtensions: selectedSubtitleExtensions,
                    outputDir: dir,
                    protectedSources: state.protectedSourceURLs
                ).baseName
                do {
                    _ = try state.exportSubtitles(
                        to: dir,
                        baseName: safeBase,
                        includeASS: includeASS,
                        includeSRT: includeSRT,
                        includeVTT: includeVTT,
                        includeTXT: includeTXT,
                        mode: exportMode,
                        reviewedCues: delivery.cues,
                        allowOverwrite: false,
                        revealInFinder: revealInFinder
                    )
                    dismiss()
                } catch {
                    exportError = error.localizedDescription
                }
            }
            return
        }

        let panel = NSSavePanel()
        panel.allowedContentTypes = (deliveryPreset == .resolveProResMOV) ? [.quickTimeMovie] : [.mpeg4Movie]
        panel.directoryURL = outputDir
        panel.nameFieldStringValue = videoOutputFileName
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.message = currentExportSelection.savePanelSummary
        panel.prompt = activeTab == .both ? "导出字幕并烧录" : "开始烧录保存"
        if panel.runModal() == .OK, let outURL = panel.url {
            var stagedCompanions: [AppState.PreparedSubtitleFile] = []
            let confirmedVideoDest: ExportDestination
            do {
                // Capture user-confirmed target destination identity FIRST immediately after `.OK`,
                // before any source inspection or subtitle staging (`P0-D`)!
                confirmedVideoDest = try ExportDestination(url: outURL, protecting: state.protectedSourceURLs)
                try checkSource()
                if activeTab == .both {
                    let chosenDir = outURL.deletingLastPathComponent()
                    let chosenStem = outURL.deletingPathExtension().lastPathComponent
                        .replacingOccurrences(of: "_硬字幕", with: "")
                        .replacingOccurrences(of: "_双语成片", with: "")
                    let safeSubBase = HiggsfieldExportPreset.safeSubtitleBaseName(
                        stem: chosenStem.isEmpty ? sanitizedBase : chosenStem,
                        subtitleExtensions: selectedSubtitleExtensions,
                        outputDir: chosenDir,
                        protectedSources: state.protectedSourceURLs
                    ).baseName
                    stagedCompanions = try state.prepareSubtitleDeliveries(
                        to: chosenDir,
                        baseName: safeSubBase,
                        includeASS: includeASS,
                        includeSRT: includeSRT,
                        includeVTT: includeVTT,
                        includeTXT: includeTXT,
                        includesVideo: true,
                        mode: exportMode,
                        reviewedCues: delivery.cues,
                        allowOverwrite: false
                    )
                }
            } catch {
                exportError = error.localizedDescription
                return
            }
            let m = exportMode
            let p = deliveryPreset
            let opts = burnOptions
            let rev = revealInFinder
            let trashOrig = trashOriginalAfterBurn
            let persistGlobal = !appliedHiggsfieldPreset
            dismiss()
            state.startBurnHardSubtitles(
                to: outURL,
                mode: m,
                preset: p,
                options: opts,
                sdrConsent: consent,
                reviewedCues: delivery.cues,
                companionSubtitles: stagedCompanions,
                requiresCompanionSubtitles: activeTab == .both,
                allowOverwrite: confirmedVideoDest.hasExistingFile,
                confirmedDestination: confirmedVideoDest,
                persistDefaultCodec: persistGlobal,
                trashOriginalAfterBurn: trashOrig,
                revealInFinder: rev
            )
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
                    VStack(alignment: .leading, spacing: 4) {
                        Text("费用账本、缓存复用统计与脱敏日志")
                            .font(.system(size: 19, weight: .bold))
                            .foregroundColor(BilineTheme.paperWhite)
                        Text("所有 API Key 在落盘和复制前强制脱敏；时间一律按美西太平洋时间（PST/PDT）记录。")
                            .font(.system(size: 13.5))
                            .foregroundColor(BilineTheme.textSecondary)
                    }
                    Spacer()

                    HStack(spacing: 9) {
                        Button("清空日志") { state.clearLogs() }
                            .buttonStyle(.bordered)
                            .controlSize(.regular)
                            .disabled(state.logs.isEmpty)

                        Button("清空账单") { state.clearUsageRecords() }
                            .buttonStyle(.bordered)
                            .controlSize(.regular)
                            .disabled(state.usageRecords.isEmpty)

                        Button("清空缓存 (\(state.cacheStats.translationChunks + state.cacheStats.asrChunks))", role: .destructive) {
                            confirmClearCaches = true
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                        .disabled(state.cacheStats.translationChunks + state.cacheStats.asrChunks == 0)

                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(state.exportRedactedDiagnosticsLog(), forType: .string)
                            state.showToast("已复制脱敏运行日志到剪贴板")
                        } label: {
                            Label("复制日志", systemImage: "doc.on.doc")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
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
                VStack(alignment: .leading, spacing: 9) {
                    Text("明细账单（最近 \(state.usageRecords.count) 条）")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(BilineTheme.paperWhite)

                    if state.usageRecords.isEmpty {
                        Text("尚无真实 API 扣费记录。所有离线转写、样式精校、ASS/SRT/VTT 导出与原生硬字幕烧录均为 $0.00。")
                            .font(.system(size: 13))
                            .foregroundColor(BilineTheme.textMuted)
                            .padding(14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(BilineTheme.panelBg)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    } else {
                        ForEach(state.usageRecords.prefix(40)) { r in
                            HStack(spacing: 10) {
                                Text(PacificTime.shortTimestamp(r.createdAt))
                                    .font(.system(size: 12.5, design: .monospaced))
                                    .foregroundColor(BilineTheme.textMuted)
                                    .frame(width: 132, alignment: .leading)
                                Text(r.projectTitle)
                                    .font(.system(size: 13.5, weight: .medium))
                                    .foregroundColor(BilineTheme.paperWhite)
                                    .lineLimit(1)
                                Spacer()
                                PillBadge(text: "\(r.provider):\(r.modelId)", color: BilineTheme.teal)
                                Text("in \(r.inputTokens) / out \(r.outputTokens)")
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundColor(BilineTheme.textSecondary)
                                Text(String(format: "$%.4f", r.costUSD))
                                    .font(.system(size: 13.5, weight: .bold, design: .monospaced))
                                    .foregroundColor(BilineTheme.warmGold)
                                    .frame(width: 78, alignment: .trailing)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .background(BilineTheme.panelBg)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }

                // Redacted Run Logs Console
                VStack(alignment: .leading, spacing: 9) {
                    Text("运行记录（自动脱敏 · 最近 \(state.logs.count) 条）")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(BilineTheme.paperWhite)

                    if state.logs.isEmpty {
                        Text("暂无运行记录。")
                            .font(.system(size: 13))
                            .foregroundColor(BilineTheme.textMuted)
                            .padding(14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(BilineTheme.panelBg)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    } else {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(state.logs.prefix(60)) { entry in
                                HStack(alignment: .top, spacing: 8) {
                                    Text(PacificTime.shortTimestamp(entry.createdAt))
                                        .font(.system(size: 12, design: .monospaced))
                                        .foregroundColor(BilineTheme.textMuted)
                                    Text("[\(entry.tag)]")
                                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                        .foregroundColor(logColor(entry.level))
                                        .frame(width: 84, alignment: .leading)
                                    Text(entry.message)
                                        .font(.system(size: 12.5, design: .monospaced))
                                        .foregroundColor(BilineTheme.paperWhite.opacity(0.92))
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

// MARK: - Legacy SettingsSheet Alias (Routes Directly to Full-Page SettingsPageView)

struct SettingsSheet: View {
    var body: some View {
        SettingsPageView()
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

    private func formatEstimatedDuration(_ effectiveSeconds: Double, engine: TranscriptionEngine) -> String {
        let rate: Double
        let floorSec: Double
        switch engine {
        case .geminiAPI:
            rate = 0.11; floorSec = 6
        case .openAIWhisper:
            rate = 0.14; floorSec = 6
        case .localWhisper:
            rate = 0.12; floorSec = 5
        case .localAppleSpeech:
            rate = 0.22; floorSec = 4
        }
        let est = max(floorSec, effectiveSeconds * rate)
        let low = max(3, Int((est * 0.75).rounded()))
        let high = max(low + 3, Int((est * 1.35).rounded()))
        if high < 60 {
            return "约 \(low)–\(high) 秒"
        }
        let lowM = max(1, Int((Double(low) / 60.0).rounded(.down)))
        let highM = max(lowM, Int((Double(high) / 60.0).rounded(.up)))
        return lowM == highM ? "约 \(lowM) 分钟" : "约 \(lowM)–\(highM) 分钟"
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
            // Calm Header (Quiet Info Tip + Frameless X Close)
            HStack(alignment: .center, spacing: 10) {
                HStack(spacing: 5) {
                    Text("语音转写")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(BilineTheme.paperWhite)
                    BilineInfoTip(text: "OpenAI 自动按停顿切块并在本机对轴；识别到中文原片将自动切为「中文直出」并跳过翻译。")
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

                // Glossary (Multi-Pack Checkable) & Language Row
                HStack(spacing: 10) {
                    Text("词库语言")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(BilineTheme.paperWhite)
                        .frame(width: 58, alignment: .leading)

                    let allIds = state.glossaryPacks.map(\.id)
                    let chosenSet = GlossaryPack.selectedPackIds(from: selectedGlossaryPackId, allPackIds: allIds)
                    Menu {
                        Button {
                            selectedGlossaryPackId = GlossaryPack.allPacksId
                        } label: {
                            HStack {
                                Text("全部词库（默认 · \(state.glossary.count) 条）")
                                if selectedGlossaryPackId == GlossaryPack.allPacksId {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                        Divider()
                        Section("可同时勾选多个词库联合参考") {
                            ForEach(state.glossaryPacks) { pack in
                                let cnt = state.glossary.filter { $0.packId == pack.id }.count
                                Button {
                                    selectedGlossaryPackId = GlossaryPack.toggling(pack.id, in: selectedGlossaryPackId, allPackIds: allIds)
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
                            selectedGlossaryPackId = GlossaryPack.noPackId
                        } label: {
                            HStack {
                                Text("不使用词库")
                                if selectedGlossaryPackId == GlossaryPack.noPackId {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Text(state.glossaryPackName(for: selectedGlossaryPackId))
                                .font(.system(size: 12))
                                .foregroundColor(BilineTheme.paperWhite)
                                .lineLimit(1)
                            Spacer()
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundColor(BilineTheme.textMuted)
                        }
                        .padding(.horizontal, 9)
                        .frame(height: 25)
                        .background(BilineTheme.canvasBg.opacity(0.75))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(BilineTheme.borderSubtle, lineWidth: 0.7))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .focusEffectDisabled()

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
                                    selectPreferredCloudIntroEngine()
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
                                selectPreferredCloudIntroEngine()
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

            if selectedEngine == .localWhisper && state.discoveredWhisperModels.isEmpty {
                let recModel = WhisperModelOption.catalog[0]
                HStack(spacing: 10) {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 15))
                        .foregroundColor(BilineTheme.warmGold)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(state.downloadingWhisperModelId != nil
                             ? (state.whisperDownloadStatus ?? "正在下载本地 Whisper 模型…")
                             : "尚未下载本地 Whisper 模型（需先下 1 个模型才可离线转写）")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundColor(BilineTheme.paperWhite)
                        if state.downloadingWhisperModelId != nil {
                            ProgressView(value: state.whisperDownloadProgress)
                                .tint(BilineTheme.warmGold)
                        }
                    }
                    Spacer()
                    if state.downloadingWhisperModelId != nil {
                        Button("取消") { state.cancelWhisperModelDownload() }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    } else {
                        Button("一键下载推荐模型 (\(recModel.sizeLabel))") {
                            state.downloadWhisperModel(recModel)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(BilineTheme.warmGoldDim)
                        .controlSize(.small)
                    }
                }
                .padding(10)
                .background(BilineTheme.warmGold.opacity(0.10))
                .overlay(RoundedRectangle(cornerRadius: 9).stroke(BilineTheme.warmGold.opacity(0.45), lineWidth: 0.8))
                .clipShape(RoundedRectangle(cornerRadius: 9))
            }

            if let missingKey {
                HStack(spacing: 8) {
                    Image(systemName: "key.fill").foregroundColor(BilineTheme.red)
                    Text("尚未保存 \(missingKey.displayName) API Key，请先在「设置」中存入钥匙串。")
                        .font(.system(size: 11.5))
                        .foregroundColor(BilineTheme.red)
                    Spacer()
                    Button("打开设置") {
                        dismiss()
                        state.openSettings(tab: .apiAndModels)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            // Calm Hairline Footer Bar (Estimated Duration + Estimated Cost Side-by-Side)
            Divider().opacity(0.6)

            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        HStack(spacing: 4) {
                            Image(systemName: "clock")
                                .font(.system(size: 11.5))
                                .foregroundColor(BilineTheme.teal)
                            Text("预计 \(formatEstimatedDuration(effectiveDurSec, engine: selectedEngine))")
                                .font(.system(size: 13.5, weight: .semibold, design: .monospaced))
                                .foregroundColor(BilineTheme.teal)
                        }
                        Text("·")
                            .foregroundColor(BilineTheme.textMuted)
                        Text(mayRescue
                             ? String(format: "预估 $%.4f（补听另估 $%.4f）", estimate.estimatedCostUSD, rescueEstimate)
                             : (selectedEngine.isCloudAPI ? String(format: "预估 ~$%.4f", estimate.estimatedCostUSD) : "$0.00（本机离线）"))
                            .font(.system(size: 14, weight: .semibold, design: .monospaced))
                            .foregroundColor(selectedEngine.isCloudAPI || mayRescue ? BilineTheme.warmGold : BilineTheme.green)
                    }
                    Text("\(estimate.modelId) · \(estimate.totalChunks) 块 · 词库 \(chosenGlossaryCount) 条" + (selectedEngine.isCloudAPI ? " · 最终扣费以服务商官方账单为准" : " · 单行智能断句"))
                        .font(.system(size: 10.5))
                        .foregroundColor(BilineTheme.textSecondary)
                        .lineLimit(1)
                    Text(state.cues.isEmpty
                         ? "按段复用本地去重缓存，避免重复计费"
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

    private func selectPreferredCloudIntroEngine() {
        // Respect the user's currently chosen cloud engine if its key is configured (never hijack OpenAI -> Gemini when Gemini quota is exhausted).
        if selectedEngine == .openAIWhisper && state.keyStore.hasKey(for: .openAI) {
            if selectedModelId.isEmpty {
                selectedModelId = state.settings.openAIASRModel.isEmpty ? "gpt-transcribe" : state.settings.openAIASRModel
            }
            return
        }
        if selectedEngine == .geminiAPI && state.keyStore.hasKey(for: .gemini) {
            if selectedModelId.isEmpty {
                selectedModelId = state.settings.geminiASRModel.isEmpty ? "gemini-3.8-flash" : state.settings.geminiASRModel
            }
            return
        }
        if state.keyStore.hasKey(for: .gemini) {
            selectedEngine = .geminiAPI
            selectedModelId = state.settings.geminiASRModel.isEmpty ? "gemini-3.8-flash" : state.settings.geminiASRModel
        } else if state.keyStore.hasKey(for: .openAI) {
            selectedEngine = .openAIWhisper
            selectedModelId = state.settings.openAIASRModel.isEmpty ? "gpt-transcribe" : state.settings.openAIASRModel
        }
    }
}
