// [Hazkey Community Patch]
// 要求で保護を指定された学習語 (ConvertRequestOptions.ZenzaiMode.protectedLearnedWords) を、
// Zenzaiの評価・再試行・制約の引き継ぎでユーザ辞書の語と同じく扱うことを、モデルなしで検証する
// 指定のない学習語は従来どおり扱う (別の文脈ではZenzaiが選び直せる)
@testable import KanaKanjiConverterModule
import XCTest

final class HazkeyZenzaiProtectedLearnedWordTests: XCTestCase {
    private static let kikai = ConvertRequestOptions.ZenzaiMode.ProtectedLearnedWord(ruby: "キカイ", word: "機械")
    private static let protection = Kana2Kanji.ZenzaiWordProtection(learnedWords: [kikai])

    // MARK: - 保護の判定

    func testProtectsOnlySpecifiedLearnedWord() {
        let empty = Kana2Kanji.ZenzaiWordProtection()
        let cases: [(label: String, protection: Kana2Kanji.ZenzaiWordProtection, element: DicdataElement, expected: Bool)] = [
            ("指定した学習語", Self.protection, Self.element("機械", "キカイ", metadata: .isLearned), true),
            ("指定のない学習語", Self.protection, Self.element("機会", "キカイ", metadata: .isLearned), false),
            ("指定と同じ表記の通常の語", Self.protection, Self.element("機械", "キカイ"), false),
            ("ユーザ辞書の語", Self.protection, Self.element("機会", "キカイ", metadata: .isFromUserDictionary), true),
            ("指定なしの学習語", empty, Self.element("機械", "キカイ", metadata: .isLearned), false),
            ("指定なしのユーザ辞書の語", empty, Self.element("機械", "キカイ", metadata: .isFromUserDictionary), true),
        ]
        for (label, protection, element, expected) in cases {
            XCTAssertEqual(protection.protects(element), expected, label)
        }
    }

    // MARK: - 再試行

    func testOnlyUnprotectedLearnedWordIsRetriedWithoutMemory() {
        let cases: [(label: String, word: String, constraint: String, protection: Kana2Kanji.ZenzaiWordProtection, expected: Bool)] = [
            ("保護する学習語", "機械", "機会", Self.protection, false),
            ("指定のない学習語", "機会", "機械", Self.protection, true),
            ("指定なし", "機会", "機械", Kana2Kanji.ZenzaiWordProtection(), true),
        ]
        for (label, word, constraint, protection, expected) in cases {
            let candidate = Self.candidate([Self.element(word, "キカイ", metadata: .isLearned)])
            let actual = Kana2Kanji.retriesWithoutMemory(candidate, constraint: .init(Array(constraint.utf8)), protection: protection)
            XCTAssertEqual(actual, expected, label)
        }
    }

    // MARK: - 評価で保護するトークンの範囲

    func testMaskProtectsTokensOfProtectedLearnedWord() {
        let data = [Self.element("いい", "イイ"), Self.element("機械", "キカイ", metadata: .isLearned)]
        let protection = ZenzCandidateEvaluator.userDictionaryProtection(
            candidateText: "いい機械",
            data: data,
            candidateTokenPieces: [Array("いい".utf8), Array("機".utf8), Array("械".utf8)],
            normalize: { $0 },
            isProtected: Self.protection.protects
        )
        XCTAssertEqual(protection?.tokenMask, [false, true, true])
    }

    // MARK: - 制約の引き継ぎ

    func testOnlyProtectedLearnedWordIsCutFromConstraint() {
        let cases: [(label: String, word: String, expected: String)] = [
            ("保護する学習語は引き継がない", "機械", "いい"),
            ("指定のない学習語は引き継ぐ", "機会", "いい機会"),
        ]
        for (label, word, expected) in cases {
            let cache = Self.cache(evaluated: "いいきかい", elements: [
                Self.element("いい", "イイ"),
                Self.element(word, "キカイ", metadata: .isLearned),
            ])
            let constraint = cache.getNewConstraint(for: Self.composingText("いいきかいだ"), userDictionary: [], protection: Self.protection)
            XCTAssertEqual(constraint.constraint, Array(expected.utf8), label)
        }
    }

    /// 候補を持たない制約も、評価済みの読みの中で揃っていた保護する学習語の表記を含み得るので捨てる (ユーザ辞書の語と同じ)
    func testRawConstraintWithProtectedLearnedWordInsideEvaluatedReadingIsDropped() {
        let cache = Kana2Kanji.ZenzaiCache(
            Self.composingText("いいきかい"),
            constraint: Kana2Kanji.PrefixConstraint(Array("いい機械".utf8)),
            satisfyingCandidate: nil
        )
        let constraint = cache.getNewConstraint(for: Self.composingText("いいきかいだ"), userDictionary: [], protection: Self.protection)
        XCTAssertEqual(constraint.constraint, [])
    }

    // MARK: - 評価キャッシュのキー

    /// 保護した要求で作成した制約は、保護が同じ要求へのみ引き継ぐ
    ///
    /// 保護しない要求へ引き継ぐと、保護した語が評価されずに合格し得るため
    func testConstraintIsCarriedOnlyWhenProtectionIsUnchanged() {
        var cache = Self.cache(evaluated: "いいきかい", elements: [
            Self.element("いい", "イイ"),
            Self.element("機械", "キカイ", metadata: .isLearned),
        ])
        cache.wordProtection = Self.protection
        let cases: [(label: String, protection: Kana2Kanji.ZenzaiWordProtection, expected: String)] = [
            ("保護しない要求", Kana2Kanji.ZenzaiWordProtection(), ""),
            ("保護が同じ要求", Self.protection, "いい"),
        ]
        for (label, protection, expected) in cases {
            let constraint = cache.adoptingWordProtection(protection)
                .getNewConstraint(for: Self.composingText("いいきかいだ"), userDictionary: [], protection: protection)
            XCTAssertEqual(constraint.constraint, Array(expected.utf8), label)
        }
    }

    func testCandidateSegmentDistinguishesProtection() {
        let learned = Self.element("機械", "キカイ", metadata: .isLearned)
        XCTAssertNotEqual(
            ZenzEvaluationCacheKey.CandidateSegment(learned, protection: Self.protection),
            ZenzEvaluationCacheKey.CandidateSegment(learned)
        )
    }

    // MARK: - ヘルパ

    private static func element(_ word: String, _ ruby: String, metadata: DicdataElementMetadata = .empty) -> DicdataElement {
        DicdataElement(word: word, ruby: ruby, cid: CIDData.一般名詞.cid, mid: 100, value: -10, metadata: metadata)
    }

    private static func candidate(_ data: [DicdataElement]) -> Candidate {
        Candidate(
            text: data.map(\.word).joined(),
            value: -20,
            composingCount: .inputCount(data.map(\.ruby.count).reduce(0, +)),
            lastMid: 100,
            data: data
        )
    }

    private static func cache(evaluated reading: String, elements data: [DicdataElement]) -> Kana2Kanji.ZenzaiCache {
        let candidate = Self.candidate(data)
        return Kana2Kanji.ZenzaiCache(
            Self.composingText(reading),
            constraint: Kana2Kanji.PrefixConstraint(Array(candidate.text.utf8)),
            satisfyingCandidate: candidate
        )
    }

    private static func composingText(_ text: String) -> ComposingText {
        var composing = ComposingText()
        composing.insertAtCursorPosition(text, inputStyle: .direct)
        return composing
    }
}
