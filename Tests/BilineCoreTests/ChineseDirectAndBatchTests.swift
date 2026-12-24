import XCTest
import Foundation
import BilineCore

final class ChineseDirectAndBatchTests: XCTestCase {

    func testTraditionalToSimplifiedAndCJKPunctuationTidying() {
        let converted = SimplifiedChineseConverter.toSimplified("這是一個繁體字幕燒錄測試,真的很好用!")
        XCTAssertEqual(converted, "这是一个繁体字幕烧录测试，真的很好用！")

        let spaced = SimplifiedChineseConverter.toSimplified("今 天 用 AI 工具 剪 片")
        XCTAssertEqual(spaced, "今天用 AI 工具剪片")
    }

    func testPredominantlyChineseDetectionDoesNotMisclassifyJapaneseOrEnglish() {
        let chineseCues = [
            SubtitleCue(index: 1, startMs: 0, endMs: 2000, sourceText: "今天带大家看一个超好用的 Seedance 运镜技巧"),
            SubtitleCue(index: 2, startMs: 2100, endMs: 4200, sourceText: "直接一键出片，完全不用手动对轴"),
        ]
        XCTAssertTrue(SimplifiedChineseConverter.isPredominantlyChinese(chineseCues))

        let japaneseAnimeCues = [
            SubtitleCue(index: 1, startMs: 0, endMs: 2000, sourceText: "お姉ちゃん、わしらはいい人なんだ"),
            SubtitleCue(index: 2, startMs: 2100, endMs: 4200, sourceText: "本当にお願いします"),
        ]
        XCTAssertFalse(SimplifiedChineseConverter.isPredominantlyChinese(japaneseAnimeCues))

        let englishCues = [
            SubtitleCue(index: 1, startMs: 0, endMs: 2000, sourceText: "Lock blocking in Seedance before pushing in."),
        ]
        XCTAssertFalse(SimplifiedChineseConverter.isPredominantlyChinese(englishCues))
    }

    func testPrepareCuesForChineseDirectAndSingleTrackStyle() {
        let raw = [
            SubtitleCue(index: 1, startMs: 500, endMs: 2500, sourceText: "這段抖音口播直接出簡體字幕"),
        ]
        let prepared = SimplifiedChineseConverter.prepareCuesForChineseDirect(raw, convertTraditionalToSimplified: true)
        XCTAssertEqual(prepared.convertedCount, 1)
        XCTAssertEqual(prepared.cues[0].sourceText, "这段抖音口播直接出简体字幕")
        XCTAssertEqual(prepared.cues[0].targetText, "这段抖音口播直接出简体字幕")

        let vertStyle = SimplifiedChineseConverter.singleTrackChineseStyle(from: .warmAmberDefault, isVertical: true)
        XCTAssertTrue(vertStyle.chineseTop.enabled)
        XCTAssertFalse(vertStyle.originalBottom.enabled)
        XCTAssertTrue(vertStyle.isVerticalSafeZone)
        XCTAssertGreaterThanOrEqual(vertStyle.bottomMarginAt1080p, 260)
    }

    func testPlainTextTranscriptExport() {
        let cues = [
            SubtitleCue(index: 1, startMs: 2000, endMs: 4500, sourceText: "Hello", targetText: "第一句中文"),
            SubtitleCue(index: 2, startMs: 65000, endMs: 68000, sourceText: "World", targetText: "第二句中文"),
        ]
        let plain = SubtitleCodec.exportPlainTextTranscript(cues: cues, mode: .chineseOnly, includeTimestamps: false)
        XCTAssertEqual(plain, "第一句中文\n第二句中文\n")

        let timed = SubtitleCodec.exportPlainTextTranscript(cues: cues, mode: .chineseOnly, includeTimestamps: true)
        XCTAssertEqual(timed, "[00:02] 第一句中文\n[01:05] 第二句中文\n")
    }

    func testRecommendedChineseASREngineFollowsKeyAndLocalPriority() {
        XCTAssertEqual(
            SimplifiedChineseConverter.recommendedChineseASREngine(hasGeminiKey: true, hasLocalWhisperReady: true, hasOpenAIKey: true),
            .geminiAPI
        )
        XCTAssertEqual(
            SimplifiedChineseConverter.recommendedChineseASREngine(hasGeminiKey: false, hasLocalWhisperReady: true, hasOpenAIKey: true),
            .localWhisper
        )
        XCTAssertEqual(
            SimplifiedChineseConverter.recommendedChineseASREngine(hasGeminiKey: false, hasLocalWhisperReady: false, hasOpenAIKey: true),
            .openAIWhisper
        )
        XCTAssertEqual(
            SimplifiedChineseConverter.recommendedChineseASREngine(hasGeminiKey: false, hasLocalWhisperReady: false, hasOpenAIKey: false),
            .localWhisper
        )
    }

