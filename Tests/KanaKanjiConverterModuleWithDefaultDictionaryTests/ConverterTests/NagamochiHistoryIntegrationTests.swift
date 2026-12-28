import Foundation
@testable import KanaKanjiConverterModule
import KanaKanjiConverterModuleWithDefaultDictionary
import SwiftUtils
import XCTest

final class NagamochiHistoryIntegrationTests: XCTestCase {
    // [Hazkey Community Patch]
    // backendLibraryを指定しない場合はllama.cppで読み込む (Linuxの経路)
    private func modelAndLibrary() throws -> (model: URL, library: URL?) {
        let environment = ProcessInfo.processInfo.environment
        guard let model = environment["AZK_TEST_NAGAMOCHI_MODEL"] else {
            throw XCTSkip("Supply a Nagamochi GGUF (and optionally a dylib) to run this test")
        }
        let library = environment["AZK_TEST_NAGAMOCHI_LIBRARY"].map { URL(fileURLWithPath: $0) }
        if library == nil {
            #if Zenzai || ZenzaiCPU
            loadGGMLBackends(from: environment["GGML_BACKEND_DIR"])
            #else
            throw XCTSkip("Build with a Zenzai trait or supply AZK_TEST_NAGAMOCHI_LIBRARY")
            #endif
        }
        return (URL(fileURLWithPath: model), library)
    }

    private func mode(
        _ paths: (model: URL, library: URL?), directory: URL, searchCorrectionCheckpoints: Bool = true
    ) -> ConvertRequestOptions.ZenzaiMode {
        guard let library = paths.library else {
            return .on(weight: paths.model, personalizationMode: nil, correctionHistoryDirectory: directory,
                       searchCorrectionCheckpoints: searchCorrectionCheckpoints)
        }
        return .nagamochi(weight: paths.model, backendLibrary: library, correctionHistoryDirectory: directory,
                          searchCorrectionCheckpoints: searchCorrectionCheckpoints)
    }

    private func options(
        _ learning: LearningType, mode: ConvertRequestOptions.ZenzaiMode, directory: URL
    ) -> ConvertRequestOptions {
        .init(requireJapanesePrediction: .disabled, requireEnglishPrediction: .disabled,
              keyboardLanguage: .ja_JP, learningType: learning, memoryDirectoryURL: directory,
              sharedContainerURL: directory, textReplacer: .empty, specialCandidateProviders: [],
              zenzaiMode: mode, metadata: nil)
    }

    private func temporaryDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    private var candidate: Candidate {
        Candidate(text: "型学", value: -8, composingCount: .surfaceCount(4), lastMid: MIDData.一般.mid,
                  data: [.init(word: "型学", ruby: "カタガク", cid: CIDData.一般名詞.cid,
                               mid: MIDData.一般.mid, value: -8)])
    }

    private func top(_ reading: String, converter: KanaKanjiConverter, options: ConvertRequestOptions) -> String? {
        var composing = ComposingText()
        composing.insertAtCursorPosition(reading, inputStyle: .direct)
        converter.stopComposition()
        return converter.requestCandidates(composing, options: options).mainResults.first?.text
    }

