// [Hazkey Community Patch]
// 動的ユーザ辞書の索引 (DynamicUserDictionaryIndex) が、従来の全件走査と同じ結果を返すことを検証する
// 従来の実装を試験内に写し、同じ辞書と問い合わせで添字を比べる
@testable import KanaKanjiConverterModule
import SwiftUtils
import XCTest

final class HazkeyDynamicUserDictionaryIndexTests: XCTestCase {
    /// 読みに使う部品
    ///
    /// 濁点を結合文字で書いたガ (正準等価) と、空の読みも含める
    private static let parts = ["ア", "カ", "ガ", "カ\u{3099}", "ン", "ー"]

    /// 乱数で作った辞書と全ての問い合わせで、索引と全件走査の結果が一致する
    func testIndexMatchesLinearScan() {
        var generator = SplitMix64(seed: 20261209)
        for _ in 0 ..< 20 {
            var rubies: [String] = []
            for _ in 0 ..< 120 {
                let length = Int(generator.next() % 5)
                rubies.append((0 ..< length).map { _ in Self.parts[Int(generator.next() % UInt64(Self.parts.count))] }.joined())
            }
            // 同じ読みの重複も含める
            rubies.append(contentsOf: rubies.prefix(10))
            var queries: Set<String> = [""]
            for ruby in rubies {
                for count in 0 ... ruby.count {
                    queries.insert(String(ruby.prefix(count)))
                }
                queries.insert(ruby + "ア")
            }
            Self.assertMatchesLinearScan(rubies: rubies, queries: queries)
        }
    }

    /// 半濁点の結合文字 (正準等価) は、合成済みの文字と同じ読みとして扱う
    func testCombiningHandakutenMatchesLinearScan() {
        let rubies = ["ハ\u{309A}", "パ", "ハ", "パン", "ハ\u{309A}ン"]
        Self.assertMatchesLinearScan(rubies: rubies, queries: Self.queries(of: rubies, extra: ["ハ\u{309A}", "パ", "ハ", "パンパ", "ハ\u{309A}ン"]))
    }

    /// 結合ひらがなを含む読みと問い合わせ (カタカナへの変換後を含む) でも一致する
    func testCombiningHiraganaMatchesLinearScan() {
        let hiragana = ["か\u{3099}", "か\u{3099}く", "が"]
        let rubies = hiragana + hiragana.map { String($0.toKatakana()) } + ["ガ", "ガク"]
        let extra = ["か\u{3099}", "が", "ガ", "か\u{3099}くか\u{3099}", "ガクガ"]
        let queries = Self.queries(of: rubies, extra: extra + extra.map { String($0.toKatakana()) })
        Self.assertMatchesLinearScan(rubies: rubies, queries: queries)
    }

    /// 英字を含む読みでも一致する
    func testLatinLettersMatchLinearScan() {
        let rubies = ["ABC", "アB", "AB", "B", "abc", "ＡＢＣ"]
        Self.assertMatchesLinearScan(rubies: rubies, queries: Self.queries(of: rubies, extra: ["ABCABC", "アBアB", "xABC", "ＡＢ"]))
    }

    /// 同じ開始位置で、長い語は評価済みの読みを越えて終わり、短い語は越えない場合も一致する
    func testEarliestWordStartWithShortAndLongWordsAtSameStart() {
        let rubies = ["アイ", "アイウエ", "ウエ", "エ"]
        let reading = Array("アイウエオ")
        let index = DynamicUserDictionaryIndex(rubies: rubies)
        for evaluatedCount in 0 ... reading.count + 1 {
            XCTAssertEqual(
                index.earliestWordStart(in: reading, completedAfter: evaluatedCount),
                Self.linearWordStart(rubies, reading, evaluatedCount),
                "\(evaluatedCount)"
            )
        }
        // 開始位置0の短い語 (終端2) だけが評価済み以下で、長い語 (終端4) は越える
        XCTAssertEqual(index.earliestWordStart(in: reading, completedAfter: 2), 0)
        XCTAssertEqual(index.earliestWordStart(in: reading, completedAfter: 3), 0)
        XCTAssertNil(index.earliestWordStart(in: reading, completedAfter: 4))
    }

