// [Hazkey Community Patch]
// 前回の評価の後で読みが揃ったユーザ辞書の語を、Zenzaiの引き継ぎ制約が締め出さないことを検証する
// 読みの途中で評価した表記 (ひらがな) が制約に残ると、その語がラティスに現れず、表記が固定されていた
@testable import KanaKanjiConverterModule
import XCTest

final class HazkeyZenzaiUserDictionaryConstraintTests: XCTestCase {
    private let matouZouken = DicdataElement(word: "間桐臓硯", ruby: "マトウゾウケン", cid: CIDData.固有名詞.cid, mid: 100, value: -5)
    private let matou = DicdataElement(word: "間桐", ruby: "マトウ", cid: CIDData.固有名詞.cid, mid: 100, value: -5)

    /// 評価済みの候補から引き継ぐ制約は、ユーザ辞書の語の手前までにする
    func testConstraintFromEvaluatedCandidate() {
        let cases: [(label: String, evaluated: String, elements: [DicdataElement], reading: String, userDictionary: [DicdataElement], expected: String)] = [
            (
                "前回の評価の時点で読みが途中だった語は、揃った時点で制約から外す",
                "まとうぞうけ",
                [Self.element("まとうぞうけ", "マトウゾウケ")],
                "まとうぞうけんと",
                [self.matouZouken],
                ""
            ),
            (
                "語の開始位置より前の表記は制約に残す",
                "きょうはまと",
                [Self.element("今日", "キョウ"), Self.element("は", "ハ"), Self.element("まと", "マト")],
                "きょうはまとう",
                [self.matou],
                "今日は"
            ),
            (
                "評価済みの読みの中で揃っていた語は、モデルが評価済みなので制約を保つ",
                "まとうぞうけんと",
                [Self.element("間桐臓硯", "マトウゾウケン"), Self.element("と", "ト")],
                "まとうぞうけんとま",
                [self.matouZouken, self.matou],
                "間桐臓硯と"
            ),
            (
                "未確定のローマ字を含んで評価した候補でも、揃った語の手前までを制約に残す",
                "まとうぞうけんとまt",
                [Self.element("まとうぞうけんと", "マトウゾウケント"), Self.element("まt", "マt")],
                "まとうぞうけんとまとう",
                [self.matou],
                "まとうぞうけんと"
            ),
            (
                "ユーザ辞書が空なら従来どおり候補の表記を全て制約にする",
                "まとうぞうけ",
                [Self.element("まとうぞうけ", "マトウゾウケ")],
                "まとうぞうけんと",
                [],
                "まとうぞうけ"
            ),
            (
                // 引き継ぐと以後の文脈で選び直せない
                "評価で常に受け入れたユーザ辞書の語は、制約へ引き継がない",
                "ゆうきを",
                [Self.element("結城", "ユウキ", metadata: .isFromUserDictionary), Self.element("を", "ヲ")],
                "ゆうきをだ",
                [Self.yuuki],
                ""
            ),
            (
                "候補の中のユーザ辞書の語より前の表記は制約に残す",
                "きょうはゆうきと",
                [
                    Self.element("今日", "キョウ"),
                    Self.element("は", "ハ"),
                    Self.element("結城", "ユウキ", metadata: .isFromUserDictionary),
                    Self.element("と", "ト"),
                ],
                "きょうはゆうきとあ",
                [Self.yuuki],
                "今日は"
            ),
            (
                "読みが一致しない語より後ろの語は、制約へ連結しない",
                "あい",
                [Self.element("A", "ア"), Self.element("B", "イ")],
                "い",
                [],
                ""
            ),
        ]
        for (label, evaluated, elements, reading, userDictionary, expected) in cases {
            let cache = Self.cache(evaluated: evaluated, elements: elements)
            let constraint = cache.getNewConstraint(for: Self.composingText(reading), userDictionary: userDictionary)
            XCTAssertEqual(constraint.constraint, Array(expected.utf8), label)
        }
    }

    /// 候補を持たない制約は、評価済みの読みで始まる語があれば捨てる
    ///
    /// 評価済みの読みの中で揃っていた語の表記も、制約に含まれ得るため
    func testRawConstraintWithoutSatisfyingCandidate() {
        let cases: [(label: String, evaluated: String, raw: String, reading: String, userDictionary: [DicdataElement], expected: String)] = [
            ("評価済みの読みにかかる語が揃った", "まとうぞうけ", "まとうぞ", "まとうぞうけんと", [self.matouZouken], ""),
            ("評価済みの読みより後ろで始まる語", "きょうは", "今日は", "きょうはまとう", [self.matou], "今日は"),
            ("評価済みの読みの中で揃っていた語", "ゆうきを", "結城を", "ゆうきをだ", [Self.yuuki], ""),
        ]
        for (label, evaluated, raw, reading, userDictionary, expected) in cases {
            let cache = Kana2Kanji.ZenzaiCache(
                Self.composingText(evaluated),
                constraint: Kana2Kanji.PrefixConstraint(Array(raw.utf8)),
                satisfyingCandidate: nil
            )
            let constraint = cache.getNewConstraint(for: Self.composingText(reading), userDictionary: userDictionary)
            XCTAssertEqual(constraint.constraint, Array(expected.utf8), label)
        }
    }

