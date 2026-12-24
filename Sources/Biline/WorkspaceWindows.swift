import AppKit
import SwiftUI
import BilineCore

/// Window identity is intentionally independent of the selected project.
/// Asking to inspect a project twice always creates two distinct scene values.
struct WorkspaceTarget: Codable, Hashable {
    let instance: UUID
    var projectID: UUID?

    init(projectID: UUID? = nil) {
        instance = UUID()
        self.projectID = projectID
    }
}

@MainActor
final class WorkspaceFiles {
    static let shared = WorkspaceFiles()
    private let hosts = NSHashTable<WorkspaceAnchor>.weakObjects()
    private var batches = [[URL]]()
    private var processing = false
    private var opening = [URL: UUID]()
    private let activate: @MainActor (NSWindow) -> Void

    init(activate: @escaping @MainActor (NSWindow) -> Void = { window in
        if window.isMiniaturized { window.deminiaturize(nil) }
        if let group = window.tabGroup { group.selectedWindow = window }
        window.makeKeyAndOrderFront(nil)
    }) {
        self.activate = activate
    }

    func register(_ host: WorkspaceAnchor) {
        hosts.add(host)
        if let id = host.state?.activeProject?.id { opening = opening.filter { $0.value != id } }
        schedule()
    }

    func unregister(_ host: WorkspaceAnchor) { hosts.remove(host) }

    /// Finder may deliver a request before the first SwiftUI view is mounted.
    /// Keep the batch until a workspace can own it, then route it only once.
    func enqueue(_ urls: [URL]) {
        var seen = Set<URL>()
        let files = urls.filter { $0.isFileURL && seen.insert(Self.key($0)).inserted }
        guard !files.isEmpty else { return }
        batches.append(files)
        schedule()
    }

    private static func key(_ url: URL) -> URL {
        url.standardizedFileURL.resolvingSymlinksInPath()
    }

    private var primary: WorkspaceAnchor? {
        let active = hosts.allObjects.filter { $0.window != nil && $0.state != nil }
        let key = NSApp?.keyWindow
        let target = key?.sheetParent ?? (key?.canBecomeMain == true ? key : NSApp?.mainWindow)
        return active.first { $0.window === target } ?? active.first
    }

    private func schedule() {
        guard !processing, !batches.isEmpty, primary != nil else { return }
        processing = true
        Task { @MainActor [weak self] in await self?.drain() }
    }

    private func drain() async {
        defer { processing = false }
        while !batches.isEmpty, let host = primary, let state = host.state {
            let batch = batches.removeFirst()
            let videos = batch.filter { AppState.supportedVideoExtensions.contains($0.pathExtension.lowercased()) }
            let captions = batch.filter { AppState.supportedSubtitleExtensions.contains($0.pathExtension.lowercased()) }
            if videos.isEmpty {
                let fresh = batch.filter { !reuse([$0], preferred: host) }
                guard !fresh.isEmpty else { continue }
                await dispatch(fresh, to: host, state: state)
            } else {
                for video in videos {
                    let paired = captions.first { caption in
                        (videos.count == 1 && captions.count == 1)
                            || caption.deletingPathExtension().lastPathComponent.caseInsensitiveCompare(
                                video.deletingPathExtension().lastPathComponent) == .orderedSame
                    }
                    let inputs = [video] + (paired.map { [$0] } ?? [])
                    if !reuse(inputs, preferred: host) { await dispatch(inputs, to: host, state: state) }
                }
            }
        }
    }

    private func reuse(_ urls: [URL], preferred: WorkspaceAnchor) -> Bool {
        let keys = urls.map(Self.key)
        if let id = keys.first.flatMap({ opening[$0] }), keys.allSatisfy({ opening[$0] == id }) { return true }
        for host in [preferred] + hosts.allObjects where host.window != nil {
            guard let state = host.state, let window = host.window else { continue }
            let known = Set(state.protectedSourceURLs.map(Self.key))
            guard keys.allSatisfy(known.contains) else { continue }
            // Never reload from disk here. The owner can have unsaved edits.
            state.selectedSection = .studio
            host.synchronizeTitle()
            activate(window)
            return true
        }
        return false
    }

    private func dispatch(_ urls: [URL], to host: WorkspaceAnchor, state: AppState) async {
        await state.handleDroppedFileURLs(urls) { [weak self, weak state] id in
            guard let self, let state, let window = host.openProject else { return }
            let project = state.projects.first { $0.id == id }
            for path in [project?.videoPath, project?.sourceSubtitlePath].compactMap({ $0 }) {
                self.opening[Self.key(URL(fileURLWithPath: path))] = id
            }
            window(id)
            // A refused scene request must not permanently block a later retry.
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                self?.opening = self?.opening.filter { $0.value != id } ?? [:]
            }
        }
        host.synchronizeTitle()
    }
}