    /// 辞書語と保護学習語の開始位置は、前にある方を使い、連結した配列の全件走査と一致する
    func testDictionaryAndLearnedWordStartMatchesConcatenatedLinearScan() {
        let reading = Array("アイウエオカキク")
        let cases: [(dictionary: [String], learned: [String])] = [
            // 学習語が先に始まる
            (["ウエ", "カキ"], ["アイ"]),
            // 辞書語が先に始まる
            (["イウ"], ["エオ", "キク"]),
            // 同じ位置で始まる
            (["ウエ"], ["ウエオ"]),
            // 片方だけ該当する
            (["ン"], ["オカ"]),
            ([], ["オカ"]),
            (["オカ"], []),
            ([], []),
        ]
        for (dictionary, learned) in cases {
            let index = DynamicUserDictionaryIndex(rubies: dictionary)
            let learnedElements = learned.map { Self.element("", $0) }
            let combined = (dictionary + learned).map { Self.element("", $0) }
            for evaluatedCount in 0 ... reading.count + 1 {
                // zenzai.swift の getReplaceableConstraint 内 wordStart(completedAfter:) と同じ式
                let starts = [
                    index.earliestWordStart(in: reading, completedAfter: evaluatedCount),
                    Kana2Kanji.ZenzaiCache.userDictionaryWordStart(in: reading, completedAfter: evaluatedCount, userDictionary: learnedElements),
                ]
                let actual = starts.compactMap { $0 }.min()
                let expected = Kana2Kanji.ZenzaiCache.userDictionaryWordStart(in: reading, completedAfter: evaluatedCount, userDictionary: combined)
                XCTAssertEqual(actual, expected, "\(dictionary) \(learned) \(evaluatedCount)")
            }
        }
    }

    /// 重なる前方一致を複数渡しても、同じ要素は1回だけ元の順で返す
    func testPrefixMatchAnyOfRemovesDuplicatesInOriginalOrder() {
        let index = DynamicUserDictionaryIndex(rubies: ["バンゴウ", "バ", "バングミ", "ラン"])
        XCTAssertEqual(index.prefixMatchIndices(anyOf: ["バ", "バン", "ラ"]), [0, 1, 2, 3])
    }

    /// 終端が評価済みの読みを越える語のうち、最も前の開始位置を返す
    func testEarliestWordStartRespectsCompletedAfter() {
        let index = DynamicUserDictionaryIndex(rubies: ["マトウ", "トウ"])
        let reading = Array("マトウゾウ")
        XCTAssertEqual(index.earliestWordStart(in: reading, completedAfter: 0), 0)
        XCTAssertEqual(index.earliestWordStart(in: reading, completedAfter: 2), 0)
        XCTAssertNil(index.earliestWordStart(in: reading, completedAfter: 3))
    }

    /// 注入し直すと索引も作り直し、空を注入すると何も見つからない
    func testImportRebuildsIndex() throws {
        let store = DicdataStore(dictionaryURL: FileManager.default.temporaryDirectory)
        let state = store.prepareState()
        state.importDynamicUserDictionary([Self.element("番", "バン"), Self.element("番組", "バングミ")])
        XCTAssertEqual(store.getMatchDynamicUserDict("バン", state: state).map(\.word), ["番"])
        XCTAssertEqual(store.getPrefixMatchDynamicUserDict("バン", state: state).map(\.word), ["番", "番組"])

        state.importDynamicUserDictionary([Self.element("蘭", "ラン")])
        XCTAssertEqual(store.getMatchDynamicUserDict("バン", state: state), [])
        XCTAssertEqual(store.getPrefixMatchDynamicUserDict(anyOf: ["ラ"], state: state).map(\.word), ["蘭"])
        XCTAssertEqual(store.longestDynamicUserDictPrefixMatchCount(Array("らんま"), state: state), 2)

        state.importDynamicUserDictionary([])
        XCTAssertEqual(store.getPrefixMatchDynamicUserDict("", state: state), [])
        XCTAssertEqual(store.longestDynamicUserDictPrefixMatchCount(Array("らん"), state: state), 0)
    }

