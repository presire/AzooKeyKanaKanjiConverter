import Foundation
@testable import KanaKanjiConverterModule
@testable import KanaKanjiConverterModuleWithDefaultDictionary
import SwiftUtils
import XCTest

// [Hazkey Community Patch]
// 文の途中の予測候補が、直前の語とつながる語から選ばれることの回帰テストをまとめる
/// 文の途中で最後の文節が1文字の時の予測候補を検証する
final class HazkeyMidSentencePredictionTests: XCTestCase {
    /// 1文字ずつ入力しながら変換し、読み全体を入力した時点の予測候補の表記を返す
    ///
    /// - Parameters:
    ///   - reading: 読み
    ///   - userDictionary: 動的ユーザ辞書の語
    ///   - learnedWord: 一時学習させる語
    /// - Returns: 予測候補の表記の列
    private func predictions(_ reading: String, userDictionary: [DicdataElement] = [], learnedWord: DicdataElement? = nil) -> [String] {
        let converter = KanaKanjiConverter.withDefaultDictionary()
        converter.importDynamicUserDictionary(userDictionary)
        let options = ConvertRequestOptions(
            N_best: 10,
            requireJapanesePrediction: .manualMix,
            requireEnglishPrediction: .disabled,
            keyboardLanguage: .ja_JP,
            learningType: learnedWord == nil ? .nothing : .inputAndOutput,
            memoryDirectoryURL: URL(fileURLWithPath: ""),
            sharedContainerURL: URL(fileURLWithPath: ""),
            textReplacer: .empty,
            specialCandidateProviders: [],
            zenzaiMode: .off,
            metadata: nil
        )
        if let learnedWord {
            // 設定を反映してから学習させる
            var first = ComposingText()
            first.insertAtCursorPosition("あ", inputStyle: .direct)
            _ = converter.requestCandidates(first, options: options)
            converter.updateLearningData(Candidate(
                text: learnedWord.word, value: learnedWord.value(), composingCount: .surfaceCount(learnedWord.ruby.count),
                lastMid: learnedWord.mid, data: [learnedWord]
            ))
            converter.stopComposition()
        }
        var composingText = ComposingText()
        var result: [String] = []
        for character in reading {
            composingText.insertAtCursorPosition(String(character), inputStyle: .direct)
            result = converter.requestCandidates(composingText, options: options).predictionResults.map(\.text)
        }
        return result
    }

    /// 予測は直前の語 (変更) からつながる語を選び、つながりの弱い語 (すご) を出さない
    func testPredictionConnectsToPrecedingWord() {
        XCTAssertEqual(self.predictions("よていをへんこうす"), ["予定を変更する"])
    }

    /// 直前の語 (変更) とのつながりが下限より弱い語
    private func weaklyLinkedWord() -> DicdataElement {
        let word = DicdataElement(word: "スゴロク盤", ruby: "スゴロクバン", cid: CIDData.固有名詞.cid, mid: MIDData.一般.mid, value: -8)
        XCTAssertLessThan(DicdataStore.withDefaultDictionary().getCCValue(1283, word.lcid) + word.value(), -7, "前提: 下限より弱い語である")
        return word
    }

    /// ユーザ辞書の語は、つながりが弱くても1文字の文節の予測に残る
    func testUserDictionaryWordIsKeptForSingleCharacterClause() {
        let predictions = self.predictions("よていをへんこうす", userDictionary: [self.weaklyLinkedWord()])
        XCTAssertTrue(predictions.contains("予定を変更スゴロク盤"), "\(predictions)")
    }

    /// 学習した語は、つながりが弱くても1文字の文節の予測に残る
    func testLearnedWordIsKeptForSingleCharacterClause() {
        let predictions = self.predictions("よていをへんこうす", learnedWord: self.weaklyLinkedWord())
        XCTAssertTrue(predictions.contains("予定を変更スゴロク盤"), "\(predictions)")
    }
}
