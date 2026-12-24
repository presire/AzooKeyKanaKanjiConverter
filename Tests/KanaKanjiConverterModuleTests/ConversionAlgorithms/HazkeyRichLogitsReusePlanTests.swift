// [Hazkey Community Patch]
// 候補一覧用の評価で前回のロジット行を再利用する範囲を検証する
// 範囲はプロンプトが同じかどうかではなく、トークン列が実際に一致した長さで決まる
@testable import KanaKanjiConverterModule
import XCTest

/// ZenzContext.richLogitsReusePlanの回帰テストをまとめる
final class HazkeyRichLogitsReusePlanTests: XCTestCase {
    private func plan(
        previous: [Int32],
        previousStart: Int,
        tokens: [Int32],
        start: Int
    ) -> ZenzContext.RichLogitsReusePlan? {
        ZenzContext.richLogitsReusePlan(
            previousTokens: previous,
            previousLogitsStart: previousStart,
            tokens: tokens,
            logitsStart: start
        )
    }

    /// 実際に一致したトークン長までの再利用と、再利用しない条件を検証する
    func testRichLogitsReusePlan() {
        let cases: [(previous: [Int32], previousStart: Int, tokens: [Int32], start: Int, expected: ZenzContext.RichLogitsReusePlan?)] = [
            ([1, 2, 3, 4, 5, 6], 2, [1, 2, 3, 4, 9, 9, 9], 2, ZenzContext.RichLogitsReusePlan(feedStart: 4)),
            // 今回のトークン列が前回の先頭部分、または前回と同じなら、全ての位置で再利用する
            ([1, 2, 3, 4, 5, 6], 2, [1, 2, 3, 4], 2, ZenzContext.RichLogitsReusePlan(feedStart: 4)),
            ([1, 2, 3, 4], 2, [1, 2, 3, 4], 2, ZenzContext.RichLogitsReusePlan(feedStart: 4)),
            ([1, 2, 3, 4, 5], 2, [1, 2, 3, 7, 8], 3, nil),
            ([1, 2, 3, 4, 5], 2, [1, 2, 9, 9, 9], 2, nil),
            ([], 0, [1, 2, 3], 0, nil),
            ([1, 2, 3, 4, 5, 6], 3, [1, 2, 3, 4, 5, 6], 2, nil),
            ([1, 2, 3, 4, 5, 6], 1, [1, 2, 3, 4, 5, 7], 3, ZenzContext.RichLogitsReusePlan(feedStart: 5)),
        ]
        for testCase in cases {
            XCTAssertEqual(
                plan(
                    previous: testCase.previous,
                    previousStart: testCase.previousStart,
                    tokens: testCase.tokens,
                    start: testCase.start
                ),
                testCase.expected,
                "previous=\(testCase.previous) previousStart=\(testCase.previousStart) tokens=\(testCase.tokens) start=\(testCase.start)"
            )
        }
    }
}

/// RichLogitsRowStore (候補一覧用の評価のロジット行の保持) の回帰テストをまとめる
///
/// 各行の値は位置の100倍に列を足した値とし、集めた行が正しい位置のものかを値で確かめる
final class HazkeyRichLogitsRowStoreTests: XCTestCase {
    private let width = 3

    /// 指定した位置の範囲の行を並べた値
    private func rows(_ positions: Range<Int>) -> [Float] {
        positions.flatMap { position in (0..<width).map { Float(position * 100 + $0) } }
    }

    /// 領域の先頭から指定した行数を読む
    private func read(_ buffer: UnsafeMutablePointer<Float>?, rowCount count: Int) -> [Float]? {
        buffer.map { Array(UnsafeBufferPointer(start: $0, count: count * width)) }
    }

    /// 位置が今回の開始位置からトークン列の末尾までの行を、再利用する行と今回計算した行から集める
    private func assemble(
        _ store: RichLogitsRowStore,
        tokens: [Int32],
        start: Int,
        reused: RichLogitsRowStore.ReusedRows?
    ) -> UnsafeMutablePointer<Float>? {
        let freshStart = start + (reused?.rowCount ?? 0)
        let fresh = rows(freshStart..<tokens.count)
        return fresh.withUnsafeBufferPointer {
            store.assemble(tokens: tokens, logitsStart: start, reusedRows: reused, freshRows: fresh.isEmpty ? nil : $0.baseAddress)
        }
    }

