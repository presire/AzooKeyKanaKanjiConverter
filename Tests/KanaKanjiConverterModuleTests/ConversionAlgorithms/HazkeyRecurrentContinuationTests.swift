// [Hazkey Community Patch]
// 再帰型モデル (Nagamochi / RWKV-7) で前回の状態から続けて推論してよい範囲を検証する
// 再帰型の状態は途中の位置へ巻き戻せないため、前回の入力が今回の真の先頭部分で、かつロジットの開始位置を越えない時のみ続ける
@testable import KanaKanjiConverterModule
import XCTest

/// ZenzContext.recurrentContinuationと固定接頭辞の境界の回帰テストをまとめる
final class HazkeyRecurrentContinuationTests: XCTestCase {
    /// 前回の入力が今回の真の先頭部分でロジットの開始位置以前に収まる場合のみ前回の長さから続け、それ以外は0から推論する
    func testRecurrentContinuation() {
        let cases: [(previous: [Int32], current: [Int32], logitsStart: Int, expected: Int)] = [
            // 前回の入力が今回の真の先頭部分で、ロジットの開始位置以前に収まる
            ([1, 2, 3], [1, 2, 3, 4, 5], 3, 3),
            ([1, 2], [1, 2, 3, 4], 3, 2),
            // 先頭が食い違う、同じ長さ、短くなった、前回が空
            ([1, 9, 3], [1, 2, 3, 4], 3, 0),
            ([1, 2, 3], [1, 2, 3], 3, 0),
            ([1, 2, 3, 4], [1, 2, 3], 2, 0),
            ([], [1, 2, 3], 0, 0),
            // 前回の入力がロジットの開始位置を越える
            ([1, 2, 3], [1, 2, 3, 4, 5], 2, 0),
        ]
        for testCase in cases {
            XCTAssertEqual(
                ZenzContext.recurrentContinuation(
                    previous: testCase.previous,
                    current: testCase.current,
                    logitsStart: testCase.logitsStart
                ),
                testCase.expected,
                "previous=\(testCase.previous) current=\(testCase.current) logitsStart=\(testCase.logitsStart)"
            )
        }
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
