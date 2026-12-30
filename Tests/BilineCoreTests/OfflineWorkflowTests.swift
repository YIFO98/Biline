import Foundation
import SQLite3
import Security
import CoreText
import AppKit
import XCTest
@testable import BilineCore

final class OfflineWorkflowTests: XCTestCase {
    private func fixture(count: Int) -> [SubtitleCue] {
        (0..<count).map { i in
            SubtitleCue(index: i+1, startMs: 2_000*i, endMs: 2_000*i+1_850, sourceText: "fixture-\(i)")
        }
    }

    private static func reply(_ n: Int, prefix: String = "翻译", usage: Int = 100) throws -> HTTPResponseData {
        let rows = (0..<n).map { ["id": $0, "zh": "\(prefix)\($0)", "src": "", "note": "", "changed": true] as [String: Any] }
        let content = try JSONSerialization.data(withJSONObject: ["items": rows])
        let json: [String: Any] = [
            "choices": [["message": ["content": String(decoding: content, as: UTF8.self)]]],
            "usage": ["prompt_tokens": usage, "completion_tokens": usage]
        ]
        return HTTPResponseData(statusCode: 200, body: try JSONSerialization.data(withJSONObject: json))
    }

    func testHalfBatch429ResumesOnlyMissingHalf() async throws {
        for editorial in [false, true] {
            let store = try SQLiteStore(path: ":memory:")
            let project = BilineProject(title: "split", videoSummary: "same context")
            let cues = fixture(count: 6)
            try store.saveProject(project)
            try store.saveCues(cues, for: project.id)
            let keys = InMemoryAPIKeyStore(initial: [.openAI: "fixture"])
            let mock = MockHTTPTransport { call, request in
                if call <= 2 { return try Self.reply(1, usage: 0) }
                if call == 3 { return try Self.reply(3, prefix: "左") }
                if call == 4 { return HTTPResponseData(statusCode: 429, body: Data()) }
                return try Self.reply(3, prefix: "右")
            }
            var settings = AppSettings()
            settings.chunkSizeCues = 6
            func run() async throws -> [SubtitleCue] {
                if editorial {
                    return try await EditorialPolishPipeline(store: store, keyStore: keys, transport: mock).polishCues(
                        project: project, cues: cues, glossary: [], provider: .openAI, modelId: "gpt-5.4-mini",
                        style: .cinemaFlow, fixObviousASRTypos: false, settings: settings
                    ).0
                }
                return try await TranslationPipeline(store: store, keyStore: keys, transport: mock).translateCues(
                    project: project, cues: cues, glossary: [], provider: .openAI, modelId: "gpt-5.4-mini", settings: settings
                ).cues
            }
            do { _ = try await run(); XCTFail("429 must stop here") } catch TranslationError.rateLimited {}
            XCTAssertEqual(mock.callCount, 4)
            XCTAssertEqual(store.loadUsageRecords().reduce(0) { $0 + $1.inputTokens }, 100)
            let done = try await run()
            XCTAssertEqual(done.map(\.targetText), ["左0","左1","左2","右0","右1","右2"])
            XCTAssertEqual(mock.callCount, 5, "Resume must not repeat the parent or the paid left half")
            _ = try await run()
            XCTAssertEqual(mock.callCount, 5)
            XCTAssertEqual(store.loadUsageRecords().reduce(0) { $0 + $1.inputTokens }, 200)
        }
    }
}