    /// 再利用しない時は、今回計算した行をそのまま並べて記録する
    func testAssembleWithoutReuseCopiesFreshRows() {
        let store = RichLogitsRowStore(rowWidth: width)
        let buffer = assemble(store, tokens: [1, 2, 3, 4], start: 1, reused: nil)
        XCTAssertEqual(read(buffer, rowCount: 3), rows(1..<4))
        XCTAssertEqual(store.record?.tokens, [1, 2, 3, 4])
        XCTAssertEqual(store.record?.logitsStart, 1)
    }

    /// 領域を広げ直しても再利用する行が残り、その後ろに今回計算した行が並ぶ
    func testGrowingTheBufferKeepsReusedRows() {
        let store = RichLogitsRowStore(rowWidth: width)
        _ = assemble(store, tokens: [1, 2, 3], start: 1, reused: nil)
        XCTAssertEqual(store.capacity, 2 * width)
        let buffer = assemble(store, tokens: [1, 2, 3, 4, 5, 6], start: 1, reused: .init(previousLogitsStart: 1, rowCount: 2))
        XCTAssertEqual(store.capacity, 5 * width)
        XCTAssertEqual(read(buffer, rowCount: 5), rows(1..<6))
    }

    /// 今回の開始位置が後ろへずれた時は、前回の行を詰めてから今回計算した行を並べる (広げ直しも同時に起きる)
    func testShiftedStartMovesReusedRowsToTheFront() {
        let store = RichLogitsRowStore(rowWidth: width)
        _ = assemble(store, tokens: [1, 2, 3, 4, 5], start: 1, reused: nil)
        let buffer = assemble(store, tokens: [1, 2, 3, 4, 5, 6, 7, 8, 9], start: 3, reused: .init(previousLogitsStart: 1, rowCount: 2))
        XCTAssertEqual(read(buffer, rowCount: 6), rows(3..<9))
    }

    /// 全ての行を再利用する時は、今回計算した行が無くてよい
    func testFullReuseNeedsNoFreshRows() {
        let store = RichLogitsRowStore(rowWidth: width)
        _ = assemble(store, tokens: [1, 2, 3, 4, 5], start: 1, reused: nil)
        let buffer = store.assemble(tokens: [1, 2, 3, 4], logitsStart: 2, reusedRows: .init(previousLogitsStart: 1, rowCount: 2), freshRows: nil)
        XCTAssertEqual(read(buffer, rowCount: 2), rows(2..<4))
    }

    /// 前回の行が足りない、または今回計算した行が無い時は集めず、記録も捨てる
    func testAssembleRejectsMissingRows() {
        let store = RichLogitsRowStore(rowWidth: width)
        _ = assemble(store, tokens: [1, 2, 3], start: 1, reused: nil)
        XCTAssertNil(store.assemble(tokens: [1, 2, 3, 4, 5], logitsStart: 1, reusedRows: .init(previousLogitsStart: 1, rowCount: 3), freshRows: nil))
        XCTAssertNil(store.record)
        _ = assemble(store, tokens: [1, 2, 3], start: 1, reused: nil)
        XCTAssertNil(store.assemble(tokens: [1, 2, 3, 4], logitsStart: 1, reusedRows: .init(previousLogitsStart: 1, rowCount: 2), freshRows: nil))
        XCTAssertNil(store.assemble(tokens: [1, 2, 3, 4], logitsStart: 1, reusedRows: .init(previousLogitsStart: 2, rowCount: 1), freshRows: nil))
    }

    /// 解放した後は前回の行が無いため、再利用しようとしても集めない
    func testReleaseDropsRowsAndRecord() {
        let store = RichLogitsRowStore(rowWidth: width)
        _ = assemble(store, tokens: [1, 2, 3], start: 1, reused: nil)
        store.release()
        XCTAssertEqual(store.capacity, 0)
        XCTAssertNil(store.record)
        XCTAssertNil(assemble(store, tokens: [1, 2, 3, 4], start: 1, reused: .init(previousLogitsStart: 1, rowCount: 2)))
    }

