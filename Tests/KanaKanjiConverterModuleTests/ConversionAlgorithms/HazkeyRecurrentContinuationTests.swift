// [Hazkey Community Patch]
// 再帰型モデル (Nagamochi / RWKV-7) で前回の状態から続けて推論してよい範囲を検証する
// 再帰型の状態は途中の位置へ巻き戻せないため、前回の入力が今回の真の先頭部分で、かつロジットの開始位置を越えないときだけ続ける
@testable import KanaKanjiConverterModule
import XCTest

/// `ZenzContext.recurrentContinuation(previous:current:logitsStart:)` と固定接頭辞の境界の回帰テストをまとめる
final class HazkeyRecurrentContinuationTests: XCTestCase {
    /// 前回の入力が今回の真の先頭部分で、ロジットの開始位置以前に収まれば、前回の長さから続ける
    func testContinuesFromPreviousWhenItIsATruePrefix() {
        XCTAssertEqual(ZenzContext.recurrentContinuation(previous: [1, 2, 3], current: [1, 2, 3, 4, 5], logitsStart: 3), 3)
        XCTAssertEqual(ZenzContext.recurrentContinuation(previous: [1, 2], current: [1, 2, 3, 4], logitsStart: 3), 2)
    }

    /// 先頭が食い違う、同じ長さ、短くなった、前回が空のいずれかなら、状態を消して最初から推論する
    func testRestartsWhenPreviousIsNotATruePrefix() {
        XCTAssertEqual(ZenzContext.recurrentContinuation(previous: [1, 9, 3], current: [1, 2, 3, 4], logitsStart: 3), 0)
        XCTAssertEqual(ZenzContext.recurrentContinuation(previous: [1, 2, 3], current: [1, 2, 3], logitsStart: 3), 0)
        XCTAssertEqual(ZenzContext.recurrentContinuation(previous: [1, 2, 3, 4], current: [1, 2, 3], logitsStart: 2), 0)
        XCTAssertEqual(ZenzContext.recurrentContinuation(previous: [], current: [1, 2, 3], logitsStart: 0), 0)
    }

    /// 前回の入力がロジットの開始位置を越えるなら、必要な位置のロジットを得られないため最初から推論する
    func testRestartsWhenPreviousPassesTheLogitsStart() {
        XCTAssertEqual(ZenzContext.recurrentContinuation(previous: [1, 2, 3], current: [1, 2, 3, 4, 5], logitsStart: 2), 0)
    }

    /// 固定接頭辞は条件・文脈と入力タグU+EE00までで、読みと出力タグを含まない
    func testStablePrefixEndsAtTheInputTag() {
        XCTAssertEqual(
            ZenzPromptBuilder.recurrentStablePrefix(of: "\u{EE04}電子回路\u{EE02}左\u{EE07}右\u{EE00}カンジ\u{EE01}"),
            "\u{EE04}電子回路\u{EE02}左\u{EE07}右\u{EE00}"
        )
        XCTAssertEqual(ZenzPromptBuilder.recurrentStablePrefix(of: "\u{EE00}カンジ\u{EE01}"), "\u{EE00}")
        XCTAssertNil(ZenzPromptBuilder.recurrentStablePrefix(of: "カンジ\u{EE01}"))
    }
}