    func testExplicitCorrectionIsRetrievedAfterReload() throws {
        let paths = try self.modelAndLibrary()
        let root = try self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let mode = self.mode(paths, directory: root)
        let teaching = self.options(.inputAndOutput, mode: mode, directory: root)
        let reading = self.options(.onlyOutput, mode: mode, directory: root)
        let disabled = self.options(.nothing, mode: mode, directory: root)
        let candidate = self.candidate
        let teacher = KanaKanjiConverter.withDefaultDictionary()
        defer { teacher.releaseZenzaiResources() }
        XCTAssertFalse(try teacher.recordNagamochiCorrection(candidate, options: reading))
        XCTAssertFalse(try teacher.recordNagamochiCorrection(candidate, replacing: candidate, options: teaching))
        for _ in 0..<4 {
            XCTAssertTrue(try teacher.recordNagamochiCorrection(candidate, options: teaching))
        }
        let corrected = try XCTUnwrap(teacher.nagamochiHistorySnapshot)
        // [Hazkey Community Patch]
        // 通常の確定のみでは履歴を変えない
        XCTAssertFalse(try teacher.recordNagamochiHistory([.confirmation(surface: "京都に行きました。")], options: teaching))
        XCTAssertEqual(teacher.nagamochiHistorySnapshot, corrected)
        XCTAssertTrue(try teacher.recordNagamochiHistory([.correction(reading: "オウサカ", surface: "逢坂")], options: teaching))
        let last = try XCTUnwrap(teacher.nagamochiHistorySnapshot)
        XCTAssertNotEqual(last, corrected)
        teacher.releaseZenzaiResources()

        let files = try FileManager.default.subpathsOfDirectory(atPath: root.path)
        XCTAssertTrue(files.contains { $0.contains("checkpoints/") && $0.hasSuffix(".bin") })

        let fresh = KanaKanjiConverter.withDefaultDictionary()
        defer { fresh.releaseZenzaiResources() }
        XCTAssertNotEqual(self.top("かたがく", converter: fresh, options: disabled), "型学")
        XCTAssertEqual(self.top("かたがく", converter: fresh, options: reading), "型学")
        XCTAssertEqual(fresh.lastZenzaiCheckpointLookup?.restored, true)
        // [Hazkey Community Patch]
        // 訂正直後の状態で「学ぶ」と「学」のどちらを選ぶかはモデルに依存するため、訂正した語の表記のみを確かめる
        XCTAssertEqual(self.top("かたがくをまなぶ", converter: fresh, options: reading)?.hasPrefix("型学を"), true)
        XCTAssertEqual(fresh.lastZenzaiCheckpointLookup?.matched, true)

        let unmatched = self.top("きょうと", converter: fresh, options: reading)
        XCTAssertEqual(fresh.lastZenzaiCheckpointLookup?.matched, false)
        XCTAssertEqual(fresh.nagamochiHistorySnapshot, last)
        let noHistory = self.mode(paths, directory: root, searchCorrectionCheckpoints: false)
        XCTAssertEqual(unmatched, self.top("きょうと", converter: fresh,
            options: self.options(.onlyOutput, mode: noHistory, directory: root)))
        fresh.releaseZenzaiResources()

        // Simulate a checkpoint eviction while retaining the learned dictionary.
        for path in try FileManager.default.subpathsOfDirectory(atPath: root.path) where path.hasSuffix("/checkpoints") {
            try FileManager.default.removeItem(at: root.appendingPathComponent(path))
        }
        _ = self.top("かたがく", converter: fresh, options: reading)
        XCTAssertEqual(fresh.lastZenzaiCheckpointLookup?.matched, false)
        XCTAssertTrue(fresh.unlearnedZenzaiUserDictionaryTerms(in: candidate).contains(.init(reading: "カタガク", surface: "型学")))
        try fresh.forgetNagamochiHistory(directory: root)
        XCTAssertNotEqual(self.top("かたがく", converter: fresh, options: reading), "型学")
    }

    func testCorrectionCanBeRetrievedByItsWordAfterRestart() throws {
        let paths = try self.modelAndLibrary()
        let root = try self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let mode = self.mode(paths, directory: root)
        let teacher = KanaKanjiConverter.withDefaultDictionary()
        defer { teacher.releaseZenzaiResources() }
        let term = ZenzaiCheckpointTerm(reading: "カタガク", surface: "型学")
        XCTAssertTrue(try teacher.recordNagamochiHistory([
            .confirmation(surface: "専攻について。"),
            .correction(reading: "カタガクヲマナブ", surface: "型学を学ぶ"),
            .correction(reading: "オウサカ", surface: "逢坂")
        ], options: self.options(.inputAndOutput, mode: mode, directory: root), correctionTerms: [1: [term]]))
        teacher.releaseZenzaiResources()

        let fresh = KanaKanjiConverter.withDefaultDictionary()
        defer { fresh.releaseZenzaiResources() }
        let reading = self.options(.onlyOutput, mode: mode, directory: root)
        _ = self.top("かたがく", converter: fresh, options: reading)
        XCTAssertEqual(fresh.lastZenzaiCheckpointLookup?.restored, true)
    }

