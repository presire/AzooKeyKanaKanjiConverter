// [Hazkey Community Patch]
// Nagamochiの訂正履歴の土台の選択と、評価の鍵によるキャッシュの分離を検証する
@testable import KanaKanjiConverterModule
import Foundation
import XCTest

final class ZenzCorrectionHistoryTests: XCTestCase {
    private typealias Term = ZenzaiCheckpointTerm

    private func plan(
        matched: [Term]? = nil,
        position: Int? = nil,
        lastLength: Int = 10,
        learned: Set<Term> = [],
        userDictionary: [Term] = [],
        corrections: [Term] = [],
        checkpoints: Set<Term> = []
    ) -> ZenzHistoryPlan {
        ZenzHistoryPlan(
            matchedTerms: matched,
            matchedPosition: position,
            lastLength: lastLength,
            learnedTerms: learned,
            userDictionaryTerms: userDictionary,
            learnedCorrectionTerms: corrections,
            checkpointTerms: checkpoints
        )
    }

    func testOnlyACheckpointBeforeTheLivePositionIsRestored() {
        let term = Term(reading: "こうえん", surface: "公演")

        let earlier = self.plan(matched: [term], position: 4)
        XCTAssertTrue(earlier.matched)
        XCTAssertTrue(earlier.usesCheckpoint)

        let latest = self.plan(matched: [term], position: 10)
        XCTAssertTrue(latest.matched)
        XCTAssertFalse(latest.usesCheckpoint)
    }

    func testCheckpointAfterTheLivePositionIsIgnored() {
        let term = Term(reading: "こうえん", surface: "公演")
        let correction = Term(reading: "かいぎ", surface: "会議")

        let result = self.plan(matched: [term], position: 11, corrections: [correction])

        XCTAssertFalse(result.matched)
        XCTAssertFalse(result.usesCheckpoint)
        XCTAssertEqual(result.hints, [correction])
    }

    func testReplayedTermsDoNotOverrideLearnedSpellings() {
        let learned = Term(reading: "はし", surface: "橋")
        let indexed = Term(reading: "かみ", surface: "紙")
        let recovered = Term(reading: "あめ", surface: "飴")

        let result = self.plan(
            learned: [learned],
            userDictionary: [
                Term(reading: "はし", surface: "箸"),
                Term(reading: "あめ", surface: "雨"),
                Term(reading: "くも", surface: "蜘蛛"),
            ],
            corrections: [Term(reading: "はし", surface: "端"), indexed, recovered],
            checkpoints: [indexed]
        )

        XCTAssertEqual(result.hints, [recovered, Term(reading: "くも", surface: "蜘蛛")])
        XCTAssertTrue(result.preferredLearnedTerms.isEmpty)
    }

    func testMatchedCheckpointPrefersItsLearnedSpellingOverTheUserDictionary() {
        let learned = Term(reading: "はし", surface: "橋")
        let unlearned = Term(reading: "くも", surface: "雲")

        let result = self.plan(
            matched: [learned, unlearned],
            position: 4,
            learned: [learned],
            userDictionary: [Term(reading: "はし", surface: "箸"), Term(reading: "くも", surface: "蜘蛛")],
            corrections: [Term(reading: "あめ", surface: "飴")]
        )

        XCTAssertEqual(result.preferredLearnedTerms, [learned])
        XCTAssertEqual(result.hints, [])
    }

    func testEvaluationKeysSeparateMemoizedResults() {
        let cache = ZenzaiMemoizationCache()
        var evaluationKey = ZenzEvaluationCacheKey(
            prompt: "prompt",
            candidateTextForEvaluation: "候補",
            originalCandidateText: "候補",
            prefixConstraint: .init([]),
            requestRichCandidates: false,
            reusesAddressedPrefix: false,
            candidateSegments: [.init(word: "候補", ruby: "コウホ", isLearned: false)]
        )
        var resolvedKey = ZenzResolvedConversionCacheKey(
            input: [],
            convertTarget: "こうほ",
            convertTargetCursorPosition: nil,
            keyboardLanguage: .ja_JP,
            versionDependentConfig: .v3(.init()),
            prefixConstraint: .init([]),
            inferenceLimit: 1,
            evaluationConvertTarget: "こうほ"
        )
        let resolved = ZenzResolvedConversion(
            resultPrevs: [],
            resultLatticeHead: ZenzResolvedLatticeHead(nodes: []),
            prefixConstraint: .init([]),
            satisfyingCandidate: Candidate(text: "候補", value: 0, composingCount: .inputCount(0), lastMid: 0, data: [])
        )
        evaluationKey.checkpointID = .live(1)
        resolvedKey.checkpointID = .live(1)
        cache.cacheEvaluation(.wholeResult("cached"), for: evaluationKey)
        cache.cacheResolvedConversion(resolved, for: resolvedKey)

        XCTAssertNotNil(cache.cachedEvaluation(for: evaluationKey))
        XCTAssertNotNil(cache.cachedResolvedConversion(for: resolvedKey))
        let otherKeys: [ZenzEvaluationHistoryKey] = [
            .none, .live(2), .checkpoint(store: 1, id: 1), .userDictionary(1),
        ]
        for otherKey in otherKeys {
            evaluationKey.checkpointID = otherKey
            resolvedKey.checkpointID = otherKey
            XCTAssertNil(cache.cachedEvaluation(for: evaluationKey), "\(otherKey)")
            XCTAssertNil(cache.cachedResolvedConversion(for: resolvedKey), "\(otherKey)")
        }
    }