    /// 明示的に受け入れた先頭候補は、ユーザ辞書の語を含んでも固定部分として残す
    func testAcceptedPrefixWithUserDictionaryWordIsKeptAsFixedPrefix() {
        let candidate = Self.candidate(evaluated: "ゆうきを", elements: [
            Self.element("結城", "ユウキ", metadata: .isFromUserDictionary),
            Self.element("を", "ヲ"),
        ])
        let accepted = Self.cache(evaluated: "ゆうきを", candidate: candidate).settingPrefixCandidate(candidate)
        let expectedFixedPrefix = Kana2Kanji.PrefixConstraint.FixedPrefix(byteCount: "結城を".utf8.count, rubyCount: 4)
        for cache in [accepted, accepted.keepingOnlyAcceptedPrefix()] {
            let constraint = cache.getNewConstraint(for: Self.composingText("ゆうきをだ"), userDictionary: [Self.yuuki])
            XCTAssertEqual(constraint.constraint, Array("結城を".utf8))
            XCTAssertEqual(constraint.fixedPrefix, expectedFixedPrefix)
        }
    }

    func testRemovingPrefixCandidateDropsConstraintAndCandidate() {
        let candidate = Self.candidate(evaluated: "ゆうきを", elements: [
            Self.element("結城", "ユウキ"), Self.element("を", "ヲ"),
        ])
        let released = Self.cache(evaluated: "ゆうきを", candidate: candidate)
            .settingPrefixCandidate(candidate)
            .removingPrefixCandidate()
        for reading in ["ゆうきを", "ゆうきをだ"] {
            let text = Self.composingText(reading)
            let constraint = released.getNewConstraint(for: text, userDictionary: [])
            XCTAssertEqual(constraint.constraint, [])
            XCTAssertNil(constraint.fixedPrefix)
            XCTAssertNil(released.prefixCandidate(remainingIn: text))
        }
    }

    /// キャッシュを作り直しても固定した段を引き継ぎ、外した段の表記は制約に残さない
    func testRebuiltCachesKeepAcceptedPrefixStages() {
        let shorter = Self.candidate(evaluated: "かいぎ", elements: [Self.element("会議", "カイギ")])
        let longer = Self.candidate(evaluated: "かいぎしつ", elements: [Self.element("会議", "カイギ"), Self.element("室", "シツ")])
        let pinned = Self.cache(evaluated: "かいぎ", candidate: shorter)
            .settingPrefixCandidate(shorter)
            .settingPrefixCandidate(longer)
        let text = Self.composingText("かいぎしつで")
        let caches: [(label: String, cache: Kana2Kanji.ZenzaiCache)] = [
            ("updatingResult", pinned.updatingResult(for: text, constraint: .init([]), satisfyingCandidate: longer)),
            ("forDifferentHistory", pinned.forDifferentHistory()),
            ("keepingOnlyAcceptedPrefix", pinned.keepingOnlyAcceptedPrefix()),
            ("adoptingWordProtection", pinned.adoptingWordProtection(.init(learnedWords: [.init(ruby: "カイギ", word: "会議")]))),
            ("givingUp", pinned.givingUp(lastEvaluated: nil, constraint: .init([]))),
        ]
        for (label, cache) in caches {
            XCTAssertEqual(cache.prefixCandidates.map(\.text), ["会議", "会議室"], label)
        }

        let released = pinned.removingPrefixCandidate(keeping: [shorter])
        let constraint = released.getNewConstraint(for: text, userDictionary: [])
        XCTAssertEqual(constraint.constraint, Array("会議".utf8))
        XCTAssertEqual(constraint.fixedPrefix, .init(byteCount: "会議".utf8.count, rubyCount: 3))
    }

    private static let yuuki = DicdataElement(
        word: "結城",
        ruby: "ユウキ",
        cid: CIDData.固有名詞.cid,
        mid: 100,
        value: -5,
        metadata: .isFromUserDictionary
    )

    private static func element(_ word: String, _ ruby: String, metadata: DicdataElementMetadata = .empty) -> DicdataElement {
        DicdataElement(word: word, ruby: ruby, cid: CIDData.一般名詞.cid, mid: 100, value: -10, metadata: metadata)
    }

    private static func cache(evaluated reading: String, elements data: [DicdataElement]) -> Kana2Kanji.ZenzaiCache {
        Self.cache(evaluated: reading, candidate: Self.candidate(evaluated: reading, elements: data))
    }

    private static func candidate(evaluated reading: String, elements data: [DicdataElement]) -> Candidate {
        Candidate(
            text: data.map(\.word).joined(),
            value: -20,
            composingCount: .inputCount(reading.count),
            lastMid: 100,
            data: data
        )
    }

    private static func cache(evaluated reading: String, candidate: Candidate) -> Kana2Kanji.ZenzaiCache {
        Kana2Kanji.ZenzaiCache(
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
