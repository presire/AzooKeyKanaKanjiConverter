// [Hazkey Community Patch]
// 誤字訂正の案の一括の採点 (ReadingVariantValues) を、案の読みを最初から計算した値と照合する
@testable import KanaKanjiConverterModuleWithDefaultDictionary
@testable import KanaKanjiConverterModule
import SwiftUtils
import XCTest

final class HazkeyReadingVariantValuesTests: XCTestCase {
    /// 書き換えた範囲をまたぐ語のみを引いた値が、読み全体を計算した値と一致する
    func testVariantValuesMatchFullComputation() {
        let converter = KanaKanjiConverter.withDefaultDictionary()
        let cases: [(base: String, variants: [String])] = [
            // 置換・挿入・削除と、文字を取り除いた位置が語の境界になる場合
            ("ひょういする", ["ひょうじする", "ひょうする", "ようい する", "ひょうきする", "ひょうい", "いする", "ひょういするか"]),
            ("きょうはいいてんきですね", ["きょうはいてんきですね", "きょうはいいいてんきですね", "きようはいいてんきですね", "きょうはいいてんきですよ"]),
            // 12文字を超える語をまたぐ場合
            ("どくりつぎょうせいほうじんこくりつびょういんきこう", [
                "どくりつぎょうせいほうじんこくりつびょういんきこ", "どくりつぎょうせいほうじんこくりつびょういきこう",
                "どくりつぎょうせいほうじこくりつびょういんきこう", "とくりつぎょうせいほうじんこくりつびょういんきこう",
            ]),
            ("ぷろぐらみんぐげんごのべんきょう", ["ぷろぐらみんぐげんごのべんきょ", "ぷろぐらみんげんごのべんきょう"]),
            // 英字が残る読みと直接入力の英字
            ("じっししたいkと", ["じっししたいと", "じっししたいこと", "じっししたいかと"]),
            ("GitHubwつかう", ["GitHubをつかう", "GitHubつかう"]),
        ]
        for testCase in cases {
            let edits = testCase.variants.map { ReadingEdit(range: 0 ..< testCase.base.count, replacement: $0) }
            let values = converter.readingVariantValues(base: testCase.base, edits: edits)
            for (variant, value) in zip(testCase.variants, values.edits) {
                let expected = converter.readingVariantValues(base: variant, edits: []).base
                XCTAssertEqual(value, expected, accuracy: 0.01, "\(testCase.base) → \(variant)")
            }
        }
    }

    /// 辞書の木を直接たどった値が、通常の辞書引き (lookupDicdata) の語をつないだ値と一致する
    func testBaseValueMatchesDictionaryLookup() {
        let store = DicdataStore.withDefaultDictionary()
        let state = store.prepareState()
        state.importDynamicUserDictionary([
            DicdataElement(word: "誤字訂正機能", ruby: "ゴジテイセイキノウ", cid: CIDData.固有名詞.cid, mid: MIDData.一般.mid, value: -5),
        ])
        let dictionary = ReadingVariantDictionary(store: store, state: state)
        for reading in [
            "ごじていせいきのうをかいぜん", "さんびゃくごじゅうまんえん", "「」と12345ねん",
            "どくりつぎょうせいほうじんこくりつびょういんきこう", "じっししたいkと",
        ] {
            let count = reading.count
            var reached = [[Int: PValue]](repeating: [:], count: count + 1)
            reached[0] = [CIDData.BOS.cid: 0]
            for start in 0 ..< count {
                let nodes = store.lookupDicdata(
                    composingText: ComposingText(convertTarget: reading),
                    surfaceRange: (start, nil),
                    needTypoCorrection: false,
                    state: state
                )
                for node in nodes where !store.shouldBeRemoved(data: node.data) {
                    guard case let .surface(_, end) = node.range,
                          let value = reached[start].map({ $0.value + store.getCCValue($0.key, node.data.lcid) }).max() else {
                        continue
                    }
                    reached[end][node.data.rcid] = max(reached[end][node.data.rcid] ?? -.infinity, value + node.data.value())
                }
            }
            let expected = reached[count].values.max() ?? -.infinity
            XCTAssertEqual(ReadingVariantValues(base: reading, dictionary: dictionary).baseValue, expected, accuracy: 0.01, reading)
        }
    }

    /// 動的ユーザ辞書を変えた後は、保持した語を使わない
    func testValuesFollowUserDictionaryChanges() {
        let converter = KanaKanjiConverter.withDefaultDictionary()
        let before = converter.readingVariantValues(base: "ぬめろぽりす", edits: []).base
        converter.importDynamicUserDictionary([
            DicdataElement(word: "ヌメロポリス", ruby: "ヌメロポリス", cid: CIDData.固有名詞.cid, mid: MIDData.一般.mid, value: -5),
        ])
        XCTAssertGreaterThan(converter.readingVariantValues(base: "ぬめろぽりす", edits: []).base, before)
        converter.importDynamicUserDictionary([])
        XCTAssertEqual(converter.readingVariantValues(base: "ぬめろぽりす", edits: []).base, before)
    }
}
