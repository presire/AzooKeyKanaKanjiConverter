@testable import KanaKanjiConverterModule
import XCTest

// [Hazkey Community Patch]
/// Zenzaiの候補評価で、予測トークンと候補のトークンの区切りのみが食い違う場合の判定を検証する
///
/// 実モデルは使用せず、ZenzCandidateEvaluator.argmaxPieceAlignment(candidateRemainder:candidatePiece:maxPiece:)を直接検証する
/// 長い候補の先頭のみを先に評価する範囲 (headEvaluationEnd) も検証する
final class HazkeyZenzaiTokenBoundaryTests: XCTestCase {
    private func alignment(remainder: String, candidate: String, max: [UInt8]) -> ZenzCandidateEvaluator.ArgmaxPieceAlignment {
        ZenzCandidateEvaluator.argmaxPieceAlignment(
            candidateRemainder: Array(remainder.utf8),
            candidatePiece: Array(candidate.utf8),
            maxPiece: max
        )
    }

    /// 予測トークンが候補の残りの先頭と一致すれば区切り直し、一致しなければ不一致を返す
    func testArgmaxPieceAlignmentRetokenizesOrMismatches() {
        let cases: [
            (
                remainder: String,
                candidate: String,
                max: String,
                expected: ZenzCandidateEvaluator.ArgmaxPieceAlignment,
                label: String
            )
        ] = [
            ("短期的な", "短期", "短", .retokenize(remainder: "期的な"), "shorter prediction"),
            ("にしたもの", "に", "にした", .retokenize(remainder: "もの"), "longer prediction with remaining candidate"),
            ("にした", "に", "にした", .retokenize(remainder: ""), "longer prediction consumes candidate"),
            ("からホクトラ", "から", "から北", .mismatch, "divergent prediction"),
            ("から", "から", "から北", .mismatch, "candidate shorter than prediction"),
        ]
        for testCase in cases {
            XCTAssertEqual(
                alignment(
                    remainder: testCase.remainder,
                    candidate: testCase.candidate,
                    max: Array(testCase.max.utf8)
                ),
                testCase.expected,
                testCase.label
            )
        }
    }

    /// 予測が文字の途中で切れるバイト片なら区切り直さない
    func testByteFallbackPredictionIsMismatch() {
        let bytes = Array("短期".utf8)
        XCTAssertEqual(alignment(remainder: "短期", candidate: "短期", max: [bytes[0]]), .mismatch)
    }

    /// 残りが32トークンを超える時のみ、先頭の4トークンを先に評価する
    func testLongCandidateEvaluatesHeadFirst() {
        XCTAssertEqual(ZenzCandidateEvaluator.headEvaluationEnd(logitsStartIndex: 100, lastTokenIndex: 132), 132)
        XCTAssertEqual(ZenzCandidateEvaluator.headEvaluationEnd(logitsStartIndex: 100, lastTokenIndex: 133), 104)
    }
}
