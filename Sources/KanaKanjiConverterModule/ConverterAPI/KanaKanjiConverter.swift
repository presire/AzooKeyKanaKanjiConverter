//
//  KanaKanjiConverter.swift
//  AzooKeyKanaKanjiConverter
//
//  Created by ensan on 2020/09/03.
//  Copyright © 2020 ensan. All rights reserved.
//

import Algorithms
import EfficientNGram
public import Foundation
import SwiftUtils

// [Hazkey Community Patch]
extension Kana2Kanji {
    /// Zenzai要求中でカーソルが途中の場合のみ、変換対象をカーソルまでの読みに切り詰める
    ///
    /// Zenzaiを使用しない要求では全文をそのまま返すため、上流の挙動は変わらない
    ///
    /// - Parameters:
    ///   - inputData: 変換対象の入力
    ///   - zenzaiRequested: Zenzai変換が要求されているかどうか
    /// - Returns: 後処理とセッション状態の保存に使用する変換対象
    /// - Note: [Hazkey Community Patch]
    static func hazkeyConversionTarget(for inputData: ComposingText, zenzaiRequested: Bool) -> ComposingText {
        (zenzaiRequested && !inputData.isAtEndIndex) ? inputData.prefixToCursorPosition() : inputData
    }
}

/// かな漢字変換の管理を受け持つクラス
public final class KanaKanjiConverter {
    /// 1つのConverterを複数の入力セッションで共有するための識別子。
    public struct ConversionSessionID: Hashable, Sendable {
        fileprivate let rawValue: String
    }

    public enum ConversionSessionError: Error, Equatable, Sendable {
        case unknownSession(ConversionSessionID)
    }

    private let converter: Kana2Kanji
    // [Hazkey Community Patch]
    // @testableなテストからラティスの出所を操作するためinternalにする
    struct ConversionSessionState {
        var previousInputData: ComposingText?
        /// 現在のラティスがZenzai経路で作成されたかどうかを示す
        ///
        /// 非Zenzai経路の差分更新で再利用すると候補が失われるため、再作成の判定に使用する
        ///
        /// - Note: [Hazkey Community Patch]
        var latticeIsFromZenzai = false
        var lattice: Lattice = .init()
        var completedData: Candidate?
        var zenzaiCache: Kana2Kanji.ZenzaiCache?
        var zenzaiCheckpointID: ZenzEvaluationHistoryKey = .none
        var zenzaiUserDictionaryTerms: [ZenzaiCheckpointTerm] = []
        var zenzaiPreferredLearnedTerms: Set<ZenzaiCheckpointTerm> = []
        /// 下書きに使用した訂正語の辞書の番号 (優先する学習語がある場合のみ意味を持つ)
        var zenzaiDraftDictionarySerial: UInt64?
        /// 組成ごとの通し番号 (一時セッションではnil)
        ///
        /// - Note: [Hazkey Community Patch]
        ///   Nagamochiの読みの状態の先読み
        var readingComposition: UInt64? = ZenzHistorySerial.next()
        var zenzaiTypoCache: ZenzaiTypoGenerationCache = .init()
        var ngramCache: NGramCache = .init()
        var predictiveInputCache: PredictiveInputCacheEntry?
        var stablePredictionCandidateCache: StablePredictionCandidateCacheEntry?
        var lastData: DicdataElement?
    }
    private static let defaultSessionID = ConversionSessionID(rawValue: "default")

    public init(dicdataStore: DicdataStore) {
        self.converter = .init(dicdataStore: dicdataStore)
        self.dicdataStoreState = dicdataStore.prepareState()
    }
    /// 辞書と単一の補助辞書から変換器を作成する
    ///
    /// 複数の補助辞書に対応した実装への互換窓口で、補助辞書は先頭ソースとして登録される
    ///
    /// - Parameters:
    ///   - dictionaryURL: システム辞書の置き場
    ///   - supplementalDictionaryURL: 補助辞書の置き場 (nilの場合は補助辞書なし)
    ///   - preloadDictionary: 辞書を先読みするかどうか
    /// - Note: [Hazkey Community Patch]
    public convenience init(dictionaryURL: URL, supplementalDictionaryURL: URL? = nil, preloadDictionary: Bool = false) {
        let dicdataStore = DicdataStore(
            dictionaryURL: dictionaryURL,
            supplementalDictionaryURL: supplementalDictionaryURL,
            preloadDictionary: preloadDictionary
        )
        self.init(dicdataStore: dicdataStore)
    }
    /// 辞書と複数の補助辞書ソースから変換器を作成する
    ///
    /// ソースは構築時に固定され、IDの重複や不正なIDがある場合は失敗する
    ///
    /// - Parameters:
    ///   - dictionaryURL: システム辞書の置き場
    ///   - supplementalDictionaries: 補助辞書ソースの宣言順の一覧
    ///   - preloadDictionary: 辞書を先読みするかどうか
    /// - Throws: ソースが空の場合やIDが重複・不正な場合はSupplementalDictionaryConfigurationError
    public convenience init(
        dictionaryURL: URL,
        supplementalDictionaries: [SupplementalDictionarySource],
        preloadDictionary: Bool = false
    ) throws {
        let dicdataStore = try DicdataStore(
            dictionaryURL: dictionaryURL,
            supplementalDictionaries: supplementalDictionaries,
            preloadDictionary: preloadDictionary
        )
        self.init(dicdataStore: dicdataStore)
    }
    static func withoutDictionary() -> KanaKanjiConverter {
        KanaKanjiConverter(dictionaryURL: URL(fileURLWithPath: "/dev/null"), preloadDictionary: false)
    }

    nonisolated public static let defaultSpecialCandidateProviders: [any SpecialCandidateProvider] = [
        CalendarSpecialCandidateProvider(),
        EmailAddressSpecialCandidateProvider(),
        UnicodeSpecialCandidateProvider(),
        VersionSpecialCandidateProvider(),
        TimeExpressionSpecialCandidateProvider(),
        CommaSeparatedNumberSpecialCandidateProvider()
    ]
    private var checker = SpellChecker()
    private var checkerInitialized: [KeyboardLanguage: Bool] = [.none: true, .ja_JP: true]

    // 前回の変換や確定の情報を取っておく部分。
    private var sessions: [ConversionSessionID: ConversionSessionState] = [
        KanaKanjiConverter.defaultSessionID: .init()
    ]
    private var activeSessionID = KanaKanjiConverter.defaultSessionID
    /// Zenzaiのためのzenzモデル
    private var zenz: Zenz?
    // [Hazkey Community Patch]
    /// 訂正履歴を分ける単位 (保存先・モデル・バックエンド) と、モデルを読み込んだデバイス構成
    private struct NagamochiHistoryTarget: Equatable {
        var directory: URL
        var modelURL: URL
        var deviceConfig: ZenzaiDeviceConfig
        var backend: ZenzaiBackend

        static func normalized(_ directory: URL) -> URL {
            URL(fileURLWithPath: directory.standardizedFileURL.path, isDirectory: true)
        }

        /// デバイス構成の違いは履歴を分けない
        func sharesHistory(with other: Self) -> Bool {
            self.directory == other.directory && self.modelURL == other.modelURL && self.backend == other.backend
        }
    }
    // [Hazkey Community Patch]
    /// 開いている訂正履歴
    private struct NagamochiHistory {
        var target: NagamochiHistoryTarget
        var disk: NagamochiHistoryDisk
        var model: Zenz
        var hasUnsavedRecords = false
        /// 語の削除の後で積み直す訂正 (古い順)
        var pendingCorrections: [ZenzCorrectionCheckpoints.Entry] = []
    }
    private var nagamochiHistory: NagamochiHistory?
    /// 最後に開いた訂正履歴 (保存先かモデルが変わったら履歴の期を進める)
    private var lastNagamochiTarget: NagamochiHistoryTarget?
    private var failedNagamochiTargets: [NagamochiHistoryTarget] = []
    /// 消去に失敗し、消去をやり直すまで使用しない保存先
    private var blockedNagamochiDirectories: Set<URL> = []
    private var learnedCorrectionDictionary: (directory: URL, state: DicdataStoreState)?
    /// 訂正語を学習した状態にした辞書 (serialは作り直すたびに新しい番号)
    private var checkpointDictionary: (serial: UInt64, terms: Set<ZenzaiCheckpointTerm>, userDictionaryGeneration: UInt64?, state: DicdataStoreState)?
    private var dynamicUserDictionaryGeneration: UInt64 = 0
    /// 訂正履歴の期
    ///
    /// 消去、破損からの作り直し、モデルか保存先の切替で進み、通常の記録では進まない
    public private(set) var zenzaiCorrectionHistoryGeneration: UInt64 = 0
    /// 直前のZenzai変換の訂正履歴の検索結果 (検索しなかった場合はnil)
    public private(set) var lastZenzaiCheckpointLookup: ZenzaiCheckpointLookup?
    /// 完全な入力・文脈・制約をキーにする純粋なメモ化結果。
    /// compositionではなく、このConverterインスタンスの寿命に紐づける。
    var zenzaiMemoizationCache = ZenzaiMemoizationCache()
    private var zenzaiPersonalization: (mode: ConvertRequestOptions.ZenzaiMode.PersonalizationMode, base: EfficientNGram, personal: EfficientNGram)?
    public private(set) var zenzStatus: String = ""
    private var dicdataStoreState: DicdataStoreState
    /// 誤字訂正の案の採点に使用する語 (辞書が変わった時は捨てる)
    ///
    /// - Note: [Hazkey Community Patch]
    private var readingVariantDictionary: ReadingVariantDictionary?
    /// 変換要求の呼び出し深さ (計測有効時のみ更新する)
    ///
    /// - Note: [Hazkey Community Patch]
    private var perfRequestDepth = 0
    /// 変換結果の処理中 (深さ1) に完了したニューラル予測の時間 (ナノ秒、計測有効時のみ更新する)
    ///
    /// - Note: [Hazkey Community Patch]
    private var perfNestedNeuralPredictionNanoseconds: UInt64 = 0

    private var currentSessionState: ConversionSessionState {
        self.sessions[self.activeSessionID] ?? .init()
    }

    // [Hazkey Community Patch]
    // @testableなテストからセッション状態を操作するためinternalにする
    func updateCurrentSessionState(_ update: (inout ConversionSessionState) -> Void) {
        var state = self.currentSessionState
        update(&state)
        self.sessions[self.activeSessionID] = state
    }

    /// 独立した変換状態を持つセッションを作成します。
    ///
    /// 辞書、モデル、学習データ、Converter単位のメモ化キャッシュは同じ
    /// `KanaKanjiConverter`インスタンス内で共有されます。
    public func createSession() -> ConversionSessionID {
        let sessionID = ConversionSessionID(rawValue: UUID().uuidString)
        self.sessions[sessionID] = .init()
        return sessionID
    }

    /// 作成済みの変換セッションを破棄します。
    public func removeSession(_ sessionID: ConversionSessionID) {
        self.releaseReadingStates(of: sessionID)
        guard sessionID != Self.defaultSessionID else {
            self.sessions[sessionID] = .init()
            return
        }
        self.sessions[sessionID] = nil
        if self.activeSessionID == sessionID {
            self.activeSessionID = Self.defaultSessionID
        }
    }

    /// 指定したセッションを有効にして同期処理を実行します。
    ///
    /// `KanaKanjiConverter`はスレッドセーフではありません。複数の実行コンテキストから
    /// 利用する場合、呼び出し側でこのメソッドを含むConverterアクセスを直列化してください。
    /// `operation`終了時には、ネストした呼び出しを含めて元のセッションへ戻ります。
    public func withSession<Result>(
        _ sessionID: ConversionSessionID,
        operation: () throws -> Result
    ) throws -> Result {
        guard self.sessions[sessionID] != nil else {
            throw ConversionSessionError.unknownSession(sessionID)
        }
        let previousSessionID = self.activeSessionID
        self.activeSessionID = sessionID
        defer {
            self.activeSessionID = previousSessionID
        }
        return try operation()
    }

    private func withScratchSession<T>(_ body: () -> T) -> T {
        let scratchID = ConversionSessionID(rawValue: "scratch-\(UUID().uuidString)")
        self.sessions[scratchID] = self.currentSessionState
        // [Hazkey Community Patch]
        // 予測候補用の変換では読みの状態を先読みしない
        self.sessions[scratchID]?.readingComposition = nil
        let previousSessionID = self.activeSessionID
        let savedPersonalization = self.zenzaiPersonalization
        self.activeSessionID = scratchID
        defer {
            self.activeSessionID = previousSessionID
            self.zenzaiPersonalization = savedPersonalization
            self.sessions[scratchID] = nil
        }
        return body()
    }

    /// リセットする関数
    public func stopComposition() {
        self.zenz?.endSession()
        self.releaseReadingStates(of: self.activeSessionID)
        self.zenzaiPersonalization = nil
        self.sessions[self.activeSessionID] = .init()
    }

    // [Hazkey Community Patch]
    /// 組成が終わるセッションの読みの状態と予約を捨てる
    private func releaseReadingStates(of sessionID: ConversionSessionID) {
        if let composition = self.sessions[sessionID]?.readingComposition {
            self.zenz?.releaseReadingStates(composition: composition)
        }
    }

    /// 次の打鍵に備えた読みの状態の先読みが予約されているかどうか
    ///
    /// - Note: [Hazkey Community Patch]
    ///   Nagamochiの読みの状態の先読み
    public var hasReadingReservation: Bool {
        self.zenz?.hasReadingReservation ?? false
    }

    /// 処理待ちの要求が無い時に、予約した先読みを実行するか破棄する
    ///
    /// 呼び出した後に予約は残らない
    ///
    /// - Parameter allowsInference: falseの場合は推論せずに破棄する
    /// - Note: [Hazkey Community Patch]
    ///   Nagamochiの読みの状態の先読み
    public func prepareReadingState(allowsInference: Bool = true) {
        self.zenz?.prepareReadingState { composition in
            allowsInference && self.sessions.values.contains { $0.readingComposition == composition }
        }
    }

    /// 現在のセッションの先読みの予約のみを取り消す
    ///
    /// 確定取消に備えてセッションを残したまま組成を終える場合に使用する
    ///
    /// - Note: [Hazkey Community Patch]
    ///   Nagamochiの読みの状態の先読み
    public func cancelReadingReservation() {
        if let composition = self.currentSessionState.readingComposition {
            self.zenz?.cancelReadingReservation(composition: composition)
        }
    }

    /// Zenzaiの純粋なメモ化結果を明示的に破棄します。
    ///
    /// 通常の変換確定では呼ぶ必要はありません。メモリ警告を受けた場合など、
    /// compositionを終了せずに再計算可能なキャッシュだけを解放したい場合に利用します。
    public func purgeZenzaiMemoizationCache() {
        self.zenzaiMemoizationCache = .init()
    }

    /// Releases the converter's native inference context before the host exits.
    ///
    /// - Note: [Hazkey Community Patch]
    ///   共有キャッシュのモデルも手放すため、同じパスのファイルを差し替えた後の再読込にも使用する
    public func releaseZenzaiResources() {
        // [Hazkey Community Patch]
        self.closeNagamochiHistory()
        self.zenz = nil
        SharedZenzCache.shared.removeAll()
        #if Zenzai || ZenzaiCPU
        SharedZenzModelCache.shared.removeAll()
        #endif
        self.purgeZenzaiMemoizationCache()
        self.invalidateModelDependentCaches()
    }

    // [Hazkey Community Patch]
    /// 前のモデルで評価した制約と予測候補を全セッションから捨て、固定した段のみを残す
    private func invalidateModelDependentCaches() {
        self.sessions = self.sessions.mapValues { state in
            var next = state
            next.zenzaiTypoCache.invalidateForModelChange()
            next.zenzaiCache = state.zenzaiCache?.keepingOnlyAcceptedPrefix()
            next.zenzaiCheckpointID = .none
            next.zenzaiUserDictionaryTerms = []
            next.zenzaiPreferredLearnedTerms = []
            next.predictiveInputCache = nil
            next.stablePredictionCandidateCache = nil
            return next
        }
    }

    // MARK: - Nagamochiの訂正履歴

