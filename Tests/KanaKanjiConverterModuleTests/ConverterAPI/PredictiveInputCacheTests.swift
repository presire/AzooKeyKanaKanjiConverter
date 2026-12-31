import Foundation
@testable import KanaKanjiConverterModule
import SwiftUtils
import XCTest

final class PredictiveInputCacheTests: XCTestCase {
    private func makeCandidate(text: String, reading: String? = nil) -> Candidate {
        let reading = reading ?? text
        return Candidate(
            text: text,
            value: 0,
            composingCount: .surfaceCount(reading.count),
            lastMid: MIDData.一般.mid,
            data: [.init(word: text, ruby: reading.toKatakana(), cid: CIDData.固有名詞.cid, mid: MIDData.一般.mid, value: 0)]
        )
    }

    func testAcceptPredictionCandidateAppendsRemainingReading() {
        let converter = KanaKanjiConverter.withoutDictionary()
        var composingText = ComposingText()
        composingText.insertAtCursorPosition("ありが", inputStyle: .direct)

        let accepted = converter.acceptPredictionCandidate(
            self.makeCandidate(text: "ありがとうございます"),
            composingText: &composingText
        )

        XCTAssertTrue(accepted)
        XCTAssertEqual(composingText.convertTarget, "ありがとうございます")
    }

    func testAcceptPredictionCandidateReplacesPendingRomanSuffix() {
        let converter = KanaKanjiConverter.withoutDictionary()
        var composingText = ComposingText()
        composingText.insertAtCursorPosition("arigat", inputStyle: .roman2kana)
        XCTAssertEqual(composingText.convertTarget, "ありがt")

        let accepted = converter.acceptPredictionCandidate(
            self.makeCandidate(text: "ありがとう"),
            composingText: &composingText
        )

        XCTAssertTrue(accepted)
        XCTAssertEqual(composingText.convertTarget, "ありがとう")
    }

    func testAcceptPredictionCandidateRejectsIncompatibleCandidateWithoutMutation() {
        let converter = KanaKanjiConverter.withoutDictionary()
        var composingText = ComposingText()
        composingText.insertAtCursorPosition("こんにちは", inputStyle: .direct)
        let original = composingText

        let accepted = converter.acceptPredictionCandidate(
            self.makeCandidate(text: "こんばんは"),
            composingText: &composingText
        )

        XCTAssertFalse(accepted)
        XCTAssertEqual(composingText.convertTarget, original.convertTarget)
        XCTAssertEqual(composingText.convertTargetCursorPosition, original.convertTargetCursorPosition)
        XCTAssertEqual(composingText.input.map(\.piece), original.input.map(\.piece))
    }

    func testAcceptPredictionCandidateAcceptsReadingWithinInput() {
        let cases: [(input: String, cursorOffset: Int, candidate: String, target: String)] = [
            ("kaigi", 0, "かいぎ", "かいぎ"),
            ("kaigisitu", 0, "かいぎ", "かいぎしつ"),
            ("kaigisitu", -2, "かいぎ", "かいぎしつ"),
            ("kaigis", 0, "かいぎ", "かいぎs"),
        ]
        for testCase in cases {
            let converter = KanaKanjiConverter.withoutDictionary()
            var composingText = ComposingText()
            composingText.insertAtCursorPosition(testCase.input, inputStyle: .roman2kana)
            _ = composingText.moveCursorFromCursorPosition(count: testCase.cursorOffset)

            XCTAssertTrue(converter.acceptPredictionCandidate(self.makeCandidate(text: testCase.candidate), composingText: &composingText))
            XCTAssertEqual(composingText.convertTarget, testCase.target)
            XCTAssertTrue(composingText.isAtEndIndex)
            XCTAssertEqual(converter.acceptedPrefixCandidate(for: composingText)?.text, testCase.candidate)
        }
    }

