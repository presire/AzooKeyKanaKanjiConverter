import Foundation
@testable import KanaKanjiConverterModule
@testable import KanaKanjiConverterModuleWithDefaultDictionary
import XCTest

// [Hazkey Community Patch]
/// 辞書を引いた結果を変換の間で共有しても、変換結果が変わらないことを検証する
final class HazkeySharedLookupsTests: XCTestCase {
    /// ラティスの全ノードの、表記・範囲・品詞・評価値の列
    private func nodes(_ store: DicdataStore, _ state: DicdataStoreState, reading: String) -> [String] {
        var composingText = ComposingText()
        composingText.insertAtCursorPosition(reading, inputStyle: .direct)
        let result = Kana2Kanji(dicdataStore: store).kana2lattice_all(composingText, N_best: 1, needTypoCorrection: false, dicdataStoreState: state)
        return result.lattice.flatMap { $0 }.map {
            "\($0.data.word) \($0.range) \($0.data.lcid) \($0.data.rcid) \($0.data.value()) \($0.prevs.first?.totalValue ?? 0)"
        }.sorted()
    }

    /// 数文字のみ異なる読みを続けて変換しても、共有しない場合と同じ語が同じ位置に見つかる
    ///
    /// 隣の数字の有無で数の語の扱いが変わるため、数字を含む読みも使用する
    func testSharedLookupsKeepLattice() {
        let store = DicdataStore.withDefaultDictionary()
        let word = DicdataElement(word: "会議録", ruby: "カイギ", cid: CIDData.固有名詞.cid, mid: MIDData.一般.mid, value: -5)
        let plain = store.prepareState()
        let sharing = store.prepareState()
        plain.importDynamicUserDictionary([word])
        sharing.importDynamicUserDictionary([word])
        sharing.sharedSurfaceLookups = SharedSurfaceLookups()
        let readings = [
            "らいしゅうのかいぎまでにしりょうをかくにんする",
            "らいしゅうのかいきまでにしりょうをかくにんする",
            "らいしゅうのかいぎまでにしりょうをかくにんすると",
            "きょうは12じに3にんであう",
            "きょうは1じに3にんであう",
            "きょうは123じに3にんであう",
        ]
        for reading in readings + readings {
            XCTAssertEqual(self.nodes(store, sharing, reading: reading), self.nodes(store, plain, reading: reading), reading)
        }
    }
}