extension OfflineWorkflowTests {
    func testTwoConnectionsRejectStaleEditsAndDeletedProjectWrites() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("biline-WAL-\(UUID())")
        defer { try? FileManager.default.trashItem(at: dir, resultingItemURL: nil) }
        let path = dir.appendingPathComponent("fixture.sqlite").path
        let a = try SQLiteStore(path: path)
        let b = try SQLiteStore(path: path)
        var project = BilineProject(title: "before")
        let original = fixture(count: 4)
        let start = try a.saveProjectSnapshot(project, cues: original, creating: true)
        let stale = b.loadCueSnapshot(for: project.id)
        XCTAssertEqual(stale.revision, start)
        var revised = original
        revised[0].targetText = "edited in window A"
        project.title = "A"
        let next = try a.saveProjectSnapshot(project, cues: revised, expectedCueRevision: start)
        XCTAssertGreaterThan(next, start)
        project.title = "stale B"
        XCTAssertThrowsError(try b.saveProjectSnapshot(project, cues: original, expectedCueRevision: stale.revision))
        XCTAssertEqual(b.loadProjects().first?.title, "A", "A failed cue write must roll back the project mutation too")
        XCTAssertEqual(b.loadCues(for: project.id), revised)
        try a.deleteProject(id: project.id)
        XCTAssertThrowsError(try b.saveProjectSnapshot(project, cues: original, expectedCueRevision: next))
        XCTAssertThrowsError(try b.saveJob(TaskJob(projectId: project.id, projectTitle: "B", kind: "translate")))
        XCTAssertThrowsError(try b.saveCues(original, for: project.id))
        XCTAssertTrue(a.loadCues(for: project.id).isEmpty)
        XCTAssertTrue(a.loadProjects().isEmpty)
        XCTAssertTrue(a.loadJobs().isEmpty)
    }

    func testShortWALWriterLockIsRetried() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("biline-lock-\(UUID())")
        defer { try? FileManager.default.trashItem(at: dir, resultingItemURL: nil) }
        let path = dir.appendingPathComponent("fixture.sqlite").path
        let store = try SQLiteStore(path: path)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil), SQLITE_OK)
        let project = BilineProject(title: "writer")
        let writing = Task.detached { try store.saveProject(project) }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(sqlite3_exec(db, "COMMIT", nil, nil, nil), SQLITE_OK)
        try await writing.value
        XCTAssertEqual(store.loadProjects().first?.id, project.id)
    }

    func testUsageTotalsIgnoreListLimitAndUsePacificMonth() throws {
        let store = try SQLiteStore(path: ":memory:")
        let iso = ISO8601DateFormatter()
        let first = try XCTUnwrap(iso.date(from: "2026-12-01T08:00:00Z"))
        for i in -1...508 {
            try store.appendUsage(UsageRecord(projectTitle: "test", provider: "mock", modelId: "mock",
                                              costUSD: i < 0 ? 10 : 0.01, createdAt: first.addingTimeInterval(Double(i))))
        }
        XCTAssertEqual(store.loadUsageRecords().count, 500)
        XCTAssertEqual(try store.monthSpendUSD(at: first), 5.09, accuracy: 0.000001)
        XCTAssertEqual(try store.monthSpendUSD(at: first.addingTimeInterval(-1)), 10, accuracy: 0.000001)
    }

    func testAtomicCacheAndUsageSurviveDeletedProjectWithoutOrphan() async throws {
        let store = try SQLiteStore(path: ":memory:")
        let project = BilineProject(title: "gone")
        let cues = fixture(count: 1)
        let rev = try store.saveProjectSnapshot(project, cues: cues, creating: true)
        let mock = MockHTTPTransport { _,_ in
            try store.deleteProject(id: project.id)
            return try Self.reply(1)
        }
        let engine = TranslationPipeline(store: store, keyStore: InMemoryAPIKeyStore(initial: [.openAI: "test"]), transport: mock)
        do {
            _ = try await engine.translateCues(project: project, cues: cues, glossary: [], provider: .openAI,
                                               modelId: "gpt-5.4-mini", settings: AppSettings(), expectedCueRevision: rev)
            XCTFail("Deletion must stop the write")
        } catch SQLiteStore.ProjectWriteError.deleted {}
        XCTAssertTrue(store.loadCues(for: project.id).isEmpty)
        XCTAssertEqual(store.cacheCounts().translationChunks, 1)
        XCTAssertEqual(store.loadUsageRecords().count, 1)
    }

    func testDuplicateMissingAndUnorderedResponseIDs() throws {
        for row in [
            #"{"id":0,"zh":"一"},{"id":0,"zh":"二"}"#,
            #"{"id":0,"zh":"一"},{"id":2,"zh":"二"}"#,
            #"{"id":1,"zh":"一"},{"zh":"二"}"#,
            #"{"id":false,"zh":"一"},{"id":1,"zh":"二"}"#,
            #"{"id":1,"zh":"   "},{"id":2,"zh":"二"}"#,
            #"{"id":13,"zh":"一"},{"id":17,"zh":"二"}"#
        ] {
            let json = "{\"items\":[\(row)]}"
            XCTAssertThrowsError(try TranslationPipeline.parseTranslatedItemsStatic(from: json, expectedCount: 2, chunkIndex: 0))
            XCTAssertThrowsError(try EditorialPolishPipeline.parseEditorialItems(from: json, expectedCount: 2, chunkIndex: 0))
        }
        let reversed = #"{"items":[{"id":52,"zh":"二"},{"id":"51","zh":"一"}]}"#
        XCTAssertEqual(try TranslationPipeline.parseTranslatedItemsStatic(from: reversed, expectedCount: 2, chunkIndex: 3), ["一","二"])
        XCTAssertEqual(try EditorialPolishPipeline.parseEditorialItems(from: reversed, expectedCount: 2, chunkIndex: 3).map(\.zh), ["一","二"])
    }

    func testScopesAreValidForAllModesAndPartialTranslation() {
        var cues = fixture(count: 4)
        cues[1].targetText = "已译"
        cues[2].targetText = " \n "
        cues[3].targetText = "已译"
        let selection = [-1, 3, 0, 2, 1, 3, 5]
        XCTAssertEqual(StudioTranslationMode.polishExisting.eligibleIndices(selection, in: cues), [1,3])
        XCTAssertEqual(StudioTranslationMode.polishExisting.eligibleIndices([0,2], in: cues), [])
        for mode in [StudioTranslationMode.fastTranslate, .translateAndPolish] {
            XCTAssertEqual(mode.eligibleIndices(selection, in: cues), [0,1,2,3])
        }
    }

    func testWorkCleanupCannotTrashSourceOrSymlink() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("biline-work-\(UUID())")
        defer { try? fm.trashItem(at: dir, resultingItemURL: nil) }
        let root = dir.appendingPathComponent("Work")
        let id = UUID()
        let work = root.appendingPathComponent(id.uuidString)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        let clip = work.appendingPathComponent("download.mp4")
        try Data().write(to: clip)
        XCTAssertTrue(try ExportDestination.canTrashWorkDirectory(work, root: root, projectID: id, sourcePaths: []))
        XCTAssertFalse(try ExportDestination.canTrashWorkDirectory(work, root: root, projectID: id, sourcePaths: [clip.path]))
        let other = UUID()
        let alias = root.appendingPathComponent(other.uuidString)
        try fm.createSymbolicLink(at: alias, withDestinationURL: work)
        XCTAssertFalse(try ExportDestination.canTrashWorkDirectory(alias, root: root, projectID: other, sourcePaths: []))
        XCTAssertFalse(try ExportDestination.canTrashWorkDirectory(work, root: root, projectID: other, sourcePaths: []))
    }
}