    func testAcceptPredictionCandidateRejectsPendingRomanInCandidate() {
        let converter = KanaKanjiConverter.withoutDictionary()
        var composingText = ComposingText()
        composingText.insertAtCursorPosition("kaigis", inputStyle: .roman2kana)

        XCTAssertFalse(converter.acceptPredictionCandidate(self.makeCandidate(text: "かいぎs"), composingText: &composingText))
        XCTAssertEqual(composingText.convertTarget, "かいぎs")
        XCTAssertNil(converter.acceptedPrefixCandidate(for: composingText))
    }

    func testAcceptPredictionCandidateRejectsLongerCandidateInMiddleWithoutMutation() {
        let converter = KanaKanjiConverter.withoutDictionary()
        var composingText = ComposingText()
        composingText.insertAtCursorPosition("ありが", inputStyle: .direct)
        _ = composingText.moveCursorFromCursorPosition(count: -1)
        let original = composingText

        XCTAssertFalse(converter.acceptPredictionCandidate(self.makeCandidate(text: "ありがとう"), composingText: &composingText))
        XCTAssertEqual(composingText.convertTargetCursorPosition, original.convertTargetCursorPosition)
        XCTAssertEqual(composingText.input.map(\.piece), original.input.map(\.piece))
        XCTAssertNil(converter.acceptedPrefixCandidate(for: composingText))
    }

    func testAcceptedPrefixIsReleasedByEditOrExplicitClear() {
        let converter = KanaKanjiConverter.withoutDictionary()
        var composingText = ComposingText()
        composingText.insertAtCursorPosition("かいぎ", inputStyle: .direct)
        XCTAssertTrue(converter.acceptPredictionCandidate(self.makeCandidate(text: "かいぎ"), composingText: &composingText))

        var edited = composingText
        edited.deleteBackwardFromCursorPosition(count: 1)
        XCTAssertNil(converter.acceptedPrefixCandidate(for: edited))

        converter.clearAcceptedPrefix()
        XCTAssertNil(converter.acceptedPrefixCandidate(for: composingText))
        XCTAssertEqual(composingText.convertTarget, "かいぎ")
    }

    // [Hazkey Community Patch]
    func testRemoveLastAcceptedPrefixReturnsToEarlierStage() {
        let converter = KanaKanjiConverter.withoutDictionary()
        var composingText = ComposingText()
        composingText.insertAtCursorPosition("かいぎ", inputStyle: .direct)
        XCTAssertTrue(converter.acceptPredictionCandidate(self.makeCandidate(text: "会議", reading: "かいぎ"), composingText: &composingText))
        composingText.insertAtCursorPosition("しつ", inputStyle: .direct)
        XCTAssertTrue(converter.acceptPredictionCandidate(self.makeCandidate(text: "会議室", reading: "かいぎしつ"), composingText: &composingText))

        converter.removeLastAcceptedPrefix()
        XCTAssertEqual(converter.acceptedPrefixCandidate(for: composingText)?.text, "会議")
        XCTAssertEqual(composingText.convertTarget, "かいぎしつ")
        converter.removeLastAcceptedPrefix()
        XCTAssertNil(converter.acceptedPrefixCandidate(for: composingText))
    }

    // [Hazkey Community Patch]
    func testReleasedAcceptedPrefixStageDoesNotReviveByRetyping() {
        let converter = KanaKanjiConverter.withoutDictionary()
        var composingText = ComposingText()
        composingText.insertAtCursorPosition("かいぎ", inputStyle: .direct)
        XCTAssertTrue(converter.acceptPredictionCandidate(self.makeCandidate(text: "会議", reading: "かいぎ"), composingText: &composingText))
        composingText.insertAtCursorPosition("しつ", inputStyle: .direct)
        XCTAssertTrue(converter.acceptPredictionCandidate(self.makeCandidate(text: "会議室", reading: "かいぎしつ"), composingText: &composingText))

        composingText.deleteBackwardFromCursorPosition(count: 1)
        converter.releaseAcceptedPrefixes(notRemainingIn: composingText)
        composingText.insertAtCursorPosition("つ", inputStyle: .direct)

        XCTAssertEqual(converter.acceptedPrefixCandidate(for: composingText)?.text, "会議")
    }