    // [Hazkey Community Patch]
    // チェックポイントを書き込めない訂正は失敗を返し、それまでの履歴と以後の記録に影響しないことを検証する
    func testFailedCheckpointWriteKeepsTheSavedHistory() throws {
        let paths = try self.modelAndLibrary()
        let root = try self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let teaching = self.options(.inputAndOutput, mode: self.mode(paths, directory: root), directory: root)
        let converter = KanaKanjiConverter.withDefaultDictionary()
        defer { converter.releaseZenzaiResources() }
        XCTAssertTrue(try converter.recordNagamochiCorrection(self.candidate, options: teaching))
        let files = try FileManager.default.subpathsOfDirectory(atPath: root.path)
        let state = root.appendingPathComponent(try XCTUnwrap(files.first { $0.hasSuffix("/state.bin") }))
        let checkpoints = root.appendingPathComponent(try XCTUnwrap(files.first { $0.hasSuffix("/checkpoints") }))
        let saved = try Data(contentsOf: state)
        let snapshot = try XCTUnwrap(converter.nagamochiHistorySnapshot)

        // 2件目の書き込みのみが失敗しても、1件目のファイルと文書の照合の変更を残さない
        let bins = { try FileManager.default.subpathsOfDirectory(atPath: checkpoints.path).filter { $0.hasSuffix(".bin") }.sorted() }
        let index = checkpoints.appendingPathComponent(try XCTUnwrap(
            FileManager.default.subpathsOfDirectory(atPath: checkpoints.path).first { $0.hasSuffix("index-v1.plist") }))
        let savedIndex = try Data(contentsOf: index)
        let savedBins = try bins()
        let lastID = try XCTUnwrap(savedBins.compactMap { UInt64(($0 as NSString).lastPathComponent.dropLast(4)) }.max())
        let blocked = (UInt64(2)...9).map { index.deletingLastPathComponent().appendingPathComponent("\(lastID + $0).bin") }
        for url in blocked {
            try FileManager.default.createDirectory(at: url.appendingPathComponent("block"), withIntermediateDirectories: true)
        }
        XCTAssertThrowsError(try converter.recordNagamochiHistory(
            [.correction(reading: "オウサカ", surface: "逢坂"), .correction(reading: "ヤマ", surface: "耶麻")], options: teaching))
        for url in blocked { try FileManager.default.removeItem(at: url) }
        XCTAssertEqual(try bins(), savedBins)
        XCTAssertEqual(converter.nagamochiHistorySnapshot, snapshot)
        try converter.flushNagamochiHistory()
        XCTAssertEqual(try Data(contentsOf: index), savedIndex)

        let moved = root.appendingPathComponent("moved-checkpoints")
        try FileManager.default.moveItem(at: checkpoints, to: moved)
        try Data().write(to: checkpoints)
        XCTAssertThrowsError(try converter.recordNagamochiHistory(
            [.correction(reading: "オウサカ", surface: "逢坂")], options: teaching))
        XCTAssertEqual(try Data(contentsOf: state), saved)
        XCTAssertEqual(converter.nagamochiHistorySnapshot, snapshot)
        try FileManager.default.removeItem(at: checkpoints)
        try FileManager.default.moveItem(at: moved, to: checkpoints)

        XCTAssertTrue(try converter.recordNagamochiHistory(
            [.correction(reading: "オウサカ", surface: "逢坂")], options: teaching))
        XCTAssertNotEqual(try Data(contentsOf: state), saved)
        XCTAssertEqual(self.top("かたがく", converter: converter, options: teaching), "型学")
    }