extension OfflineWorkflowTests {
    func testTimelineFitZoomAnchorAndRepeatedNTSCSteps() {
        let scale = TimelineMath.fitScale(width: 1_000, duration: 1_862)
        XCTAssertLessThan(scale, 1)
        XCTAssertEqual(scale * 1_862, 984, accuracy: 0.001)
        let at = TimelineMath.zoomStart(start: 0, scale: scale, newScale: scale*2, anchor: 550,
                                        width: 1_000, duration: 1_862)
        XCTAssertEqual(at + 550/(scale*2), 550/scale, accuracy: 0.000001)
        var ms = 0
        for _ in 0..<30_000 {
            ms = TimelineMath.steppedTime(ms: ms, frames: 1, fps: 30_000/1_001, durationMs: 1_862_000)
        }
        XCTAssertEqual(ms, 1_001_000)
        XCTAssertEqual(TimelineMath.steppedTime(ms: 0, frames: -10, fps: 24, durationMs: 100), 0)
    }

    func testShortSplitsAndMultilingualGlossaryBoundaries() {
        let c = SubtitleCue(index: 1, startMs: 0, endMs: 2_500, sourceText: "Test", targetText: "四字字幕")
        let parts = SegmentationAndQC.splitCue(c)
        XCTAssertEqual(parts.map(\.sourceText).joined(), "Test")
        XCTAssertEqual(parts.map(\.targetText).joined(), "四字字幕")
        XCTAssertTrue(SegmentationAndQC.matchesGlossaryTerm("AI", in: "这里用AI工具"))
        XCTAssertFalse(SegmentationAndQC.matchesGlossaryTerm("AI", in: "said paid again"))
        XCTAssertFalse(SegmentationAndQC.matchesGlossaryTerm("AI", in: "OpenAI_model"))
        XCTAssertTrue(SegmentationAndQC.matchesGlossaryTerm("AI", in: "OpenAI uses AI."))
        XCTAssertFalse(SegmentationAndQC.matchesGlossaryTerm("AI", in: "ai", caseSensitive: true))
        XCTAssertTrue(SegmentationAndQC.matchesGlossaryTerm("达芬奇", in: "我会用达芬奇剪辑。"))
        let kana = [WordTiming(word: "おは", startMs: 0, endMs: 500), WordTiming(word: "よう", startMs: 510, endMs: 800)]
        XCTAssertEqual(SegmentationAndQC.segmentWordsIntoCues(words: kana).first?.sourceText, "おはよう")
        XCTAssertEqual(try? TranscriptionService.parseGeminiASRJSON(
            #"{"segments":[{"start_sec":0,"end_sec":1,"text":"(おはよう)"}]}"#
        ).first?.sourceText, "(おはよう)")
    }

