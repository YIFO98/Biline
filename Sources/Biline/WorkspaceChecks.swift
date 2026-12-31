import BilineCore
import Foundation

/// A window can request the same local analysis from the issue strip, the sheet
/// and the rescue operation. A path alone cannot identify a replaced source.
@MainActor
final class WorkspaceAudioProfile {
    typealias Samples = (bins: [AcousticGapBin], durationMs: Int)
    private var task: Task<Samples?, Never>?
    private(set) var stamp: MediaStamp?
    private(set) var samples: Samples?
    private var generation = UUID()

    deinit { task?.cancel() }

    func reset() {
        task?.cancel()
        task = nil
        stamp = nil
        samples = nil
        generation = UUID()
    }

    func load(_ url: URL, force: Bool = false) async -> Samples? {
        guard let identity = try? MediaStamp(url) else { reset(); return nil }
        if force || stamp != identity { reset() }
        if let samples { return samples }
        if task == nil {
            stamp = identity
            task = Task.detached(priority: .utility) {
                let value = await TimelineGapDetector.extractAcousticProfile(from: url, binMs: 50)
                guard !Task.isCancelled, !value.bins.isEmpty, (try? MediaStamp(url)) == identity else { return nil }
                return value
            }
        }
        let ticket = generation
        let value = await task?.value
        guard ticket == generation else { return nil }
        samples = value
        task = nil
        return value
    }
}

struct WorkspaceCheckID: Equatable {
    let project: UUID?
    let revision: Double?
    let media: String?
    let busy: Bool
}

extension AppState {
    func stopWorkspaceChecks() {
        gapScanID = UUID()
        audioProfile.reset()
        isScanningGaps = false
        completedWorkspaceCheck = nil
    }

    var workspaceCheckID: WorkspaceCheckID {
        .init(project: activeProject?.id, revision: cueRevision, media: activeProject?.videoPath, busy: isBusy)
    }

    var smartMergeProposalCount: Int {
        smartMergeProposals.lazy.filter { $0.tier != .competingAlternative && !$0.overflowsSafeWidth }.count
    }

    /// Invoked only by the visible editor. No network, key store or paid task is involved.
    func reviewWorkspaceIfNeeded() async {
        guard let project = activeProject, !isBusy, !cues.isEmpty else { return }
        let ticket = workspaceCheckID
        do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
        guard !Task.isCancelled, ticket == workspaceCheckID else { return }
        let rows = cues
        let work = Task.detached(priority: .utility) {
            SmartCueMerger.recommendMerges(cues: rows, preset: project.customStyle,
                                           videoWidth: project.width, videoHeight: project.height)
        }
        let proposals = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        guard !Task.isCancelled, ticket == workspaceCheckID else { return }
        if !showSmartMergeSheet { smartMergeProposals = proposals }
        if project.videoPath != nil, !showGapRescueSheet {
            await scanTimelineSpeechGaps()
        }
        if !Task.isCancelled, ticket == workspaceCheckID { completedWorkspaceCheck = ticket }
    }

    func scanTimelineSpeechGaps(forceRescanAudio: Bool = false) async {
        let ticket = UUID()
        gapScanID = ticket
        defer { if gapScanID == ticket { isScanningGaps = false } }
        guard let project = activeProject, let path = project.videoPath else {
            suspectedGaps = []
            return
        }
        isScanningGaps = true
        let source = URL(fileURLWithPath: path)
        let profile = await audioProfile.load(source, force: forceRescanAudio)
        guard !Task.isCancelled, gapScanID == ticket, activeProject?.id == project.id,
              activeProject?.videoPath == path else { return }
        guard let profile else {
            suspectedGaps = []
            return
        }
        let revision = cueRevision
        let rows = cues
        let duration = max(profile.durationMs, mediaDurationMs)
        let gaps = await Task.detached(priority: .utility) {
            TimelineGapDetector.detectGaps(cues: rows, profileBins: profile.bins, binMs: 50, totalDurationMs: duration)
        }.value
        guard !Task.isCancelled, gapScanID == ticket, activeProject?.id == project.id,
              activeProject?.videoPath == path, revision == cueRevision else { return }
        suspectedGaps = gaps
    }
}
