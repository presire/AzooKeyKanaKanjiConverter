@testable import KanaKanjiConverterModule
import XCTest

/// Zenzaiの候補評価で、予測トークンと候補のトークンの区切りだけが食い違う場合の判定を検証する
///
/// 実モデルは使わず、ZenzCandidateEvaluator.argmaxPieceAlignment(candidateRemainder:candidatePiece:maxPiece:) を直接検証する
/// 長い候補の先頭のみを先に評価する範囲 (headEvaluationEnd) も検証する
final class HazkeyZenzaiTokenBoundaryTests: XCTestCase {
    private func alignment(remainder: String, candidate: String, max: [UInt8]) -> ZenzCandidateEvaluator.ArgmaxPieceAlignment {
        ZenzCandidateEvaluator.argmaxPieceAlignment(
            candidateRemainder: Array(remainder.utf8),
            candidatePiece: Array(candidate.utf8),
            maxPiece: max
        )
    }

    /// 予測「短」が候補のトークン「短期」の先頭なら、残りを区切り直す
    func testShorterPredictionRetokenizes() {
        XCTAssertEqual(alignment(remainder: "短期的な", candidate: "短期", max: Array("短".utf8)), .retokenize(remainder: "期的な"))
    }

    /// 予測「にした」が候補のトークン「に」より長くても、候補の残りの先頭なら区切り直す
    func testLongerPredictionRetokenizes() {
        XCTAssertEqual(alignment(remainder: "にしたもの", candidate: "に", max: Array("にした".utf8)), .retokenize(remainder: "もの"))
        XCTAssertEqual(alignment(remainder: "にした", candidate: "に", max: Array("にした".utf8)), .retokenize(remainder: ""))
    }

    /// 予測が候補の残りと食い違う場合と、候補が予測より短い場合は区切り直さない
    func testDivergentPredictionIsMismatch() {
        XCTAssertEqual(alignment(remainder: "からホクトラ", candidate: "から", max: Array("から北".utf8)), .mismatch)
        XCTAssertEqual(alignment(remainder: "から", candidate: "から", max: Array("から北".utf8)), .mismatch)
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
