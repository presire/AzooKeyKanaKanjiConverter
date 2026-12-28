// [Hazkey Community Patch]
// 訂正履歴について、モデルを読み込まずに判定できる変換器の扱いを検証する
@testable import KanaKanjiConverterModule
import Foundation
import XCTest

final class HazkeyNagamochiConverterHistoryTests: XCTestCase {
    private var dictionaryMockURL: URL {
        Bundle.module.resourceURL!.standardizedFileURL.appendingPathComponent("DictionaryMock", isDirectory: true)
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("HazkeyNagamochiConverterHistoryTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func contents(of directory: URL) throws -> [String] {
        try FileManager.default.subpathsOfDirectory(atPath: directory.path)
    }

    private func options(_ learning: LearningType, mode: ConvertRequestOptions.ZenzaiMode, directory: URL) -> ConvertRequestOptions {
        .init(requireJapanesePrediction: .disabled, requireEnglishPrediction: .disabled,
              keyboardLanguage: .ja_JP, learningType: learning, memoryDirectoryURL: directory,
              sharedContainerURL: directory, textReplacer: .empty, specialCandidateProviders: [],
              zenzaiMode: mode, metadata: nil)
    }

    private var candidate: Candidate {
        Candidate(text: "型学", value: -8, composingCount: .surfaceCount(4), lastMid: MIDData.一般.mid,
                  data: [.init(word: "型学", ruby: "カタガク", cid: CIDData.一般名詞.cid, mid: MIDData.一般.mid, value: -8)])
    }

    /// 記録の対象外の要求は、モデルを読み込まず、ファイルを作らない
    func testNothingIsRecordedWithoutLearningUpdatesOrADirectory() throws {
        let root = try self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let weight = root.appendingPathComponent("missing.gguf")
        let history = ConvertRequestOptions.ZenzaiMode.on(weight: weight, personalizationMode: nil, correctionHistoryDirectory: root)
        let noDirectory = ConvertRequestOptions.ZenzaiMode.on(weight: weight, personalizationMode: nil)
        let converter = KanaKanjiConverter(dictionaryURL: self.dictionaryMockURL)

        for (learning, mode) in [(LearningType.nothing, history), (.onlyOutput, history), (.inputAndOutput, .off), (.inputAndOutput, noDirectory)] {
            let options = self.options(learning, mode: mode, directory: root)
            XCTAssertFalse(try converter.recordNagamochiHistory([.confirmation(surface: "型学")], options: options))
            XCTAssertFalse(try converter.recordNagamochiCorrection(self.candidate, options: options))
        }
        XCTAssertFalse(try converter.recordNagamochiHistory([], options: self.options(.inputAndOutput, mode: history, directory: root)))
        XCTAssertEqual(converter.unlearnedZenzaiUserDictionaryTerms(in: self.candidate), [])
        XCTAssertEqual(try self.contents(of: root), [])
    }

    /// 履歴の期は消去で進み、解放と保存と破棄では進まない
    func testForgettingAdvancesTheGenerationAndReleasingDoesNot() throws {
        let root = try self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let converter = KanaKanjiConverter(dictionaryURL: self.dictionaryMockURL)
        let before = converter.zenzaiCorrectionHistoryGeneration

        try converter.flushNagamochiHistory()
        converter.discardNagamochiHistory()
        converter.releaseZenzaiResources()
        XCTAssertEqual(converter.zenzaiCorrectionHistoryGeneration, before)

        try converter.forgetNagamochiHistory(directory: root)
        XCTAssertEqual(converter.zenzaiCorrectionHistoryGeneration, before + 1)
        try converter.commitUpdateLearningData()
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("nagamochi-history-v2").path))
    }

    /// 訂正の検索用の辞書は、補助辞書の有効と無効を本体の辞書から受け継ぐ
    func testSupplementalDictionarySettingsAreCopiedToSearchDictionaries() {
        let store = DicdataStore(dictionaryURL: self.dictionaryMockURL, supplementalDictionaryURL: self.dictionaryMockURL)
        let source = store.prepareState()
        let destination = store.prepareState()
        let id = DicdataStore.legacySupplementalSourceID

        XCTAssertTrue(source.updateSupplementalDictionaryEnabled(false, for: id))
        store.copySupplementalDictionaryEnabled(from: source, to: destination)
        XCTAssertFalse(destination.isSupplementalDictionaryEnabled(id))

        XCTAssertTrue(source.updateSupplementalDictionaryEnabled(true, for: id))
        store.copySupplementalDictionaryEnabled(from: source, to: destination)
        XCTAssertTrue(destination.isSupplementalDictionaryEnabled(id))
    }

    /// 索引を使用する動的ユーザ辞書の判定は、全件を走査した判定と一致する
    func testDynamicUserDictionaryMatchEqualsAFullScan() {
        let store = DicdataStore(dictionaryURL: self.dictionaryMockURL)
        let state = store.prepareState()
        let entries = [("葭田", "ヨシダ"), ("型学", "カタガク"), ("田", "タ"), ("", "")].map { word, ruby in
            DicdataElement(word: word, ruby: ruby, cid: CIDData.固有名詞.cid, mid: MIDData.一般.mid, value: -10)
        }
        state.importDynamicUserDictionary(entries)
        for reading in ["ヨシダ", "オハヨシダ", "ヨシ", "シダ", "カタガクヲ", "カタカ", "タ", "ア", ""] {
            XCTAssertEqual(
                store.mayMatchUserDictionary(in: reading, state: state),
                entries.contains { !$0.ruby.isEmpty && reading.contains($0.ruby) },
                reading
            )
        }
    }

    #if Zenzai || ZenzaiCPU
    /// 読み込めないモデルでは、訂正履歴のファイルを作らない
    func testAnUnloadableModelCreatesNoHistory() throws {
        let root = try self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let mode = ConvertRequestOptions.ZenzaiMode.on(
            weight: root.appendingPathComponent("missing.gguf"), personalizationMode: nil, correctionHistoryDirectory: root
        )
        let converter = KanaKanjiConverter(dictionaryURL: self.dictionaryMockURL)
        XCTAssertFalse(try converter.recordNagamochiHistory(
            [.correction(reading: "カタガク", surface: "型学")],
            options: self.options(.inputAndOutput, mode: mode, directory: root)
        ))
        XCTAssertEqual(try self.contents(of: root), [])
    }
    #endif
}