    func testVisualWidthCanSplitShortWideLineOnVerticalCanvas() {
        var preset = SubtitleStylePreset.warmAmberDefault
        preset.originalBottom.letterSpacing = 6
        let text = "WWW WIDE WWW MIXED WWW WIDER WWW"
        let cue = SubtitleCue(index: 1, startMs: 0, endMs: 6_000, sourceText: text)
        XCTAssertLessThan(text.count, preset.maxSourceCharsPerLine)
        let qc = SegmentationAndQC.evaluateQC(cues: [cue], preset: preset, videoWidth: 1_080, videoHeight: 1_920)
        XCTAssertEqual(qc.summary.srcTooLongCount, 1)
        let parts = SegmentationAndQC.splitAllOverlongCues([cue], preset: preset, videoWidth: 1_080, videoHeight: 1_920)
        XCTAssertGreaterThan(parts.count, 1)
        let full = SegmentationAndQC.measureTextWidth(text, style: preset.originalBottom, videoWidth: 1_920, videoHeight: 1_080)
        let ultra = SegmentationAndQC.measureTextWidth(text, style: preset.originalBottom, videoWidth: 3_840, videoHeight: 2_160)
        let style = preset.originalBottom
        let font = SegmentationAndQC.resolveNSFont(name: style.fontName, size: style.fontSizeAt1080p * 2, weight: style.fontWeight)
        let line = CTLineCreateWithAttributedString(NSAttributedString(
            string: text, attributes: [.font: font, .kern: CGFloat(style.letterSpacing * 2)]
        ))
        XCTAssertGreaterThan(ultra, full)
        XCTAssertEqual(ultra, CTLineGetTypographicBounds(line, nil, nil, nil), accuracy: 0.001)
    }