    // [Hazkey Community Patch]
    // 索引を公開できない訂正は失敗を返すがメモリに残り、次の保存で公開されることを検証する
    func testFailedIndexPublicationIsRetried() throws {
        let paths = try self.modelAndLibrary()
        let root = try self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let teaching = self.options(.inputAndOutput, mode: self.mode(paths, directory: root), directory: root)
        let converter = KanaKanjiConverter.withDefaultDictionary()
        defer { converter.releaseZenzaiResources() }
        XCTAssertTrue(try converter.recordNagamochiHistory(
            [.correction(reading: "オウサカ", surface: "逢坂")], options: teaching))
        let index = root.appendingPathComponent(try XCTUnwrap(
            FileManager.default.subpathsOfDirectory(atPath: root.path).first { $0.hasSuffix("/index-v1.plist") }))
        let saved = try Data(contentsOf: index)

        try FileManager.default.removeItem(at: index)
        try FileManager.default.createDirectory(at: index.appendingPathComponent("block"), withIntermediateDirectories: true)
        XCTAssertThrowsError(try converter.recordNagamochiCorrection(self.candidate, options: teaching))
        XCTAssertEqual(self.top("かたがく", converter: converter, options: teaching), "型学")

        try FileManager.default.removeItem(at: index)
        try converter.flushNagamochiHistory()
        XCTAssertNotEqual(try Data(contentsOf: index), saved)
        converter.releaseZenzaiResources()
        XCTAssertEqual(self.top("かたがく", converter: converter, options: teaching), "型学")
    }

    // [Hazkey Community Patch]
    // 検索キーで除かれる改行や、空白を含めて上限を超える読みの訂正を記録しないことを検証する
    func testCorrectionWithNewlineOrOverlongRawReadingIsNotRecorded() throws {
        let paths = try self.modelAndLibrary()
        let root = try self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let teaching = self.options(.inputAndOutput, mode: self.mode(paths, directory: root), directory: root)
        let converter = KanaKanjiConverter.withDefaultDictionary()
        defer { converter.releaseZenzaiResources() }
        for reading in ["ア\nイ", "ア" + String(repeating: " ", count: 256)] {
            XCTAssertFalse(try converter.recordNagamochiHistory(
                [.correction(reading: reading, surface: "愛")], options: teaching))
        }
        XCTAssertNil(converter.nagamochiHistorySnapshot)
    }

    // [Hazkey Community Patch]
    // 同じパスのモデルを差し替えた場合は、読み直すまで訂正履歴を記録しないことを検証する
    func testReplacedModelIsNotRecordedUntilReloaded() throws {
        let paths = try self.modelAndLibrary()
        let root = try self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = root.appendingPathComponent("model.gguf")
        let source = paths.model.resolvingSymlinksInPath()
        try FileManager.default.copyItem(at: source, to: model)
        let teaching = self.options(
            .inputAndOutput, mode: self.mode((model, paths.library), directory: root), directory: root)
        let converter = KanaKanjiConverter.withDefaultDictionary()
        defer { converter.releaseZenzaiResources() }
        _ = self.top("かたがく", converter: converter, options: self.options(
            .nothing, mode: self.mode((model, paths.library), directory: root), directory: root))

        try FileManager.default.removeItem(at: model)
        try FileManager.default.copyItem(at: source, to: model)
        XCTAssertNotEqual(try? converter.recordNagamochiCorrection(self.candidate, options: teaching), true)
        converter.releaseZenzaiResources()
        XCTAssertTrue(try converter.recordNagamochiCorrection(self.candidate, options: teaching))
    }

