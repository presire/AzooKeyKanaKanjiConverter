@testable import KanaKanjiConverterModule
import XCTest

// [Hazkey Community Patch]
/// モデルの制約を満たす候補を作れずに探索を打ち切った場合の、次の入力への引き継ぎを検証する
final class HazkeyZenzaiGiveUpPrefixTests: XCTestCase {
    private static func element(_ word: String, _ ruby: String) -> DicdataElement {
        DicdataElement(word: word, ruby: ruby, cid: CIDData.一般名詞.cid, mid: 100, value: -10)
    }

    private static func candidate(_ items: [(word: String, ruby: String)]) -> Candidate {
        Candidate(
            text: items.map(\.word).joined(),
            value: -20,
            composingCount: .inputCount(items.map(\.ruby.count).reduce(0, +)),
            lastMid: 100,
            data: items.map { Self.element($0.word, $0.ruby) }
        )
    }

    private static func composingText(_ reading: String) -> ComposingText {
        var c = ComposingText()
        c.insertAtCursorPosition(reading, inputStyle: .direct)
        return c
    }

    private static func giveUpCache(_ reading: String, _ items: [(word: String, ruby: String)]) -> Kana2Kanji.ZenzaiCache {
        let candidate = Self.candidate(items)
        return Self.emptyCache(reading).givingUp(
            lastEvaluated: candidate,
            constraint: .init(Array(candidate.text.utf8))
        )
    }

    private static func emptyCache(_ reading: String) -> Kana2Kanji.ZenzaiCache {
        Kana2Kanji.ZenzaiCache(Self.composingText(reading), constraint: .init([]), satisfyingCandidate: nil)
    }

    func testAcceptedPrefixKeepsOnlyMatchingWords() {
        let candidate = Self.candidate([("今日", "キョウ"), ("は", "ハ"), ("雨", "アメ")])
        func accepted(_ constraint: String) -> [String]? {
            Kana2Kanji.acceptedPrefix(of: candidate, constraint: .init(Array(constraint.utf8)))?.data.map(\.word)
        }
        XCTAssertEqual(accepted("今日は飴"), ["今日", "は"])
        XCTAssertEqual(accepted("今日は雨だ"), ["今日", "は", "雨"])
        // 制約の途中で終わる語は、一致を確認できないため残さない
        XCTAssertEqual(accepted("今"), nil)
        XCTAssertEqual(accepted("京は"), nil)
    }

    /// Jinenの制約はNFKC正規化後の表記で比べ、固定した先頭は元の表記で比べる
    func testAcceptedPrefixNormalizesJinenConstraint() {
        let candidate = Self.candidate([("Ａ", "エー"), ("㌔", "キロ"), ("雨", "アメ")])
        func accepted(_ constraint: String, fixed: String = "") -> [String]? {
            Kana2Kanji.acceptedPrefix(of: candidate, constraint: .init(
                Array(constraint.utf8),
                fixedPrefix: fixed.isEmpty ? nil : .init(byteCount: fixed.utf8.count, rubyCount: 2),
                normalizesUnfixedConstraintForJinen: true
            ))?.data.map(\.word)
        }
        XCTAssertEqual(accepted("Aキロ飴"), ["Ａ", "㌔"])
        XCTAssertEqual(accepted("Ａキロ飴", fixed: "Ａ"), ["Ａ", "㌔"])
        XCTAssertEqual(accepted("Aキロ飴", fixed: "A"), nil)
    }

    /// 末尾への追加では引き継ぎ、部分確定や編集の後には引き継がない
    func testGiveUpPrefixIsCarriedOnlyWhenAppending() {
        let cache = Self.giveUpCache("ああ", [("亜", "ア")])
        func constraint(_ cache: Kana2Kanji.ZenzaiCache, _ reading: String) -> [UInt8] {
            cache.getNewConstraint(for: Self.composingText(reading), userDictionary: []).constraint
        }
        // 評価を保留した後と、履歴が変わった後も同じ条件で扱う
        let deferred = Self.emptyCache("ああい").carryingEvaluatedCandidate(from: cache)
        for (cache, appended) in [(cache, "ああい"), (cache.forDifferentHistory(), "ああい"), (deferred, "ああいう")] {
            XCTAssertEqual(constraint(cache, appended), Array("亜".utf8))
            XCTAssertEqual(constraint(cache, "あ"), [])
        }
        XCTAssertNil(Self.emptyCache("あ").carryingEvaluatedCandidate(from: cache).evaluatedSatisfyingCandidate)
    }

    /// 打ち切った入力の中で読みが揃っていたユーザ辞書の語も、制約で締め出さない
    func testGiveUpPrefixStopsBeforeUserDictionaryWord() {
        let cache = Self.giveUpCache("きょうはまとうと", [("今日", "キョウ"), ("は", "ハ"), ("的", "マト"), ("卯", "ウ")])
        let word = DicdataElement(word: "間桐", ruby: "マトウ", cid: CIDData.固有名詞.cid, mid: 100, value: -5)
        let constraint = cache.getNewConstraint(for: Self.composingText("きょうはまとうとあ"), userDictionary: [word])
        XCTAssertEqual(constraint.constraint, Array("今日は".utf8))
    }
}