    func testCacheRemainsUsableWithZeroBudgetAndNoKey() async throws {
        let store = try SQLiteStore(path: ":memory:")
        let project = BilineProject(title: "empty summary")
        let cues = fixture(count: 2)
        try store.saveProjectSnapshot(project, cues: cues, creating: true)
        let keys = InMemoryAPIKeyStore(initial: [.openAI: "fixture"])
        let mock = MockHTTPTransport { _,_ in try Self.reply(2) }
        let pipeline = TranslationPipeline(store: store, keyStore: keys, transport: mock)
        var settings = AppSettings()
        _ = try await pipeline.translateCues(project: project, cues: cues, glossary: [], provider: .openAI,
                                             modelId: "gpt-5.4-mini", settings: settings)
        let estimate = pipeline.estimateCost(
            cues: cues, videoSummary: TranslationPipeline.effectiveSummary("", title: project.title),
            glossary: [], provider: .openAI, modelId: "gpt-5.4-mini", targetLanguage: project.targetLanguage,
            maxZhChars: project.customStyle.maxChineseCharsPerLine, chunkSize: settings.chunkSizeCues
        )
        XCTAssertEqual(estimate.estimatedCostUSD, 0)
        try keys.deleteKey(for: .openAI)
        settings.monthlyBudgetLimitUSD = 0
        let again = try await pipeline.translateCues(project: project, cues: cues, glossary: [], provider: .openAI,
                                                     modelId: "gpt-5.4-mini", settings: settings)
        XCTAssertEqual(again.summary.cacheHitChunks, 1)
        XCTAssertEqual(mock.callCount, 1)
    }

    func testEditorialDoesNotDoubleCountThePreviousWindow() async throws {
        let keys = InMemoryAPIKeyStore(initial: [.openAI: "fixture"])
        let cost = ModelPricing.find(provider: .openAI, modelId: "gpt-5.4-mini")
            .costUSD(inputTokens: 100, cachedInputTokens: 0, outputTokens: 100)

        func runWithLimit(_ limit: Double) async throws -> (holds: [Double], calls: Int, spend: Double, held: Double, doneCount: Int, stoppedByBudget: Bool) {
            let store = try SQLiteStore(path: ":memory:")
            let project = BilineProject(title: "budget", videoSummary: "consistent")
            let cues = fixture(count: 24)
            try store.saveProjectSnapshot(project, cues: cues, creating: true)
            let holdLock = NSLock()
            var observedHolds: [Double] = []
            let mock = MockHTTPTransport { _, _ in
                let h = try store.heldBudgetUSD()
                holdLock.lock(); observedHolds.append(h); holdLock.unlock()
                return try Self.reply(12)
            }
            let engine = EditorialPolishPipeline(store: store, keyStore: keys, transport: mock)
            var settings = AppSettings()
            settings.monthlyBudgetLimitUSD = limit
            let done = try await engine.polishCues(
                project: project, cues: cues, glossary: [], provider: .openAI,
                modelId: "gpt-5.4-mini", style: .cinemaFlow, fixObviousASRTypos: false,
                settings: settings, windowSize: 12
            )
            let doneCount = done.0.filter { !$0.targetText.isEmpty }.count
            return (observedHolds, done.1.apiCalledChunks, try store.monthSpendUSD(), try store.heldBudgetUSD(), doneCount, done.1.stoppedByBudgetGuard)
        }

        // Control 1 (original micro-budget): must send 0 requests when budget cannot cover 1 full window hold.
        let micro = try await runWithLimit(cost * 2)
        XCTAssertEqual(micro.calls, 0)
        XCTAssertEqual(micro.spend, 0, accuracy: 1e-12)
        XCTAssertTrue(micro.stoppedByBudget)

        // Derive exact threshold from 1 full pre-send hold + 1 settled chunk cost (strictly < sum of both holds!).
        let pilot = try await runWithLimit(5.0)
        XCTAssertEqual(pilot.holds.count, 2)
        let threshold = max(pilot.holds[0], pilot.holds[1] + cost)
        XCTAssertLessThan(threshold, pilot.holds.reduce(0, +))

        // Main assertion (just above threshold): window 1's hold is released once settled, so both windows succeed and charge 2 * cost.
        let exact = try await runWithLimit(threshold + 1e-8)
        XCTAssertEqual(exact.calls, 2)
        XCTAssertEqual(exact.doneCount, 24)
        XCTAssertEqual(exact.spend, 2 * cost, accuracy: 1e-9)
        XCTAssertEqual(exact.held, 0, accuracy: 1e-12)
        XCTAssertFalse(exact.stoppedByBudget)

        // Control 2 (just below threshold): window 1 succeeds and window 2 stops cleanly before sending.
        let under = try await runWithLimit(threshold - 1e-7)
        XCTAssertEqual(under.calls, 1)
        XCTAssertEqual(under.doneCount, 12)
        XCTAssertEqual(under.spend, cost, accuracy: 1e-9)
        XCTAssertTrue(under.stoppedByBudget)
    }
}

