import Foundation
@testable import KanaKanjiConverterModule
import XCTest

// [Hazkey Community Patch]
final class HazkeyJinenSubwordAlignmentTests: XCTestCase {
    private let identity: (String) -> String = { $0 }
    private let nfkc: (String) -> String = { $0.hazkeyNFKC }
    private let zenzNormalize: (String) -> String = {
        $0.replacingOccurrences(of: " ", with: "\u{3000}").replacingOccurrences(of: "\n", with: "")
    }

    private func element(
        _ word: String,
        _ ruby: String,
        metadata: DicdataElementMetadata = .empty
    ) -> DicdataElement {
        DicdataElement(
            word: word,
            ruby: ruby,
            cid: CIDData.一般名詞.cid,
            mid: MIDData.一般.mid,
            value: -10,
            metadata: metadata
        )
    }

    private func learned(_ word: String, _ ruby: String) -> DicdataElement {
        self.element(word, ruby, metadata: .isLearned)
    }

    private func pieces(_ parts: [String]) -> [[UInt8]] {
        parts.map { Array($0.utf8) }
    }

    // MARK: - F1: learnedTokenPriorities

    func testLearnedPrioritiesAlignAcrossSubwordMerge() {
        let kouen = self.learned("公演", "コウエン")
        let data = [
            self.element("日本", "ニホン"),
            self.element("語", "ゴ"),
            self.element("の", "ノ"),
            kouen,
        ]
        let expected = logf(ZenzCandidateEvaluator.learningPriority(data: kouen))
        let cases: [(pieces: [String], normalize: (String) -> String, expected: [Float], label: String)] = [
            (["日本語の", "公演"], self.nfkc, [0, expected], "subword merge"),
            (["日", "本", "語", "の", "公", "演"], self.zenzNormalize, [0, 0, 0, 0, expected, expected], "per-character tokens for zenz"),
        ]
        for testCase in cases {
            let priorities = ZenzCandidateEvaluator.learnedTokenPriorities(
                candidateText: "日本語の公演",
                data: data,
                candidateTokenPieces: self.pieces(testCase.pieces),
                normalize: testCase.normalize
            )
            XCTAssertEqual(priorities?.count, testCase.expected.count, testCase.label)
            for (index, expectedValue) in testCase.expected.enumerated() {
                XCTAssertEqual(
                    priorities?[index] ?? -1,
                    expectedValue,
                    accuracy: 1e-5,
                    "\(testCase.label) index \(index)"
                )
            }
        }
    }

    func testLearnedPrioritiesDoNotBoostTokenStraddlingNormalAndLearnedWord() {
        let kouen = self.learned("公演", "コウエン")
        let data = [
            self.element("の", "ノ"),
            kouen,
        ]
        let priorities = ZenzCandidateEvaluator.learnedTokenPriorities(
            candidateText: "の公演",
            data: data,
            candidateTokenPieces: self.pieces(["の公", "演"]),
            normalize: self.nfkc
        )
        let expected = logf(ZenzCandidateEvaluator.learningPriority(data: kouen))
        XCTAssertEqual(priorities?.count, 2)
        XCTAssertEqual(priorities?[0], 0)
        XCTAssertEqual(priorities?[1] ?? -1, expected, accuracy: 1e-5)
    }

    func testLearnedPrioritiesUseMinPriorityAcrossAdjacentLearnedWords() {
        let shortLearned = self.learned("新", "シン")
        let longLearned = self.learned("幹線鉄道", "カンセンテツドウ")
        let data = [shortLearned, longLearned]
        let priorities = ZenzCandidateEvaluator.learnedTokenPriorities(
            candidateText: "新幹線鉄道",
            data: data,
            candidateTokenPieces: self.pieces(["新幹", "線鉄道"]),
            normalize: self.nfkc
        )
        let pShort = logf(ZenzCandidateEvaluator.learningPriority(data: shortLearned))
        let pLong = logf(ZenzCandidateEvaluator.learningPriority(data: longLearned))
        XCTAssertLessThan(pShort, pLong)
        XCTAssertEqual(priorities?.count, 2)
        XCTAssertEqual(priorities?[0] ?? -1, pShort, accuracy: 1e-5)
        XCTAssertEqual(priorities?[1] ?? -1, pLong, accuracy: 1e-5)
    }

