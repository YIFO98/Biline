import AVFoundation
import BilineCore
import SwiftUI

/// Only the AVAudioPlayer clock, not a button tap, enables confirmation.
@MainActor
final class IntroAudition: ObservableObject {
    @Published private(set) var offer: IntroOffer?
    @Published private(set) var playing = false
    @Published private(set) var heard = false
    @Published private(set) var isMuted = true
    var isHostAttached = false
    private var volume: Float = 1
    var playbackVolume: Float? { player?.volume }

    func setMuted(_ mute: Bool) {
        isMuted = mute
        player?.volume = mute ? 0 : volume
    }
    @Published private(set) var fraction: Double = 0
    @Published private(set) var issue: String?
    private var continuation: CheckedContinuation<IntroDecision, Never>?
    private var player: AVAudioPlayer?
    private var clock: Task<Void,Never>?

    func ask(_ proposal: IntroOffer, muted: Bool = true, volume: Float = 1) async -> IntroDecision {
        guard continuation == nil, !Task.isCancelled else { return .skip }
        let id = proposal.id
        return await withTaskCancellationHandler {
            await withCheckedContinuation { next in
                guard !Task.isCancelled else { next.resume(returning:.skip); return }
                continuation = next
                let level = volume.isFinite ? min(1, max(0,volume)) : 0
                isMuted = muted || level <= 0.005
                self.volume = level <= 0.005 ? 0.85 : level
                heard = false
                playing = false
                fraction = 0
                issue = nil
                offer = proposal
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.end(id, approve:false) }
        }
    }

    func playOrPause(_ id: UUID) {
        guard let offer, offer.id == id else { return }
        if playing {
            player?.pause()
            clock?.cancel()
            playing = false
            return
        }
        do {
            let audio = try player ?? AVAudioPlayer(data:offer.audio)
            guard audio.duration.isFinite, audio.duration > 0 else { throw CocoaError(.fileReadCorruptFile) }
            // Apply the per-window mute state before the first sample can play.
            audio.volume = isMuted ? 0 : volume
            player = audio
            if fraction >= 1 { audio.currentTime = 0; fraction = 0 }
            guard audio.play() else { throw CocoaError(.fileReadUnknown) }
            playing = true
            issue = nil
            clock?.cancel()
            clock = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds:80_000_000)
                    guard !Task.isCancelled, let self, self.offer?.id == id, let audio = self.player else { break }
                    self.observe(id, position:audio.currentTime, duration:audio.duration)
                    if !audio.isPlaying {
                        self.playing = false
                        if self.heard { self.fraction = 1 }
                        break
                    }
                }
            }
        } catch {
            issue = "本机无法试听，未上传，可重试或跳过。"
            heard = false
            playing = false
        }
    }

    func observe(_ id: UUID, position: Double, duration: Double) {
        guard id == offer?.id, duration.isFinite, duration > 0, position.isFinite, position > 0 else { return }
        heard = true
        fraction = min(1, position / duration)
    }

    func end(_ id: UUID, approve: Bool) {
        guard let offer, offer.id == id, !approve || heard else { return }
        let next = continuation
        continuation = nil
        clock?.cancel()
        clock = nil
        player?.stop()
        player = nil
        playing = false
        self.offer = nil
        next?.resume(returning:approve ? .approve(id) : .skip)
    }

    func skipPending() {
        if let id = offer?.id { end(id,approve:false) }
    }
}

struct IntroAuditionHost: View {
    @ObservedObject var audition: IntroAudition
    var body: some View {
        Color.clear
            .onAppear { audition.isHostAttached = true }
            .sheet(item:Binding(get: { audition.offer }, set: { _ in })) { proposal in
                IntroAuditionSheet(audition:audition, proposal:proposal)
                    .onDisappear { audition.end(proposal.id,approve:false) }
            }
            .onDisappear {
                audition.isHostAttached = false
                audition.skipPending()
            }
    }
}

struct IntroAuditionSheet: View {
    @ObservedObject var audition: IntroAudition
    let proposal: IntroOffer

    private var action: String {
        #if BILINE_OFFLINE_TESTS
        return "确认演练"
        #else
        return proposal.cached ? "确认使用缓存" : "确认发送到 \(proposal.provider.displayName)"
        #endif
    }

