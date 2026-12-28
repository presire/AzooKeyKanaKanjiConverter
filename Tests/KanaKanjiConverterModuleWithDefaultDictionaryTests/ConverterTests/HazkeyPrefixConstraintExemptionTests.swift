// [Hazkey Community Patch]
// 制約付きの再探索では、学習語にモデルの制約を掛け、ユーザ辞書の語は免除することを検証する
import Foundation
@testable import KanaKanjiConverterModule
@testable import KanaKanjiConverterModuleWithDefaultDictionary
import XCTest

final class HazkeyPrefixConstraintExemptionTests: XCTestCase {
    /// 上流 082987a の試験を元に、制約に合わない学習語を締め出し、ユーザ辞書の語は残すことをN_best 1と3の両方で確かめる
    func testConstrainedRetryExcludesMismatchedLearnedWordAndKeepsUserDictionaryWord() {
        let dictionary = DicdataStore.withDefaultDictionary()
        let kanaKanji = Kana2Kanji(dicdataStore: dictionary)
        let state = dictionary.prepareState()
        var input = ComposingText()
        input.insertAtCursorPosition("ね。", inputStyle: .direct)

        let noun = CIDData.一般名詞.cid
        let mid = MIDData.一般.mid
        let wrong = DicdataElement(word: "値", ruby: "ネ", cid: noun, mid: mid, value: -1, metadata: .isLearned)
        let right = DicdataElement(word: "ね", ruby: "ネ", cid: noun, mid: mid, value: -20, metadata: .isLearned)
        let punctuation = DicdataElement(word: "。", ruby: "。", cid: 8, mid: mid, value: -1)
        let sentence = DicdataElement(word: "違。", ruby: "ネ。", cid: noun, mid: mid, value: -1, metadata: .isFromUserDictionary)
        let lattice = Lattice(inputCount: input.input.count, surfaceCount: input.convertTarget.count, rawNodes: [
            [
                LatticeNode(data: wrong, range: .surface(from: 0, to: 1)),
                LatticeNode(data: right, range: .surface(from: 0, to: 1)),
                LatticeNode(data: sentence, range: .surface(from: 0, to: 2)),
            ],
            [LatticeNode(data: punctuation, range: .surface(from: 1, to: 2))],
        ])

        for nBest in [1, 3] {
            lattice.resetNodeStates()
            let result = kanaKanji.kana2lattice_all_with_prefix_constraint(
                input,
                N_best: nBest,
                constraint: .init(Array("ね".utf8), ignoreMemoryAndUserDictionary: true),
                preprocessedLattice: lattice,
                dicdataStoreState: state
            )
            let texts = result.result.getCandidateData().map(kanaKanji.processClauseCandidate).map(\.text)
            XCTAssertEqual(Set(texts), ["ね。", "違。"], "N_best \(nBest): \(texts)")
            XCTAssertFalse(texts.contains("値。"), "N_best \(nBest): \(texts)")
        }
    }
}