    // [Hazkey Community Patch]
    // 消去しても固定した候補は残り、以後の学習の保存や解放で履歴が書き戻されないことを検証する
    func testForgettingKeepsThePinnedCandidateAndNothingIsWrittenBack() throws {
        let paths = try self.modelAndLibrary()
        let root = try self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let teaching = self.options(.inputAndOutput, mode: self.mode(paths, directory: root), directory: root)
        let converter = KanaKanjiConverter.withDefaultDictionary()
        defer { converter.releaseZenzaiResources() }
        XCTAssertTrue(try converter.recordNagamochiCorrection(self.candidate, options: teaching))
        XCTAssertNotNil(converter.nagamochiHistorySnapshot)

        var composing = ComposingText()
        composing.insertAtCursorPosition("きょうと", inputStyle: .direct)
        let accepted = try XCTUnwrap(converter.requestCandidates(composing, options: teaching).mainResults.first)
        XCTAssertTrue(converter.acceptPredictionCandidate(accepted, composingText: &composing))
        _ = converter.requestCandidates(composing, options: teaching)
        XCTAssertNotNil(converter.acceptedPrefixCandidate(for: composing))

        let generation = converter.zenzaiCorrectionHistoryGeneration
        try converter.forgetNagamochiHistory(directory: root)
        XCTAssertEqual(converter.zenzaiCorrectionHistoryGeneration, generation + 1)
        XCTAssertNil(converter.nagamochiHistorySnapshot)
        XCTAssertNotNil(converter.acceptedPrefixCandidate(for: composing))

        try converter.commitUpdateLearningData()
        converter.releaseZenzaiResources()
        let files = try FileManager.default.subpathsOfDirectory(atPath: root.path)
        XCTAssertEqual(files.filter { $0.contains("nagamochi-history") && ($0.hasSuffix(".bin") || $0.contains("learned-corrections/")) }, [])
    }

