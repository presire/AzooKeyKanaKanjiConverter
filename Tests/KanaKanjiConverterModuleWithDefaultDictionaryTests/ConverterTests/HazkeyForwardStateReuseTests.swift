import Algorithms
@testable import KanaKanjiConverterModule
@testable import KanaKanjiConverterModuleWithDefaultDictionary
import XCTest

// [Hazkey Community Patch]
/// 制約なしの下書きで前回の計算結果を再利用しても、結果が変わらないことを検証する
final class HazkeyForwardStateReuseTests: XCTestCase {
    private struct Path: Equatable {
        var words: [String]
        var totalValue: PValue
    }

    private func paths(_ node: LatticeNode) -> [Path] {
        node.prevs.map {
            var words: [String] = []
            var current: RegisteredNode? = $0
            while let node = current {
                words.append(node.data.word)
                current = node.prev
            }
            return Path(words: words.reversed(), totalValue: $0.totalValue)
        }
    }

    /// 操作ごとにラティスを差分更新し、同じラティスを再利用ありとなしで探索して比べる
    private func assertSameResult(
        _ label: String,
        _ edits: [(inout ComposingText) -> Void],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let dicdataStore = DicdataStore.withDefaultDictionary()
        let state = dicdataStore.prepareState()
        let kanaKanji = Kana2Kanji(dicdataStore: dicdataStore)
        var composingText = ComposingText()
        var cache: (inputData: ComposingText, lattice: Lattice)?
        var reusedNodeCount = 0
        for (step, edit) in edits.enumerated() {
            edit(&composingText)
            let lattice = kanaKanji.buildLatticeWithIncrementalCache(
                inputData: composingText,
                inputCount: composingText.input.count,
                surfaceCount: composingText.convertTarget.count,
                incrementalCacheInfo: cache,
                dicdataStoreState: state
            )
            func search(reusesForwardStates: Bool) -> [Path] {
                lattice.resetNodeStates()
                return self.paths(kanaKanji.kana2lattice_all(
                    composingText,
                    N_best: 2,
                    needTypoCorrection: false,
                    preprocessedLattice: lattice,
                    reusesForwardStates: reusesForwardStates,
                    dicdataStoreState: state
                ).result)
            }
            for index in LatticeDualIndexMap(composingText).indices(
                inputCount: composingText.input.count,
                surfaceCount: composingText.convertTarget.count
            ) {
                for node in lattice[index: index] where node.unconstrainedForward != nil {
                    reusedNodeCount += 1
                }
            }
            let reused = search(reusesForwardStates: true)
            let expected = search(reusesForwardStates: false)
            XCTAssertFalse(expected.isEmpty, "\(label) step \(step): \(composingText.convertTarget)", file: file, line: line)
            XCTAssertEqual(reused, expected, "\(label) step \(step): \(composingText.convertTarget)", file: file, line: line)
            cache = (composingText, lattice)
        }
        // 再利用の経路を通らずに一致した場合を除く
        XCTAssertGreaterThan(reusedNodeCount, 0, "\(label): 再利用の経路を通った", file: file, line: line)
    }

    private func typing(_ text: String, _ style: InputStyle) -> [(inout ComposingText) -> Void] {
        text.map { character in
            { $0.insertAtCursorPosition(String(character), inputStyle: style) }
        }
    }

    func testForwardStateReuseMatchesFullSearch() {
        let cases: [(label: String, edits: [(inout ComposingText) -> Void])] = [
            ("かなが追加される場合", self.typing("きょうはこうえんでともだちとあそんだ", .direct)),
            (
                "末尾の未確定のローマ字がかなへ置き換わる場合 (拗音・撥音・促音)",
                self.typing("kyouhakonnnatokorodegakkounisyuppatusita", .roman2kana)
            ),
            (
                "入力の途中を編集する場合",
                self.typing("kyouhaamegafuru", .roman2kana)
                    + [{ $0.deleteBackwardFromCursorPosition(count: 2) }]
                    + self.typing("tta", .roman2kana)
                    + [
                        { _ = $0.moveCursorFromCursorPosition(count: -4) },
                        { $0.deleteBackwardFromCursorPosition(count: 1) },
                    ]
                    + self.typing("mo", .roman2kana)
                    + [{ _ = $0.moveCursorFromCursorPosition(count: 4) }]
                    + self.typing("node", .roman2kana)
            ),
        ]
        for (label, edits) in cases {
            self.assertSameResult(label, edits)
        }
    }
}