    /// 候補一覧用の評価が続く時は、一致した範囲を再利用する計画を返し、記録を捨てる
    func testRichEvaluationAfterRichEvaluationReuses() {
        let store = RichLogitsRowStore(rowWidth: width)
        _ = assemble(store, tokens: [1, 2, 3, 4, 5], start: 1, reused: nil)
        let start = store.beginInference(isEvaluationSequence: true, isRichEvaluation: true, reuseEnabled: true, kvTokens: [1, 2, 3, 4, 5], tokens: [1, 2, 3, 9], logitsStart: 1)
        XCTAssertEqual(start, .init(keepsRows: true, reusePlan: .init(feedStart: 3), previousLogitsStart: 1))
        XCTAssertNil(store.record)
    }

    /// 通常の評価を挟むと、記録を捨てて領域も解放し、次の候補一覧用の評価では再利用しない
    func testNonRichEvaluationDiscardsRecordAndReleasesBuffer() {
        let store = RichLogitsRowStore(rowWidth: width)
        _ = assemble(store, tokens: [1, 2, 3, 4, 5], start: 1, reused: nil)
        let plain = store.beginInference(isEvaluationSequence: true, isRichEvaluation: false, reuseEnabled: true, kvTokens: [1, 2, 3, 4, 5], tokens: [1, 2, 3, 4, 5], logitsStart: 1)
        XCTAssertEqual(plain, .init(keepsRows: false, reusePlan: nil, previousLogitsStart: nil))
        XCTAssertEqual(store.capacity, 0)
        let rich = store.beginInference(isEvaluationSequence: true, isRichEvaluation: true, reuseEnabled: true, kvTokens: [1, 2, 3, 4, 5], tokens: [1, 2, 3, 4, 5], logitsStart: 1)
        XCTAssertEqual(rich, .init(keepsRows: true, reusePlan: nil, previousLogitsStart: nil))
    }

    /// 再利用を無効にすると、行を保持せず領域も解放する (元のllama_get_logitsをそのまま使用する)
    func testDisabledReuseKeepsNoRows() {
        let store = RichLogitsRowStore(rowWidth: width)
        _ = assemble(store, tokens: [1, 2, 3, 4, 5], start: 1, reused: nil)
        let start = store.beginInference(isEvaluationSequence: true, isRichEvaluation: true, reuseEnabled: false, kvTokens: [1, 2, 3, 4, 5], tokens: [1, 2, 3, 4, 5], logitsStart: 1)
        XCTAssertEqual(start, .init(keepsRows: false, reusePlan: nil, previousLogitsStart: nil))
        XCTAssertEqual(store.capacity, 0)
        XCTAssertNil(store.record)
    }

    /// 入力予測用シーケンスの推論を挟んでも、記録と行は残り、次の候補一覧用の評価で再利用する
    func testInputPredictionSequenceKeepsRecord() {
        let store = RichLogitsRowStore(rowWidth: width)
        _ = assemble(store, tokens: [1, 2, 3, 4, 5], start: 1, reused: nil)
        let other = store.beginInference(isEvaluationSequence: false, isRichEvaluation: false, reuseEnabled: true, kvTokens: [7, 8], tokens: [7, 8, 9], logitsStart: 2)
        XCTAssertEqual(other, .init(keepsRows: false, reusePlan: nil, previousLogitsStart: nil))
        XCTAssertEqual(store.record?.tokens, [1, 2, 3, 4, 5])
        let rich = store.beginInference(isEvaluationSequence: true, isRichEvaluation: true, reuseEnabled: true, kvTokens: [1, 2, 3, 4, 5], tokens: [1, 2, 3, 4, 5], logitsStart: 1)
        XCTAssertEqual(rich.reusePlan, .init(feedStart: 5))
    }

    /// KVキャッシュの内容が記録と食い違う (別のシーケンスから写した、失敗で巻き戻した等) 時は再利用しない
    func testMismatchedKVCacheIsNotReused() {
        let store = RichLogitsRowStore(rowWidth: width)
        _ = assemble(store, tokens: [1, 2, 3, 4, 5], start: 1, reused: nil)
        let start = store.beginInference(isEvaluationSequence: true, isRichEvaluation: true, reuseEnabled: true, kvTokens: [1, 2], tokens: [1, 2, 3, 4, 5], logitsStart: 1)
        XCTAssertEqual(start, .init(keepsRows: true, reusePlan: nil, previousLogitsStart: nil))
    }
}