extension OfflineWorkflowTests {
    func testNoDestructiveKeychainFallbackUsingStatusCodesOnly() {
        var adds = 0
        XCTAssertEqual(KeychainAPIKeyStore.updateOrInsert(
            update: { errSecAuthFailed }, insert: { adds += 1; return errSecSuccess }
        ), errSecAuthFailed)
        XCTAssertEqual(adds, 0)
        var updates = 0
        XCTAssertEqual(KeychainAPIKeyStore.updateOrInsert(
            update: { updates += 1; return updates == 1 ? errSecItemNotFound : errSecSuccess },
            insert: { adds += 1; return errSecDuplicateItem }
        ), errSecSuccess)
        XCTAssertEqual(updates, 2)
        XCTAssertEqual(adds, 1)
    }

    func testRedactionOfHeadersJSONQueryAndPrivatePaths() {
        let fake = "example.untrusted+fixture/123=="
        let email = "sample" + "@example.invalid"
        let path = "/Use" + "rs/sample/Movies/a b.mov"
        for text in ["Authorization: Bearer \(fake)", "X-API-Key: \(fake)", "?access_token=\(fake)&next=1",
                     "{\"api_key\":\"\(fake)\"}", "?key=\(fake)", email, path] {
            let result = LogRedactor.redact(text)
            XCTAssertFalse(result.contains("fixture"))
            XCTAssertFalse(result.contains(email))
            XCTAssertFalse(result.contains("sample/Movies"))
            XCTAssertTrue(result.contains("[REDACTED_SECRET]"))
        }
    }
}

extension OfflineWorkflowTests {
    func testPartialBilingualIsNeverMarkedCompleteAndInvalidTimesFailSafely() {
        let parsed = SubtitleCodec.parseSRT("""
        1
        00:00:01,000 --> 00:00:02,000
        你好
        Hello

        2
        00:00:02,040 --> 00:00:03,040
        Missing translation
        """)
        XCTAssertTrue(parsed.detectedBilingual)
        XCTAssertFalse(parsed.isFullyBilingual)
        let probe = MediaProbeResult(sourceKind: "local", title: "partial", externalSubtitlePath: "fixture.srt",
                                     detectedSubtitleIsBilingual: parsed.isFullyBilingual)
        let plan = SmartSkipPlanner.makePlan(for: probe)
        XCTAssertTrue(plan[.transcribe].isSkipped)
        XCTAssertFalse(plan[.translate].isSkipped)
        XCTAssertNil(SubtitleCodec.parseArrowTimecode("00:1e60 --> 00:02.000"))
        XCTAssertNil(SubtitleCodec.parseArrowTimecode("9000000000000000000:00:00 --> 00:02.000"))
        XCTAssertNil(SubtitleCodec.parseArrowTimecode("00:NaN --> 00:02.000"))
        XCTAssertEqual(ForcedAligner.tokenizeForAlignment("おはよう。こんにちは！").joined(), "おはよう。こんにちは！")
    }
}

