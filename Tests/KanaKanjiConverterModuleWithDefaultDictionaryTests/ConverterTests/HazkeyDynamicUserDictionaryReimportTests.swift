import Foundation
@testable import KanaKanjiConverterModule
@testable import KanaKanjiConverterModuleWithDefaultDictionary
import XCTest

// [Hazkey Community Patch]
// 動的ユーザ辞書を入れ替えた時、入力中のセッションが前の辞書で作成したラティスを再利用しないことの回帰テスト
/// 動的ユーザ辞書の入れ替えを入力中のセッションへ反映する回帰テストをまとめる
final class HazkeyDynamicUserDictionaryReimportTests: XCTestCase {
    /// 検証用の変換要求を作成する
    ///
    /// 学習・誤字訂正・Zenzaiの影響を除く
    ///
    /// - Returns: 固定条件の変換要求
    private func requestOptions() -> ConvertRequestOptions {
        ConvertRequestOptions(
            N_best: 10,
            requireJapanesePrediction: .disabled,
            requireEnglishPrediction: .disabled,
            keyboardLanguage: .ja_JP,
            englishCandidateInRoman2KanaInput: true,
            fullWidthRomanCandidate: false,
            halfWidthKanaCandidate: false,
            learningType: .nothing,
            maxMemoryCount: 0,
            shouldResetMemory: false,
            memoryDirectoryURL: URL(fileURLWithPath: ""),
            sharedContainerURL: URL(fileURLWithPath: ""),
            textReplacer: .empty,
            specialCandidateProviders: [],
            zenzaiMode: .off,
            typoCorrectionMode: .disabled,
            metadata: nil
        )
    }

    /// 同じ組成で変換を要求し、候補の表記を返す
    ///
    /// - Parameters:
    ///   - converter: 変換器
    ///   - session: 要求するセッション
    ///   - composingText: 保持し続ける組成
    /// - Returns: 候補の表記列
    private func candidateTexts(
        _ converter: KanaKanjiConverter, session: KanaKanjiConverter.ConversionSessionID, composingText: ComposingText
    ) throws -> [String] {
        try converter.withSession(session) {
            converter.requestCandidates(composingText, options: self.requestOptions()).mainResults.map(\.text)
        }
    }

    /// 別のセッションの入力中に辞書を空にすると登録語が消え、戻すと再び出る
    func testReimportAppliesToComposingSessionWithoutResettingIt() throws {
        let converter = KanaKanjiConverter.withDefaultDictionary()
        let word = DicdataElement(
            word: "登録語ヌポラム", ruby: "ヌポラム", cid: CIDData.固有名詞.cid, mid: MIDData.一般.mid, value: -5)
        converter.importDynamicUserDictionary([word])
        let composing = converter.createSession()
        var c = ComposingText()
        for char in "nuporamu" {
            c.insertAtCursorPosition(String(char), inputStyle: .roman2kana)
        }

        let before = try self.candidateTexts(converter, session: composing, composingText: c)
        XCTAssertTrue(before.contains("登録語ヌポラム"))

        converter.importDynamicUserDictionary([])
        let cleared = try self.candidateTexts(converter, session: composing, composingText: c)
        XCTAssertFalse(cleared.contains("登録語ヌポラム"), "辞書を空にしても前のラティスの登録語が残っている")

        converter.importDynamicUserDictionary([word])
        let restored = try self.candidateTexts(converter, session: composing, composingText: c)
        XCTAssertTrue(restored.contains("登録語ヌポラム"), "辞書を戻しても登録語が出ない")
    }
}