    // [Hazkey Community Patch]
    func testAcceptPredictionCandidateDropsIncompatibleEarlierStage() {
        let cases: [(label: String, text: String, reading: String)] = [
            ("同じ読みは置き換える", "会議", "かいぎ"),
            ("表記が食い違う段は捨てる", "懐疑的", "かいぎてき"),
        ]
        for testCase in cases {
            let converter = KanaKanjiConverter.withoutDictionary()
            var composingText = ComposingText()
            composingText.insertAtCursorPosition(testCase.reading, inputStyle: .direct)
            XCTAssertTrue(converter.acceptPredictionCandidate(self.makeCandidate(text: "かいぎ"), composingText: &composingText))
            XCTAssertTrue(converter.acceptPredictionCandidate(self.makeCandidate(text: testCase.text, reading: testCase.reading), composingText: &composingText))

            converter.removeLastAcceptedPrefix()
            XCTAssertNil(converter.acceptedPrefixCandidate(for: composingText), testCase.label)
        }
    }

    // [Hazkey Community Patch]
    func testPredictiveInputSourceExcludesDirectInputFromPendingRoman() {
        let kanaKanji = Kana2Kanji(dicdataStore: DicdataStore(dictionaryURL: URL(fileURLWithPath: "")))
        let cases: [(typed: String, base: String, dropped: Int)] = [
            ("w", "GitHub", 1),
            ("sh", "GitHub", 2),
            ("kk", "GitHubっ", 1),
        ]
        for testCase in cases {
            var composingText = ComposingText()
            composingText.insertAtCursorPosition("GitHub", inputStyle: .direct)
            composingText.insertAtCursorPosition(testCase.typed, inputStyle: .roman2kana)

            let source = kanaKanji.resolvePredictiveInputSource(composingText: composingText, inputStyle: .roman2kana)

            XCTAssertEqual(source.baseConvertTarget, testCase.base, testCase.typed)
            XCTAssertEqual(source.droppedSuffixCount, testCase.dropped, testCase.typed)
            XCTAssertFalse(source.possibleNexts.isEmpty, testCase.typed)
        }
    }

    // [Hazkey Community Patch]
    func testPredictiveInputSourceHasNoPendingRomanAfterDirectInputOnly() {
        let kanaKanji = Kana2Kanji(dicdataStore: DicdataStore(dictionaryURL: URL(fileURLWithPath: "")))
        var composingText = ComposingText()
        composingText.insertAtCursorPosition("w", inputStyle: .direct)

        let source = kanaKanji.resolvePredictiveInputSource(composingText: composingText, inputStyle: .roman2kana)

        XCTAssertEqual(source.baseConvertTarget, "w")
        XCTAssertEqual(source.droppedSuffixCount, 0)
        XCTAssertTrue(source.possibleNexts.isEmpty)
    }

    // [Hazkey Community Patch]
    func testPredictiveInputSourceKeepsPendingRomanWithoutDirectInput() {
        let kanaKanji = Kana2Kanji(dicdataStore: DicdataStore(dictionaryURL: URL(fileURLWithPath: "")))
        var composingText = ComposingText()
        composingText.insertAtCursorPosition("arigats", inputStyle: .roman2kana)
        XCTAssertEqual(composingText.convertTarget, "ありがts")

        let source = kanaKanji.resolvePredictiveInputSource(composingText: composingText, inputStyle: .roman2kana)

        XCTAssertEqual(source.baseConvertTarget, "ありが")
        XCTAssertEqual(source.droppedSuffixCount, 2)
        XCTAssertFalse(source.possibleNexts.isEmpty)
    }

    func testRemainingPredictionReturnsUnconsumedSuffix() {
        let entry = PredictiveInputCacheEntry(
            context: .init(
                leftSideContext: "左文脈",
                inputStyle: .direct,
                weightURL: URL(fileURLWithPath: "/tmp/model.gguf"),
                versionDependentConfig: .v3(.init(topic: "swift"))
            ),
            originalConvertTarget: "あ",
            suffixCount: 0,
            predictedText: "いうえお"
        )

        XCTAssertEqual(entry.remainingPrediction(currentConvertTarget: "あい", count: 10), "うえお")
        XCTAssertEqual(entry.remainingPrediction(currentConvertTarget: "あいう", count: 1), "え")
    }