    func testHistorySerialsDoNotRepeat() {
        let first = ZenzHistorySerial.next()
        let second = ZenzHistorySerial.next()

        XCTAssertNotEqual(first, second)
    }

    #if Zenzai || ZenzaiCPU
    func testEvaluationAfterSwitchingHistoryMatchesFreshContexts() throws {
        guard let model = ProcessInfo.processInfo.environment["AZK_TEST_NAGAMOCHI_MODEL"] else {
            throw XCTSkip("Set AZK_TEST_NAGAMOCHI_MODEL to a Nagamochi GGUF to run this test")
        }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ZenzCorrectionHistoryTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        loadGGMLBackends(from: ProcessInfo.processInfo.environment["GGML_BACKEND_DIR"])

        typealias Record = KanaKanjiConverter.ZenzaiHistoryRecord
        let performance = Term(reading: "コウエン", surface: "公演")
        let meeting = Term(reading: "カイギ", surface: "懐疑")
        let replayed = Term(reading: "ヨシダ", surface: "葭田")
        // 同じトークン列でもバッチの区切りでlogitsが変わるため、比較先も同じ区切りで追記する
        var batches: [[Record]] = [
            [
                .confirmation(surface: "今日は京都の劇場へ行きます。"),
                .correction(reading: performance.reading, surface: performance.surface),
            ],
            [
                .confirmation(surface: "明日は東京で打ち合わせです。"),
                .correction(reading: meeting.reading, surface: meeting.surface),
            ],
            [.correction(reading: "ヤマ", surface: "耶麻")],
        ]

        let performanceContext = KanaKanjiConverter.ZenzaiCheckpointContext(documentID: "performance")
        let meetingContext = KanaKanjiConverter.ZenzaiCheckpointContext(documentID: "meeting")

        let warm = try ZenzContext.createContext(path: model)
        XCTAssertTrue(try warm.configureCorrectionCheckpoints(directoryURL: directory, compressesStates: false))
        for (batch, context) in zip(batches, [performanceContext, meetingContext, nil]) {
            XCTAssertTrue(try warm.appendHistory(batch, checkpointContext: context))
        }
        XCTAssertFalse(try warm.appendHistory([.confirmation(surface: "帰りに本を買いました。")], checkpointContext: nil))

        let tokens = warm.encodeRaw("\u{EE00}コウエンデアソブ\u{EE01}", addBOS: true)
        func scores(_ context: ZenzContext) throws -> [Float] {
            let logits = try XCTUnwrap(context.evaluationLogits(tokens: tokens, startOffset: tokens.count - 1))
            return Array(UnsafeBufferPointer(start: logits, count: context.vocabSize))
        }
        func freshScores(_ batches: [[Record]]) throws -> [Float] {
            let cold = try ZenzContext.createContext(path: model)
            for batch in batches {
                XCTAssertTrue(try cold.appendHistory(batch, checkpointContext: nil))
            }
            return try scores(cold)
        }
        func difference(_ lhs: [Float], _ rhs: [Float]) -> Float {
            zip(lhs, rhs).map { abs($0 - $1) }.max() ?? .infinity
        }
        func assertMatches(_ expected: [Float], _ label: String, line: UInt = #line) throws {
            let actual = try scores(warm)
            XCTAssertLessThan(difference(actual, expected), 0.05, label, line: line)
        }
        func select(
            _ reading: String,
            _ context: KanaKanjiConverter.ZenzaiCheckpointContext?,
            userDictionary: [Term] = []
        ) -> ZenzHistorySelection {
            warm.selectHistoryCheckpoint(
                reading: reading, context: context, learnedTerms: [],
                userDictionaryTerms: userDictionary, learnedCorrectionTerms: []
            )
        }

        var live = try freshScores(batches)
        let atPerformance = try freshScores(Array(batches.prefix(1)))
        let atMeeting = try freshScores(Array(batches.prefix(2)))
        let empty = try freshScores([])
        let withReplay = try freshScores([[.correction(reading: replayed.reading, surface: replayed.surface)]])
        // 土台の取り違えを検出できるよう、状態ごとのlogitsが区別できることを確認する
        XCTAssertGreaterThan(difference(live, atPerformance), 0.05)
        XCTAssertGreaterThan(difference(atPerformance, atMeeting), 0.05)
        XCTAssertGreaterThan(difference(live, empty), 0.05)
        XCTAssertGreaterThan(difference(live, withReplay), 0.05)
        XCTAssertGreaterThan(difference(empty, withReplay), 0.05)

        try assertMatches(live, "latest")
        let liveKey = warm.evaluationHistoryKey

        XCTAssertTrue(select(performance.reading, performanceContext).restored)
        try assertMatches(atPerformance, "first checkpoint")
        XCTAssertTrue(select(meeting.reading, meetingContext).restored)
        try assertMatches(atMeeting, "second checkpoint")
        XCTAssertTrue(select(performance.reading, performanceContext).restored)
        try assertMatches(atPerformance, "first checkpoint again")

        XCTAssertEqual(warm.selectNoHistory().checkpointID, ZenzEvaluationHistoryKey.none)
        XCTAssertEqual(warm.evaluationHistoryKey, ZenzEvaluationHistoryKey.none)
        try assertMatches(empty, "no history")

        XCTAssertTrue(select(performance.reading, performanceContext).restored)
        XCTAssertEqual(select("ゼンゼン", meetingContext).checkpointID, ZenzEvaluationHistoryKey.none)
        try assertMatches(empty, "unmatched reading")

        let replay = select("ゼンゼン", nil, userDictionary: [replayed])
        XCTAssertEqual(replay.userDictionaryTerms, [replayed])
        XCTAssertNotEqual(replay.checkpointID, liveKey)
        try assertMatches(withReplay, "user dictionary replay")
        XCTAssertEqual(select("ゼンゼン", nil, userDictionary: [replayed]).checkpointID, replay.checkpointID)

        let schedule = Term(reading: "ヨテイ", surface: "予程")
        let added = Record.correction(reading: schedule.reading, surface: schedule.surface)
        let scheduleContext = KanaKanjiConverter.ZenzaiCheckpointContext(documentID: "schedule")
        let checkpointKey = select(performance.reading, performanceContext).checkpointID
        XCTAssertTrue(try warm.appendHistory([added], checkpointContext: scheduleContext))
        batches.append([added])
        live = try freshScores(batches)
        XCTAssertEqual(warm.evaluationHistoryKey, checkpointKey)
        try assertMatches(atPerformance, "checkpoint after appending")

        let latest = select(schedule.reading, scheduleContext)
        XCTAssertTrue(latest.matched)
        XCTAssertFalse(latest.restored)
        XCTAssertNotEqual(latest.checkpointID, liveKey)
        try assertMatches(live, "latest correction")

        XCTAssertTrue(try warm.appendHistory([added], checkpointContext: nil))
        batches.append([added])
        XCTAssertNotEqual(warm.evaluationHistoryKey, latest.checkpointID)
        live = try freshScores(batches)
        try assertMatches(live, "latest key after appending")

        let state = try XCTUnwrap(warm.snapshotCorrectionHistory())
        let restored = try ZenzContext.createContext(path: model)
        XCTAssertTrue(restored.restoreCorrectionHistory(state))
        XCTAssertLessThan(difference(try scores(restored), live), 0.05)

        // 最新の訂正に一致した後で別の訂正を追記すると、同じ選択でも土台がチェックポイントへ変わる
        XCTAssertTrue(try warm.appendHistory([added], checkpointContext: scheduleContext))
        let onLatest = select(schedule.reading, scheduleContext, userDictionary: [replayed])
        XCTAssertEqual(onLatest.userDictionaryTerms, [replayed])
        XCTAssertFalse(onLatest.restored)
        XCTAssertTrue(try warm.appendHistory([.correction(reading: "ヤマ", surface: "耶麻")], checkpointContext: nil))
        let onCheckpoint = select(schedule.reading, scheduleContext, userDictionary: [replayed])
        XCTAssertTrue(onCheckpoint.restored)
        XCTAssertNotEqual(onCheckpoint.checkpointID, onLatest.checkpointID)

        warm.discardCorrectionHistory()
        try assertMatches(empty, "discarded")
    }
    #endif
}