extension OfflineWorkflowTests {
    func testInvalidReplyWithReportedUsageIsChargedBeforeRetry() async throws {
        let keys = InMemoryAPIKeyStore(initial: [.openAI: "fixture"])
        let cost = ModelPricing.find(provider: .openAI, modelId: "gpt-5.4-mini")
            .costUSD(inputTokens: 100, cachedInputTokens: 0, outputTokens: 100)

        func runBadReply(editorial: Bool, limit: Double) async throws -> (holds: [Double], calls: Int, spend: Double, held: Double, pending: Int, cuesUnchanged: Bool, hitBudget: Bool) {
            let store = try SQLiteStore(path: ":memory:")
            let project = BilineProject(title: "reported")
            let cues = fixture(count: 2)
            try store.saveProjectSnapshot(project, cues: cues, creating: true)
            let holdLock = NSLock()
            var holds: [Double] = []
            let mock = MockHTTPTransport { call, _ in
                let h = try store.heldBudgetUSD()
                holdLock.lock(); holds.append(h); holdLock.unlock()
                return try Self.reply(call == 1 ? 1 : 2, usage: 100)
            }
            var settings = AppSettings()
            settings.monthlyBudgetLimitUSD = limit
            var hitBudget = false
            do {
                if editorial {
                    let res = try await EditorialPolishPipeline(store: store, keyStore: keys, transport: mock)
                        .polishCues(project: project, cues: cues, glossary: [], provider: .openAI, modelId: "gpt-5.4-mini",
                                    style: .cinemaFlow, fixObviousASRTypos: false, settings: settings)
                    hitBudget = res.1.stoppedByBudgetGuard
                } else {
                    _ = try await TranslationPipeline(store: store, keyStore: keys, transport: mock)
                        .translateCues(project: project, cues: cues, glossary: [], provider: .openAI, modelId: "gpt-5.4-mini", settings: settings)
                }
            } catch TranslationError.budgetExceeded {
                hitBudget = true
            }
            return (
                holds,
                mock.callCount,
                try store.monthSpendUSD(),
                try store.heldBudgetUSD(),
                store.loadPendingBudgetReceipts().count,
                store.loadCues(for: project.id) == cues,
                hitBudget
            )
        }

        for editorial in [true, false] {
            // Negative control (original micro-budget): must block before attempt 1 (0 calls, $0 spend).
            let micro = try await runBadReply(editorial: editorial, limit: cost * 0.9)
            XCTAssertTrue(micro.hitBudget)
            XCTAssertEqual(micro.calls, 0)
            XCTAssertEqual(micro.spend, 0, accuracy: 1e-12)
            XCTAssertTrue(micro.cuesUnchanged)

            // Pilot with generous limit to derive exact per-service hold threshold.
            let pilot = try await runBadReply(editorial: editorial, limit: 5.0)
            XCTAssertEqual(pilot.holds.count, 2, "Expected 2 attempts when budget allows strict retry")
            let threshold = pilot.holds[0] + cost * 0.4
            XCTAssertLessThan(threshold, pilot.holds[1] + cost)

            // Main assertion (A3): attempt 1 passes hold, returns invalid reply with billable usage,
            // settles `cost` immediately, and blocks attempt 2 with zero bad cues written.
            let controlled = try await runBadReply(editorial: editorial, limit: threshold)
            XCTAssertTrue(controlled.hitBudget, "A billable invalid response must exhaust the budget before retry")
            XCTAssertEqual(controlled.calls, 1)
            XCTAssertEqual(controlled.spend, cost, accuracy: 1e-9)
            XCTAssertEqual(controlled.held, 0, accuracy: 1e-12)
            XCTAssertEqual(controlled.pending, 0)
            XCTAssertTrue(controlled.cuesUnchanged)
        }
    }
}
