@testable import KanaKanjiConverterModule
import XCTest

// [Hazkey Community Patch]
/// 途中の打鍵が変わった場合に、前回のラティスの引き継ぎで候補が変わらないことを検証する
final class HazkeyZenzaiDraftReuseTests: XCTestCase {
    /// 数の語は直後が数字かどうかで変わるため、数字の直後では前回のラティスを切らない
    func testReusedLatticeHasSameNumberNodesAsNewLattice() throws {
        let store = DicdataStore(dictionaryURL: URL(fileURLWithPath: ""))
        let kanaKanji = Kana2Kanji(dicdataStore: store)
        let state = store.prepareState()
        func composing(_ text: String) -> ComposingText {
            var composing = ComposingText()
            composing.insertAtCursorPosition(text, inputStyle: .direct)
            return composing
        }
        func newLattice(_ text: ComposingText) -> Lattice {
            kanaKanji.buildLatticeWithIncrementalCache(
                inputData: text, inputCount: text.input.count, surfaceCount: text.convertTarget.count,
                incrementalCacheInfo: nil, dicdataStoreState: state)
        }
        func words(_ lattice: Lattice) -> [String] {
            lattice.flatMap { $0.map { "\($0.data.word)/\($0.data.ruby)/\($0.range)" } }.sorted()
        }
        for (old, new) in [("12あ", "123"), ("123", "12"), ("123", "12あ"), ("あ12い", "あ123い"), ("あ1い", "あい")] {
            let cache = Kana2Kanji.ZenzaiCache(
                composing(old), constraint: .init([]), satisfyingCandidate: nil, lattice: newLattice(composing(old)))
            let reused = try XCTUnwrap(
                cache.getPreprocessedLattice(for: composing(new), kanaKanji: kanaKanji, dicdataStoreState: state))
            XCTAssertEqual(words(reused), words(newLattice(composing(new))), "\(old) → \(new)")
        }
    }
}