    // [Hazkey Community Patch]
    // 語を消すとその語を含む訂正のみが消え、積み直しを中断しても、残りのみを初めから記録した履歴と同じになることを検証する
    func testForgettingAWordRebuildsTheOtherCorrections() throws {
        let paths = try self.modelAndLibrary()
        let root = try self.temporaryDirectory()
        let expectedRoot = try self.temporaryDirectory()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: expectedRoot)
        }
        let kept: [(reading: String, surface: String)] = [("カタガク", "型学"), ("オウサカ", "逢坂"), ("ヤマ", "耶麻")]
        let forgotten = ZenzaiCheckpointTerm(reading: "キカイ", surface: "奇怪")
        func record(_ item: (reading: String, surface: String), terms: [ZenzaiCheckpointTerm] = [],
                    in directory: URL, with converter: KanaKanjiConverter) throws {
            let options = self.options(.inputAndOutput, mode: self.mode(paths, directory: directory), directory: directory)
            XCTAssertTrue(try converter.recordNagamochiHistory(
                [.correction(reading: item.reading, surface: item.surface)], options: options, correctionTerms: [0: terms]))
        }
        let expected = KanaKanjiConverter.withDefaultDictionary()
        for item in kept { try record(item, in: expectedRoot, with: expected) }
        let expectedSnapshot = try XCTUnwrap(expected.nagamochiHistorySnapshot)
        expected.releaseZenzaiResources()

        let reading = self.options(.onlyOutput, mode: self.mode(paths, directory: root), directory: root)
        let converter = KanaKanjiConverter.withDefaultDictionary()
        try record(kept[0], in: root, with: converter)
        try record(("キカイナジケン", "奇怪な事件"), terms: [forgotten], in: root, with: converter)
        try record(kept[1], in: root, with: converter)
        try record(kept[2], in: root, with: converter)

        // 含まれない語の削除では何も変えない
        let snapshot = try XCTUnwrap(converter.nagamochiHistorySnapshot)
        try converter.forgetNagamochiCorrections([.init(reading: "キカイ", surface: "機械")], directory: root)
        XCTAssertEqual(converter.nagamochiHistorySnapshot, snapshot)
        XCTAssertFalse(converter.needsNagamochiHistoryRebuild)

        try converter.forgetNagamochiCorrections([forgotten], directory: root)
        for path in try FileManager.default.subpathsOfDirectory(atPath: root.path) where !path.hasSuffix(".lock") {
            guard let data = try? Data(contentsOf: root.appendingPathComponent(path)) else { continue }
            for encoding in [String.Encoding.utf8, .utf16BigEndian] {
                XCTAssertNil(data.range(of: try XCTUnwrap("奇怪".data(using: encoding))), path)
            }
        }
        _ = self.top("かたがく", converter: converter, options: reading)
        XCTAssertTrue(converter.needsNagamochiHistoryRebuild)
        converter.rebuildNagamochiHistoryStep()
        XCTAssertEqual(self.top("かたがく", converter: converter, options: reading), "型学")
        XCTAssertTrue(converter.needsNagamochiHistoryRebuild)
        converter.releaseZenzaiResources()

        let fresh = KanaKanjiConverter.withDefaultDictionary()
        defer { fresh.releaseZenzaiResources() }
        _ = self.top("かたがく", converter: fresh, options: reading)
        // 推論できない間は中断し、次に開いた時に残りから再開する
        fresh.rebuildNagamochiHistoryStep(allowsInference: false)
        XCTAssertFalse(fresh.needsNagamochiHistoryRebuild)
        fresh.releaseZenzaiResources()
        _ = self.top("かたがく", converter: fresh, options: reading)
        for _ in 1..<kept.count {
            XCTAssertTrue(fresh.needsNagamochiHistoryRebuild)
            fresh.rebuildNagamochiHistoryStep()
        }
        XCTAssertFalse(fresh.needsNagamochiHistoryRebuild)
        XCTAssertEqual(fresh.nagamochiHistorySnapshot, expectedSnapshot)
        for item in kept {
            _ = self.top(item.reading.toHiragana(), converter: fresh, options: reading)
            XCTAssertEqual(fresh.lastZenzaiCheckpointLookup?.matched, true, item.reading)
        }
        _ = self.top("きかい", converter: fresh, options: reading)
        XCTAssertEqual(fresh.lastZenzaiCheckpointLookup?.matched, false)
        XCTAssertFalse(try FileManager.default.subpathsOfDirectory(atPath: root.path)
            .contains { $0.hasSuffix(NagamochiHistoryDisk.pendingFileName) || $0.contains(NagamochiHistoryDisk.deletingPrefix) })
    }

    // [Hazkey Community Patch]
    // 索引と状態の保存の間で終了しても、状態に無い訂正のみを積み直し、終了しなかった場合と同じ履歴になることを検証する
    func testCorrectionsMissingFromTheStateAreRebuiltFromTheIndex() throws {
        let paths = try self.modelAndLibrary()
        let root = try self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let teaching = self.options(.inputAndOutput, mode: self.mode(paths, directory: root), directory: root)
        let teacher = KanaKanjiConverter.withDefaultDictionary()
        let first = KanaKanjiConverter.ZenzaiHistoryRecord.correction(reading: "オウサカ", surface: "逢坂")
        XCTAssertTrue(try teacher.recordNagamochiHistory([first], options: teaching))
        let state = root.appendingPathComponent(try XCTUnwrap(
            FileManager.default.subpathsOfDirectory(atPath: root.path).first { $0.hasSuffix("/state.bin") }))
        let saved = try Data(contentsOf: state)
        // 同じ語をもう一度訂正すると、索引の位置は状態より後ろへ変わる
        XCTAssertTrue(try teacher.recordNagamochiHistory([first], options: teaching))
        XCTAssertTrue(try teacher.recordNagamochiCorrection(self.candidate, options: teaching))
        let expected = try XCTUnwrap(teacher.nagamochiHistorySnapshot)
        teacher.releaseZenzaiResources()
        try saved.write(to: state)

        // 積み直す前に索引を保存しても、残りを失わない
        let interrupted = KanaKanjiConverter.withDefaultDictionary()
        _ = self.top("かたがく", converter: interrupted, options: teaching)
        XCTAssertTrue(interrupted.needsNagamochiHistoryRebuild)
        try interrupted.flushNagamochiHistory()
        interrupted.releaseZenzaiResources()

        let converter = KanaKanjiConverter.withDefaultDictionary()
        defer { converter.releaseZenzaiResources() }
        _ = self.top("かたがく", converter: converter, options: teaching)
        for _ in 0..<2 {
            XCTAssertTrue(converter.needsNagamochiHistoryRebuild)
            converter.rebuildNagamochiHistoryStep()
        }
        XCTAssertFalse(converter.needsNagamochiHistoryRebuild)
        XCTAssertEqual(converter.nagamochiHistorySnapshot, expected)
        XCTAssertEqual(self.top("かたがく", converter: converter, options: teaching), "型学")
        XCTAssertEqual(converter.lastZenzaiCheckpointLookup?.matched, true)
    }

    // [Hazkey Community Patch]
    // 積み直せない訂正がある場合は中断し、残りの一覧を消さないことを検証する
    func testFailedRebuildKeepsTheRemainingCorrections() throws {
        let paths = try self.modelAndLibrary()
        let root = try self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let teaching = self.options(.inputAndOutput, mode: self.mode(paths, directory: root), directory: root)
        let teacher = KanaKanjiConverter.withDefaultDictionary()
        XCTAssertTrue(try teacher.recordNagamochiCorrection(self.candidate, options: teaching))
        teacher.releaseZenzaiResources()
        let state = root.appendingPathComponent(try XCTUnwrap(
            FileManager.default.subpathsOfDirectory(atPath: root.path).first { $0.hasSuffix("/state.bin") }))
        let pending = state.deletingLastPathComponent().appendingPathComponent(NagamochiHistoryDisk.pendingFileName)
        // 改行を含む読みは積み直せない
        let entries = ["ア\nイ", "ヤマ"].enumerated().map { offset, reading in
            ZenzCorrectionCheckpoints.Entry(
                key: .init(documentID: nil, scope: nil, unscopedContext: nil, reading: reading, surface: "耶麻"),
                id: UInt64(offset + 1), position: offset + 1, size: 1, digest: Data(count: 32), bigrams: [], aliases: nil,
                lastAccess: UInt64(offset + 1))
        }
        try ZenzCorrectionCheckpoints.encode(.init(entries: entries, scopes: nil)).write(to: pending)

        let converter = KanaKanjiConverter.withDefaultDictionary()
        defer { converter.releaseZenzaiResources() }
        _ = self.top("かたがく", converter: converter, options: teaching)
        XCTAssertTrue(converter.needsNagamochiHistoryRebuild)
        converter.rebuildNagamochiHistoryStep()
        XCTAssertFalse(converter.needsNagamochiHistoryRebuild)
        try converter.flushNagamochiHistory()
        XCTAssertEqual(try ZenzCorrectionCheckpoints.readIndex(at: pending)?.entries.map(\.key.reading), ["ア\nイ", "ヤマ"])
    }

    // [Hazkey Community Patch]
    // 索引を読めず、語を含むかを判定できない場合は、語を残さないために全て消すことを検証する
    func testForgettingErasesEverythingWhenTheIndexIsUnreadable() throws {
        let root = try self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let checkpoints = root.appendingPathComponent("\(NagamochiHistoryDisk.rootDirectoryName)/model/backend/checkpoints")
        try FileManager.default.createDirectory(at: checkpoints, withIntermediateDirectories: true)
        try Data("not a plist".utf8).write(to: checkpoints.appendingPathComponent("index-v1.plist"))
        let converter = KanaKanjiConverter.withDefaultDictionary()
        try converter.forgetNagamochiCorrections([.init(reading: "キカイ", surface: "奇怪")], directory: root)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: root.appendingPathComponent(NagamochiHistoryDisk.rootDirectoryName).path))
    }
}
