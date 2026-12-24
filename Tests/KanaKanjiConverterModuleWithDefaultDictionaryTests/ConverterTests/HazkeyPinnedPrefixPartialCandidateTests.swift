#if Zenzai || ZenzaiCPU
import Foundation
@testable import KanaKanjiConverterModule
@testable import KanaKanjiConverterModuleWithDefaultDictionary
import XCTest

// [Hazkey Community Patch]
// 固定の表記に残りの読みの語とかな表記を続けた候補の回帰テストをまとめる
// 実モデルは使用せず、実在しない重みを指すZenzai有効モードで辞書の変換へ切り替える
final class HazkeyPinnedPrefixPartialCandidateTests: XCTestCase {
    private static let pinned = Candidate(
        text: "会議で",
        value: -20,
        composingCount: .surfaceCount(4),
        lastMid: MIDData.一般.mid,
        data: [
            DicdataElement(word: "会議", ruby: "カイギ", cid: CIDData.一般名詞.cid, mid: MIDData.一般.mid, value: -10),
            DicdataElement(word: "で", ruby: "デ", cid: CIDData.一般名詞.cid, mid: MIDData.一般.mid, value: -10),
        ]
    )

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
            zenzaiMode: .on(
                weight: URL(fileURLWithPath: "/nonexistent/hazkey-pinned-prefix.gguf"),
                inferenceLimit: 0,
                personalizationMode: .none,
                versionDependentMode: .v3(.init(leftSideContext: nil))
            ),
            typoCorrectionMode: .automatic,
            metadata: nil
        )
    }

    private func makeConverter() -> KanaKanjiConverter {
        KanaKanjiConverter(dicdataStore: DicdataStore.withDefaultDictionary(preloadDictionary: true))
    }

    private func pinnedInput(
        _ converter: KanaKanjiConverter,
        head: String,
        tail: String,
        inputStyle: InputStyle
    ) -> ComposingText {
        var composingText = ComposingText()
        composingText.insertAtCursorPosition(head, inputStyle: inputStyle)
        _ = converter.requestCandidates(composingText, options: self.requestOptions())
        XCTAssertTrue(converter.acceptPredictionCandidate(Self.pinned, composingText: &composingText))
        composingText.insertAtCursorPosition(tail, inputStyle: inputStyle)
        return composingText
    }

    private func followingWords(_ candidates: [Candidate]) -> [Candidate] {
        candidates.filter {
            guard $0.data.count == Self.pinned.data.count + 1, let word = $0.data.last else {
                return false
            }
            return $0.data.dropLast().map(\.word) == ["会議", "で"]
                && $0.composingCount == .surfaceCount(4 + word.ruby.count)
        }
    }

    private func assertPinnedCandidates(
        _ candidates: [Candidate],
        composingText: ComposingText,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let texts = candidates.map(\.text)
        XCTAssertTrue(texts.contains("会議で資料"), "\(texts)", file: file, line: line)
        XCTAssertTrue(texts.contains("会議でしりょうさくせい"), "\(texts)", file: file, line: line)
        XCTAssertTrue(texts.allSatisfy { $0.hasPrefix("会議で") }, "\(texts)", file: file, line: line)
        XCTAssertEqual(Set(texts).count, texts.count, "\(texts)", file: file, line: line)

        let words = self.followingWords(candidates)
        let rubyCounts = words.map(\.rubyCount)
        XCTAssertEqual(rubyCounts, rubyCounts.sorted(by: >), file: file, line: line)
        // かな表記は語の後ろに並ぶ
        XCTAssertEqual(texts.last { $0 == words.last?.text || $0 == "会議でしりょうさくせい" }, "会議でしりょうさくせい", "\(texts)", file: file, line: line)
        for candidate in words {
            XCTAssertEqual(candidate.data.map(\.word).joined(), candidate.text, file: file, line: line)
            var rest = composingText
            rest.prefixComplete(composingCount: candidate.composingCount)
            XCTAssertEqual(
                rest.convertTarget,
                String(composingText.convertTarget.dropFirst(candidate.rubyCount)),
                candidate.text,
                file: file,
                line: line
            )
        }
    }

    func testAddsRemainingWordsForDirectAndRomanInput() throws {
        for (head, tail, inputStyle) in [
            ("かいぎで", "しりょうさくせい", InputStyle.direct),
            ("kaigide", "siryousakusei", InputStyle.roman2kana),
        ] {
            let converter = self.makeConverter()
            let composingText = self.pinnedInput(converter, head: head, tail: tail, inputStyle: inputStyle)
            XCTAssertEqual(composingText.convertTarget, "かいぎでしりょうさくせい")
            let candidates = converter.requestCandidates(composingText, options: self.requestOptions()).mainResults
            self.assertPinnedCandidates(candidates, composingText: composingText)

            let word = try XCTUnwrap(candidates.first { $0.text == "会議で資料" })
            var rest = composingText
            rest.prefixComplete(composingCount: word.composingCount)
            XCTAssertEqual(rest.convertTarget, "さくせい")
        }
    }

    func testAddsWordsAfterSpaces() throws {
        for (head, tail, spaces, inputStyle) in [
            ("かいぎで", "　しりょうさくせい", "　", InputStyle.direct),
            ("かいぎで", "　　しりょうさくせい", "　　", InputStyle.direct),
            ("kaigide", "　siryousakusei", "　", InputStyle.roman2kana),
        ] {
            let converter = self.makeConverter()
            let composingText = self.pinnedInput(converter, head: head, tail: tail, inputStyle: inputStyle)
            let candidates = converter.requestCandidates(composingText, options: self.requestOptions()).mainResults
            let texts = candidates.map(\.text)
            XCTAssertTrue(texts.contains("会議で　"), "\(texts)")
            XCTAssertEqual(Set(texts).count, texts.count, "\(texts)")

            let word = try XCTUnwrap(candidates.first { $0.text == "会議で\(spaces)資料" }, "\(texts)")
            XCTAssertEqual(word.data.map(\.word), ["会議", "で", spaces, "資料"])
            var rest = composingText
            rest.prefixComplete(composingCount: word.composingCount)
            XCTAssertEqual(rest.convertTarget, "さくせい")
        }

        // 空白の後に読みが無い場合は、語を加えない
        let converter = self.makeConverter()
        let composingText = self.pinnedInput(converter, head: "かいぎで", tail: "　", inputStyle: .direct)
        let texts = converter.requestCandidates(composingText, options: self.requestOptions()).mainResults.map(\.text)
        XCTAssertTrue(texts.allSatisfy { $0.trimmingCharacters(in: .whitespaces) == "会議で" }, "\(texts)")
    }

    func testAddsNothingWithoutPinOrRemainingReading() {
        let converter = self.makeConverter()
        var unpinned = ComposingText()
        unpinned.insertAtCursorPosition("かいぎでしりょうさくせい", inputStyle: .direct)
        let unpinnedTexts = converter.requestCandidates(unpinned, options: self.requestOptions()).mainResults.map(\.text)
        XCTAssertFalse(unpinnedTexts.contains("会議で資料"), "\(unpinnedTexts)")

        let composingText = self.pinnedInput(converter, head: "かいぎで", tail: "", inputStyle: .direct)
        let candidates = converter.requestCandidates(composingText, options: self.requestOptions()).mainResults
        XCTAssertTrue(candidates.allSatisfy { $0.rubyCount <= 4 }, "\(candidates.map(\.text))")
    }

    func testStaysInRangeWithCursorInTheMiddle() {
        for (head, tail, inputStyle) in [
            ("かいぎで", "しりょうさくせい", InputStyle.direct),
            ("kaigide", "siryousakusei", InputStyle.roman2kana),
        ] {
            let converter = self.makeConverter()
            let composingText = self.pinnedInput(converter, head: head, tail: tail, inputStyle: inputStyle)
            for cursor in (0 ... composingText.convertTarget.count).reversed() {
                var moved = composingText
                _ = moved.moveCursorFromCursorPosition(count: cursor - composingText.convertTarget.count)
                let candidates = converter.requestCandidates(moved, options: self.requestOptions()).mainResults
                XCTAssertTrue(candidates.allSatisfy { $0.rubyCount <= cursor }, "\(cursor) \(candidates.map(\.text))")
                if cursor <= 4 {
                    XCTAssertTrue(self.followingWords(candidates).isEmpty, "\(cursor)")
                }
                if cursor == 8 {
                    XCTAssertTrue(candidates.contains { $0.text == "会議で資料" }, "\(candidates.map(\.text))")
                }
            }
        }
    }

    func testLooksUpDictionaryWhenLatticeColumnIsMissing() {
        let converter = self.makeConverter()
        let composingText = self.pinnedInput(converter, head: "かいぎで", tail: "しりょうさくせい", inputStyle: .direct)
        _ = converter.requestCandidates(composingText, options: self.requestOptions())

        // Zenzaiのメモ化キャッシュから復元したラティスと同じく固定の直後の列が無い状態にする
        converter.updateCurrentSessionState {
            let columns = $0.lattice.map { Array($0) }
            let others = columns.filter { $0.first?.range.startIndex != .surface(4) }
            XCTAssertLessThan(others.count, columns.count)
            $0.lattice = Lattice(
                inputCount: composingText.input.count,
                surfaceCount: composingText.convertTarget.count,
                rawNodes: others
            )
        }
        let candidates = converter.requestCandidates(composingText, options: self.requestOptions()).mainResults

        converter.updateCurrentSessionState {
            XCTAssertFalse($0.lattice.contains { $0.contains { $0.range.startIndex == .surface(4) } })
        }
        self.assertPinnedCandidates(candidates, composingText: composingText)
    }
}
#endif