    func testLearnedPrioritiesRespectLeadingDropCountAfterFixedPrefix() {
        let kouen = self.learned("公演", "コウエン")
        let data = [
            self.element("日本語の", "ニホンゴノ"),
            kouen,
        ]
        let priorities = ZenzCandidateEvaluator.learnedTokenPriorities(
            candidateText: "語の公演",
            data: data,
            candidateTokenPieces: self.pieces(["語の", "公演"]),
            normalize: self.nfkc
        )
        let expected = logf(ZenzCandidateEvaluator.learningPriority(data: kouen))
        XCTAssertEqual(priorities?.count, 2)
        XCTAssertEqual(priorities?[0], 0)
        XCTAssertEqual(priorities?[1] ?? -1, expected, accuracy: 1e-5)
    }

    func testLearnedPrioritiesReturnsNilWhenNoLearnedElementOrNormalizationMismatch() {
        let normalData = [
            self.element("日本語", "ニホンゴ"),
            self.element("の", "ノ"),
        ]
        XCTAssertNil(
            ZenzCandidateEvaluator.learnedTokenPriorities(
                candidateText: "日本語の",
                data: normalData,
                candidateTokenPieces: self.pieces(["日本語の"]),
                normalize: self.nfkc
            )
        )

        let learnedData = [self.learned("A B", "エービー")]
        XCTAssertNil(
            ZenzCandidateEvaluator.learnedTokenPriorities(
                candidateText: "A B",
                data: learnedData,
                candidateTokenPieces: self.pieces(["A", "\u{2581}", "B"]),
                normalize: self.nfkc
            )
        )
    }

    // MARK: - F2: reusableAddressedTokenCount

    func testReusableAddressedTokenCountSkipsExactLeadingSubwordTokens() {
        let cases: [(pieces: [String], constraint: String, normalize: (String) -> String, expected: Int, label: String)] = [
            (["ありがとう", "ご", "ざい", "ます"], "ありがと", self.nfkc, 0, "constraint ends inside leading token"),
            (["日本語の", "変換"], "日", self.nfkc, 0, "merged token is not skipped"),
            (["ありがとう", "ご", "ざい", "ます"], "ありがとう", self.nfkc, 1, "exact first token"),
            (["ありがとう", "ご", "ざい", "ます"], "ありがとうご", self.nfkc, 2, "exact first two tokens"),
            (["あ", "り", "が", "と", "う"], "ありがと", self.identity, 4, "per-character tokens"),
        ]
        for testCase in cases {
            let count = ZenzCandidateEvaluator.reusableAddressedTokenCount(
                candidateTokenPieces: self.pieces(testCase.pieces),
                prefixConstraint: Kana2Kanji.PrefixConstraint(Array(testCase.constraint.utf8)),
                normalize: testCase.normalize
            )
            XCTAssertEqual(count, testCase.expected, testCase.label)
        }
    }

    func testReusableAddressedTokenCountNormalizesConstraint() {
        let cases: [(pieces: [String], constraint: String, normalize: (String) -> String, expected: Int, label: String)] = [
            (["A", "B"], "Ａ", self.nfkc, 1, "jinen NFKC"),
            (["あ", "\u{3000}", "い"], "あ ", self.zenzNormalize, 2, "zenz space"),
        ]
        for testCase in cases {
            let count = ZenzCandidateEvaluator.reusableAddressedTokenCount(
                candidateTokenPieces: self.pieces(testCase.pieces),
                prefixConstraint: Kana2Kanji.PrefixConstraint(Array(testCase.constraint.utf8)),
                normalize: testCase.normalize
            )
            XCTAssertEqual(count, testCase.expected, testCase.label)
        }
    }

    func testHazkeyNFKCComposesHalfwidthVoicedKana() {
        XCTAssertEqual("ｶﾞｲﾄﾞ".hazkeyNFKC, "ガイド")
        XCTAssertEqual("ﾊﾟｿｺﾝ①Ａ".hazkeyNFKC, "パソコン1A")
        let count = ZenzCandidateEvaluator.reusableAddressedTokenCount(
            candidateTokenPieces: self.pieces(["ガイ", "ド"]),
            prefixConstraint: Kana2Kanji.PrefixConstraint(Array("ｶﾞｲﾄﾞ".utf8)),
            normalize: self.nfkc
        )
        XCTAssertEqual(count, 2)
    }