    func testRemainingPredictionHandlesRoman2KanaInsertion() {
        let entry = PredictiveInputCacheEntry(
            context: .init(
                leftSideContext: "",
                inputStyle: .roman2kana,
                weightURL: URL(fileURLWithPath: "/tmp/model.gguf"),
                versionDependentConfig: .v3(.init())
            ),
            originalConvertTarget: "k",
            suffixCount: 1,
            predictedText: "カナ"
        )

        XCTAssertEqual(entry.remainingPrediction(currentConvertTarget: "か", count: 10), "ナ")
        XCTAssertEqual(entry.remainingPrediction(currentConvertTarget: "かな", count: 10), nil)
    }

    func testRemainingPredictionReturnsNilWhenCurrentInputDiverges() {
        let entry = PredictiveInputCacheEntry(
            context: .init(
                leftSideContext: "",
                inputStyle: .direct,
                weightURL: URL(fileURLWithPath: "/tmp/model.gguf"),
                versionDependentConfig: .v3(.init(profile: "dev"))
            ),
            originalConvertTarget: "あ",
            suffixCount: 0,
            predictedText: "いう"
        )

        XCTAssertNil(entry.remainingPrediction(currentConvertTarget: "あか", count: 10))
        XCTAssertNil(entry.remainingPrediction(currentConvertTarget: "い", count: 10))
    }

    func testStablePredictionCandidateCacheKeepsPrefixCompatibleCandidates() {
        let entry = StablePredictionCandidateCacheEntry(
            originalConvertTarget: "あいうえおかきくk",
            suffixCount: 1,
            candidates: [
                self.makeCandidate(text: "あいうえおかきくけこ"),
                self.makeCandidate(text: "あいうえおかきくけど"),
                self.makeCandidate(text: "別候補")
            ]
        )

        XCTAssertEqual(
            entry.compatibleCandidates(
                currentConvertTarget: "あいうえおかきくけ",
                baseConvertTarget: "あいうえおかきくけ",
                possibleNexts: []
            ).map(\.text),
            ["あいうえおかきくけこ", "あいうえおかきくけど"]
        )
    }

    func testStablePredictionCandidateCacheUsesPossibleNextsForRomanSuffix() {
        let entry = StablePredictionCandidateCacheEntry(
            originalConvertTarget: "あいうえおかきくけ",
            suffixCount: 0,
            candidates: [
                self.makeCandidate(text: "あいうえおかきくけこ"),
                self.makeCandidate(text: "あいうえおかきくけど")
            ]
        )

        XCTAssertEqual(
            entry.compatibleCandidates(
                currentConvertTarget: "あいうえおかきくけk",
                baseConvertTarget: "あいうえおかきくけ",
                possibleNexts: ["こ", "か"]
            ).map(\.text),
            ["あいうえおかきくけこ"]
        )
    }

    func testStablePredictionCandidateCacheUpdatesComposingCountForGrownDirectInput() {
        let entry = StablePredictionCandidateCacheEntry(
            originalConvertTarget: "おはよ",
            suffixCount: 0,
            candidates: [
                Candidate(
                    text: "おはようございます",
                    value: 0,
                    composingCount: .surfaceCount(3),
                    lastMid: MIDData.一般.mid,
                    data: [.init(word: "おはようございます", ruby: "オハヨウゴザイマス", cid: CIDData.固有名詞.cid, mid: MIDData.一般.mid, value: 0)]
                )
            ]
        )

        let candidates = entry.compatibleCandidates(
            currentConvertTarget: "おはよう",
            baseConvertTarget: "おはよう",
            possibleNexts: []
        )

        XCTAssertEqual(candidates.map(\.text), ["おはようございます"])
        XCTAssertEqual(candidates.first?.composingCount, .surfaceCount(4))
    }
}