@MainActor
final class WorkspaceAnchor: NSView {
    weak var state: AppState?
    var openProject: ((UUID) -> Void)?
    private let files: WorkspaceFiles
    private weak var observed: NSWindow?

    init(files: WorkspaceFiles) {
        self.files = files
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        disconnect()
        guard let window else { return }
        observed = window
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(syncAfterActivation(_:)),
                           name: NSWindow.didBecomeMainNotification, object: window)
        center.addObserver(self, selector: #selector(windowClosing(_:)),
                           name: NSWindow.willCloseNotification, object: window)
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didEndSheetNotification] {
            center.addObserver(self, selector: #selector(resetAutomaticFocus(_:)), name: name, object: window)
        }
        refresh()
        settleInitialFocus()
    }

    func refresh() {
        guard observed != nil else { return }
        files.register(self)
        synchronizeTitle()
        // SwiftUI can set the navigation title later in the same run loop.
        DispatchQueue.main.async { [weak self] in self?.synchronizeTitle() }
    }

    // SwiftUI can assign a default key view after constructing a scene or
    // dismissing a sheet. Reset that automatic choice once, never on redraw.
    @objc private func resetAutomaticFocus(_ notification: Notification) { settleInitialFocus() }

    private func settleInitialFocus() {
        DispatchQueue.main.async { [weak self, weak window = observed] in
            guard let window, self?.observed === window else { return }
            Self.suppressNonTextFocusRings(in: window)
            if window.isKeyWindow {
                Self.clearAutomaticFocus(in: window)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self, weak window = observed] in
            guard let window, self?.observed === window else { return }
            Self.suppressNonTextFocusRings(in: window)
            if window.isKeyWindow {
                Self.clearAutomaticFocus(in: window)
            }
        }
    }

    static func suppressNonTextFocusRings(in window: NSWindow) {
        guard let root = window.contentView else { return }
        suppressNonTextFocusRingsRecursive(root)
    }

    private static func suppressNonTextFocusRingsRecursive(_ view: NSView) {
        if let control = view as? NSControl,
           !(control is NSTextField),
           !(control is NSSearchField) {
            if control.focusRingType != .none {
                control.focusRingType = .none
            }
        }
        for sub in view.subviews {
            suppressNonTextFocusRingsRecursive(sub)
        }
    }

    static func clearAutomaticFocus(in window: NSWindow) {
        suppressNonTextFocusRings(in: window)
        guard window.attachedSheet == nil, NSApp?.modalWindow == nil,
              let responder = window.firstResponder, responder !== window,
              !StudioFocus.editing(responder) else { return }
        if let event = NSApp?.currentEvent, event.type == .keyDown, event.keyCode == 48 { return }
        window.makeFirstResponder(nil)
    }

    @objc private func syncAfterActivation(_ notification: Notification) {
        synchronizeTitle()
        settleInitialFocus()
    }
    @objc private func windowClosing(_ notification: Notification) { disconnect() }

    func synchronizeTitle() {
        guard let window = observed, let state else { return }
        let name = state.activeProject?.title ?? ""
        let title = name.isEmpty ? "Biline · 字轨" : "\(name) — Biline · 字轨"
        if window.title != title { window.title = title }
        let tabTitle = name.isEmpty ? title : name
        if window.tab.title != tabTitle { window.tab.title = tabTitle }
    }

    func disconnect() {
        if let observed { NotificationCenter.default.removeObserver(self, name: nil, object: observed) }
        observed = nil
        files.unregister(self)
    }
}

struct WorkspaceBinding: NSViewRepresentable {
    let state: AppState
    let projectID: UUID?
    let title: String
    @Environment(\.openWindow) private var openWindow

    func makeNSView(context: Context) -> WorkspaceAnchor {
        let host = WorkspaceAnchor(files: .shared)
        host.state = state
        host.openProject = { [openWindow] id in openWindow(id: "workspace", value: WorkspaceTarget(projectID: id)) }
        return host
    }

    func updateNSView(_ host: WorkspaceAnchor, context: Context) {
        host.state = state
        host.refresh()
    }

    static func dismantleNSView(_ host: WorkspaceAnchor, coordinator: ()) {
        host.disconnect()
        host.state = nil
        host.openProject = nil
    }
}