    var body: some View {
        VStack(alignment:.leading,spacing:15) {
            Text("片头试听").font(.title2.weight(.semibold))
            Text("听到对白再确认，跳过就不发送这段音频。")
                .foregroundStyle(.secondary)
            VStack(alignment:.leading,spacing:12) {
                HStack {
                    Button { audition.playOrPause(proposal.id) } label: {
                        Label(audition.playing ? "暂停" : (audition.heard ? "继续 / 重听" : "本机试听"),
                              systemImage:audition.playing ? "pause.fill" : "play.fill")
                    }
                    Toggle("试听静音", isOn: Binding(get: { audition.isMuted }, set: { audition.setMuted($0) }))
                        .toggleStyle(.switch).controlSize(.small)
                        .help("仅影响本次试听，不改系统音量")
                    Spacer()
                    Text("\(PacificTime.formatTimecode(ms:proposal.startMs)) – \(PacificTime.formatTimecode(ms:proposal.endMs))")
                        .monospacedDigit()
                }
                GeometryReader { area in
                    ZStack(alignment:.leading) {
                        Capsule().fill(Color.secondary.opacity(0.2))
                        Capsule().fill(BilineTheme.warmGold).frame(width:area.size.width * audition.fraction)
                    }
                }
                .frame(height:5)
                .accessibilityLabel("试听进度")
                .accessibilityValue("\(Int(audition.fraction*100))%")
                Text(proposal.enhanced ? "试听的是本机增强后的音频。" : "点「本机试听」播放。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(14).background(.quaternary,in:RoundedRectangle(cornerRadius:10))
            HStack {
                Text("\(proposal.provider.displayName) · \(proposal.model)").fontWeight(.medium)
                Spacer()
                Text(proposal.cached ? "复用缓存 · $0" : String(format:"预计 $%.5f", proposal.estimateUSD))
                    .monospacedDigit()
            }
            #if BILINE_OFFLINE_TESTS
            Text("离线演练不发音频，不扣费。")
            #else
            if proposal.cached {
                Text("复用已存结果，无需再次发送。")
            } else {
                Text("仅本次发送至 \(proposal.endpointHost)。")
                Text("发送本段音频" + (proposal.includesTitle ? "、片名" : "") +
                     (proposal.glossaryTerms > 0 ? "及最多 \(proposal.glossaryTerms) 条术语提示。" : "。"))
            }
            #endif
            if let issue = audition.issue { Text(issue).foregroundStyle(.red) }
            HStack {
                Button("跳过") { audition.end(proposal.id, approve:false) }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                if !audition.heard { Text("试听后才能确认").font(.caption).foregroundStyle(.secondary) }
                Button(action) { audition.end(proposal.id,approve:true) }
                    .buttonStyle(.borderedProminent)
                    #if BILINE_OFFLINE_TESTS
                    .accessibilityLabel("确认演练 · 不发送")
                    #endif
                    .disabled(!audition.heard || audition.offer?.id != proposal.id)
            }
        }
        .padding(22).frame(width:535)
    }
}

#if BILINE_OFFLINE_TESTS
extension AppState {
    func rehearseOpening() async {
        guard let project = activeProject, let path = project.videoPath, !isBusy else {
            showToast("先导入一段带声音的本机测试片。")
            return
        }
        player.pause()
        do {
            let end = min(max(1,mediaDurationMs),45_000,cues.first(where: { $0.startMs > 0 })?.startMs ?? 8_000)
            let dir = workRoot.appendingPathComponent(UUID().uuidString)
            let result = try await TranscriptionService.extractCompressedAudioChunks(
                from:URL(fileURLWithPath:path),chunkSeconds:60,timeRangeMs:(0,end),outputDir:dir
            )
            guard let part = result.chunks.first, activeProject?.id == project.id else { return }
            let local = try Data(contentsOf:part.url)
            let cost = TranscriptionService.estimateCost(durationSeconds:part.durationSeconds,engine:.geminiAPI,settings:settings)
            let review = IntroOffer(audio:local,startMs:0,endMs:Int(part.durationSeconds*1000),provider:.gemini,
                                    model:cost.modelId,endpointHost:"离线模拟",estimateUSD:cost.estimatedCostUSD,
                                    cached:false,enhanced:false,glossaryTerms:0,includesTitle:false)
            let choice = await introAudition.ask(review, muted: isMuted, volume: volume)
            showToast(choice == .skip ? "已跳过，未发送" : "已确认试听，未发送、未扣费")
        } catch { showToast("无法准备试听，请检查音轨。") }
    }
}
#endif