    func testWhisperModelCatalogAndOfflineBlock() async {
        XCTAssertEqual(WhisperModelOption.catalog.count, 4)
        XCTAssertTrue(WhisperModelOption.catalog.allSatisfy { $0.downloadURL.scheme == "https" && $0.expectedMinBytes > 100_000_000 })
        #if BILINE_OFFLINE_TESTS
        do {
            _ = try await WhisperModelManager.downloadModel(WhisperModelOption.catalog[0]) { _, _, _ in }
            XCTFail("Offline test build must block model downloads")
        } catch let err as WhisperModelError {
            if case .offlineBuildBlocked = err {
                // expected
            } else {
                XCTFail("Unexpected WhisperModelError: \(err)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        #endif
    }

    func testAsyncConcurrencyLimiterEnforcesCapAndCancellation() async throws {
        let limiter = AsyncConcurrencyLimiter(limit: 2)
        actor Tracker {
            var current = 0
            var peak = 0
            func enter() { current += 1; peak = max(peak, current) }
            func leave() { current -= 1 }
        }
        let tracker = Tracker()

        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<6 {
                group.addTask {
                    try await limiter.withPermit {
                        await tracker.enter()
                        try await Task.sleep(nanoseconds: 25_000_000)
                        await tracker.leave()
                    }
                }
            }
            try await group.waitForAll()
        }
        let peak = await tracker.peak
        XCTAssertLessThanOrEqual(peak, 2)
        XCTAssertGreaterThanOrEqual(peak, 1)

        // Cancel a waiter cleanly without wedging the limiter
        let serial = AsyncConcurrencyLimiter(limit: 1)
        try await serial.acquire()
        let waiter = Task {
            try await serial.withPermit { 42 }
        }
        try await Task.sleep(nanoseconds: 15_000_000)
        waiter.cancel()
        do {
            _ = try await waiter.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // expected
        }
        await serial.release()
        let nextResult = try await serial.withPermit { 99 }
        XCTAssertEqual(nextResult, 99)
    }

    func testBatchCostSummarySkipsTranslationCostInChineseDirectMode() {
        let items = [
            BatchQueueItem(projectId: UUID(), title: "a.mp4", videoPath: "/tmp/a.mp4", durationSeconds: 180),
            BatchQueueItem(projectId: UUID(), title: "b.mp4", videoPath: "/tmp/b.mp4", durationSeconds: 180),
        ]
        var recipe = BatchWorkflowRecipe(flowMode: .chineseDirect, deliveryMode: .subtitlesOnly, asrEngine: .localWhisper)
        let freeLocal = BatchCostSummary.estimate(items: items, recipe: recipe, settings: AppSettings())
        XCTAssertEqual(freeLocal.itemCount, 2)
        XCTAssertEqual(freeLocal.estimatedASRCostUSD, 0, accuracy: 0.00001)
        XCTAssertEqual(freeLocal.estimatedTranslationCostUSD, 0, accuracy: 0.00001)

        recipe.flowMode = .bilingualFull
        let bilingual = BatchCostSummary.estimate(items: items, recipe: recipe, settings: AppSettings())
        XCTAssertGreaterThan(bilingual.estimatedTranslationCostUSD, 0)
    }

    func testChineseSegmentationNeverSplitsWordsOrClauses() {
        let preset = SubtitleStylePreset.verticalShortsPreset // maxChineseCharsPerLine = 14

        func makeTimedWords(_ text: String, startMs: Int = 0, stepMs: Int = 140) -> [WordTiming] {
            let tokens = ForcedAligner.tokenizeForAlignment(text)
            return tokens.enumerated().map { idx, tok in
                WordTiming(word: tok, startMs: startMs + idx * stepMs, endMs: startMs + (idx + 1) * stepMs - 10)
            }
        }

        // 1. Real Dou+ clip #1: MUST NEVER split "老板" into "老" | "板"
        let bossText = "为什么生意做得好的老板都舍得花钱找优质投手？"
        let bossWords = makeTimedWords(bossText)
        let bossCues = SegmentationAndQC.segmentWordsIntoCues(
            words: bossWords,
            maxSourceChars: preset.maxSourceCharsPerLine,
            maxChineseChars: preset.maxChineseCharsPerLine
        )
        XCTAssertEqual(bossCues.count, 2, "Expected clean 2-line split: \(bossCues.map(\.sourceText))")
        XCTAssertTrue(bossCues.contains { $0.sourceText.contains("老板") }, "Must keep 老板 intact: \(bossCues.map(\.sourceText))")
        XCTAssertFalse(bossCues.first!.sourceText.hasSuffix("老"), "Must never leave dangling 老: \(bossCues.map(\.sourceText))")
        XCTAssertFalse(bossCues.last!.sourceText.hasPrefix("板"), "Must never start next line with 板: \(bossCues.map(\.sourceText))")
        for c in bossCues {
            XCTAssertLessThanOrEqual(c.sourceText.count, preset.maxChineseCharsPerLine, "Line exceeded vertical limit: \(c.sourceText)")
        }

        // Also test direct `splitAllOverlongCues` without word timings
        let bossCueNoWords = SubtitleCue(index: 1, startMs: 40, endMs: 2_980, sourceText: bossText, targetText: bossText)
        let splitNoWords = SegmentationAndQC.splitAllOverlongCues([bossCueNoWords], preset: preset)
        XCTAssertTrue(splitNoWords.contains { $0.sourceText.contains("老板") }, "splitAllOverlongCues must keep 老板 intact: \(splitNoWords.map(\.sourceText))")

        // 2. Real Dou+ clip #3: MUST break cleanly at comma so "新号不投抖加" stays intact in one cue!
        let douPlusText = "别开玩笑了，新号不投抖加根本打不上标签，"
        let douPlusCues = SegmentationAndQC.segmentWordsIntoCues(
            words: makeTimedWords(douPlusText),
            maxSourceChars: preset.maxSourceCharsPerLine,
            maxChineseChars: preset.maxChineseCharsPerLine
        )
        XCTAssertEqual(douPlusCues.map(\.sourceText), ["别开玩笑了，", "新号不投抖加根本打不上标签，"])

        // 3. Real Dou+ clip #3: MUST break cleanly at commas and never split "耐心" or "感兴趣的人"
        let patienceText = "既浪费作品又浪费自己的耐心，内容再好也找不到感兴趣的人，涨粉还很慢。"
        let patienceCues = SegmentationAndQC.segmentWordsIntoCues(
            words: makeTimedWords(patienceText),
            maxSourceChars: preset.maxSourceCharsPerLine,
            maxChineseChars: preset.maxChineseCharsPerLine
        )
        XCTAssertTrue(patienceCues.contains { $0.sourceText.contains("耐心") }, "Must keep 耐心 intact: \(patienceCues.map(\.sourceText))")
        XCTAssertTrue(patienceCues.contains { $0.sourceText.contains("感兴趣的人") }, "Must keep 感兴趣的人 intact: \(patienceCues.map(\.sourceText))")
        XCTAssertFalse(patienceCues.contains { $0.sourceText.hasPrefix("心") || $0.sourceText.hasPrefix("人") })

        // 4. Real Dou+ clip #1: MUST keep "半小时" and "8%" intact
        let halfHourText = "时机一：作品发布后半小时，点赞播放比在8%果断投，"
        let halfHourCues = SegmentationAndQC.segmentWordsIntoCues(
            words: makeTimedWords(halfHourText),
            maxSourceChars: preset.maxSourceCharsPerLine,
            maxChineseChars: preset.maxChineseCharsPerLine
        )
        XCTAssertTrue(halfHourCues.contains { $0.sourceText.contains("半小时") }, "Must keep 半小时 intact: \(halfHourCues.map(\.sourceText))")
        XCTAssertTrue(halfHourCues.contains { $0.sourceText.contains("8%") }, "Must keep 8% intact: \(halfHourCues.map(\.sourceText))")

        // 5. Real Dou+ clip #4: MUST NOT split "够了" or "投了"
        let enoughText = "我跟你讲，二百就够了，三天就打上标签。"
        let enoughCues = SegmentationAndQC.segmentWordsIntoCues(
            words: makeTimedWords(enoughText),
            maxSourceChars: preset.maxSourceCharsPerLine,
            maxChineseChars: preset.maxChineseCharsPerLine
        )
        XCTAssertFalse(enoughCues.contains { $0.sourceText.hasPrefix("了") }, "Must never start cue with 了: \(enoughCues.map(\.sourceText))")
    }

    func testChineseChunk0PromptIncludesTitleAndPrioritizesLargeGlossary() {
        // Simulate a 190-entry glossary where "DOU+ -> 抖加" sits near the end (past the old .prefix(28) cutoff!)
        var largeGlossary: [GlossaryEntry] = (1...185).map { idx in
            GlossaryEntry(sourceTerm: "GenericTool\(idx)", targetTerm: "通用工具\(idx)")
        }
        largeGlossary.append(GlossaryEntry(sourceTerm: "DOU+", targetTerm: "抖加", notes: "抖音流量助推工具"))
        largeGlossary.append(GlossaryEntry(sourceTerm: "抖加", targetTerm: "抖加"))

        let title = "到现在还有人不知道什么时机投DOU+？今天1分钟看准DOU+的投放时机 #我要上热门展开"

        // Opening chunk (Chunk #0) for short <60s Chinese videos MUST include Simplified Chinese instruction, title, and prioritized "抖加" / "DOU+"
        let gptPrompt = TranscriptionService.buildWhisperPromptHint(
            videoTitle: title,
            glossary: largeGlossary,
            language: "zh",
            modelId: "gpt-transcribe",
            isOpeningChunk: true
        )
        XCTAssertTrue(gptPrompt.contains("简体中文"), "Expected Simplified Chinese instruction: \(gptPrompt)")
        XCTAssertTrue(gptPrompt.contains("抖加"), "Chunk #0 prompt must include 抖加 even from 190-term glossary: \(gptPrompt)")
        XCTAssertTrue(gptPrompt.contains("DOU+"), "Chunk #0 prompt must include DOU+: \(gptPrompt)")

        let whisperPrompt = TranscriptionService.buildWhisperPromptHint(
            videoTitle: title,
            glossary: largeGlossary,
            language: "zh",
            modelId: "whisper-1",
            isOpeningChunk: true
        )
        XCTAssertTrue(whisperPrompt.contains("抖加"), "whisper-1 Chinese prompt must include 抖加: \(whisperPrompt)")
        XCTAssertTrue(whisperPrompt.contains("DOU+"), "whisper-1 Chinese prompt must include DOU+: \(whisperPrompt)")

        // Regression check: auto-language opening chunk for classic whisper-1 must still remain empty to protect Japanese cold opens
        let autoOpening = TranscriptionService.buildWhisperPromptHint(
            videoTitle: "English Video Title",
            glossary: largeGlossary,
            language: "auto",
            modelId: "whisper-1",
            isOpeningChunk: true
        )
        XCTAssertEqual(autoOpening, "")
    }

    func testTraditionalWhisperAnchorsAlignWithSimplifiedChineseTranscript() {
        let simplifiedTranscript = "别开玩笑了，新号不投抖加根本打不上标签"
        // Whisper-cli often emits Traditional characters (別開/號/標籤) on Mandarin audio
        let traditionalChars = ["別", "開", "玩", "笑", "了", "新", "號", "不", "投", "抖", "加", "根", "本", "打", "不", "上", "標", "籤"]
        let anchors: [WordTiming] = traditionalChars.enumerated().map { idx, ch in
            WordTiming(word: ch, startMs: 1_000 + idx * 180, endMs: 1_000 + idx * 180 + 150)
        }

        let aligned = ForcedAligner.alignTokensToAnchors(
            transcriptText: simplifiedTranscript,
            anchorWords: anchors,
            chunkDurationMs: 6_000
        )
        XCTAssertEqual(aligned.count, 18)
        // Verify Traditional-to-Simplified matched tokens lock to exact anchor timestamps
        XCTAssertEqual(aligned[1].word, "开")
        XCTAssertEqual(aligned[1].startMs, 1_180)
        XCTAssertEqual(aligned[6].word, "号")
        XCTAssertEqual(aligned[6].startMs, 2_080)
        XCTAssertEqual(aligned[16].word, "标")
        XCTAssertEqual(aligned[16].startMs, 3_880)
        XCTAssertEqual(aligned[17].word, "签")
        XCTAssertEqual(aligned[17].startMs, 4_060)
    }

    func testReplaceOriginalMovingToTrashSafetyAndRename() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("BilineSafeReplace-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.trashItem(at: tempDir, resultingItemURL: nil) }

        let origURL = tempDir.appendingPathComponent("douyin_clip.mp4")
        let emptyBurnedURL = tempDir.appendingPathComponent("douyin_clip_硬字幕.mp4")
        try Data(repeating: 0x11, count: 2048).write(to: origURL)
        try Data().write(to: emptyBurnedURL) // 0-byte invalid output

        // 1. Safety guard: must reject empty/corrupt burned file and keep original intact
        XCTAssertThrowsError(try SubtitleBurner.replaceOriginalMovingToTrash(originalURL: origURL, burnedURL: emptyBurnedURL))
        XCTAssertTrue(fm.fileExists(atPath: origURL.path), "Original must never be touched if burned file is empty")

        // 2. Valid burned output (>= 1 KB): safely moves original to Trash and renames burned output to original filename
        let burnedPayload = Data(repeating: 0x22, count: 4096)
        try burnedPayload.write(to: emptyBurnedURL)
        let delivered = try SubtitleBurner.replaceOriginalMovingToTrash(originalURL: origURL, burnedURL: emptyBurnedURL)
        XCTAssertEqual(delivered.standardizedFileURL, origURL.standardizedFileURL)
        XCTAssertFalse(fm.fileExists(atPath: emptyBurnedURL.path), "Temp _硬字幕 file should be renamed to original filename")
        XCTAssertEqual(try Data(contentsOf: delivered), burnedPayload)
    }

    func testBroadcastSubtitlePunctuationFormattingAcrossChineseEnglishAndExports() {
        // 1. Minimal clean: strip trailing periods/commas & turn internal commas into spaces; preserve ?! and numbers/abbrevs
        XCTAssertEqual(
            SubtitleCodec.formatDisplayText("别开玩笑了，新号不投抖加根本打不上标签。", punctuation: .minimalClean),
            "别开玩笑了 新号不投抖加根本打不上标签"
        )
        XCTAssertEqual(
            SubtitleCodec.formatDisplayText("为什么生意做得好的老板都舍得花钱？", punctuation: .minimalClean),
            "为什么生意做得好的老板都舍得花钱？"
        )
        XCTAssertEqual(
            SubtitleCodec.formatDisplayText("点赞播放比在8%，用了DOU+和4.5版本。", punctuation: .minimalClean),
            "点赞播放比在8% 用了DOU+和4.5版本"
        )
        XCTAssertEqual(
            SubtitleCodec.formatDisplayText("Wait, don't shoot in 4.5K, it costs $1,000.", punctuation: .minimalClean),
            "Wait don't shoot in 4.5K it costs $1,000"
        )
        XCTAssertEqual(
            SubtitleCodec.formatDisplayText("He moved to the U.S.", punctuation: .minimalClean),
            "He moved to the U.S."
        )
        XCTAssertEqual(
            SubtitleCodec.formatDisplayText("Hold on...", punctuation: .minimalClean),
            "Hold on..."
        )
        XCTAssertEqual(
            SubtitleCodec.formatDisplayText("Ready to roll?", punctuation: .minimalClean),
            "Ready to roll?"
        )

        // 2. Strip all: removes ?! too, still protects decimals, ratios, thousands, apostrophes, and brands
        XCTAssertEqual(
            SubtitleCodec.formatDisplayText("16:9画幅卖$1,000，DOU+涨了8%，值吗？", punctuation: .stripAll),
            "16:9画幅卖$1,000 DOU+涨了8% 值吗"
        )
        XCTAssertEqual(
            SubtitleCodec.formatDisplayText("Don't miss 4.5K!", punctuation: .stripAll),
            "Don't miss 4.5K"
        )

        // 3. Non-destructive export integration (SRT & ASS respect punctuationStyle without mutating SubtitleCue)
        let cue = SubtitleCue(index: 1, startMs: 0, endMs: 2_000, sourceText: "Wait, it's ready.", targetText: "等等，准备好了。")
        let srtClean = SubtitleCodec.exportSRT(cues: [cue], mode: .bilingual, punctuation: .minimalClean)
        XCTAssertTrue(srtClean.contains("等等 准备好了\nWait it's ready"))
        var preset = SubtitleStylePreset.warmAmberDefault
        preset.punctuationStyle = .minimalClean
        let assClean = SubtitleCodec.exportASS(cues: [cue], preset: preset, mode: .bilingual)
        XCTAssertTrue(assClean.contains("等等 准备好了"))
        XCTAssertTrue(assClean.contains("Wait it's ready"))
        XCTAssertEqual(cue.targetText, "等等，准备好了。")
    }

    func testBatchAutoAspectRatioRoutingClassifiesPortraitSquareAndLandscape() {
        XCTAssertEqual(VideoOrientationClass.classify(width: 1080, height: 1920), .portrait)
        XCTAssertEqual(VideoOrientationClass.classify(width: 720, height: 1280), .portrait)
        XCTAssertEqual(VideoOrientationClass.classify(width: 1094, height: 1080), .square)
        XCTAssertEqual(VideoOrientationClass.classify(width: 1920, height: 1080), .landscape)

        var recipe = BatchWorkflowRecipe(
            styleRoutingMode: .autoByAspectRatio,
            landscapeStylePresetId: SubtitleStylePreset.warmAmberDefault.id,
            portraitStylePresetId: SubtitleStylePreset.verticalShortsPreset.id,
            punctuationStyle: .minimalClean
        )
        let presets = SubtitleStylePreset.builtInPresets
        let vert = recipe.resolvedStylePreset(forWidth: 720, height: 1280, availablePresets: presets)
        let sq = recipe.resolvedStylePreset(forWidth: 1094, height: 1080, availablePresets: presets)
        let land = recipe.resolvedStylePreset(forWidth: 1920, height: 1080, availablePresets: presets)

        XCTAssertEqual(vert.id, SubtitleStylePreset.verticalShortsPreset.id)
        XCTAssertEqual(vert.punctuationStyle, .minimalClean)
        XCTAssertEqual(sq.id, SubtitleStylePreset.warmAmberDefault.id)
        XCTAssertEqual(land.id, SubtitleStylePreset.warmAmberDefault.id)

        recipe.styleRoutingMode = .singleUnified
        recipe.stylePresetId = SubtitleStylePreset.verticalShortsPreset.id
        let forced = recipe.resolvedStylePreset(forWidth: 1920, height: 1080, availablePresets: presets)
        XCTAssertEqual(forced.id, SubtitleStylePreset.verticalShortsPreset.id)
    }

    func testBatchCostSummaryItemizedReceiptLineItems() {
        let items = [
            BatchQueueItem(projectId: UUID(), title: "a.mp4", videoPath: "/tmp/a.mp4", width: 1080, height: 1920, durationSeconds: 60),
            BatchQueueItem(projectId: UUID(), title: "b.mp4", videoPath: "/tmp/b.mp4", width: 1920, height: 1080, durationSeconds: 120),
        ]
        var settings = AppSettings()
        settings.openAIASRModel = "gpt-4o-transcribe"
        settings.editorialProvider = .gemini
        settings.editorialGeminiModel = "gemini-4-neon"

        let paidRecipe = BatchWorkflowRecipe(
            flowMode: .chineseDirect,
            deliveryMode: .burnVideo,
            asrEngine: .openAIWhisper,
            enableChineseTypoProofread: true
        )
        let summary = BatchCostSummary.estimate(items: items, recipe: paidRecipe, settings: settings)
        XCTAssertEqual(summary.lineItems.count, 3)
        XCTAssertTrue(summary.lineItems[0].isPaid)
        XCTAssertTrue(summary.lineItems[0].engineAndModel.contains("gpt-4o-transcribe"))
        XCTAssertTrue(summary.lineItems[1].isPaid)
        XCTAssertTrue(summary.lineItems[1].engineAndModel.contains("gemini-4-neon"))
        XCTAssertFalse(summary.lineItems[2].isPaid)
        XCTAssertEqual(summary.lineItems[2].estimatedCostUSD, 0, accuracy: 0.000001)
        let sumLines = summary.lineItems.reduce(0.0) { $0 + $1.estimatedCostUSD }
        XCTAssertEqual(sumLines, summary.totalEstimatedCostUSD, accuracy: 0.000001)

        let freeRecipe = BatchWorkflowRecipe(
            flowMode: .chineseDirect,
            deliveryMode: .burnVideo,
            asrEngine: .localWhisper,
            enableChineseTypoProofread: false
        )
        let freeSummary = BatchCostSummary.estimate(items: items, recipe: freeRecipe, settings: settings)
        XCTAssertEqual(freeSummary.totalEstimatedCostUSD, 0, accuracy: 0.000001)
        XCTAssertTrue(freeSummary.lineItems.allSatisfy { !$0.isPaid })
        XCTAssertTrue(freeSummary.lineItems.contains { $0.isSkipped })
    }

    func testBatchCostSummaryChineseToEnglishCombinedEditorialShowsThreeCleanSteps() {
        let items = [
            BatchQueueItem(
                projectId: UUID(),
                title: "dou_plus.mp4",
                videoPath: "/tmp/dou_plus.mp4",
                width: 1080,
                height: 1920,
                durationSeconds: 60,
                detectedChinese: true
            ),
        ]
        var settings = AppSettings()
        settings.openAIASRModel = "gpt-transcribe"
        settings.defaultProvider = .openAI
        settings.defaultOpenAIModel = "gpt-6.1-terra"
        settings.editorialProvider = .openAI
        settings.editorialOpenAIModel = "gpt-6.2-sol"

        let recipe = BatchWorkflowRecipe(
            sourceLanguage: .zh,
            targetLanguage: .en,
            swapTrackOrder: true,
            enableEditorialPolish: true,
            deliveryMode: .burnVideo,
            asrEngine: .openAIWhisper
        )
        let summary = BatchCostSummary.estimate(items: items, recipe: recipe, settings: settings)
        XCTAssertEqual(summary.lineItems.count, 3, "Combined translate+typo-fix should charge ONE AI pass, not two")
        XCTAssertEqual(summary.lineItems[0].id, "asr")
        XCTAssertEqual(summary.lineItems[1].id, "translate")
        XCTAssertTrue(summary.lineItems[1].title.contains("边译边审"))
        XCTAssertEqual(summary.lineItems[2].id, "deliver")
        XCTAssertTrue(summary.estimatedTranslationCostUSD > 0)
        XCTAssertEqual(summary.estimatedProofreadCostUSD, 0, accuracy: 0.000001, "Must not double-charge separate proofread when editorial polish handles both")
        XCTAssertEqual(summary.lineItems[2].estimatedCostUSD, 0, accuracy: 0.000001)
    }

    func testChineseToEnglishTranslationAndSwapTrackOrderInExports() async throws {
        final class MockTransport: HTTPTransport, @unchecked Sendable {
            var lastPromptText: String = ""
            func send(_ request: URLRequest) async throws -> HTTPResponseData {
                lastPromptText = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
                let responseJSON = """
                {
                  "choices": [{
                    "message": {
                      "content": "{\\"items\\":[{\\"id\\":0,\\"zh\\":\\"Should new accounts run DOU+?\\"},{\\"id\\":1,\\"zh\\":\\"Start with organic traffic first.\\"}]}"
                    }
                  }],
                  "usage": {"prompt_tokens": 120, "completion_tokens": 30}
                }
                """
                return HTTPResponseData(statusCode: 200, body: Data(responseJSON.utf8))
            }
        }
        final class MockKeyStore: APIKeyStore, @unchecked Sendable {
            func saveKey(_ key: String, for provider: TranslationProvider) throws {}
            func loadKey(for provider: TranslationProvider) -> String? { "sk-test-offline" }
            func hasKey(for provider: TranslationProvider) -> Bool { true }
            func deleteKey(for provider: TranslationProvider) throws {}
        }

        let tmpDB = FileManager.default.temporaryDirectory.appendingPathComponent("biline-zh2en-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: tmpDB) }
        let store = try SQLiteStore(path: tmpDB.path)
        let transport = MockTransport()
        let pipeline = TranslationPipeline(store: store, keyStore: MockKeyStore(), transport: transport)

        var project = BilineProject(title: "抖加测试", targetLanguage: "en")
        let initialCues = [
            SubtitleCue(index: 1, startMs: 0, endMs: 2000, sourceText: "新号要不要投抖加", targetText: ""),
            SubtitleCue(index: 2, startMs: 2100, endMs: 4200, sourceText: "先跑自然流量更稳", targetText: ""),
        ]
        project.workflowMode = .bilingual
        try store.saveProjectSnapshot(project, cues: initialCues, creating: true)

        let (translated, summary) = try await pipeline.translateCues(
            project: project,
            cues: initialCues,
            glossary: [GlossaryEntry(sourceTerm: "抖加", targetTerm: "DOU+", policy: .forceTranslate)],
            provider: .openAI,
            modelId: "gpt-6.1-terra",
            settings: AppSettings()
        )

        XCTAssertEqual(summary.apiCalledChunks, 1)
        XCTAssertTrue(transport.lastPromptText.contains("单行英文字幕"))
        // Symmetric data model: sourceText is ALWAYS 原文, targetText is ALWAYS 译文!
        XCTAssertEqual(translated[0].sourceText, "新号要不要投抖加")
        XCTAssertEqual(translated[0].targetText, "Should new accounts run DOU+?")

        // Default order (译文在上 · 原文在下)
        let srtTargetTop = SubtitleCodec.exportSRT(cues: translated, mode: .bilingual, swapTrackOrder: false)
        XCTAssertTrue(srtTargetTop.contains("Should new accounts run DOU+?\n新号要不要投抖加"))

        // Swapped order (原文在上 · 译文在下)
        let srtSourceTop = SubtitleCodec.exportSRT(cues: translated, mode: .bilingual, swapTrackOrder: true)
        XCTAssertTrue(srtSourceTop.contains("新号要不要投抖加\nShould new accounts run DOU+?"))

        // ASS respects swapTrackOrder by placing the upper track in the prominent top style!
        var preset = SubtitleStylePreset.warmAmberDefault
        preset.swapTrackOrder = true
        let assSourceTop = SubtitleCodec.exportASS(cues: translated, preset: preset, mode: .bilingual)
        XCTAssertTrue(assSourceTop.contains("Chinese,,0,0,0,,") && assSourceTop.contains("新号要不要投抖加"))
        XCTAssertTrue(assSourceTop.contains("Original,,0,0,0,,") && assSourceTop.contains("Should new accounts run DOU+?"))
    }

    func testEditorialPolishChineseToEnglishFixesSourceTypoAndOutputsTargetInOneCall() async throws {
        final class MockTransport: HTTPTransport, @unchecked Sendable {
            func send(_ request: URLRequest) async throws -> HTTPResponseData {
                let responseJSON = """
                {
                  "choices": [{
                    "message": {
                      "content": "{\\"items\\":[{\\"id\\":0,\\"zh\\":\\"Should you run DOU+ on a new account?\\",\\"src\\":\\"新号要不要投抖加？\\",\\"changed\\":true,\\"note\\":\\"修正偷偷加为抖加并译英文\\"}]}"
                    }
                  }],
                  "usage": {"prompt_tokens": 140, "completion_tokens": 40}
                }
                """
                return HTTPResponseData(statusCode: 200, body: Data(responseJSON.utf8))
            }
        }
        final class MockKeyStore: APIKeyStore, @unchecked Sendable {
            func saveKey(_ key: String, for provider: TranslationProvider) throws {}
            func loadKey(for provider: TranslationProvider) -> String? { "sk-test-offline" }
            func hasKey(for provider: TranslationProvider) -> Bool { true }
            func deleteKey(for provider: TranslationProvider) throws {}
        }

        let tmpDB = FileManager.default.temporaryDirectory.appendingPathComponent("biline-ed-zh2en-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: tmpDB) }
        let store = try SQLiteStore(path: tmpDB.path)
        let pipeline = EditorialPolishPipeline(store: store, keyStore: MockKeyStore(), transport: MockTransport())

        let project = BilineProject(title: "抖加审校测试", targetLanguage: "en")
        let initialCues = [
            SubtitleCue(index: 1, startMs: 500, endMs: 2600, sourceText: "新号要不要投偷偷加？", targetText: ""),
        ]
        try store.saveProjectSnapshot(project, cues: initialCues, creating: true)

        let (polished, summary) = try await pipeline.polishCues(
            project: project,
            cues: initialCues,
            glossary: [GlossaryEntry(sourceTerm: "抖加", targetTerm: "DOU+", policy: .forceTranslate)],
            provider: .openAI,
            modelId: "gpt-6.2-sol",
            style: .cinemaFlow,
            fixObviousASRTypos: true,
            settings: AppSettings()
        )

        XCTAssertEqual(summary.apiCalledChunks, 1)
        XCTAssertEqual(summary.modifiedCuesCount, 1)
        XCTAssertEqual(summary.sourceFixedCount, 1)
        XCTAssertEqual(polished[0].startMs, 500)
        XCTAssertEqual(polished[0].endMs, 2600)
        XCTAssertEqual(polished[0].sourceText, "新号要不要投抖加？", "Typo-fixed original stays in sourceText")
        XCTAssertEqual(polished[0].targetText, "Should you run DOU+ on a new account?", "Polished target translation goes to targetText")
    }

    func testCustomTargetLanguageAndUnmergedSingleTrackRecipe() {
        XCTAssertEqual(TranslationTargetLanguage.from(code: "fr"), .fr)
        XCTAssertEqual(TranslationTargetLanguage.promptName(forCode: "fr"), "法语（Français）")
        XCTAssertEqual(TranslationTargetLanguage.from(code: "粤语"), .custom)
        XCTAssertEqual(TranslationTargetLanguage.promptName(forCode: "粤语"), "粤语")
        XCTAssertTrue(TranslationTargetLanguage.isCJKCompact(forCode: "粤语"))
        XCTAssertFalse(TranslationTargetLanguage.isCJKCompact(forCode: "荷兰语"))

        let recipe = BatchWorkflowRecipe(
            sourceLanguage: .auto,
            targetLanguage: .custom,
            customTargetLanguage: "荷兰语",
            mergeBilingualSubtitles: false,
            deliveryMode: .burnVideo,
            asrEngine: .openAIWhisper
        )
        XCTAssertEqual(recipe.effectiveTargetLanguageCode, "荷兰语")
        XCTAssertEqual(recipe.effectiveTargetLanguageDisplayName, "荷兰语")
        let items = [BatchQueueItem(projectId: UUID(), title: "clip.mp4", videoPath: "/tmp/clip.mp4", durationSeconds: 60)]
        let summary = BatchCostSummary.estimate(items: items, recipe: recipe, settings: AppSettings())
        XCTAssertTrue(summary.lineItems.contains { $0.id == "translate" && $0.title.contains("荷兰语") && $0.detailNote.contains("仅译文单字幕") })
    }

    func testBilineTrashTwoStepPersistenceBatchGroupNameAndOriginalReplace() throws {
        let tmpRoot = FileManager.default.temporaryDirectory.appendingPathComponent("biline-trash-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let dbURL = tmpRoot.appendingPathComponent("test.sqlite")
        let store = try SQLiteStore(path: dbURL.path)

        let groupId = UUID()
        let folderName = BilineProject.deriveBatchGroupName(from: [
            URL(fileURLWithPath: "/tmp/抖加/a.mp4"),
            URL(fileURLWithPath: "/tmp/抖加/b.mp4"),
        ])
        XCTAssertEqual(folderName, "抖加")

        let proj = BilineProject(title: "测试视频", batchGroupId: groupId, batchGroupName: folderName)
        let cues = [SubtitleCue(index: 1, startMs: 0, endMs: 1500, sourceText: "你好", targetText: "Hello")]
        try store.saveProjectSnapshot(proj, cues: cues, creating: true)

        // Step 1: Move project snapshot into Biline Trash
        let trashItem = BilineTrashItem(
            kind: .batchGroup,
            title: folderName,
            detail: "1 条视频",
            projects: [proj],
            cuesByProjectId: [proj.id.uuidString: cues]
        )
        try store.saveTrashItem(trashItem)
        try store.deleteProject(id: proj.id)
        XCTAssertTrue(store.loadProjects().isEmpty)
        XCTAssertEqual(store.loadTrashItems().count, 1)
        XCTAssertEqual(store.loadTrashItems()[0].projects[0].batchGroupId, groupId)

        // Step 2a: Restore losslessly
        let loadedTrash = store.loadTrashItems()[0]
        try store.saveProjectSnapshot(loadedTrash.projects[0], cues: loadedTrash.cuesByProjectId[proj.id.uuidString] ?? [], creating: true)
        try store.deleteTrashItem(id: loadedTrash.id)
        XCTAssertEqual(store.loadProjects().count, 1)
        XCTAssertEqual(store.loadCues(for: proj.id).count, 1)
        XCTAssertTrue(store.loadTrashItems().isEmpty)

        // Step 2b: Custom Trash folder preserves replaced original video
        let customTrashDir = tmpRoot.appendingPathComponent("CustomTrash", isDirectory: true)
        let origFile = tmpRoot.appendingPathComponent("demo.mp4")
        let burnedFile = tmpRoot.appendingPathComponent("demo_硬字幕.mp4")
        try Data(repeating: 0x11, count: 2048).write(to: origFile)
        try Data(repeating: 0x22, count: 4096).write(to: burnedFile)

        let replaced = try SubtitleBurner.replaceOriginalMovingToBilineTrash(
            originalURL: origFile,
            burnedURL: burnedFile,
            bilineTrashDir: customTrashDir
        )
        XCTAssertEqual(replaced.outputURL.lastPathComponent, "demo.mp4")
        XCTAssertEqual(try Data(contentsOf: replaced.outputURL).count, 4096)
        XCTAssertNotNil(replaced.trashedOriginalURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: replaced.trashedOriginalURL!.path))
        XCTAssertEqual(try Data(contentsOf: replaced.trashedOriginalURL!).count, 2048)
    }

    func testBatchQueuePreferredRevealPathPrefersVideoOverSubtitles() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("BilineReveal-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.trashItem(at: tmp, resultingItemURL: nil) }

        let srt = tmp.appendingPathComponent("clip.srt")
        let mp4 = tmp.appendingPathComponent("clip.mp4")
        try Data("1\n00:00:00,000 --> 00:00:01,000\nHi\n".utf8).write(to: srt)
        try Data(repeating: 0x33, count: 1024).write(to: mp4)

        // Even when .srt appears before .mp4 in outputPaths, preferredRevealPath must pick .mp4
        let both = BatchQueueItem(
            projectId: UUID(),
            title: "clip",
            videoPath: mp4.path,
            phase: .completed,
            progress: 1.0,
            outputPaths: [srt.path, mp4.path]
        )
        XCTAssertEqual(both.preferredRevealPath, mp4.path)

        // Subtitle-only delivery falls back cleanly to .srt
        let subOnly = BatchQueueItem(
            projectId: UUID(),
            title: "clip",
            videoPath: nil,
            phase: .completed,
            progress: 1.0,
            outputPaths: [srt.path]
        )
        XCTAssertEqual(subOnly.preferredRevealPath, srt.path)
    }
}