    /// 訂正履歴へ記録する確定
    public enum ZenzaiHistoryRecord: Sendable {
        /// 通常の確定 (履歴の状態へは積まず、同時に渡した訂正の文書のまとまりの照合に使用する)
        case confirmation(surface: String)
        case correction(reading: String, surface: String)
    }

    // [Hazkey Community Patch]
    /// 訂正を順に訂正履歴へ記録する
    ///
    /// - Parameters:
    ///   - records: 確定した内容
    ///   - options: 確定した時の変換の設定
    ///   - correctionTerms: recordsの添字ごとの、訂正で変わった語 (訂正以外の添字は使用しない)
    /// - Returns: 記録した場合はtrue (訂正が無い場合、Zenzaiの無効、訂正履歴を使用しない設定、再帰型でないモデル、学習を更新しない設定ではfalse)
    /// - Throws: 訂正履歴の準備か保存に失敗した場合
    @discardableResult
    public func recordNagamochiHistory(
        _ records: [ZenzaiHistoryRecord],
        options: ConvertRequestOptions,
        correctionTerms: [Int: [ZenzaiCheckpointTerm]] = [:]
    ) throws -> Bool {
        let mode = options.zenzaiMode
        guard !records.isEmpty, mode.enabled, options.learningType.needUpdateMemory,
              var context = mode.checkpointContext,
              let model = self.getModel(modelURL: mode.weightURL, deviceConfig: mode.deviceConfig, backend: mode.backend),
              let history = try self.prepareNagamochiHistory(for: mode, model: model) else {
            return false
        }
        let termsByRecord = correctionTerms.filter { index, _ in
            guard records.indices.contains(index), case .correction = records[index] else { return false }
            return true
        }
        context.correctionTerms = termsByRecord
        let recorded = try model.recordHistory(records, checkpointContext: context)
        if self.recoverLostNagamochiHistory() || !recorded {
            return false
        }
        self.learnZenzaiCorrections(records, aliases: termsByRecord.values.flatMap { $0 }, directory: history.disk.learnedCorrectionDirectory)
        self.nagamochiHistory?.hasUnsavedRecords = true
        try self.saveNagamochiHistory()
        return true
    }

    // [Hazkey Community Patch]
    /// 明示的に訂正した候補を記録する
    ///
    /// 部分確定では訂正した範囲の候補を渡す
    ///
    /// - Parameters:
    ///   - candidate: 確定した候補
    ///   - previousCandidate: 置き換えた候補 (変わった語を検索キーにする)
    ///   - options: 確定した時の変換の設定
    /// - Returns: 記録した場合はtrue
    /// - Throws: 訂正履歴の準備か保存に失敗した場合
    @discardableResult
    public func recordNagamochiCorrection(
        _ candidate: Candidate, replacing previousCandidate: Candidate? = nil, options: ConvertRequestOptions
    ) throws -> Bool {
        let reading = candidate.data.map(\.ruby).joined()
        guard candidate.isLearningTarget, !reading.isEmpty, previousCandidate?.text != candidate.text else { return false }
        let previousTerms = Set(previousCandidate.map { ZenzaiCheckpointTerm.fromConfirmedCandidate($0, includeWords: true) } ?? [])
        let terms = ZenzaiCheckpointTerm.fromConfirmedCandidate(candidate, includeWords: true).filter { !previousTerms.contains($0) }
        return try self.recordNagamochiHistory(
            [.correction(reading: reading, surface: candidate.text)],
            options: options,
            correctionTerms: [0: terms]
        )
    }

    // [Hazkey Community Patch]
    /// 確定した候補のうち、ユーザ辞書の語でまだチェックポイントが無いものを返す
    public func unlearnedZenzaiUserDictionaryTerms(in candidate: Candidate) -> [ZenzaiCheckpointTerm] {
        guard candidate.isLearningTarget, let model = self.nagamochiHistory?.model,
              candidate.data.map(\.word).joined() == candidate.text else { return [] }
        let active = Set(self.currentSessionState.zenzaiUserDictionaryTerms)
        let learned = model.checkpointTerms()
        var seen = Set<ZenzaiCheckpointTerm>()
        return candidate.data.compactMap { item in
            let term = ZenzaiCheckpointTerm(reading: item.ruby, surface: item.word)
            guard term.canUseAsDictionaryHistory, !learned.contains(term), seen.insert(term).inserted,
                  active.contains(term) || (item.metadata.contains(.isFromUserDictionary)
                    && self.converter.dicdataStore.containsUserDictionaryTerm(term, state: self.dicdataStoreState))
            else { return nil }
            return term
        }
    }

    // [Hazkey Community Patch]
    /// 未保存の訂正履歴を保存する
    ///
    /// - Throws: 保存に失敗した場合
    public func flushNagamochiHistory() throws {
        try self.saveNagamochiHistory()
    }

    /// 開いている訂正履歴の状態の複製 (テストでの比較用)
    var nagamochiHistorySnapshot: Data? {
        self.nagamochiHistory?.model.snapshotCorrectionHistory()
    }

    // [Hazkey Community Patch]
    /// 保存せずに、メモリ上の訂正履歴を全て捨てる
    public func discardNagamochiHistory() {
        self.nagamochiHistory?.model.discardCorrectionHistory()
        self.zenz?.discardCorrectionHistory()
        self.nagamochiHistory = nil
        self.learnedCorrectionDictionary = nil
        self.checkpointDictionary = nil
        self.purgeZenzaiMemoizationCache()
        self.sessions = self.sessions.mapValues { state in
            guard state.zenzaiCheckpointID != .none || !state.zenzaiUserDictionaryTerms.isEmpty
                    || !state.zenzaiPreferredLearnedTerms.isEmpty else { return state }
            var next = state
            next.zenzaiCache = state.zenzaiPreferredLearnedTerms.isEmpty
                ? state.zenzaiCache?.forDifferentHistory()
                : state.zenzaiCache?.keepingOnlyAcceptedPrefix()
            next.zenzaiCheckpointID = .none
            next.zenzaiUserDictionaryTerms = []
            next.zenzaiPreferredLearnedTerms = []
            next.stablePredictionCandidateCache = nil
            return next
        }
    }

    // [Hazkey Community Patch]
    /// 学習の保存先にある全モデルの訂正履歴を消す
    ///
    /// 開いている履歴がこの保存先の場合は、保存せずにメモリ上の状態を捨ててから消す
    ///
    /// - Parameter directory: 学習の保存先
    /// - Throws: 消せなかった場合 (消去をやり直すまでこの保存先を使用しない)
    public func forgetNagamochiHistory(directory: URL) throws {
        let root = NagamochiHistoryTarget.normalized(directory)
        if self.nagamochiHistory?.target.directory == root {
            self.discardNagamochiHistory()
        }
        self.zenzaiCorrectionHistoryGeneration &+= 1
        self.failedNagamochiTargets.removeAll { $0.directory == root }
        do {
            try NagamochiHistoryDisk.erase(root: root)
        } catch {
            self.blockedNagamochiDirectories.insert(root)
            throw error
        }
        self.blockedNagamochiDirectories.remove(root)
    }

    // [Hazkey Community Patch]
    /// 指定した語を含む訂正のみを、学習の保存先にある全モデルの訂正履歴から消す
    ///
    /// 残りの訂正は、次に履歴を開いた後にrebuildNagamochiHistoryStepで積み直す
    ///
    /// 指定した語を含む訂正のみを消せない場合は、語を残さないために全て消す
    ///
    /// - Parameters:
    ///   - terms: 消す語 (訂正の全体と、訂正で変わった語のどちらかに一致するものを消す)
    ///   - directory: 学習の保存先
    /// - Throws: 全ての消去にも失敗した場合 (消去をやり直すまでこの保存先を使用しない)
    public func forgetNagamochiCorrections(_ terms: [ZenzaiCheckpointTerm], directory: URL) throws {
        let root = NagamochiHistoryTarget.normalized(directory)
        // 消す前に確定した内容を後から記録させない
        self.zenzaiCorrectionHistoryGeneration &+= 1
        do {
            if self.blockedNagamochiDirectories.contains(root) { throw NagamochiHistoryDisk.HistoryError.erasePending }
            let isOpen = self.nagamochiHistory?.target.directory == root
            if isOpen { try self.saveNagamochiHistory() }
            var forgetsLearnedTerm = false
            let changed = try NagamochiHistoryDisk.forget(Set(terms), root: root) { terms, directory in
                if try self.forgetLearnedCorrections(terms, directory: directory) { forgetsLearnedTerm = true }
            }
            if isOpen, forgetsLearnedTerm || !changed.isEmpty { self.discardNagamochiHistory() }
        } catch {
            NSLog("Could not remove the corrections from the Nagamochi history; erasing all of it: %@", error.localizedDescription)
            try self.forgetNagamochiHistory(directory: root)
        }
    }

    /// 訂正語の辞書から、指定した語を消す
    ///
    /// - Returns: 消した語がある場合はtrue
    private func forgetLearnedCorrections(_ terms: Set<ZenzaiCheckpointTerm>, directory: URL) throws -> Bool {
        let state = self.converter.dicdataStore.prepareState()
        state.updateLearningConfig(.init(learningType: .inputAndOutput, maxMemoryCount: 65536, memoryURL: directory))
        let keys = try state.persistedLearningMemoryKeys(exactReadings: Array(Set(terms.map(\.reading)))).filter {
            terms.contains(.init(reading: $0.reading, surface: $0.word))
        }
        for key in keys {
            try state.forgetLearningMemory(exactly: .init(reading: key.reading, word: key.word, lcid: key.lcid, rcid: key.rcid))
        }
        return !keys.isEmpty
    }

    // [Hazkey Community Patch]
    /// 積み直す訂正が残っているかどうか
    public var needsNagamochiHistoryRebuild: Bool {
        self.nagamochiHistory?.pendingCorrections.isEmpty == false
    }

    // [Hazkey Community Patch]
    /// 残りの訂正を1件のみ積み直し、最後の1件の後で保存する
    ///
    /// 推論か書き込みに失敗した場合は中断し、次に履歴を開いた時にやり直す
    ///
    /// - Parameter allowsInference: falseの場合は推論せずに中断する
    public func rebuildNagamochiHistoryStep(allowsInference: Bool = true) {
        guard let history = self.nagamochiHistory, let entry = history.pendingCorrections.first else { return }
        do {
            guard allowsInference else { throw CancellationError() }
            let replayed = try history.model.replayCorrection(entry)
            if self.recoverLostNagamochiHistory() || !replayed { throw CocoaError(.coderInvalidValue) }
            self.nagamochiHistory?.hasUnsavedRecords = true
            self.nagamochiHistory?.pendingCorrections.removeFirst()
            guard history.pendingCorrections.count == 1 else { return }
            try self.saveNagamochiHistory()
            try history.disk.removePendingCorrections()
        } catch {
            self.nagamochiHistory?.pendingCorrections = []
            if !(error is CancellationError) {
                NSLog("Could not rebuild the Nagamochi correction history: %@", error.localizedDescription)
            }
        }
    }

    // [Hazkey Community Patch]
    /// 旧形式の訂正履歴と、中断した消去の残りを消す
    ///
    /// - Parameter directory: 学習の保存先
    /// - Throws: 消せなかった場合
    public static func cleanUpNagamochiLeftovers(directory: URL) throws {
        try NagamochiHistoryDisk.cleanUpLeftovers(root: NagamochiHistoryTarget.normalized(directory))
    }

    // [Hazkey Community Patch]
    /// 読み込んだモデルが再帰型なら、保存先の訂正履歴を開いてモデルへ復元する
    ///
    /// 失敗は保存先とモデルと構成ごとに覚え、設定の更新かモデルの読み直しまで再試行しない
    ///
    /// - Returns: 訂正履歴 (保存先の未指定、再帰型でないモデル、準備に失敗済みの場合はnil)
    /// - Throws: 保存先を開けない場合や、失敗した消去をやり直せない場合
    private func prepareNagamochiHistory(for mode: ConvertRequestOptions.ZenzaiMode, model: Zenz) throws -> NagamochiHistory? {
        guard model.isRecurrent, let directory = mode.correctionHistoryDirectory else { return nil }
        let target = NagamochiHistoryTarget(
            directory: NagamochiHistoryTarget.normalized(directory),
            modelURL: mode.weightURL,
            deviceConfig: mode.deviceConfig,
            backend: mode.backend
        )
        if let history = self.nagamochiHistory {
            if history.target == target, history.model === model {
                self.recoverLostNagamochiHistory()
                return self.nagamochiHistory
            }
            self.closeNagamochiHistory()
        }
        guard !self.failedNagamochiTargets.contains(target) else { return nil }
        do {
            if self.blockedNagamochiDirectories.contains(target.directory) {
                try NagamochiHistoryDisk.erase(root: target.directory)
                self.blockedNagamochiDirectories.remove(target.directory)
            }
            let backendID = switch target.backend {
            case .zenz: NagamochiHistoryDisk.llamaStateBackendID
            case .nagamochi(let library): try NagamochiHistoryDisk.fingerprint(file: library)
            }
            let disk = try NagamochiHistoryDisk(root: target.directory, model: target.modelURL, backendID: backendID)
            guard model.modelFileIdentity == NagamochiHistoryDisk.FileIdentity(target.modelURL) else {
                throw NagamochiHistoryDisk.HistoryError.modelReplaced(target.modelURL)
            }
            if let last = self.lastNagamochiTarget, !last.sharesHistory(with: target) {
                self.zenzaiCorrectionHistoryGeneration &+= 1
            }
            self.lastNagamochiTarget = target
            let pending = try self.loadNagamochiHistory(disk, into: model)
            self.nagamochiHistory = NagamochiHistory(target: target, disk: disk, model: model, pendingCorrections: pending)
        } catch {
            self.failedNagamochiTargets.append(target)
            model.discardCorrectionHistory()
            NSLog("Could not prepare the Nagamochi correction history: %@", error.localizedDescription)
            throw error
        }
        return self.nagamochiHistory
    }

    // [Hazkey Community Patch]
    /// 保存した状態とチェックポイントの索引を読み込み、モデルの訂正履歴を置き換える
    ///
    /// - Returns: 積み直す訂正 (語の削除で残したものと、保存の途中で終了したもの)
    private func loadNagamochiHistory(
        _ disk: NagamochiHistoryDisk, into model: Zenz
    ) throws -> [ZenzCorrectionCheckpoints.Entry] {
        // 共有のモデルに残った別の保存先の履歴を使用しない
        model.discardCorrectionHistory()
        let restored = switch disk.restore() {
        case .none: true
        case .corrupted: false
        case .state(let snapshot): model.restoreCorrectionHistory(snapshot)
        }
        if !restored {
            NSLog("The saved Nagamochi correction history could not be restored; starting with an empty history")
            model.discardCorrectionHistory()
            try disk.discardModelDirectory()
            self.zenzaiCorrectionHistoryGeneration &+= 1
        }
        if try !model.configureCorrectionCheckpoints(directoryURL: disk.checkpointDirectory, compressesStates: true) {
            NSLog("Could not configure the Nagamochi correction checkpoints")
            return []
        }
        do {
            guard let pending = model.pendingCorrections(in: try disk.loadPendingCorrections()) else { return [] }
            if pending.entries.isEmpty {
                try disk.removePendingCorrections()
            } else {
                // 索引から除かれた訂正を、積み直しが終わるまで失わない
                try disk.savePendingCorrections(pending)
            }
            return pending.entries
        } catch {
            NSLog("Could not load the Nagamochi corrections to rebuild: %@", error.localizedDescription)
            return []
        }
    }

    // [Hazkey Community Patch]
    /// モデルが状態の異常で訂正履歴を失った場合は、保存した状態と索引を読み直す
    ///
    /// - Returns: 失っていた場合はtrue
    @discardableResult
    private func recoverLostNagamochiHistory() -> Bool {
        guard let history = self.nagamochiHistory, history.model.consumeLostCorrectionHistory() else { return false }
        do {
            self.nagamochiHistory?.pendingCorrections = try self.loadNagamochiHistory(history.disk, into: history.model)
            self.nagamochiHistory?.hasUnsavedRecords = false
        } catch {
            NSLog("Could not reload the Nagamochi correction history: %@", error.localizedDescription)
            history.model.discardCorrectionHistory()
            self.failedNagamochiTargets.append(history.target)
            self.nagamochiHistory = nil
        }
        return true
    }