    /// 省略の対象の全文字が、単独でも前後に並べてもFoundationの正規化と同じバイト列になることを確かめる
    func testHazkeyNFKCSkipMatchesFoundationForEveryStableScalar() {
        let foundationNFKC: (String) -> String = {
            $0.decomposedStringWithCompatibilityMapping.precomposedStringWithCanonicalMapping
        }
        let stable = (0 ... 0x10FFFF).compactMap(Unicode.Scalar.init).filter(String.isNFKCStableScalar)
        let kana = stable.filter { $0.value < 0x3400 }
        for scalar in stable {
            let single = String(scalar)
            XCTAssertEqual(Array(single.hazkeyNFKC.utf8), Array(foundationNFKC(single).utf8), "U+\(String(scalar.value, radix: 16))")
        }
        for first in kana {
            for second in kana {
                let pair = String(first) + String(second)
                XCTAssertEqual(Array(pair.hazkeyNFKC.utf8), Array(foundationNFKC(pair).utf8), pair)
            }
        }
        for scalar in stable where scalar.value >= 0x3400 {
            let text = "か" + String(scalar) + "ー"
            XCTAssertEqual(Array(text.hazkeyNFKC.utf8), Array(foundationNFKC(text).utf8), text)
        }
    }

    /// NFKCで変化する文字を含む文字列は、従来どおり正規化されることを確かめる
    func testHazkeyNFKCNormalizesStringsWithUnstableScalars() {
        let foundationNFKC: (String) -> String = {
            $0.decomposedStringWithCompatibilityMapping.precomposedStringWithCanonicalMapping
        }
        let cases = ["゛", "゜", "か゛", "ゟ", "ヿ", "あ\u{3000}い", "\u{2F00}", "\u{FA19}", "ｶﾞ", "Ａ", "①", "㈱", "か\u{3099}", "A\u{030A}", "あ\u{0}ｶﾞ", "漢字ｶﾞかな"]
        for text in cases {
            XCTAssertFalse(text.unicodeScalars.allSatisfy(String.isNFKCStableScalar), text)
            XCTAssertEqual(Array(text.hazkeyNFKC.utf8), Array(foundationNFKC(text).utf8), text)
        }
        XCTAssertEqual("漢字ｶﾞ".hazkeyNFKC, "漢字ガ")
        XCTAssertEqual("が".hazkeyNFKC, "が")
    }

    func testReusableAddressedTokenCountReturnsZeroForInvalidUTF8Constraint() {
        let count = ZenzCandidateEvaluator.reusableAddressedTokenCount(
            candidateTokenPieces: self.pieces(["あ", "い"]),
            prefixConstraint: Kana2Kanji.PrefixConstraint([0xFF, 0xFE]),
            normalize: self.nfkc
        )
        XCTAssertEqual(count, 0)

        let emptyPieceCount = ZenzCandidateEvaluator.reusableAddressedTokenCount(
            candidateTokenPieces: [[], Array("あ".utf8)],
            prefixConstraint: Kana2Kanji.PrefixConstraint(Array("あ".utf8)),
            normalize: self.nfkc
        )
        XCTAssertEqual(emptyPieceCount, 0)
    }

    // MARK: - F3: ZenzContext.tokenizeWithRetry

    func testTokenizeWithRetryExpandsBufferWhenNegativeCountReturned() {
        var capacities: [Int32] = []
        let tokens = ZenzContext.tokenizeWithRetry(utf8Count: 1, addBOS: false) { buffer, capacity in
            capacities.append(capacity)
            if capacity < 3 {
                return -3
            }
            buffer[0] = 230
            buffer[1] = 154
            buffer[2] = 133
            return 3
        }
        XCTAssertEqual(capacities, [1, 3])
        XCTAssertEqual(tokens, [230, 154, 133])
    }

    func testTokenizeWithRetryHandlesEmptyInputWithoutBOS() {
        var called = false
        let tokens = ZenzContext.tokenizeWithRetry(utf8Count: 0, addBOS: false) { _, _ in
            called = true
            return 0
        }
        XCTAssertFalse(called)
        XCTAssertEqual(tokens, [])
    }

    func testTokenizeWithRetryRejectsFailureWithoutFabricatingBOS() {
        let repeatedNegative = ZenzContext.tokenizeWithRetry(utf8Count: 1, addBOS: false) { _, _ in
            -3
        }
        XCTAssertNil(repeatedNegative)

        let int32Min = ZenzContext.tokenizeWithRetry(utf8Count: 1, addBOS: false) { _, _ in
            Int32.min
        }
        XCTAssertNil(int32Min)

        let excessiveCapacity = ZenzContext.tokenizeWithRetry(utf8Count: 1, addBOS: false) { _, _ in
            -100_000
        }
        XCTAssertNil(excessiveCapacity)
    }
}