    private static func element(_ word: String, _ ruby: String) -> DicdataElement {
        DicdataElement(word: word, ruby: ruby, cid: CIDData.固有名詞.cid, mid: MIDData.一般.mid, value: -5)
    }

    /// 読みの全ての接頭辞と、追加の問い合わせを合わせた問い合わせの集合
    private static func queries(of rubies: [String], extra: [String]) -> Set<String> {
        var queries: Set<String> = [""]
        queries.formUnion(extra)
        for ruby in rubies {
            for count in 0 ... ruby.count {
                queries.insert(String(ruby.prefix(count)))
            }
            queries.insert(ruby + "ア")
        }
        return queries
    }

    /// 索引の全ての検索が、全件走査と同じ結果を返すことを確かめる
    private static func assertMatchesLinearScan(rubies: [String], queries: Set<String>, file: StaticString = #filePath, line: UInt = #line) {
        let index = DynamicUserDictionaryIndex(rubies: rubies)
        for query in queries {
            XCTAssertEqual(index.exactMatchIndices(query), Self.indices(rubies) { $0 == query }, query, file: file, line: line)
            XCTAssertEqual(index.prefixMatchIndices(query), Self.indices(rubies) { $0.hasPrefix(query) }, query, file: file, line: line)
            XCTAssertEqual(
                index.hasLongerReading(withPrefix: query),
                rubies.contains { $0.count > query.count && $0.hasPrefix(query) },
                query,
                file: file,
                line: line
            )
            XCTAssertEqual(
                index.longestPrefixMatchCount(Array(query)),
                Self.linearLongestPrefixMatchCount(rubies, Array(query)),
                query,
                file: file,
                line: line
            )
            let reading = Array(query)
            for evaluatedCount in 0 ... reading.count + 1 {
                XCTAssertEqual(
                    index.earliestWordStart(in: reading, completedAfter: evaluatedCount),
                    Self.linearWordStart(rubies, reading, evaluatedCount),
                    "\(query) \(evaluatedCount)",
                    file: file,
                    line: line
                )
            }
        }
        let anyOf = Array(queries.sorted().prefix(4))
        XCTAssertEqual(
            index.prefixMatchIndices(anyOf: anyOf),
            Self.indices(rubies) { ruby in anyOf.contains { ruby.hasPrefix($0) } },
            file: file,
            line: line
        )
    }

    private static func indices(_ rubies: [String], where predicate: (String) -> Bool) -> [Int32] {
        rubies.indices.filter { predicate(rubies[$0]) }.map { Int32($0) }
    }

    /// 索引化する前の longestDynamicUserDictPrefixMatchCount と同じ処理
    private static func linearLongestPrefixMatchCount(_ rubies: [String], _ characters: [Character]) -> Int {
        var longest = 0
        for ruby in rubies {
            longest = max(longest, zip(ruby, characters).prefix { $0 == $1 }.count)
        }
        return longest
    }

    /// 索引化する前の ZenzaiCache.userDictionaryWordStart と同じ処理
    private static func linearWordStart(_ rubies: [String], _ reading: [Character], _ evaluatedCount: Int) -> Int? {
        let elements = rubies.map { element("", $0) }
        return Kana2Kanji.ZenzaiCache.userDictionaryWordStart(in: reading, completedAfter: evaluatedCount, userDictionary: elements)
    }
}

/// 再現できる乱数列
private struct SplitMix64 {
    var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func next() -> UInt64 {
        self.state &+= 0x9E37_79B9_7F4A_7C15
        var z = self.state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