    // [Hazkey Community Patch]
    /// チェックポイントの索引、状態、訂正語の辞書の順に保存し、失敗した時点で残りを書かない
    ///
    /// 索引を保存した後に終了した場合は、状態に無い訂正を次に開いた時に索引から積み直す
    ///
    /// 失敗した場合も記録した訂正はメモリに残して変換に使用し、次の保存でやり直す
    private func saveNagamochiHistory() throws {
        self.recoverLostNagamochiHistory()
        guard let history = self.nagamochiHistory else { return }
        let snapshot = history.hasUnsavedRecords ? history.model.snapshotCorrectionHistory() : nil
        guard snapshot != nil || !history.hasUnsavedRecords else { throw CocoaError(.fileWriteUnknown) }
        try history.model.flushCorrectionCheckpoints(includeNewScopes: true)
        if let snapshot { try history.disk.save(snapshot) }
        try self.learnedCorrectionDictionary?.state.saveMemory()
        self.nagamochiHistory?.hasUnsavedRecords = false
    }

    // [Hazkey Community Patch]
    /// 保存した後、開いている訂正履歴をメモリから捨てる
    private func closeNagamochiHistory() {
        guard self.nagamochiHistory != nil else { return }
        do {
            try self.saveNagamochiHistory()
        } catch {
            NSLog("Could not save the Nagamochi correction history: %@", error.localizedDescription)
        }
        self.nagamochiHistory?.model.discardCorrectionHistory()
        self.nagamochiHistory = nil
        self.learnedCorrectionDictionary = nil
        self.checkpointDictionary = nil
    }

    private func learnedCorrectionState(directory: URL) -> DicdataStoreState {
        if let cached = self.learnedCorrectionDictionary, cached.directory == directory {
            return cached.state
        }
        let state = self.converter.dicdataStore.prepareState()
        state.updateLearningConfig(.init(learningType: .inputAndOutput, maxMemoryCount: 65536, memoryURL: directory))
        self.learnedCorrectionDictionary = (directory, state)
        return state
    }

