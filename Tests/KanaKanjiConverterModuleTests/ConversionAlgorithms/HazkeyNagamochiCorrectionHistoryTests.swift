import Foundation
import XCTest
@testable import KanaKanjiConverterModule

/// Linuxのllama.cpp直接経路で使用する訂正履歴の保存先と削除を確かめる
///
/// - Note: [Hazkey Community Patch]
///   Nagamochiの訂正履歴 (Linux)
final class HazkeyNagamochiCorrectionHistoryTests: XCTestCase {
    /// 一時ディレクトリを作成し、テストの終了時に消す
    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    /// 読みと表記から語を作成する
    private func term(_ reading: String, _ surface: String) throws -> NagamochiCorrectionTerm {
        try XCTUnwrap(NagamochiCorrectionTerm(reading: reading, surface: surface))
    }

    /// 識別子の保存先は「モデルの指紋/識別子」になり、不正な識別子は拒否する
    func testBackendIDSelectsDirectory() throws {
        let root = try makeRoot()
        let model = root.appendingPathComponent("model.gguf")
        try Data("abc".utf8).write(to: model)
        let store = try NagamochiCorrectionHistory(
            root: root, model: model, backendID: NagamochiCorrectionHistory.llamaStateBackendID
        )
        try store.store(term: term("かたがく", "型学"), aliases: [], context: .init(.v3(.init())), state: Data([1]), position: 3)

        let expected = root.appendingPathComponent(NagamochiCorrectionHistory.rootDirectoryName)
            .appendingPathComponent("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
            .appendingPathComponent(NagamochiCorrectionHistory.llamaStateBackendID)
        XCTAssertEqual(NagamochiCorrectionHistory.storedDirectories(root: root).map(\.standardizedFileURL.path),
                       [expected.standardizedFileURL.path])
        XCTAssertThrowsError(try NagamochiCorrectionHistory(root: root, model: model, backendID: ".."))
        XCTAssertThrowsError(try NagamochiCorrectionHistory(root: root, model: model, backendID: "a/b"))
    }

    /// モデルの指紋はプロセスの中で再利用し、内容を書き換えたモデルでは計算し直す
    func testFingerprintIsReusedUntilModelChanges() throws {
        let root = try makeRoot()
        let model = root.appendingPathComponent("model.gguf")
        try Data("abc".utf8).write(to: model)
        let identity = try XCTUnwrap(NagamochiCorrectionHistory.FileIdentity(model))
        let id = NagamochiCorrectionHistory.llamaStateBackendID
        _ = try NagamochiCorrectionHistory(root: root, model: model, backendID: id)
        XCTAssertEqual(NagamochiCorrectionHistory.FingerprintCache.shared.value(for: identity),
                       "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")

        // 同じ大きさの内容へ書き換えると、同一性が変わり新しい指紋の保存先を使用する
        // (ファイル時刻の刻みは数ミリ秒のことがあるため、少し待機してから書き換える)
        Thread.sleep(forTimeInterval: 0.05)
        let handle = try FileHandle(forWritingTo: model)
        try handle.write(contentsOf: Data("abd".utf8))
        try handle.close()
        XCTAssertNotEqual(NagamochiCorrectionHistory.FileIdentity(model), identity)
        let store = try NagamochiCorrectionHistory(root: root, model: model, backendID: id)
        try store.store(term: term("かたがく", "型学"), aliases: [], context: .init(.v3(.init())), state: Data([1]), position: 3)
        XCTAssertEqual(NagamochiCorrectionHistory.storedDirectories(root: root).map { $0.deletingLastPathComponent().lastPathComponent },
                       ["a52d159f262b2c6ddb724a61840befc36eb30c88877a4030b65cbe86298449c9"])
    }

    /// 別名に一致した記録も消し、1件も消さない時は索引を書き換えない
    func testForgetMatchesAliasesAndKeepsIndexWhenNothingMatches() throws {
        let root = try makeRoot()
        let store = NagamochiCorrectionHistory(directory: root)
        let context = NagamochiCorrectionHistory.Context(.v3(.init()))
        try store.store(term: term("かたがく", "型学"), aliases: [term("がく", "学")], context: context, state: Data([1]), position: 3)
        try store.store(term: term("てすと", "試験"), aliases: [], context: context, state: Data([2]), position: 4)
        let index = root.appendingPathComponent("index-v1.plist")
        let before = try Data(contentsOf: index)

        XCTAssertEqual(try store.forget { $0.surface == "存在しない" }, 0)
        XCTAssertEqual(try Data(contentsOf: index), before)
        XCTAssertEqual(try store.forget { $0 == (try? self.term("ガク", "学")) }, 1)
        XCTAssertEqual(store.terms, [try term("テスト", "試験")])
    }

    /// 全てのモデルの保存先から、読みを正規化して一致した記録を消す
    func testForgetNagamochiCorrectionsAcrossModels() throws {
        let root = try makeRoot()
        let converter = KanaKanjiConverter(dicdataStore: DicdataStore(dictionaryURL: root))
        XCTAssertEqual(try converter.forgetNagamochiCorrections([(reading: "かたがく", surface: "型学")], directory: root), 0)

        for (index, backend) in ["model-a", "model-b"].enumerated() {
            let model = root.appendingPathComponent(backend)
            try Data([UInt8(index)]).write(to: model)
            let store = try NagamochiCorrectionHistory(root: root, model: model, backendID: "test")
            try store.store(term: term("かたがく", "型学"), aliases: [], context: .init(.v3(.init())), state: Data([1]), position: 3)
            // モデルのファイルが無くなった保存先も対象にする
            try FileManager.default.removeItem(at: model)
        }
        XCTAssertEqual(try converter.forgetNagamochiCorrections([(reading: "かたがく", surface: "型学")], directory: root), 2)
        XCTAssertTrue(NagamochiCorrectionHistory.storedDirectories(root: root).allSatisfy {
            NagamochiCorrectionHistory(directory: $0).terms.isEmpty
        })
    }

    /// Zenzaiが無効な時は記録せず、再帰型モデルを読み込んでいない時は保存先を作成しない
    func testRecordAndResetSkipWithoutRecurrentModel() throws {
        let root = try makeRoot()
        let converter = KanaKanjiConverter(dicdataStore: DicdataStore(dictionaryURL: root))
        let element = DicdataElement(word: "型学", ruby: "カタガク", cid: CIDData.一般名詞.cid, mid: 100, value: -10)
        let candidate = Candidate(text: "型学", value: -10, composingCount: .inputCount(4), lastMid: 100, data: [element])
        var options = ConvertRequestOptions(
            requireJapanesePrediction: .disabled,
            requireEnglishPrediction: .disabled,
            keyboardLanguage: .ja_JP,
            learningType: .inputAndOutput,
            memoryDirectoryURL: root,
            sharedContainerURL: root,
            textReplacer: .empty,
            specialCandidateProviders: [],
            metadata: nil
        )
        options.zenzaiMode = ConvertRequestOptions.ZenzaiMode.off
        XCTAssertFalse(try converter.recordNagamochiCorrection(candidate, options: options))

        let mode = ConvertRequestOptions.ZenzaiMode.on(
            weight: root.appendingPathComponent("missing.gguf"), personalizationMode: nil, correctionHistoryDirectory: root
        )
        try converter.resetNagamochiCorrectionHistory(mode)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: root.appendingPathComponent(NagamochiCorrectionHistory.rootDirectoryName).path
        ))
    }

    /// 訂正履歴のキャッシュを捨てると、記録を使用した変換の評価済み候補は再利用しない
    func testDiscardCacheDropsEvaluatedCandidateOfHistoryConversion() throws {
        let root = try makeRoot()
        let converter = KanaKanjiConverter(dicdataStore: DicdataStore(dictionaryURL: root))
        let element = DicdataElement(word: "型学", ruby: "カタガク", cid: CIDData.一般名詞.cid, mid: 100, value: -10)
        let candidate = Candidate(text: "型学", value: -10, composingCount: .inputCount(4), lastMid: 100, data: [element])
        var input = ComposingText()
        input.insertAtCursorPosition("かたがく", inputStyle: .direct)
        converter.updateCurrentSessionState {
            $0.nagamochiCheckpointID = UUID()
            $0.zenzaiCache = Kana2Kanji.ZenzaiCache(
                input, constraint: Kana2Kanji.PrefixConstraint(Array("型学".utf8)),
                satisfyingCandidate: candidate, evaluatedSatisfyingCandidate: candidate
            )
        }

        converter.discardNagamochiCorrectionHistoryCache()

        var session: KanaKanjiConverter.ConversionSessionState?
        converter.updateCurrentSessionState { session = $0 }
        XCTAssertNil(session?.nagamochiCheckpointID)
        XCTAssertNotNil(session?.zenzaiCache)
        XCTAssertNil(session?.zenzaiCache?.evaluatedSatisfyingCandidate)
    }
}
