import SwiftUI
import BilineCore

enum DraftProblem: Equatable {
    case newer, deleted, busy, unavailable

    var label: String {
        switch self {
        case .newer: return "另一窗口已保存新内容，本窗不会覆盖。"
        case .deleted: return "原工程已移除，本窗草稿仍可另存。"
        case .busy: return "另一窗口正在处理，修改仍留在本窗。"
        case .unavailable: return "工程库读写失败，本窗草稿尚未保存。"
        }
    }
}

/// Only keep weak references. A normal window close must release its player
/// and observer tokens even while other independent windows remain open.
@MainActor
final class WorkspaceExitGuard {
    static let shared = WorkspaceExitGuard()
    private let windows = NSHashTable<AppState>.weakObjects()

    func register(_ state: AppState) { windows.add(state) }
    func unregister(_ state: AppState) { windows.remove(state) }
    var hasUnresolvedDraft: Bool { windows.allObjects.contains { $0.protectsDraft } }
}

extension AppState {
    var protectsDraft: Bool { saveProblem != nil && hasUnsavedDraft }
}

extension View {
    @ViewBuilder
    func protectingDraft(_ protected: Bool) -> some View {
        if #available(macOS 15.0, *) {
            windowDismissBehavior(protected ? .disabled : .automatic)
        } else {
            interactiveDismissDisabled(protected)
                .background(LegacyCloseGuard(protected: protected))
        }
    }
}

/// On macOS 14 keep SwiftUI's own window delegate in place.
private struct LegacyCloseGuard: NSViewRepresentable {
    let protected: Bool

    final class Host: NSView {
        var protected = false { didSet { updateCloseButton() } }
        private weak var disabledButton: NSButton?

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if window !== newWindow { reset() }
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            updateCloseButton()
        }

        func reset() {
            disabledButton?.isEnabled = true
            disabledButton = nil
        }

        private func updateCloseButton() {
            guard protected else { reset(); return }
            guard let button = window?.standardWindowButton(.closeButton), button.isEnabled else { return }
            button.isEnabled = false
            disabledButton = button
        }
    }

    func makeNSView(context: Context) -> Host { Host() }
    func updateNSView(_ view: Host, context: Context) { view.protected = protected }
    static func dismantleNSView(_ view: Host, coordinator: ()) { view.reset() }
}

struct WorkspaceProtectionBar: View {
    @EnvironmentObject private var state: AppState
    @Environment(\.colorScheme) private var scheme
    @State private var copyName = ""
    @State private var nameCopy = false
    @State private var confirmReload = false
    @State private var confirmClose = false
    #if BILINE_OFFLINE_TESTS
    @State private var showTrial = false
    #endif

    var body: some View {
        VStack(spacing: 0) {
            if state.isTemporarySession {
                HStack(spacing: 9) {
                    Image(systemName: "externaldrive.badge.exclamationmark")
                    #if BILINE_OFFLINE_TESTS
                    Text("离线验收 · 临时会话").fontWeight(.semibold)
                    #else
                    Text(state.store.recoveredFromOpenFailure ? "工程库未能打开 · 临时会话" : "临时会话")
                        .fontWeight(.semibold)
                    #endif
                    Text("工程和词库仅本次有效，退出前请导出。")
                    Spacer()
                    #if BILINE_OFFLINE_TESTS
                    Button("片头试听") { Task { await state.rehearseOpening() } }
                        .disabled(state.activeProject?.videoPath == nil || state.isBusy)
                    Button("预算演练") { showTrial = true }
                        .sheet(isPresented: $showTrial) { TemporaryBudgetView() }
                    #endif
                    Button("导出字幕") { state.exportWindowCaptions() }
                        .disabled(state.cues.isEmpty)
                }
                .padding(.horizontal, 16).padding(.vertical, 5)
                .background(state.showCinemaPreview || scheme == .dark
                            ? Color(hex: "#392C1C") : Color(hex: "#F3EADD"))
            }
            if state.selectedSection == .studio, state.activeProject?.videoPath != nil,
               let issue = state.inspectionError ?? state.inspection?.videoIssue ?? state.inspection?.audioIssue {
                HStack(spacing:10) {
                    Image(systemName:"exclamationmark.triangle")
                    Text(issue).fixedSize(horizontal:false, vertical:true)
                    Spacer()
                    Button("重新预检") { state.inspectSource() }
                    Button("仅导出字幕") { state.exportWindowCaptions() }.disabled(state.cues.isEmpty)
                }
                .padding(.horizontal,16).padding(.vertical,7)
                .background(BilineTheme.warmGold.opacity(0.12))
            }
            if let problem = state.saveProblem {
                HStack(spacing: 10) {
                    Image(systemName: "doc.on.doc")
                    Text(problem.label)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("另存为新工程") {
                        copyName = (state.activeProject?.title ?? "字幕工程") + " · 本窗副本"
                        nameCopy = true
                    }
                    .disabled(state.isBusy)
                    if problem != .deleted {
                        Button("重载最新内容") {
                            if state.hasUnsavedDraft { confirmReload = true }
                            else { state.reloadAfterConflict() }
                        }
                        .disabled(state.isBusy)
                    }
                    Button("导出本窗字幕") { state.exportWindowCaptions() }
                        .disabled(state.cues.isEmpty)
                    if state.protectsDraft {
                        Button("放弃并关窗…") { confirmClose = true }
                            .disabled(state.isBusy)
                            .confirmationDialog("放弃本窗未保存的修改并关闭？", isPresented: $confirmClose,
                                                titleVisibility: .visible) {
                                Button("放弃并关闭", role: .destructive) {
                                    guard state.protectsDraft, !state.isBusy else { return }
                                    state.workspaceHost?.window?.close()
                                }
                                .accessibilityLabel("放弃并关闭本窗")
                                Button("保留本窗草稿", role: .cancel) {}
                            } message: {
                                Text("无法撤销，不影响其他窗口保存的工程。")
                            }
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 8)
                .background(BilineTheme.red.opacity(0.12))
            }
        }
        .font(.system(size: 12))
        .foregroundStyle(state.showCinemaPreview || scheme == .dark
                         ? Color(hex: "#FFF4DA") : Color(hex: "#302316"))
        .buttonStyle(.bordered)
        .controlSize(.small)
        .focusEffectDisabled()
        .environment(\.colorScheme, state.showCinemaPreview ? .dark : scheme)
        .background(state.showCinemaPreview ? BilineTheme.cinemaHUD : BilineTheme.panelBg)
        .alert("另存本窗草稿", isPresented: $nameCopy) {
            TextField("新工程名称", text: $copyName)
            Button("取消", role: .cancel) {}
            Button("另存") { state.saveDraftAsCopy(title: copyName) }
                .disabled(copyName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } message: {
            Text(state.isTemporarySession
                 ? "副本仅本次有效，退出前请导出字幕。"
                 : "保留字幕、样式和术语，共用原片，不复制视频、账单或任务。")
        }
        .confirmationDialog("放弃本窗未保存的修改？", isPresented: $confirmReload, titleVisibility: .visible) {
            Button("放弃并重载", role: .destructive) {
                state.reloadAfterConflict(discardLocalEdits: true)
            }
            .accessibilityLabel("放弃本窗修改并重载")
            Button("保留本窗草稿", role: .cancel) {}
        } message: {
            Text("成功读取后才替换本窗草稿，需保留请先另存。")
        }
    }
}