    private func learnZenzaiCorrections(_ records: [ZenzaiHistoryRecord], aliases: [ZenzaiCheckpointTerm], directory: URL) {
        let corrections = records.compactMap { record -> ZenzaiCheckpointTerm? in
            guard case .correction(let reading, let surface) = record else { return nil }
            return ZenzaiCheckpointTerm(reading: reading, surface: surface)
        }
        var seen: Set<ZenzaiCheckpointTerm> = []
        let terms = (corrections + aliases).filter { $0.canUseAsDictionaryHistory && seen.insert($0).inserted }
        guard !terms.isEmpty else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            NSLog("Could not open the Nagamochi learned correction dictionary: %@", error.localizedDescription)
            return
        }
        let state = self.learnedCorrectionState(directory: directory)
        for term in terms {
            state.learningMemoryManager.update(data: [
                DicdataElement(word: term.surface, ruby: term.reading, cid: CIDData.一般名詞.cid,
                               mid: MIDData.一般.mid, value: -8)
            ])
        }
    }

    private func getZenzaiPersonalization(mode: ConvertRequestOptions.ZenzaiMode.PersonalizationMode?) -> (mode: ConvertRequestOptions.ZenzaiMode.PersonalizationMode, base: EfficientNGram, personal: EfficientNGram)? {
        guard let mode else {
            return nil
        }
        if let zenzaiPersonalization, zenzaiPersonalization.mode == mode {
            return zenzaiPersonalization
        }
        let tokenizer = ZenzTokenizer()
        let baseModel = EfficientNGram(baseFilename: mode.baseNgramLanguageModel, n: mode.n, d: mode.d, tokenizer: tokenizer)
        let personalModel = EfficientNGram(baseFilename: mode.personalNgramLanguageModel, n: mode.n, d: mode.d, tokenizer: tokenizer)
        self.zenzaiPersonalization = (mode, baseModel, personalModel)
        return (mode, baseModel, personalModel)
    }

    private func cachedPredictiveInputText(
        context: PredictiveInputCacheContext,
        composingText: ComposingText,
        count: Int
    ) -> (predictedText: String, suffixCount: Int)? {
        guard let predictiveInputCache = self.currentSessionState.predictiveInputCache else {
            return nil
        }
        guard predictiveInputCache.context == context else {
            self.invalidatePredictiveInputCache()
            return nil
        }
        guard let predictedText = predictiveInputCache.remainingPrediction(
            currentConvertTarget: composingText.convertTarget,
            count: count
        ) else {
            self.invalidatePredictiveInputCache()
            return nil
        }
        return (predictedText, 0)
    }

    private func invalidatePredictiveInputCache() {
        self.updateCurrentSessionState {
            $0.predictiveInputCache = nil
        }
    }

    private func invalidateStablePredictionCandidateCache() {
        self.updateCurrentSessionState {
            $0.stablePredictionCandidateCache = nil
        }
    }

    private func stablePredictionCandidates(
        composingText: ComposingText,
        inputStyle: InputStyle
    ) -> [Candidate] {
        guard let stablePredictionCandidateCache = self.currentSessionState.stablePredictionCandidateCache else {
            return []
        }
        let source = self.converter.resolvePredictiveInputSource(composingText: composingText, inputStyle: inputStyle)
        let candidates = stablePredictionCandidateCache.compatibleCandidates(
            currentConvertTarget: composingText.convertTarget,
            baseConvertTarget: source.baseConvertTarget,
            possibleNexts: source.possibleNexts
        )
        if candidates.isEmpty {
            self.invalidateStablePredictionCandidateCache()
        }
        return candidates
    }

    private func updateStablePredictionCandidateCache(
        inputData: ComposingText,
        inputStyle: InputStyle,
        candidates: [Candidate]
    ) {
        guard !candidates.isEmpty else {
            self.invalidateStablePredictionCandidateCache()
            return
        }
        let source = self.converter.resolvePredictiveInputSource(composingText: inputData, inputStyle: inputStyle)
        self.updateCurrentSessionState {
            $0.stablePredictionCandidateCache = .init(
                originalConvertTarget: inputData.convertTarget,
                suffixCount: source.droppedSuffixCount,
                candidates: candidates
            )
        }
    }

    private func mergeStableCandidates(
        stableCandidates: [Candidate],
        otherCandidates: [Candidate],
        limit: Int
    ) -> [Candidate] {
        guard limit > 0 else {
            return []
        }
        let uniqueStableCandidates = self.getUniqueCandidate(stableCandidates)
        if uniqueStableCandidates.count >= limit {
            return Array(uniqueStableCandidates.prefix(limit))
        }
        let seenCandidates = Set(uniqueStableCandidates.map(\.text))
        let additionalCandidates = self.getUniqueCandidate(otherCandidates, seenCandidates: seenCandidates)
            .min(count: limit - uniqueStableCandidates.count, sortedBy: {$0.value > $1.value})
        return uniqueStableCandidates + additionalCandidates
    }

    /// 末尾に、ローマ字表でかなへ確定していない入力があるかを判定する
    ///
    /// リッチ候補を要求しない変換は、この入力がある間はモデルの評価を先送りする
    ///
    /// - Parameter composingText: 変換へ渡す組成テキスト
    /// - Returns: 次の入力でかなへ変わり得る英字が末尾にある場合はtrue (直接入力と、表にない綴りではfalse)
    /// - Note: [Hazkey Community Patch]
    public func hasPendingRomanInput(_ composingText: ComposingText) -> Bool {
        self.converter.resolvePredictiveInputSource(
            composingText: composingText, inputStyle: composingText.input.last?.inputStyle ?? .direct
        ).droppedSuffixCount > 0
    }

    /// 読みの大部分が等しい複数の変換の間、辞書を引いた結果を共有する
    ///
    /// 変換結果は変えない
    ///
    /// endSharingLookups()を呼ぶまでは、辞書・学習データ・入力言語を変えてはならない
    ///
    /// - Note: [Hazkey Community Patch]
    public func beginSharingLookups() {
        self.dicdataStoreState.sharedSurfaceLookups = SharedSurfaceLookups()
    }

    /// beginSharingLookups()で始めた共有を終える
    ///
    /// - Note: [Hazkey Community Patch]
    public func endSharingLookups() {
        self.dicdataStoreState.sharedSurfaceLookups = nil
    }

    /// 元の読みと、その一部を書き換えた読みの、辞書の最良の値をまとめて返す
    ///
    /// 1打鍵違いの多数の読みから、変換する価値のあるものを選ぶために使用する
    ///
    /// 値は同じ呼び出しの中の比較にのみ使用でき、変換結果の値とは一致しない。組成と学習の状態は変えない
    ///
    /// - Parameters:
    ///   - base: 元の読み
    ///   - edits: 元の読みの一部の書き換え
    /// - Returns: 元の読みの値と、editsと同じ順の値 (つながる経路が無い場合は負の無限大)
    /// - Note: [Hazkey Community Patch]
    public func readingVariantValues(base: String, edits: [ReadingEdit]) -> (base: Float, edits: [Float]) {
        let dictionary = self.readingVariantDictionary
            ?? ReadingVariantDictionary(store: self.converter.dicdataStore, state: self.dicdataStoreState)
        self.readingVariantDictionary = dictionary
        dictionary.trimIfNeeded()
        var values = ReadingVariantValues(base: base, dictionary: dictionary)
        return (Float(values.baseValue), edits.map { Float(values.value(of: $0)) })
    }

    /// 動的ユーザ辞書から、指定した読みに完全一致する語を返す
    ///
    /// - Parameter exactReadings: 完全一致で探す読みの一覧 (カタカナ)
    /// - Returns: ユーザ辞書の語の一覧
    /// - Note: [Hazkey Community Patch]
    public func dynamicUserDictionaryEntries(exactReadings: [String]) -> [DicdataElement] {
        exactReadings.flatMap { self.converter.dicdataStore.getMatchDynamicUserDict($0, state: self.dicdataStoreState) }
    }

    /// 学習メモリから、指定した読みに完全一致する語を学習回数とともに返す
    ///
    /// 未永続化の学習も含む。学習データのLOUDSを使用したポイント照会のため、打鍵ごとに多数の読みを渡せる
    ///
    /// 学習データの保存先はrequestCandidates(_:options:)の内部で遅延適用されるため、変換要求の後に呼ぶ必要がある
    ///
    /// - Parameter exactReadings: 完全一致で探す読みの一覧 (カタカナ)
    /// - Returns: 学習した語の一覧 (学習が無効な場合は空)
    /// - Throws: 学習データが停止中の場合、破損している場合
    /// - Note: [Hazkey Community Patch]
    public func learningMemoryEntries(exactReadings: [String]) throws -> [LearningMemoryEntry] {
        try self.dicdataStoreState.learningMemoryEntries(exactReadings: exactReadings)
    }

    /// 1回に採点できる表記の数
    /// - Note: [Hazkey Community Patch]
    public static let surfaceScoreCapacity = ZenzSurfaceScorer.capacity

    /// 前後の文脈の中での表記の自然さを、読みを使わずにニューラルモデルで採点する
    ///
    /// 主変換のキャッシュと変換結果は変えない
    ///
    /// - Parameters:
    ///   - surfaces: 採点する表記 (2件以上surfaceScoreCapacity件以下)
    ///   - leftContext: 表記の左の文脈
    ///   - rightContext: 表記の右の文脈
    ///   - zenzaiMode: 変換と同じニューラル変換の設定
    /// - Returns: 表記ごとの点 (ニューラル変換が無効・再帰型モデル・長すぎる文・推論の失敗ではnil)
    /// - Note: [Hazkey Community Patch]
    public func surfaceScores(
        _ surfaces: [String],
        leftContext: String,
        rightContext: String,
        zenzaiMode: ConvertRequestOptions.ZenzaiMode
    ) -> [SurfaceScore]? {
        guard zenzaiMode.enabled,
              let model = self.getModel(modelURL: zenzaiMode.weightURL, deviceConfig: zenzaiMode.deviceConfig, backend: zenzaiMode.backend) else {
            return nil
        }
        return model.surfaceScores(surfaces, leftContext: leftContext, rightContext: rightContext)
    }

    /// Zenzaiモデルを取得する
    ///
    /// 要求された重みとデバイス構成がキャッシュと一致すれば再利用し、異なる構成が要求された場合は再作成する
    ///
    /// - Parameters:
    ///   - modelURL: Zenzaiモデルの重みファイルパス
    ///   - deviceConfig: GGMLバックエンドデバイス構成 (GPUオフロード層数・デバイス名)
    ///
    ///     ConvertRequestOptions.ZenzaiModeのデバイス構成から伝播する
    ///   - backend: 推論バックエンドの種別 (上流のNagamochi対応で追加)
    /// - Returns: 利用可能なZenzaiモデル (読込に失敗した場合はnil)
    /// - Note: [Hazkey Community Patch]
    package func getModel(modelURL: URL, deviceConfig: ZenzaiDeviceConfig = ZenzaiDeviceConfig(), backend: ZenzaiBackend = .zenz) -> Zenz? {
        // [Hazkey Community Patch]
        // 呼び出し元に関わらずモデル取得の時間と結果を記録する
        let perf = ZenzInferencePerf.shared
        let start = perf.now()
        if let model = self.zenz, Zenz.canReuse(cachedURL: model.resourceURL, cachedDeviceConfig: model.deviceConfig, requestedURL: modelURL, requestedDeviceConfig: deviceConfig, cachedBackend: model.backend, requestedBackend: backend) {
            self.zenzStatus = "load \(modelURL.absoluteString)"
            if start != 0 {
                let elapsed = perf.elapsed(since: start)
                perf.count {
                    $0.modelLoadNanoseconds &+= elapsed
                    $0.modelCacheHitCount += 1
                }
            }
            return model
        } else {
            do {
                self.zenz = try Zenz.shared(resourceURL: modelURL, deviceConfig: deviceConfig, backend: backend)
                // [Hazkey Community Patch]
                // 置き換えたモデルの訂正履歴は保存してから閉じ、準備の失敗の記録を忘れる
                if let history = self.nagamochiHistory, history.model !== self.zenz {
                    if history.target.modelURL != modelURL || history.target.backend != backend {
                        self.zenzaiCorrectionHistoryGeneration &+= 1
                        self.lastNagamochiTarget = nil
                    }
                    self.closeNagamochiHistory()
                }
                self.failedNagamochiTargets = []
                self.purgeZenzaiMemoizationCache()
                self.invalidateModelDependentCaches()
                self.zenzStatus = "load \(modelURL.absoluteString)"
                if start != 0 {
                    let elapsed = perf.elapsed(since: start)
                    perf.count {
                        $0.modelLoadNanoseconds &+= elapsed
                        $0.modelLoadCount += 1
                    }
                }
                return self.zenz
            } catch {
                self.zenzStatus = "load \(modelURL.absoluteString)    " + error.localizedDescription
                if start != 0 {
                    let elapsed = perf.elapsed(since: start)
                    perf.count {
                        $0.modelLoadNanoseconds &+= elapsed
                        $0.modelLoadFailureCount += 1
                    }
                }
                return nil
            }
        }
    }

    package func predictNextInputText(
        leftSideContext: String,
        composingText: ComposingText,
        count: Int,
        minLength: Int = 1,
        maxEntropy: Float?,
        options: ConvertRequestOptions,
        inputStyle: InputStyle = .direct,
        debugPossibleNexts: Bool = false
    ) -> (predictedText: String, suffixCount: Int) {
        guard options.zenzaiMode.enabled else {
            self.invalidatePredictiveInputCache()
            print("zenz mode is disabled")
            return ("", 0)
        }
        guard case .v3 = options.zenzaiMode.versionDependentMode else {
            self.invalidatePredictiveInputCache()
            print("input prediction requires zenz-v3 models")
            return ("", 0)
        }
        let cacheContext = PredictiveInputCacheContext(
            leftSideContext: leftSideContext,
            inputStyle: inputStyle,
            weightURL: options.zenzaiMode.weightURL,
            backend: options.zenzaiMode.backend,
            versionDependentConfig: options.zenzaiMode.versionDependentMode
        )
        if let cachedPrediction = self.cachedPredictiveInputText(
            context: cacheContext,
            composingText: composingText,
            count: count
        ) {
            return cachedPrediction
        }
        // [Hazkey Community Patch]
        guard let zenz = self.getModel(modelURL: options.zenzaiMode.weightURL, deviceConfig: options.zenzaiMode.deviceConfig, backend: options.zenzaiMode.backend) else {
            self.invalidatePredictiveInputCache()
            print("zenz-v3 model unavailable")
            return ("", 0)
        }
        let source = self.converter.resolvePredictiveInputSource(composingText: composingText, inputStyle: inputStyle)
        if debugPossibleNexts {
            print("possibleNexts:", source.possibleNexts)
        }
        let predictedText = zenz.predictNextInputText(
            leftSideContext: leftSideContext,
            composingText: source.baseConvertTarget,
            count: count,
            minLength: minLength,
            maxEntropy: maxEntropy,
            versionDependentConfig: options.zenzaiMode.versionDependentMode,
            possibleNexts: source.possibleNexts
        )
        if predictedText.isEmpty {
            self.invalidatePredictiveInputCache()
        } else {
            self.updateCurrentSessionState {
                $0.predictiveInputCache = .init(
                    context: cacheContext,
                    originalConvertTarget: composingText.convertTarget,
                    suffixCount: source.droppedSuffixCount,
                    predictedText: predictedText
                )
            }
        }
        return (predictedText, source.droppedSuffixCount)
    }

    /// LMベース typo correction の候補を返す実験的API。
    /// - Warning: このAPIは experimental であり、予告なく変更または削除される可能性があります。
    public func experimentalRequestTypoCorrection(
        leftSideContext: String,
        composingText: ComposingText,
        options: ConvertRequestOptions,
        inputStyle: InputStyle,
        config: ExperimentalTypoCorrectionConfig = .init()
    ) -> [ZenzaiTypoCandidate] {
        debug("[Warning] KanaKanjiConverter.experimentalRequestTypoCorrection is experimental and may change without notice.")
        switch config.languageModel {
        case .zenz:
            guard options.zenzaiMode.enabled else {
                debug("zenz mode is disabled")
                return []
            }
            // [Hazkey Community Patch]
            guard let zenz = self.getModel(modelURL: options.zenzaiMode.weightURL, deviceConfig: options.zenzaiMode.deviceConfig, backend: options.zenzaiMode.backend) else {
                debug("zenz model unavailable")
                return []
            }
            return zenz.generateTypoCandidates(
                leftSideContext: leftSideContext,
                composingText: composingText,
                inputStyle: inputStyle,
                experimentalConfig: config,
                cache: self.currentSessionState.zenzaiTypoCache
            )
        case .ngram:
            guard let context = ZenzaiTypoCandidateGenerator.resolveNGramContext(
                experimentalConfig: config,
                cache: self.currentSessionState.ngramCache
            ) else {
                return []
            }
            return ZenzaiTypoCandidateGenerator.generate(
                context: context,
                leftSideContext: leftSideContext,
                composingText: composingText,
                inputStyle: inputStyle,
                experimentalConfig: config,
                cache: self.currentSessionState.zenzaiTypoCache
            )
        }
    }

    /// 直前のLMベース typo correctionが行った探索量。性能テスト・診断用。
    var latestExperimentalTypoCorrectionMetrics: ZenzaiTypoGenerationMetrics {
        self.currentSessionState.zenzaiTypoCache.lastMetrics
    }

    /// 入力する言語が分かったらこの関数をなるべく早い段階で呼ぶことで、SpellCheckerの初期化が行われ、変換がスムーズになる
    public func setKeyboardLanguage(_ language: KeyboardLanguage) {
        self.dicdataStoreState.updateKeyboardLanguage(language)
        if !checkerInitialized[language, default: false] {
            switch language {
            case .en_US:
                _ = self.checker.completions(forPartialWordRange: NSRange(location: 0, length: 1), in: "a", language: "en-US")
                self.checkerInitialized[language] = true
            case .el_GR:
                _ = self.checker.completions(forPartialWordRange: NSRange(location: 0, length: 1), in: "a", language: "el-GR")
                self.checkerInitialized[language] = true
            case .none, .ja_JP:
                checkerInitialized[language] = true
            }
        }
    }

    /// 動的ユーザ辞書を引数に与えたデータで上書きします。
    /// - Parameters:
    ///   - dicdata: ユーザ辞書エントリです。動的ユーザ辞書エントリは検索効率が悪いため、現実的な件数に抑えてください。
    ///   - shortcuts: ユーザショートカットエントリです。Rubyに完全一致する場合のみ利用されます。こちらも現実的な件数に抑えてください。
    public func importDynamicUserDictionary(_ dicdata: [DicdataElement], shortcuts: [DicdataElement] = []) {
        // [Hazkey Community Patch]
        // 変更前か変更後に語があれば、前の辞書から作成した変換結果を全セッションで捨てる
        let hadEntries = !self.dicdataStoreState.dynamicUserDictionary.isEmpty
            || !self.dicdataStoreState.dynamicUserShortcuts.isEmpty
        self.dicdataStoreState.importDynamicUserDictionary(dicdata, shortcuts: shortcuts)
        self.dynamicUserDictionaryGeneration &+= 1
        if hadEntries || !dicdata.isEmpty || !shortcuts.isEmpty {
            self.invalidateDictionaryDependentCaches()
        }
    }

    public func updateUserDictionaryURL(_ newURL: URL, forceReload: Bool = false) {
        // [Hazkey Community Patch]
        // 訂正語の検索用の辞書は前のユーザ辞書の内容を持つため作り直す
        if forceReload || newURL != self.dicdataStoreState.userDictionaryURL {
            self.checkpointDictionary = nil
            self.readingVariantDictionary = nil
        }
        self.dicdataStoreState.updateUserDictionaryURL(newURL, forceReload: forceReload)
    }

    public func updateLearningConfig(_ newConfig: LearningConfig) {
        // [Hazkey Community Patch]
        self.failedNagamochiTargets = []
        self.dicdataStoreState.updateLearningConfig(newConfig)
    }

    /// 先頭の補助辞書が利用可能かどうかを示す
    ///
    /// ディレクトリ欠落やcharID.chid不一致で無効化された場合はfalse
    ///
    /// - Note: [Hazkey Community Patch]
    public var isSupplementalDictionaryAvailable: Bool {
        self.converter.dicdataStore.hasSupplementalDictionary
    }

    /// 先頭の補助辞書を有効化または無効化する
    ///
    /// - Parameter enabled: 有効にするかどうか
    public func setSupplementalDictionaryEnabled(_ enabled: Bool) {
        guard let firstID = self.dicdataStoreState.firstSupplementalSourceID else {
            return
        }
        self.setSupplementalDictionaryEnabled(enabled, for: firstID)
    }

    /// 指定IDの補助辞書が登録済みかつ検証済みかどうかを示す
    ///
    /// 実行時の有効・無効には依存しない
    ///
    /// - Parameter id: 補助辞書ソースのID
    /// - Returns: 登録済みかつ検証済みの場合のみtrue
    public func isSupplementalDictionaryAvailable(for id: String) -> Bool {
        self.converter.dicdataStore.isSupplementalDictionaryAvailable(for: id)
    }

    /// 指定IDの補助辞書を有効化または無効化する
    ///
    /// 未登録のIDでは何もせずfalseを返す
    ///
    /// - Parameters:
    ///   - enabled: 有効にするかどうか
    ///   - id: 補助辞書ソースのID
    /// - Returns: フラグを更新した場合はtrue
    @discardableResult
    public func setSupplementalDictionaryEnabled(_ enabled: Bool, for id: String) -> Bool {
        let wasEnabled = self.dicdataStoreState.isSupplementalDictionaryEnabled(id)
        guard self.dicdataStoreState.updateSupplementalDictionaryEnabled(enabled, for: id) else {
            return false
        }
        if wasEnabled != enabled {
            self.invalidateDictionaryDependentCaches()
        }
        return true
    }

    /// 補助辞書の有効フラグや動的ユーザ辞書の変更後、変更前の辞書から作成した変換結果を再利用しないため、全セッションで破棄する
    ///
    /// 利用者が明示的に受け入れた予測候補と、学習用の直前の確定語のみ保持する
    private func invalidateDictionaryDependentCaches() {
        self.readingVariantDictionary = nil
        self.purgeZenzaiMemoizationCache()
        self.sessions = self.sessions.mapValues { state in
            var next = state
            next.previousInputData = nil
            next.lattice = .init()
            next.completedData = nil
            next.zenzaiCache = next.zenzaiCache?.keepingOnlyAcceptedPrefix()
            next.zenzaiUserDictionaryTerms = []
            next.zenzaiPreferredLearnedTerms = []
            next.stablePredictionCandidateCache = nil
            return next
        }
    }

    /// 確定操作後、内部状態のキャッシュを変更する関数。
    /// - Parameters:
    ///   - candidate: 確定された候補。
    public func setCompletedData(_ candidate: Candidate) {
        self.updateCurrentSessionState {
            $0.completedData = candidate
        }
    }

    /// 候補を未確定入力に受け入れる
    ///
    /// 候補の方が長い場合は残りの読みを入力へ追加し、以降の変換と予測を受け入れた表記で始まるものに制約する
    /// - Parameters:
    ///   - candidate: 受け入れるConversionResultの変換候補か予測候補
    ///   - composingText: 候補を受け入れる未確定入力。
    /// - Returns: 候補が現在の入力に適用でき、入力と制約を更新した場合は `true`。それ以外は `false`。
    /// - Note:
    ///   この関数は候補の再計算を行わない。更新後の `composingText` を使って `requestCandidates(_:options:)` を呼び出すこと。
    ///   受け入れた表記による先頭の制約は Zenzai の変換でだけ使われる。
    /// - Note: [Hazkey Community Patch]
    ///   読みが入力に収まる候補も受け入れ、打ちかけのローマ字は入力に残し、カーソルは末尾へ移動する
    ///
    ///   読みが入力より長い候補は、カーソルが途中にある場合と、打ちかけのローマ字を英字のまま含む場合は受け入れない
    ///
    ///   受け入れた候補は段として重ねて保持し、読みがより短く、読みと表記が新しい候補の先頭に一致する段を残す
    @discardableResult
    public func acceptPredictionCandidate(_ candidate: Candidate, composingText: inout ComposingText) -> Bool {
        // [Hazkey Community Patch]
        // 固定が残っているかの判定 (ZenzaiCache.prefixCandidate(remainingIn:)) と同じ形の読みで比較する
        let candidateRuby = candidate.data.map(\.ruby).joined()
        guard !composingText.isEmpty, !candidateRuby.isEmpty else {
            return false
        }
        var accepted = composingText
        _ = accepted.moveCursorFromCursorPosition(count: accepted.convertTarget.count)
        let source = self.converter.resolvePredictiveInputSource(
            composingText: accepted,
            inputStyle: accepted.input.last?.inputStyle ?? .direct
        )
        let currentRuby = source.baseConvertTarget.toKatakana()
        if !currentRuby.hasPrefix(candidateRuby) {
            let includesPendingInput = source.droppedSuffixCount > 0
                && candidateRuby.hasPrefix(accepted.convertTarget.toKatakana())
            guard composingText.isAtEndIndex, !includesPendingInput, candidateRuby.hasPrefix(currentRuby) else {
                return false
            }
            if source.droppedSuffixCount > 0 {
                accepted.deleteBackwardFromCursorPosition(count: source.droppedSuffixCount)
            }
            let remainingRuby = String(candidateRuby.dropFirst(currentRuby.count)).toHiragana()
            accepted.insertAtCursorPosition(remainingRuby, inputStyle: .direct)
        }
        composingText = accepted

        // 前のキー入力の予測は先頭を決める前の文脈のものなので捨てる
        self.invalidateStablePredictionCandidateCache()
        self.updateCurrentSessionState {
            $0.zenzaiCache = $0.zenzaiCache?.settingPrefixCandidate(candidate)
                ?? Kana2Kanji.ZenzaiCache(
                    $0.previousInputData ?? ComposingText(),
                    constraint: .init([]),
                    satisfyingCandidate: candidate,
                    evaluatedSatisfyingCandidate: candidate,
                    prefixCandidates: [candidate]
                )
        }
        return true
    }

    // [Hazkey Community Patch]
    /// 受け入れた候補の段のうち、読みが入力の先頭に残っている最も長いものを返す
    ///
    /// カーソル位置は考慮しないため、カーソルまでを変換する場合はカーソルまでの入力を渡す
    ///
    /// - Parameter composingText: 現在の未確定入力
    /// - Returns: 受け入れた候補が無い場合や、読みが先頭に残っていない場合はnil
    public func acceptedPrefixCandidate(for composingText: ComposingText) -> Candidate? {
        self.currentSessionState.zenzaiCache?.prefixCandidate(remainingIn: composingText)
    }

    // [Hazkey Community Patch]
    /// 受け入れた候補による先頭の制約を全ての段で解除する
    ///
    /// 未確定入力は変更しない
    public func clearAcceptedPrefix() {
        guard self.currentSessionState.zenzaiCache?.prefixCandidate != nil else { return }
        self.keepAcceptedPrefixStages([])
    }

    // [Hazkey Community Patch]
    /// 最後に受け入れた段を1つだけ解除する
    ///
    /// 前の段があればその固定に戻り、未確定入力は変更しない
    public func removeLastAcceptedPrefix() {
        guard let stages = self.currentSessionState.zenzaiCache?.prefixCandidates, !stages.isEmpty else { return }
        self.keepAcceptedPrefixStages(Array(stages.dropLast()))
    }

    // [Hazkey Community Patch]
    /// 読みが入力の先頭に残っていない段を解除する
    ///
    /// 外す段が無い場合は何もしない
    ///
    /// - Parameter composingText: 現在の未確定入力
    public func releaseAcceptedPrefixes(notRemainingIn composingText: ComposingText) {
        guard let cache = self.currentSessionState.zenzaiCache else { return }
        let remaining = cache.prefixCandidates(remainingIn: composingText)
        guard remaining.count < cache.prefixCandidates.count else { return }
        self.keepAcceptedPrefixStages(remaining)
    }

    // [Hazkey Community Patch]
    // 外した段の表記が予測のキャッシュに残ると残りの段の固定を通り抜けるため、予測のキャッシュも捨てる
    private func keepAcceptedPrefixStages(_ stages: [Candidate]) {
        self.invalidateStablePredictionCandidateCache()
        self.invalidatePredictiveInputCache()
        self.updateCurrentSessionState {
            $0.zenzaiCache = $0.zenzaiCache?.removingPrefixCandidate(keeping: stages)
        }
    }

    /// 確定操作後、学習メモリをアップデートする関数。
    /// - Parameters:
    ///   - candidate: 確定された候補。
    /// - Warning:
    ///   `commitUpdateLearningData`を呼び出すまで永続化されません。
    public func updateLearningData(_ candidate: Candidate) {
        self.dicdataStoreState.updateLearningData(candidate, with: self.currentSessionState.lastData)
        self.updateCurrentSessionState {
            $0.lastData = candidate.data.last
        }
    }

    /// 確定操作後、学習メモリをアップデートする関数。
    /// - Parameters:
    ///   - candidate: 確定された候補。
    /// - Warning:
    ///   `commitUpdateLearningData`を呼び出すまで永続化されません。
    public func updateLearningData(_ candidate: Candidate, with predictionCandidate: PostCompositionPredictionCandidate) {
        self.dicdataStoreState.updateLearningData(candidate, with: predictionCandidate)
        self.updateCurrentSessionState {
            $0.lastData = predictionCandidate.lastData
        }
    }

    /// 確定操作後の学習メモリの更新を確定させます。
    /// - Throws: 学習データの保存に失敗した場合
    /// - Note: [Hazkey Community Patch]
    public func commitUpdateLearningData() throws {
        // 訂正履歴の保存の失敗は通常の学習の保存を妨げない
        if self.nagamochiHistory?.hasUnsavedRecords == true {
            do {
                try self.saveNagamochiHistory()
            } catch {
                NSLog("Could not save the Nagamochi correction history: %@", error.localizedDescription)
            }
        }
        try self.dicdataStoreState.saveMemory()
    }

    /// 確定操作後の学習メモリの更新を確定させます。
    public func forgetMemory(_ candidate: Candidate) {
        self.dicdataStoreState.forgetMemory(candidate)
    }

    /// 指定した読みと表記と接続IDに完全一致する学習メモリのみを削除する
    ///
    /// - Parameters:
    ///   - reading: 削除対象の読み
    ///   - word: 削除対象の表記
    ///   - lcid: 削除対象の左接続ID
    ///   - rcid: 削除対象の右接続ID
    /// - Throws: 学習メモリの保存先が無い場合や削除の保存に失敗した場合
    /// - Note: [Hazkey Community Patch]
    ///   学習を更新しない設定でも永続化済みの学習は変換に使用されるため、明示的な削除は学習種別によらず実行する
    public func forgetLearningMemory(reading: String, word: String, lcid: Int, rcid: Int) throws {
        try self.dicdataStoreState.forgetLearningMemory(
            exactly: .init(reading: reading, word: word, lcid: lcid, rcid: rcid)
        )
    }

    /// 永続化済み学習メモリをページ単位で取得する
    ///
    /// - Parameters:
    ///   - offset: 取得開始位置
    ///   - limit: 取得件数の上限 (1から1024の範囲に丸める)
    /// - Returns: 取得したページ
    /// - Throws: 開始位置が負の場合や学習メモリの読込に失敗した場合
    public func learningMemoryEntries(offset: Int = 0, limit: Int = 256) throws -> LearningMemoryPage {
        try self.dicdataStoreState.learningMemoryEntries(
            offset: offset,
            limit: min(max(limit, 1), 1024)
        )
    }

    /// 永続化済み学習メモリを1回の走査でまとめて取得する
    ///
    /// learningMemoryEntries(offset:limit:)と異なり、件数の上限を丸めず、指定件数に達した時点で走査を打ち切る
    ///
    /// - Parameter limit: 取得件数の上限 (負の場合は0として扱う)
    /// - Returns: 取得したページ
    /// - Throws: 学習メモリの読込に失敗した場合
    public func allLearningMemoryEntries(limit: Int) throws -> LearningMemoryPage {
        try self.dicdataStoreState.learningMemoryEntriesSinglePass(limit: max(limit, 0))
    }

    /// 永続化済み学習メモリから指定した読みに完全一致するエントリのキーを取得する
    ///
    /// 変換経路がキャッシュしている学習データ用のLOUDSを用いたポイント照会のため、保存件数に依存しない
    ///
    /// 一時記憶 (未永続化の学習) は含まない
    ///
    /// 一時記憶はpendingLearningMemoryKeys(exactReadings:)で取得する
    ///
    /// - Parameter exactReadings: 完全一致で探す読みの一覧
    /// - Returns: 読みと表記と品詞IDのキーの一覧
    /// - Throws: 学習データの置き場が無い場合、停止中の場合、破損している場合
    /// - Note: 学習データの保存先はrequestCandidates(_:options:)の内部で遅延適用されるため、プロファイル切替直後は変換要求の**後**に呼ぶ必要がある
    public func persistedLearningMemoryKeys(exactReadings: [String]) throws -> [PersistedLearningMemoryKey] {
        try self.dicdataStoreState.persistedLearningMemoryKeys(exactReadings: exactReadings)
    }

    /// 一時記憶から指定した読みに完全一致する学習エントリのキーを取得する
    ///
    /// 永続化前の未確定の学習のみを対象とし、ディスクの読み出しは行わない
    ///
    /// - Parameter exactReadings: 完全一致で探す読みの一覧
    /// - Returns: 読みと表記と品詞IDのキーの一覧
    public func pendingLearningMemoryKeys(exactReadings: [String]) -> [PersistedLearningMemoryKey] {
        self.dicdataStoreState.pendingLearningMemoryKeys(exactReadings: exactReadings)
    }

    /// 確定操作後の学習メモリの更新を確定させます。
    public func resetMemory() {
        self.dicdataStoreState.resetMemory()
    }

    /// 賢い変換候補を生成する関数。
    /// - Parameters:
    ///   - string: 入力されたString
    /// - Returns:
    ///   `賢い変換候補
    private func getSpecialCandidate(_ inputData: ComposingText, options: ConvertRequestOptions) -> [Candidate] {
        options.specialCandidateProviders.flatMap { provider in
            provider.provideCandidates(converter: self, inputData: inputData, options: options)
        }
    }

    /// 変換候補の重複を除去する関数。
    /// - Parameters:
    ///   - candidates: uniqueを実行する候補列。
    /// - Returns:
    ///   `candidates`から重複を削除したもの。
    private func getUniqueCandidate(_ candidates: some Sequence<Candidate>, seenCandidates: Set<String> = []) -> [Candidate] {
        var result = [Candidate]()
        var textIndex = [String: Int]()
        result.reserveCapacity(candidates.underestimatedCount)
        textIndex.reserveCapacity(candidates.underestimatedCount)
        for candidate in candidates where !candidate.text.isEmpty && !seenCandidates.contains(candidate.text) {
            if let index = textIndex[candidate.text] {
                if result[index].value < candidate.value || result[index].rubyCount < candidate.rubyCount {
                    result[index] = candidate
                }
            } else {
                textIndex[candidate.text] = result.endIndex
                result.append(candidate)
            }
        }
        return result
    }

    /// 変換候補の重複を除去する関数。
    /// - Parameters:
    ///   - candidates: uniqueを実行する候補列。
    /// - Returns:
    ///   `candidates`から重複を削除したもの。
    private func getUniquePostCompositionPredictionCandidate(_ candidates: some Sequence<PostCompositionPredictionCandidate>, seenCandidates: Set<String> = []) -> [PostCompositionPredictionCandidate] {
        var result = [PostCompositionPredictionCandidate]()
        for candidate in candidates where !candidate.text.isEmpty && !seenCandidates.contains(candidate.text) {
            if let index = result.firstIndex(where: {$0.text == candidate.text}) {
                if result[index].value < candidate.value {
                    result[index] = candidate
                }
            } else {
                result.append(candidate)
            }
        }
        return result
    }

    /// 英字readingを持つ辞書候補を取得する。小文字入力は大文字にも一致する。
    func getEnglishDictionaryCandidates(ruby: String, inputCount: Int, penalty: PValue) -> [Candidate] {
        guard ruby.isEnglishDictionaryPrefix else { return [] }
        let entries = self.converter.dicdataStore.getEnglishPredictionDicdata(
            key: ruby,
            state: self.dicdataStoreState
        )
        let candidates = entries.filter { $0.ruby.isEnglishDictionaryWord && $0.word.isEnglishDictionaryWord }.map { entry in
            Candidate(
                text: entry.word,
                value: entry.value() + penalty,
                composingCount: .inputCount(inputCount),
                lastMid: entry.mid,
                data: [entry]
            )
        }
        return self.getUniqueCandidate(candidates).sorted {
            if $0.value != $1.value { return $0.value > $1.value }
            return $0.text < $1.text
        }
    }

    /// 外国語への予測変換候補を生成する関数
    /// - Parameters:
    ///   - inputData: 変換対象のデータ。
    ///   - language: 言語コード。現在は`en-US`と`el(ギリシャ語)`のみ対応している。
    /// - Returns:
    ///   予測変換候補
    private func getForeignPredictionCandidate(inputData: ComposingText, language: String, penalty: PValue = -5) -> [Candidate] {
        switch language {
        case "en-US":
            var result: [Candidate] = []
            let ruby = String(inputData.input.compactMap {
                if case let .character(c) = $0.piece { c } else { nil }
            })
            let range = NSRange(location: 0, length: ruby.utf16.count)
            if !ruby.isEnglishDictionaryPrefix {
                return result
            }
            result = self.getEnglishDictionaryCandidates(ruby: ruby, inputCount: inputData.input.count, penalty: penalty)
            if ruby.onlyRomanAlphabet, let completions = checker.completions(forPartialWordRange: range, in: ruby, language: language) {
                if !completions.isEmpty {
                    let data = [DicdataElement(ruby: ruby, cid: CIDData.固有名詞.cid, mid: MIDData.一般.mid, value: penalty)]
                    let candidate: Candidate = Candidate(
                        text: ruby,
                        value: penalty,
                        composingCount: .inputCount(inputData.input.count),
                        lastMid: MIDData.一般.mid,
                        data: data
                    )
                    result.append(candidate)
                }
                var value: PValue = -5 + penalty
                let delta: PValue = -10 / PValue(completions.count)
                for word in completions {
                    let data = [DicdataElement(ruby: word, cid: CIDData.固有名詞.cid, mid: MIDData.一般.mid, value: value)]
                    let candidate: Candidate = Candidate(
                        text: word,
                        value: value,
                        composingCount: .inputCount(inputData.input.count),
                        lastMid: MIDData.一般.mid,
                        data: data
                    )
                    result.append(candidate)
                    value += delta
                }
            }
            return self.getUniqueCandidate(result).sorted {
                if $0.value != $1.value { return $0.value > $1.value }
                return $0.text < $1.text
            }
        case "el":
            var result: [Candidate] = []
            let ruby = String(inputData.input.compactMap {
                if case let .character(c) = $0.piece { c } else { nil }
            })
            let range = NSRange(location: 0, length: ruby.utf16.count)
            if let completions = checker.completions(forPartialWordRange: range, in: ruby, language: language) {
                if !completions.isEmpty {
                    let data = [DicdataElement(ruby: ruby, cid: CIDData.固有名詞.cid, mid: MIDData.一般.mid, value: penalty)]
                    let candidate: Candidate = Candidate(
                        text: ruby,
                        value: penalty,
                        composingCount: .inputCount(inputData.input.count),
                        lastMid: MIDData.一般.mid,
                        data: data
                    )
                    result.append(candidate)
                }
                var value: PValue = -5 + penalty
                let delta: PValue = -10 / PValue(completions.count)
                for word in completions {
                    let data = [DicdataElement(ruby: word, cid: CIDData.固有名詞.cid, mid: MIDData.一般.mid, value: value)]
                    let candidate: Candidate = Candidate(
                        text: word,
                        value: value,
                        composingCount: .inputCount(inputData.input.count),
                        lastMid: MIDData.一般.mid,
                        data: data
                    )
                    result.append(candidate)
                    value += delta
                }
            }
            return result
        default:
            return []
        }
    }

    /// 予測変換候補を生成する関数
    /// - Parameters:
    ///   - sums: 変換対象のデータ。
    /// - Returns:
    ///   予測変換候補
    private func getPredictionCandidate(_ bestCandidateDataForPrediction: consuming CandidateData, composingText: ComposingText, options: ConvertRequestOptions, prefixText: String? = nil) -> [Candidate] {
        // 予測変換は次の方針で行う。
        // prepart: 前半文節 lastPart: 最終文節とする。
        // まず、lastPartがnilであるところから始める

        var candidates: [Candidate] = []
        var prepart = consume bestCandidateDataForPrediction
        var lastpart: CandidateData.ClausesUnit?
        var count = 0
        while true {
            if count == 2 {
                break
            }
            if prepart.isEmpty {
                break
            }
            if let oldlastPart = lastpart {
                // 現在の最終分節をもう1つ取得
                let lastUnit = prepart.clauses.popLast()!   // prepartをmutatingでlastを取る。
                var newUnit = lastUnit.clause               // 新しいlastpartとなる部分。
                newUnit.merge(with: oldlastPart.clause)     // マージする。(最終文節の範囲を広げたことになる)
                let newValue = lastUnit.value + oldlastPart.value
                let newlastPart: CandidateData.ClausesUnit = (clause: newUnit, value: newValue)
                let predictions = converter.getPredictionCandidates(composingText: composingText, prepart: prepart, lastClause: newlastPart.clause, N_best: 5, dicdataStoreState: self.dicdataStoreState)
                lastpart = newlastPart
                // 結果がemptyでなければ
                if !predictions.isEmpty {
                    candidates.append(contentsOf: consume predictions)
                    count += 1
                }
            } else {
                // 最終分節を取得
                lastpart = prepart.clauses.popLast()
                // 予測変換を受け取る
                let predictions = converter.getPredictionCandidates(composingText: composingText, prepart: prepart, lastClause: lastpart!.clause, N_best: 5, dicdataStoreState: self.dicdataStoreState)
                // 結果がemptyでなければ
                if !predictions.isEmpty {
                    // 結果に追加
                    candidates.append(contentsOf: consume predictions)
                    count += 1
                }
            }
        }
        // 入力全体を使って予測候補を作る
        if !prepart.isEmpty, let lastpart {
            var fullClause = prepart.clauses.first!.clause
            for unit in prepart.clauses.dropFirst() {
                fullClause.merge(with: unit.clause)
            }
            fullClause.merge(with: lastpart.clause)
            let emptyPrepart = CandidateData(clauses: [], data: [])
            let predictions = converter.getPredictionCandidates(
                composingText: composingText,
                prepart: emptyPrepart,
                lastClause: fullClause,
                N_best: 5,
                dicdataStoreState: self.dicdataStoreState
            )
            candidates.append(contentsOf: consume predictions)
        }
        // 辞書の予測は最後の文節を読みで引き直すため、先頭の表記を含まない候補が出る。それは除く
        if let prefixText {
            candidates.removeAll { !$0.text.hasPrefix(prefixText) }
        }
        if !candidates.isEmpty {
            return candidates
        }
        guard options.zenzaiMode.enabled, options.experimentalZenzaiPredictiveInput else {
            return []
        }
        // [Hazkey Community Patch]
        // ニューラル予測全体 (別セッションの変換要求を含む) をL4の親として計測し、深さ1の変換結果の処理から差し引くために積算する
        let perf = ZenzInferencePerf.shared
        let neuralStart = perf.now()
        let recordNestedNeural = neuralStart != 0 && self.perfRequestDepth == 1
        defer {
            if neuralStart != 0 {
                let elapsed = perf.elapsed(since: neuralStart)
                if recordNestedNeural {
                    self.perfNestedNeuralPredictionNanoseconds &+= elapsed
                }
                perf.count { $0.neuralPredictionNanoseconds &+= elapsed }
            }
        }
        let leftSideContext: String = switch options.zenzaiMode.versionDependentMode {
        case .v2(let mode):
            mode.leftSideContext ?? ""
        case .v3(let mode):
            mode.leftSideContext ?? ""
        }

        let inputStyle = composingText.input.last?.inputStyle ?? .direct
        let (predictedText, suffixCount) = self.predictNextInputText(
            leftSideContext: leftSideContext,
            composingText: composingText,
            count: 10,
            minLength: 1,
            maxEntropy: 3.0,
            options: options,
            inputStyle: inputStyle
        )
        guard !predictedText.isEmpty else {
            return []
        }

        let insertText = (inputStyle == .roman2kana) ? predictedText.toHiragana() : predictedText
        var predictedComposingText = composingText
        if suffixCount > 0 {
            predictedComposingText.deleteBackwardFromCursorPosition(count: suffixCount)
        }
        predictedComposingText.insertAtCursorPosition(insertText, inputStyle: inputStyle)

        var fallbackOptions = options
        fallbackOptions.requireJapanesePrediction = .disabled
        fallbackOptions.requireEnglishPrediction = .disabled
        // 別セッションで変換候補を生成
        let predictedResult = self.withScratchSession {
            self.requestCandidates(predictedComposingText, options: fallbackOptions)
        }
        guard let firstCandidate = predictedResult.mainResults.first else {
            return []
        }
        if let prefixText, !firstCandidate.text.hasPrefix(prefixText) {
            return []
        }
        return [firstCandidate]
    }

    /// トップレベルに追加する付加的な変換候補を生成する関数
    /// - Parameters:
    ///   - inputData: 変換対象のInputData。
    /// - Returns:
    ///   付加的な変換候補
    private func getTopLevelAdditionalCandidate(_ inputData: ComposingText, options: ConvertRequestOptions) -> [Candidate] {
        var candidates: [Candidate] = []
        if options.englishCandidateInRoman2KanaInput, inputData.input.allSatisfy({
            if case let .character(c) = $0.piece { c.isASCII } else { false }
        }) {
            candidates.append(contentsOf: self.getForeignPredictionCandidate(inputData: inputData, language: "en-US", penalty: -10))
        }
        return candidates
    }
    /// 部分がカタカナである可能性を調べる
    /// 小さいほどよい。
    private func getKatakanaScore<S: StringProtocol>(_ katakana: S) -> PValue {
        var score: PValue = 1
        // テキスト分析によってこれらのカタカナが入っている場合カタカナ語である可能性が高いと分かった。
        for c in katakana {
            if "プヴペィフ".contains(c) {
                score *= 0.5
            } else if "ュピポ".contains(c) {
                score *= 0.6
            } else if "パォグーム".contains(c) {
                score *= 0.7
            }
        }
        return score
    }

    /// 付加的な変換候補を生成する関数
    /// - Parameters:
    ///   - inputData: 変換対象のInputData。
    /// - Returns:
    ///   付加的な変換候補
    private func getAdditionalCandidate(_ inputData: ComposingText, options: ConvertRequestOptions) -> [Candidate] {
        var candidates: [Candidate] = []
        let string = inputData.convertTarget.toKatakana()
        let composingCount: ComposingCount = .inputCount(inputData.input.count)
        do {
            // カタカナ
            let value = -14 * getKatakanaScore(string)
            let data = DicdataElement(ruby: string, cid: CIDData.固有名詞.cid, mid: MIDData.一般.mid, value: value)
            let katakana = Candidate(
                text: string,
                value: value,
                composingCount: composingCount,
                lastMid: MIDData.一般.mid,
                data: [data]
            )
            candidates.append(katakana)
        }
        let hiraganaString = string.toHiragana()
        do {
            // ひらがな
            let data = DicdataElement(word: hiraganaString, ruby: string, cid: CIDData.固有名詞.cid, mid: MIDData.一般.mid, value: -14.5)

            let hiragana = Candidate(
                text: hiraganaString,
                value: -14.5,
                composingCount: composingCount,
                lastMid: MIDData.一般.mid,
                data: [data]
            )
            candidates.append(hiragana)
        }
        do {
            // 大文字
            let word = string.uppercased()
            let data = DicdataElement(word: word, ruby: string, cid: CIDData.固有名詞.cid, mid: MIDData.一般.mid, value: -15)
            let uppercasedLetter = Candidate(
                text: word,
                value: -14.6,
                composingCount: composingCount,
                lastMid: MIDData.一般.mid,
                data: [data]
            )
            candidates.append(uppercasedLetter)
        }
        if options.fullWidthRomanCandidate {
            // 全角英数字
            let word = string.applyingTransform(.fullwidthToHalfwidth, reverse: true) ?? ""
            let data = DicdataElement(word: word, ruby: string, cid: CIDData.固有名詞.cid, mid: MIDData.一般.mid, value: -15)
            let fullWidthLetter = Candidate(
                text: word,
                value: -14.7,
                composingCount: composingCount,
                lastMid: MIDData.一般.mid,
                data: [data]
            )
            candidates.append(fullWidthLetter)
        }
        if options.halfWidthKanaCandidate {
            // 半角カタカナ
            let word = string.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? ""
            let data = DicdataElement(word: word, ruby: string, cid: CIDData.固有名詞.cid, mid: MIDData.一般.mid, value: -15)
            let halfWidthKatakana = Candidate(
                text: word,
                value: -15,
                composingCount: composingCount,
                lastMid: MIDData.一般.mid,
                data: [data]
            )
            candidates.append(halfWidthKatakana)
        }

        return candidates
    }

    /// `Candidate.text` がテンプレート展開済みでも、辞書内の表記を使って制約できるようにする。
    private func prefixText(of candidate: Candidate) -> String {
        let dictionaryText = candidate.data.map(\.word).joined()
        return dictionaryText.isEmpty ? candidate.text : dictionaryText
    }

    private func candidates(_ candidates: [Candidate], matchingPrefix prefixText: String?) -> [Candidate] {
        guard let prefixText else {
            return candidates
        }
        return candidates.filter { $0.text.hasPrefix(prefixText) }
    }

    /// 確定済みのテンプレート部分は再展開せず、その表示を維持して残りだけを展開する。
    private func prepareCandidateForResult(_ candidate: inout Candidate, prefixCandidate: Candidate?) {
        candidate.withActions(self.getAppropriateActions(candidate))
        if let prefixCandidate {
            let rawPrefixText = self.prefixText(of: prefixCandidate)
            if rawPrefixText != prefixCandidate.text, candidate.text.hasPrefix(rawPrefixText) {
                candidate.text = prefixCandidate.text + String(candidate.text.dropFirst(rawPrefixText.count))
                candidate.isLearningTarget = false
            }
        }
        candidate.parseTemplate()
    }

    // [Hazkey Community Patch]
    // 固定の表記に、残りの読みの先頭から始まる語と残りの読み全体のかな表記をつないだ候補を作成する
    private func candidatesFollowingPinnedPrefix(_ pinned: Candidate, inputData: ComposingText, lattice: Lattice, options: ConvertRequestOptions, seenCandidates: Set<String>) -> [Candidate] {
        let pinnedCount = pinned.data.reduce(0) { $0 + $1.ruby.count }
        // Latticeの添字は範囲外でトラップするため、残りの読みがある時のみ進む
        guard 0 < pinnedCount, pinnedCount < inputData.convertTarget.count else {
            return []
        }
        let indexMap = LatticeDualIndexMap(inputData)
        let wordsStarting = { (surfaceIndex: Int) -> [Candidate] in
            // 入力の添字で始まるノードは誤り訂正の語で、指定した位置の読みから始まらないため使用しない
            var nodes = lattice[index: indexMap.dualIndex(for: .surface(surfaceIndex))].filter {
                if case .surface = $0.range.startIndex { true } else { false }
            }
            // Zenzaiのメモ化キャッシュから復元したラティスは先頭の列しか持たないため、辞書を引く
            if nodes.isEmpty {
                nodes = self.converter.dicdataStore.lookupDicdata(composingText: inputData, surfaceRange: (surfaceIndex, nil), needTypoCorrection: false, state: self.dicdataStoreState)
            }
            return nodes.map {
                Candidate(text: $0.data.word, value: $0.data.value(), composingCount: $0.range.count, lastMid: $0.data.mid, data: [$0.data])
            }
        }
        var following = wordsStarting(pinnedCount)
        // 空白は1語のノードになり、続きの語とつながらないため、空白の次から始まる語も空白を挟んで加える
        let spaces = String(inputData.convertTarget.dropFirst(pinnedCount).prefix(while: \.isWhitespace))
        if !spaces.isEmpty, pinnedCount + spaces.count < inputData.convertTarget.count {
            let element = DicdataElement(ruby: spaces, cid: CIDData.固有名詞.cid, mid: MIDData.一般.mid, value: -14)
            let spacePart = Candidate(text: spaces, value: element.value(), composingCount: .surfaceCount(spaces.count), lastMid: element.mid, data: [element])
            following += wordsStarting(pinnedCount + spaces.count).map { self.converter.mergeCandidates(spacePart, $0) }
        }
        let pinnedPart = Candidate(
            text: self.prefixText(of: pinned),
            value: pinned.value,
            composingCount: .surfaceCount(pinnedCount),
            lastMid: pinned.lastMid,
            data: pinned.data,
            isLearningTarget: pinned.isLearningTarget
        )
        let join = { (following: Candidate) -> Candidate in
            var candidate = self.converter.mergeCandidates(pinnedPart, following)
            candidate.isLearningTarget = pinnedPart.isLearningTarget && following.isLearningTarget
            return candidate
        }
        let words = self.getUniqueCandidate(
            following.map(join),
            seenCandidates: seenCandidates
        ).sorted {
            $0.rubyCount == $1.rubyCount ? $0.value > $1.value : $0.rubyCount > $1.rubyCount
        }
        var remaining = inputData
        remaining.prefixComplete(composingCount: .surfaceCount(pinnedCount))
        let kana = self.getAdditionalCandidate(remaining, options: options).map(join)
        return self.getUniqueCandidate(words + kana, seenCandidates: seenCandidates)
    }

    /// ラティスを処理し変換候補の形にまとめる関数
    /// - Parameters:
    ///   - inputData: 変換対象のInputData。
    ///   - result: convertToLatticeによって得られた結果。
    ///   - options: リクエストにかかるオプション。
    /// - Returns:
    ///   重複のない変換候補。
    /// - Note:
    ///   現在の実装は非常に複雑な方法で候補の順序を決定している。
    private func processResult(inputData: ComposingText, result: (result: LatticeNode, lattice: Lattice), options: ConvertRequestOptions) -> ConversionResult {
        // [Hazkey Community Patch]
        // 深さ1でのみ変換結果の処理全体の時間を計り、その処理中に実行したニューラル予測の時間を除いた排他時間をL3へ記録する
        let perf = ZenzInferencePerf.shared
        let measureL3 = perf.enabled && self.perfRequestDepth == 1
        let processStart = measureL3 ? perf.now() : 0
        let savedNestedNeural = measureL3 ? self.perfNestedNeuralPredictionNanoseconds : 0
        if measureL3 {
            self.perfNestedNeuralPredictionNanoseconds = 0
        }
        defer {
            if measureL3 {
                let total = perf.elapsed(since: processStart)
                let neural = self.perfNestedNeuralPredictionNanoseconds
                self.perfNestedNeuralPredictionNanoseconds = savedNestedNeural
                let exclusive = total > neural ? total - neural : 0
                perf.count { $0.processResultNanoseconds &+= exclusive }
            }
        }
        self.updateCurrentSessionState {
            $0.previousInputData = inputData
            $0.lattice = result.lattice
        }
        let inputStyle = inputData.input.last?.inputStyle ?? .direct
        let prefixCandidate = options.zenzaiMode.enabled ? self.currentSessionState.zenzaiCache?.prefixCandidate : nil
        // テンプレート候補の `text` は表示用に展開済みなので、ラティスや辞書候補との比較には元の表記を使う。
        let prefixText = prefixCandidate.map { self.prefixText(of: $0) }
        // 比較的大きい配列（〜1000、2000程度の候補が含まれることがある）
        let clauseResult = result.result.getCandidateData()
        if clauseResult.isEmpty {
            // [Hazkey Community Patch]
            // 予測なしの要求 ([Space]の変換等) は予測候補を作成しないため、入力中に作成した予測候補のキャッシュを消さない
            // [Esc]で入力中の表示へ戻した時に同じ予測候補を返すため (以下の予測候補のキャッシュの消去・更新も同じ条件にする)
            if options.requireJapanesePrediction.isEnabled {
                self.invalidateStablePredictionCandidateCache()
            }
            let candidates = self.candidates(
                self.getUniqueCandidate(self.getAdditionalCandidate(inputData, options: options)),
                matchingPrefix: prefixText
            )
            return ConversionResult(mainResults: candidates, predictionResults: [], englishPredictionResults: [], firstClauseResults: candidates)   // アーリーリターン
        }

        // 予測変換用のベスト候補
        var bestCandidateDataForPrediction: CandidateData?
        // 文章全体を変換した場合の候補上位5件を作る（不要なときはlazyで中間配列を避ける）
        let wholeSentenceUniqueCandidates: [Candidate]
        if options.requireJapanesePrediction.isEnabled {
            let clauseResultCandidates = clauseResult.map { self.converter.processClauseCandidate($0) }
            let candidatePairs = zip(clauseResult, clauseResultCandidates)
            let prefixPairs = prefixText.map { text in candidatePairs.filter { $0.1.text.hasPrefix(text) } } ?? []
            bestCandidateDataForPrediction = prefixPairs.isEmpty
                ? candidatePairs.max {$0.1.value < $1.1.value}!.0
                : prefixPairs.max {$0.1.value < $1.1.value}!.0
            wholeSentenceUniqueCandidates = self.getUniqueCandidate(clauseResultCandidates)
        } else {
            wholeSentenceUniqueCandidates = self.getUniqueCandidate(clauseResult.lazy.map { self.converter.processClauseCandidate($0) })
        }
        // ユーザショートカット（全文一致のみ）候補を抽出
        let userShortcutsCandidates: [Candidate] = {
            let ruby = inputData.convertTarget.toKatakana()
            guard !ruby.isEmpty else {
                return []
            }
            let dicdata = self.converter.dicdataStore.getPerfectMatchedUserShortcutsDicdata(ruby: ruby, state: self.dicdataStoreState)
            let composingCount: ComposingCount = .surfaceCount(inputData.convertTarget.count)
            return dicdata.map { data in
                Candidate(
                    text: data.word,
                    value: data.value(),
                    composingCount: composingCount,
                    lastMid: data.mid,
                    data: [data],
                    actions: [],
                    inputable: true,
                    isLearningTarget: false
                )
            }
        }()

        if case .完全一致 = options.requestQuery {
            // [Hazkey Community Patch]
            // 予測なしの要求では予測候補のキャッシュを消さない (上のclauseResult.isEmptyの分岐と同じ理由)
            if options.requireJapanesePrediction.isEnabled {
                self.invalidateStablePredictionCandidateCache()
            }
            let merged = self.candidates(
                self.getUniqueCandidate(wholeSentenceUniqueCandidates.chained(userShortcutsCandidates)),
                matchingPrefix: prefixText
            )
            if options.zenzaiMode.enabled {
                return ConversionResult(mainResults: consume merged, predictionResults: [], englishPredictionResults: [], firstClauseResults: [])
            } else {
                return ConversionResult(mainResults: (consume merged).sorted(by: {$0.value > $1.value}), predictionResults: [], englishPredictionResults: [], firstClauseResults: [])
            }
        }
        // モデル重みを統合
        let bestFiveSentenceCandidates: [Candidate]
        if options.zenzaiMode.enabled {
            // FIXME: もう少し良い方法はありそうだけど、短期的にかなりハックな実装にした
            // candidateのvalueをZenzaiの出力順に書き換えることで、このあとのrerank処理で騙されてくれるようになっている
            // より根本的には、`Candidate`にAI評価値をもたせるなどの方法が必要そう
            var first5 = Array(wholeSentenceUniqueCandidates.prefix(5))
            let values = first5.map(\.value).sorted(by: >)
            for (i, v) in zip(first5.indices, values) {
                first5[i].value = v
            }
            bestFiveSentenceCandidates = first5
        } else {
            bestFiveSentenceCandidates = wholeSentenceUniqueCandidates.min(count: 5, sortedBy: {$0.value > $1.value})
        }

        var predictionResults: [Candidate] = []
        var englishPredictionResults: [Candidate] = []
        let fullCandidates: [Candidate]
        do {
            // 予測変換を最大3件作成する（必要な場合のみsumsを構築）
            let bestThreePredictionCandidates: [Candidate]
            var stablePredictionCandidates: [Candidate] = []
            if options.requireJapanesePrediction.isEnabled, let bestCandidateDataForPrediction {
                let candidates = self.getUniqueCandidate(
                    self.getPredictionCandidate(bestCandidateDataForPrediction, composingText: inputData, options: options, prefixText: prefixText)
                ).min(count: 3, sortedBy: {$0.value > $1.value})
                stablePredictionCandidates = self.candidates(
                    self.stablePredictionCandidates(
                        composingText: inputData,
                        inputStyle: inputStyle
                    ),
                    matchingPrefix: prefixText
                )
                predictionResults = self.mergeStableCandidates(
                    stableCandidates: stablePredictionCandidates,
                    otherCandidates: candidates,
                    limit: 3
                )
                if options.requireJapanesePrediction.shouldMix {
                    bestThreePredictionCandidates = predictionResults
                } else {
                    bestThreePredictionCandidates = []
                }
            } else {
                // [Hazkey Community Patch]
                // 予測なしの要求では予測候補のキャッシュを消さない (clauseResult.isEmptyの分岐と同じ理由)
                if options.requireJapanesePrediction.isEnabled {
                    self.invalidateStablePredictionCandidateCache()
                }
                bestThreePredictionCandidates = []
            }
            // 英単語の予測変換。appleのapiを使うため、処理が異なる。
            var foreignCandidates: [Candidate] = []
            if options.requireEnglishPrediction.isEnabled {
                var englishCandidates: [Candidate] = []
                englishCandidates.append(contentsOf: self.getForeignPredictionCandidate(inputData: inputData, language: "en-US"))
                if options.keyboardLanguage == .el_GR {
                    englishCandidates.append(contentsOf: self.getForeignPredictionCandidate(inputData: inputData, language: "el"))
                }
                englishPredictionResults = englishCandidates
                if options.requireEnglishPrediction.shouldMix {
                    foreignCandidates.append(contentsOf: englishCandidates)
                }
            }
            // その他のトップレベル変換（先頭に表示されうる変換候補）
            let topLevelAdditionalCandidates = self.getTopLevelAdditionalCandidate(inputData, options: options)
            // best8、foreign_candidates、zeroHintPrediction_candidates、toplevel_additional_candidate、user_shortcuts を混ぜて上位5件を取得する
            let mixedCandidates = self.candidates(
                getUniqueCandidate(
                    bestFiveSentenceCandidates
                        .chained(consume bestThreePredictionCandidates)
                        .chained(consume foreignCandidates)
                        .chained(consume topLevelAdditionalCandidates)
                        .chained(consume userShortcutsCandidates)
                ),
                matchingPrefix: prefixText
            )
            if options.requireJapanesePrediction.shouldMix {
                fullCandidates = self.mergeStableCandidates(
                    stableCandidates: stablePredictionCandidates,
                    otherCandidates: mixedCandidates,
                    limit: 5
                )
            } else {
                fullCandidates = mixedCandidates.min(count: 5, sortedBy: {$0.value > $1.value})
            }
        }
        // 文節のみ変換するパターン（上位5件）
        let uniqueFirstClauseCandidates = self.candidates(
            self.getUniqueCandidate((consume clauseResult).lazy.map {(candidateData: CandidateData) -> Candidate in
                let first = candidateData.clauses.first!
                let count = max(0, first.clause.dataEndIndex)
                return Candidate(
                    text: first.clause.text,
                    value: first.value,
                    composingCount: first.clause.ranges.reduce(into: .inputCount(0)) { $0 = .composite($0, $1.count) },
                    lastMid: first.clause.mid,
                    data: Array(candidateData.data[0...count])
                )
            }),
            matchingPrefix: prefixText
        )

        var firstClauseResults = uniqueFirstClauseCandidates.min(count: 5) {
            if $0.rubyCount == $1.rubyCount {
                $0.value > $1.value
            } else {
                $0.rubyCount > $1.rubyCount
            }
        }
        // 重複のない変換候補を作成するための集合
        var seenCandidate: Set<String> = fullCandidates.mapSet {$0.text}
        // 文節のみ変換するパターン（上位5件）
        let firstClauseCandidates = self.getUniqueCandidate(consume uniqueFirstClauseCandidates, seenCandidates: seenCandidate).min(count: 5) {
            if $0.rubyCount == $1.rubyCount {
                $0.value > $1.value
            } else {
                $0.rubyCount > $1.rubyCount
            }
        }
        for c in firstClauseCandidates {
            seenCandidate.insert(c.text)
        }
        // 文字列の長さごとに並べ、かつその中で評価の高いものから順に並べる。
        let wordCandidates: [Candidate]
        do {
            // 最初の辞書データ
            let dicCandidates: [Candidate] = result.lattice[index: .bothIndex(inputIndex: 0, surfaceIndex: 0)]
                .map {
                    Candidate(
                        text: $0.data.word,
                        value: $0.data.value(),
                        composingCount: $0.range.count,
                        lastMid: $0.data.mid,
                        data: [$0.data]
                    )
                }
            // その他辞書データに追加する候補
            let additionalCandidates: [Candidate] = self.getAdditionalCandidate(inputData, options: options)
            var candidates = self.candidates(
                self.getUniqueCandidate((consume dicCandidates).chained(consume additionalCandidates), seenCandidates: seenCandidate),
                matchingPrefix: prefixText
            ).sorted {
                let count0 = $0.rubyCount
                let count1 = $1.rubyCount
                return count0 == count1 ? $0.value > $1.value : count0 > count1
            }
            for c in candidates {
                seenCandidate.insert(c.text)
            }
            // 賢く変換するパターン（任意件数）
            let wiseCandidates = self.candidates(
                self.getUniqueCandidate(self.getSpecialCandidate(inputData, options: options), seenCandidates: seenCandidate),
                matchingPrefix: prefixText
            )
            // 途中でwise_candidatesを挟む
            candidates.insert(contentsOf: consume wiseCandidates, at: min(5, candidates.endIndex))
            wordCandidates = consume candidates
        }

        // [Hazkey Community Patch]
        // 予測なしの要求では予測候補が常に空で、更新するとキャッシュが消えるため、予測ありの要求でのみ更新する
        if options.requireJapanesePrediction.isEnabled {
            self.updateStablePredictionCandidateCache(inputData: inputData, inputStyle: inputStyle, candidates: predictionResults)
        }

        let lattice = result.lattice
        var result = consume fullCandidates
        // 3番目までに最低でも1つ、（誤り訂正ではなく）入力に完全一致する候補が入るようにする
        let checkRuby: (Candidate) -> Bool = {$0.data.reduce(into: "") {$0 += $1.ruby} == inputData.convertTarget.toKatakana()}
        if !result.prefix(3).contains(where: checkRuby) {
            if let candidateIndex = result.dropFirst(3).firstIndex(where: checkRuby) {
                // 3番目以降にある場合は順位を入れ替える
                let candidate = result.remove(at: candidateIndex)
                result.insert(candidate, at: min(result.endIndex, 2))
            } else if let candidate = bestFiveSentenceCandidates.first(where: checkRuby) {
                result.insert(candidate, at: min(result.endIndex, 2))
            } else if let candidate = wholeSentenceUniqueCandidates.first(where: checkRuby) {
                result.insert(candidate, at: min(result.endIndex, 2))
            }
        }

        result.append(contentsOf: consume firstClauseCandidates)
        result.append(contentsOf: consume wordCandidates)

        // [Hazkey Community Patch]
        // 固定の読みが残っている間は、固定の表記に残りの読みの語とかな表記を続けた候補を末尾に加える
        if prefixCandidate != nil, let pinned = self.currentSessionState.zenzaiCache?.prefixCandidate(remainingIn: inputData) {
            let existingTexts = result.mapSet { $0.text }
            result.append(contentsOf: self.candidatesFollowingPinnedPrefix(pinned, inputData: inputData, lattice: lattice, options: options, seenCandidates: existingTexts))
        }

        result = self.candidates(consume result, matchingPrefix: prefixText)
        predictionResults = self.candidates(consume predictionResults, matchingPrefix: prefixText)

        result.mutatingForEach { item in
            self.prepareCandidateForResult(&item, prefixCandidate: prefixCandidate)
        }
        firstClauseResults.mutatingForEach { item in
            self.prepareCandidateForResult(&item, prefixCandidate: prefixCandidate)
        }
        predictionResults.mutatingForEach { item in
            self.prepareCandidateForResult(&item, prefixCandidate: prefixCandidate)
        }
        englishPredictionResults.mutatingForEach { item in
            item.withActions(self.getAppropriateActions(item))
            item.parseTemplate()
        }
        return ConversionResult(mainResults: result, predictionResults: predictionResults, englishPredictionResults: englishPredictionResults, firstClauseResults: firstClauseResults)
    }

    // [Hazkey Community Patch]
    /// 読みに含まれる訂正済みの語とユーザ辞書の語を、辞書の変換の1位から取り出す
    ///
    /// 読みに対象が無い打鍵では辞書を引かない
    ///
    /// - Returns: 訂正済みの語 (チェックポイントの検索キー) と、状態へ再生するユーザ辞書の語
    private func historyTerms(
        for input: ComposingText,
        model: Zenz,
        searchCheckpoints: Bool,
        useUserDictionary: Bool
    ) -> (learned: Set<ZenzaiCheckpointTerm>, userDictionary: [ZenzaiCheckpointTerm]) {
        guard searchCheckpoints || useUserDictionary else { return ([], []) }
        let terms = searchCheckpoints ? model.checkpointTerms() : []
        let composing = input.isAtEndIndex ? input : input.prefixToCursorPosition()
        let reading = ZenzCorrectionCheckpoints.normalizedReading(composing.convertTarget)
        let dictionary = self.converter.dicdataStore
        let hasLearnedMatch = terms.contains { reading.contains($0.reading) }
        let hasUserMatch = useUserDictionary && dictionary.mayMatchUserDictionary(in: reading, state: self.dicdataStoreState)
        guard hasLearnedMatch || hasUserMatch else { return ([], []) }
        let state = hasLearnedMatch ? self.checkpointDictionaryState(for: terms) : self.dicdataStoreState
        let result = self.converter.kana2lattice_all(composing, N_best: 1, needTypoCorrection: false, dicdataStoreState: state)
        let candidates = result.result.getCandidateData().map(self.converter.processClauseCandidate)
        guard let best = candidates.max(by: { $0.value < $1.value }) else { return ([], []) }
        var learned: Set<ZenzaiCheckpointTerm> = []
        var userDictionary: [ZenzaiCheckpointTerm] = []
        var seen: Set<ZenzaiCheckpointTerm> = []
        let termsByReading = Dictionary(grouping: terms, by: \.reading)
        for item in best.data {
            let term = ZenzaiCheckpointTerm(reading: item.ruby, surface: item.word)
            if terms.contains(term) {
                learned.insert(term)
            } else if hasUserMatch, item.metadata.contains(.isFromUserDictionary), term.canUseAsDictionaryHistory,
                      seen.insert(term).inserted {
                learned.formUnion(termsByReading[term.reading] ?? [])
                userDictionary.append(term)
            }
        }
        return (learned, userDictionary)
    }

    // [Hazkey Community Patch]
    /// 訂正済みの語を学習した状態にした、検索と下書き用の辞書の状態を返す
    private func checkpointDictionaryState(for terms: Set<ZenzaiCheckpointTerm>) -> DicdataStoreState {
        let dictionary = self.converter.dicdataStore
        let main = self.dicdataStoreState
        let state: DicdataStoreState
        let serial: UInt64
        var importedGeneration: UInt64?
        if let cached = self.checkpointDictionary, cached.terms == terms {
            state = cached.state
            serial = cached.serial
            importedGeneration = cached.userDictionaryGeneration
        } else {
            state = dictionary.prepareState()
            serial = ZenzHistorySerial.next()
            state.updateLearningConfig(.init(learningType: .inputAndOutput))
            for term in terms.sorted(by: { ($0.reading, $0.surface) < ($1.reading, $1.surface) }) {
                guard let first = term.reading.first else { continue }
                let key = String(first)
                let ids = term.reading.map(dictionary.character2charId)
                let indices = dictionary.perfectMatchingSearch(query: key, charIDs: ids, state: main)
                let words = dictionary.getDicdataFromLoudstxt3(identifier: key, indices: indices, state: main)
                let entry = words.filter { $0.word == term.surface && $0.ruby == term.reading && DicdataStore.needWValueMemory($0) }
                    .max(by: { $0.value() < $1.value() })
                    ?? DicdataElement(word: term.surface, ruby: term.reading, cid: CIDData.一般名詞.cid, mid: MIDData.一般.mid, value: -8)
                state.learningMemoryManager.update(data: [entry])
            }
        }
        if let url = main.userDictionaryURL {
            state.updateUserDictionaryURL(url, forceReload: false)
        }
        if importedGeneration != self.dynamicUserDictionaryGeneration {
            state.importDynamicUserDictionary(main.dynamicUserDictionary, shortcuts: main.dynamicUserShortcuts)
        }
        state.updateKeyboardLanguage(main.keyboardLanguage)
        dictionary.copySupplementalDictionaryEnabled(from: main, to: state)
        self.checkpointDictionary = (serial, terms, self.dynamicUserDictionaryGeneration, state)
        return state
    }

    // [Hazkey Community Patch]
    /// 訂正語の辞書から、読みに含まれる過去の訂正を取り出す
    private func learnedCorrectionHints(for input: ComposingText, directory: URL) -> [ZenzaiCheckpointTerm] {
        let composing = input.isAtEndIndex ? input : input.prefixToCursorPosition()
        let reading = ZenzCorrectionCheckpoints.normalizedReading(composing.convertTarget)
        let dictionary = self.converter.dicdataStore
        let state = self.learnedCorrectionState(directory: directory)
        guard dictionary.mayMatchLearningMemory(in: reading, state: state) else { return [] }
        state.updateKeyboardLanguage(self.dicdataStoreState.keyboardLanguage)
        dictionary.copySupplementalDictionaryEnabled(from: self.dicdataStoreState, to: state)
        let result = self.converter.kana2lattice_all(composing, N_best: 1, needTypoCorrection: false, dicdataStoreState: state)
        let candidates = result.result.getCandidateData().map(self.converter.processClauseCandidate)
        guard let best = candidates.max(by: { $0.value < $1.value }) else { return [] }
        var seen: Set<ZenzaiCheckpointTerm> = []
        return best.data.compactMap { item in
            let term = ZenzaiCheckpointTerm(reading: item.ruby, surface: item.word)
            guard item.metadata.contains(.isLearned), term.canUseAsDictionaryHistory, seen.insert(term).inserted else { return nil }
            return term
        }
    }

    // [Hazkey Community Patch]
    /// 今回のZenzai変換で使用する訂正履歴の土台を選ぶ
    ///
    /// 訂正履歴を使用しない要求と、再帰型でないモデルでは何も作らない
    private func selectNagamochiHistory(
        for inputData: ComposingText,
        model: Zenz,
        zenzaiMode: ConvertRequestOptions.ZenzaiMode,
        useCorrectionHistory: Bool,
        defersEvaluation: Bool
    ) -> (selection: ZenzHistorySelection, lookup: ZenzaiCheckpointLookup?) {
        guard useCorrectionHistory,
              (try? self.prepareNagamochiHistory(for: zenzaiMode, model: model)) != nil,
              let history = self.nagamochiHistory else {
            return (model.selectNoHistory(), nil)
        }
        // 未確定の入力がある間は評価を先送りするため、前回の土台のままにする
        if defersEvaluation {
            let session = self.currentSessionState
            return (ZenzHistorySelection(
                checkpointID: session.zenzaiCheckpointID,
                userDictionaryTerms: session.zenzaiUserDictionaryTerms,
                preferredLearnedTerms: session.zenzaiPreferredLearnedTerms
            ), nil)
        }
        // Nagamochiの訂正語照合の時間を記録する
        let perf = ZenzInferencePerf.shared
        let start = perf.now()
        defer {
            if start != 0 {
                let elapsed = perf.elapsed(since: start)
                perf.count { $0.nagamochiTermsNanoseconds &+= elapsed }
            }
        }
        let lookupStart = DispatchTime.now().uptimeNanoseconds
        let context = zenzaiMode.checkpointContext
        let searchesCheckpoints = context?.useLearnedCandidates == true
        let terms = self.historyTerms(
            for: inputData, model: model, searchCheckpoints: searchesCheckpoints,
            useUserDictionary: zenzaiMode.useUserDictionaryHistory
        )
        let corrections = searchesCheckpoints && terms.learned.isEmpty
            ? self.learnedCorrectionHints(for: inputData, directory: history.disk.learnedCorrectionDirectory)
            : []
        func select() -> ZenzHistorySelection {
            model.selectHistoryCheckpoint(
                reading: inputData.convertTarget,
                context: context,
                learnedTerms: terms.learned,
                userDictionaryTerms: terms.userDictionary,
                learnedCorrectionTerms: corrections
            )
        }
        var selection = select()
        if self.recoverLostNagamochiHistory() {
            selection = select()
        }
        let lookup = context.map { _ in
            ZenzaiCheckpointLookup(
                matched: selection.matched, restored: selection.restored,
                elapsedNanoseconds: DispatchTime.now().uptimeNanoseconds - lookupStart
            )
        }
        return (selection, lookup)
    }

    /// 入力からラティスを構築する関数。状況に応じて呼ぶ関数を分ける。
    /// - Parameters:
    ///   - inputData: 変換対象のInputData。
    ///   - N_best: 計算途中で保存する候補数。実際に得られる候補数とは異なる。
    ///   - conversionTarget: ラティス構築とセッション状態の保存に使用する変換対象
    /// - Returns:
    ///   結果のラティスノードと、計算済みノードの全体
    /// - Note: [Hazkey Community Patch]
    private func convertToLattice(_ inputData: ComposingText, N_best: Int, zenzaiMode: ConvertRequestOptions.ZenzaiMode, needTypoCorrection: Bool, useCorrectionHistory: Bool, conversionTarget: ComposingText) -> (result: LatticeNode, lattice: Lattice)? {
        // [Hazkey Community Patch]
        // カーソル位置0では変換対象が空になるため、全文の入力があっても何もしない
        if conversionTarget.convertTarget.isEmpty {
            return nil
        }

        // FIXME: enable cache based zenzai
        if zenzaiMode.enabled, let model = self.getModel(modelURL: zenzaiMode.weightURL, deviceConfig: zenzaiMode.deviceConfig, backend: zenzaiMode.backend) {
            // [Hazkey Community Patch]
            // Zenzai分岐の回数を記録する (時間は下書きの作成時間と推論時間に入る)
            let perf = ZenzInferencePerf.shared
            if perf.enabled {
                perf.count { $0.zenzaiLatticeCount += 1 }
            }
            let personalization = self.getZenzaiPersonalization(mode: zenzaiMode.personalizationMode)
            let defersEvaluation = !zenzaiMode.requestRichCandidates && personalization == nil
                && self.hasPendingRomanInput(inputData)
            let (history, lookup) = self.selectNagamochiHistory(
                for: inputData, model: model, zenzaiMode: zenzaiMode,
                useCorrectionHistory: useCorrectionHistory, defersEvaluation: defersEvaluation
            )
            self.lastZenzaiCheckpointLookup = lookup
            let session = self.currentSessionState
            // [Hazkey Community Patch]
            // 訂正履歴の土台が変わった場合も固定した段は保つ
            // 訂正語の辞書は全セッションで共有するため、別のセッションが作り直した場合も下書きを捨てる
            let draftSerial = self.checkpointDictionary?.serial
            let changesDraft = session.zenzaiPreferredLearnedTerms != history.preferredLearnedTerms
                || (!history.preferredLearnedTerms.isEmpty && session.zenzaiDraftDictionarySerial != draftSerial)
            let changesBase = session.zenzaiCheckpointID != history.checkpointID
            let previousCache = if changesDraft {
                session.zenzaiCache?.keepingOnlyAcceptedPrefix()
            } else if changesBase {
                session.zenzaiCache?.forDifferentHistory()
            } else {
                session.zenzaiCache
            }
            if changesDraft || changesBase {
                // 前の土台や下書きで作成した予測候補を先頭へ混ぜない
                self.invalidateStablePredictionCandidateCache()
            }
            let draftState = history.preferredLearnedTerms.isEmpty
                ? self.dicdataStoreState
                : self.checkpointDictionary?.state ?? self.dicdataStoreState
            let (result, nodes, cache) = self.converter.all_zenzai(
                inputData,
                zenz: model,
                zenzaiCache: previousCache,
                zenzaiMemoizationCache: self.zenzaiMemoizationCache,
                inferenceLimit: zenzaiMode.inferenceLimit,
                requestRichCandidates: zenzaiMode.requestRichCandidates,
                defersEvaluationForPendingInput: defersEvaluation,
                personalizationMode: personalization,
                versionDependentConfig: zenzaiMode.versionDependentMode,
                dicdataStoreState: draftState,
                wordProtection: Kana2Kanji.ZenzaiWordProtection(learnedWords: zenzaiMode.protectedLearnedWords),
                checkpointID: history.checkpointID,
                preferredLearnedTerms: history.preferredLearnedTerms,
                readingComposition: session.readingComposition
            )
            self.updateCurrentSessionState {
                // [Hazkey Community Patch]
                // Zenzai経路はカーソルまでの読みのラティスを作成するため、セッションにはカーソルまでの読みを保存し、Zenzai由来の印を残す
                $0.previousInputData = conversionTarget
                $0.latticeIsFromZenzai = true
                $0.zenzaiCache = cache
                $0.zenzaiCheckpointID = history.checkpointID
                $0.zenzaiUserDictionaryTerms = history.userDictionaryTerms
                $0.zenzaiPreferredLearnedTerms = history.preferredLearnedTerms
                $0.zenzaiDraftDictionarySerial = draftSerial
            }
            return (result, nodes)
        }

        // [Hazkey Community Patch]
        // Zenzaiを使用しない要求では訂正履歴の選択を解除し、固定した段は保つ
        self.lastZenzaiCheckpointLookup = nil
        if !self.currentSessionState.zenzaiUserDictionaryTerms.isEmpty
            || !self.currentSessionState.zenzaiPreferredLearnedTerms.isEmpty {
            self.updateCurrentSessionState {
                $0.zenzaiCache = $0.zenzaiCache?.keepingOnlyAcceptedPrefix()
                $0.zenzaiCheckpointID = .none
                $0.zenzaiUserDictionaryTerms = []
                $0.zenzaiPreferredLearnedTerms = []
            }
        }

        // [Hazkey Community Patch]
        // Zenzai以外の4分岐のみ深さ1でL3の格子構築時間と分岐回数を記録する
        // Zenzai分岐のgetModelはL4のため、この区間の外で終える
        let perf = ZenzInferencePerf.shared
        let measureL3 = perf.enabled && self.perfRequestDepth == 1
        let latticeStart = measureL3 ? perf.now() : 0
        enum LatticePerfBranch {
            case all
            case noChange
            case afterComplete
            case changed
        }
        var latticeBranch: LatticePerfBranch?
        defer {
            if latticeStart != 0 {
                let elapsed = perf.elapsed(since: latticeStart)
                perf.count {
                    $0.latticeNanoseconds &+= elapsed
                    switch latticeBranch {
                    case .all:
                        $0.latticeAllCount += 1
                    case .noChange:
                        $0.latticeNoChangeCount += 1
                    case .afterComplete:
                        $0.latticeAfterCompleteCount += 1
                    case .changed:
                        $0.latticeChangedCount += 1
                    case nil:
                        break
                    }
                }
            }
        }

        // [Hazkey Community Patch]
        // Zenzaiが作成したラティスは、キャッシュ命中時は先頭の列のみで、通常時も最良の1件の制約付き探索の結果
        // 差分更新に使用すると候補が失われるため再作成する
        if self.currentSessionState.latticeIsFromZenzai {
            if measureL3 {
                latticeBranch = .all
            }
            debug("\(#function): Zenzai由来のラティスを破棄して新規計算用の関数を呼びます")
            let result = converter.kana2lattice_all(
                conversionTarget,
                N_best: N_best,
                needTypoCorrection: needTypoCorrection,
                dicdataStoreState: self.dicdataStoreState
            )
            self.updateCurrentSessionState {
                $0.previousInputData = conversionTarget
                $0.latticeIsFromZenzai = false
                // [Hazkey Community Patch]
                // 破棄したZenzai由来ラティスに属する確定状態は再利用しない
                $0.completedData = nil
            }
            return result
        }

        guard let previousInputData = self.currentSessionState.previousInputData else {
            if measureL3 {
                latticeBranch = .all
            }
            debug("\(#function): 新規計算用の関数を呼びますA")
            let result = converter.kana2lattice_all(
                conversionTarget,
                N_best: N_best,
                needTypoCorrection: needTypoCorrection,
                dicdataStoreState: self.dicdataStoreState
            )
            self.updateCurrentSessionState {
                $0.previousInputData = conversionTarget
                $0.latticeIsFromZenzai = false
            }
            return result
        }

        debug("\(#function): before \(previousInputData) after \(conversionTarget)")

        // 完全一致の場合
        if previousInputData == conversionTarget {
            if measureL3 {
                latticeBranch = .noChange
            }
            let result = converter.kana2lattice_no_change(N_best: N_best, previousResult: (inputData: previousInputData, lattice: self.currentSessionState.lattice))
            self.updateCurrentSessionState {
                $0.previousInputData = conversionTarget
                $0.latticeIsFromZenzai = false
            }
            return result
        }

        // 文節確定の後の場合
        if let completedData = self.currentSessionState.completedData, previousInputData.inputHasSuffix(inputOf: conversionTarget) {
            if measureL3 {
                latticeBranch = .afterComplete
            }
            debug("\(#function): 文節確定用の関数を呼びます、確定された文節は\(completedData)")
            let result = converter.kana2lattice_afterComplete(conversionTarget, completedData: completedData, N_best: N_best, previousResult: (inputData: previousInputData, lattice: self.currentSessionState.lattice), needTypoCorrection: needTypoCorrection)
            self.updateCurrentSessionState {
                $0.previousInputData = conversionTarget
                $0.latticeIsFromZenzai = false
                $0.completedData = nil
            }
            return result
        }

        // TODO: 元々はsuffixになっていないが、文節確定の後であるケースで、確定された文節を考慮できるようにする
        // へんかん|する → 変換 する|　のようなパターンで、previousInputData: へんかん, inputData: する, となることがある

        if measureL3 {
            latticeBranch = .changed
        }
        let diff = conversionTarget.differenceSuffix(to: previousInputData)

        debug("\(#function): 最後尾文字置換用の関数を呼びます、差分は\(diff)")
        let result = converter.kana2lattice_changed(
            conversionTarget,
            N_best: N_best,
            counts: diff,
            previousResult: (inputData: previousInputData, lattice: self.currentSessionState.lattice),
            needTypoCorrection: needTypoCorrection,
            dicdataStoreState: self.dicdataStoreState
        )
        self.updateCurrentSessionState {
            $0.previousInputData = conversionTarget
            $0.latticeIsFromZenzai = false
        }

        return result
    }

    public func getAppropriateActions(_ candidate: Candidate) -> [CompleteAction] {
        if ["[]", "()", "｛｝", "〈〉", "〔〕", "（）", "「」", "『』", "【】", "{}", "<>", "《》", "\"\"", "\'\'", "””"].contains(candidate.text) {
            return [.moveCursor(-1)]
        }
        if ["{{}}"].contains(candidate.text) {
            return [.moveCursor(-2)]
        }
        return []
    }

    /// 2つの連続する`Candidate`をマージする
    public func mergeCandidates(_ left: Candidate, _ right: Candidate) -> Candidate {
        converter.mergeCandidates(left, right)
    }

    /// 外部から呼ばれる変換候補を要求する関数。
    /// - Parameters:
    ///   - inputData: 変換対象のInputData。
    ///   - options: リクエストにかかるパラメータ。
    /// - Returns: `ConversionResult`
    public func requestCandidates(_ inputData: ComposingText, options: ConvertRequestOptions) -> ConversionResult {
        debug("requestCandidates 入力は", inputData)
        // 変換対象が無の場合
        if inputData.convertTarget.isEmpty {
            return ConversionResult(mainResults: [], predictionResults: [], englishPredictionResults: [], firstClauseResults: [])
        }
        // [Hazkey Community Patch]
        // 計測有効時のみ変換要求の深さを追い、L3の項目を深さ1でのみ記録する
        let perf = ZenzInferencePerf.shared
        let perfEnabled = perf.enabled
        let measureL3: Bool
        if perfEnabled {
            self.perfRequestDepth += 1
            measureL3 = self.perfRequestDepth == 1
        } else {
            measureL3 = false
        }
        defer {
            if perfEnabled {
                self.perfRequestDepth -= 1
            }
        }
        if options.shouldResetMemory {
            self.resetMemory()
            if let directory = options.zenzaiMode.correctionHistoryDirectory {
                do {
                    try self.forgetNagamochiHistory(directory: directory)
                } catch {
                    NSLog("Could not erase the Nagamochi correction history: %@", error.localizedDescription)
                }
            }
        }
        if measureL3 {
            let dicdataStart = perf.now()
            self.dicdataStoreState.updateIfRequired(options: options)
            let dicdataElapsed = perf.elapsed(since: dicdataStart)
            perf.count { $0.dicdataUpdateNanoseconds &+= dicdataElapsed }
        } else {
            self.dicdataStoreState.updateIfRequired(options: options)
        }
        let needTypoCorrection = self.isClassicTypoCorrectionEnabled(options)
        // [Hazkey Community Patch]
        // Zenzai要求中でカーソル途中の場合は、後処理とセッション状態をカーソルまでの読みで扱う
        let conversionTarget = Kana2Kanji.hazkeyConversionTarget(for: inputData, zenzaiRequested: options.zenzaiMode.enabled)

        guard let result = self.convertToLattice(inputData, N_best: options.N_best, zenzaiMode: options.zenzaiMode,
                                                 needTypoCorrection: needTypoCorrection, useCorrectionHistory: options.learningType.needUsingMemory,
                                                 conversionTarget: conversionTarget) else {
            return ConversionResult(mainResults: [], predictionResults: [], englishPredictionResults: [], firstClauseResults: [])
        }
        return self.processResult(inputData: conversionTarget, result: result, options: options)
    }

    private func isClassicTypoCorrectionEnabled(_ options: ConvertRequestOptions) -> Bool {
        switch options.typoCorrectionMode {
        case .enabled:
            return true
        case .disabled:
            return false
        case .automatic:
            #if os(iOS)
            return true
            #else
            return false
            #endif
        }
    }

    /// 変換確定後の予測変換候補を要求する関数
    public func requestPostCompositionPredictionCandidates(leftSideCandidate: Candidate, options: ConvertRequestOptions) -> [PostCompositionPredictionCandidate] {
        // ゼロヒント予測変換に基づく候補を列挙
        var zeroHintResults = self.getUniquePostCompositionPredictionCandidate(self.converter.getZeroHintPredictionCandidates(preparts: [leftSideCandidate], N_best: 15))
        do {
            // 助詞は最大3つに制限する
            var joshiCount = 0
            zeroHintResults = zeroHintResults.reduce(into: []) { results, candidate in
                switch candidate.type {
                case .additional(data: let data):
                    if CIDData.isJoshi(cid: data.last?.rcid ?? CIDData.EOS.cid) {
                        if joshiCount < 3 {
                            results.append(candidate)
                            joshiCount += 1
                        }
                    } else {
                        results.append(candidate)
                    }
                case .replacement:
                    results.append(candidate)
                }
            }
        }

        // 予測変換に基づく候補を列挙
        let predictionResults = self.converter.getPredictionCandidates(
            prepart: leftSideCandidate,
            N_best: 15,
            dicdataStoreState: self.dicdataStoreState
        )
        // 絵文字を追加
        let replacer = options.textReplacer
        var emojiCandidates: [PostCompositionPredictionCandidate] = []
        for data in leftSideCandidate.data where DicdataStore.includeMMValueCalculation(data) {
            let result = replacer.getSearchResult(query: data.word, target: [.emoji], ignoreNonBaseEmoji: true)
            for emoji in result {
                emojiCandidates.append(PostCompositionPredictionCandidate(text: emoji.text, value: -3, type: .additional(data: [.init(word: emoji.text, ruby: "エモジ", cid: CIDData.記号.cid, mid: MIDData.一般.mid, value: -3)])))
            }
        }
        emojiCandidates = self.getUniquePostCompositionPredictionCandidate(emojiCandidates)

        var results: [PostCompositionPredictionCandidate] = []
        var seenCandidates: Set<String> = []

        results.append(contentsOf: emojiCandidates.suffix(3))
        for c in emojiCandidates.suffix(3) {
            seenCandidates.insert(c.text)
        }
        // 残りの半分。ただしzeroHintResultsが足りない場合は全部で10個になるようにする。
        let predictionsCount = max((10 - results.count) / 2, 10 - results.count - zeroHintResults.count)
        let predictions = self.getUniquePostCompositionPredictionCandidate(predictionResults, seenCandidates: seenCandidates).min(count: predictionsCount, sortedBy: {$0.value > $1.value})
        results.append(contentsOf: predictions)
        for c in predictions {
            seenCandidates.insert(c.text)
        }

        let zeroHints = self.getUniquePostCompositionPredictionCandidate(zeroHintResults, seenCandidates: seenCandidates)
        results.append(contentsOf: zeroHints.min(count: 10 - results.count, sortedBy: {$0.value > $1.value}))
        return results
    }
}
