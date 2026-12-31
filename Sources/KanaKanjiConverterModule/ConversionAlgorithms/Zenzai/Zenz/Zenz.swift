import EfficientNGram
package import Foundation
import SwiftUtils

/// 同一モデルのnative contextをConverter間で共有する。
///
/// CPU推論を直列化することで、複数Converterが同時に18 MiBのKV cacheを保持する
/// ことを避ける。context内のKV再利用は毎回完全なtoken prefixを照合するため、
/// セッションを跨いでも推論結果には影響しない。
///
/// キャッシュキーはモデルのURLとデバイス構成の両方から構成する
///
/// URLのみをキーにすると同じモデルを異なるデバイス構成で要求した際に先に読み込まれた構成のZenzが誤って再利用されてしまう
///
/// アクセスレベルはテスト容易性のためfileprivateからinternalへ緩和している
///
/// (publicではないためモジュール外からは引き続き不可視)
///
/// - Note: [Hazkey Community Patch]
final class SharedZenzCache: @unchecked Sendable {
    static let shared = SharedZenzCache()

    private init() {}

    /// 要求されたモデルURLとデバイス構成に対応するZenzを返す
    ///
    /// キャッシュにあれば再利用し、なければ新規構築して保持する
    ///
    /// 再帰型モデル (Nagamochi) は会話ごとの状態を持つため共有しない
    ///
    /// 再帰型と分かった時点で既存のエントリを捨ててから返し、zenzのモデルとコンテキストを同時に保持しない
    ///
    /// - Parameters:
    ///   - resourceURL: モデルファイルの位置
    ///   - deviceConfig: GGMLバックエンドデバイスの構成
    ///   - backend: 要求されたバックエンドの種別 (省略時はzenz)
    /// - Returns: 要求に対応するZenz
    /// - Throws: モデルやコンテキストの読み込みに失敗した場合
    func zenz(resourceURL: URL, deviceConfig: ZenzaiDeviceConfig, backend: ZenzaiBackend = .zenz) throws -> Zenz {
        try self.lock.withLock {
            let key = Self.cacheKey(resourceURL: resourceURL, deviceConfig: deviceConfig)
            if !backend.isRecurrent, let cached = self.cache.value(forKey: key) {
                return cached
            }
            // [Hazkey Community Patch]
            // 再帰型モデルを共有キャッシュから外す (上流はバックエンドの指定のみで判定する)
            if backend.isRecurrent {
                self.cache.removeAll()
            }
            let zenz = try Zenz(resourceURL: resourceURL, deviceConfig: deviceConfig, backend: backend)
            if zenz.isRecurrent || backend.isRecurrent {
                self.cache.removeAll()
                return zenz
            }
            self.cache.set(zenz, forKey: key)
            return zenz
        }
    }

    /// モデルURLとデバイス構成からキャッシュキーを作成する
    ///
    /// 同じモデルでもデバイス構成が違えば別のZenzを保持するために両方をキーに含める
    ///
    /// - Parameters:
    ///   - resourceURL: モデルファイルの位置
    ///   - deviceConfig: GGMLバックエンドデバイスの構成
    /// - Returns: URLとデバイス名とGPU層数を連結したキー
    static func cacheKey(resourceURL: URL, deviceConfig: ZenzaiDeviceConfig) -> String {
        "\(resourceURL.absoluteString)#\(deviceConfig.deviceName ?? "")#\(deviceConfig.gpuLayers)"
    }

    // [Hazkey Community Patch]
    /// 保持中のZenzを手放す
    func removeAll() {
        self.lock.withLock { self.cache.removeAll() }
    }

    // [Hazkey Community Patch]
    // 最後に成功したZenzのみを1件保持する
    private var cache = ZenzSingleEntryCache<Zenz>()
    private let lock = NSLock()
}

package final class Zenz {
    package var resourceURL: URL
    /// このZenzを構築した時のGGMLバックエンドデバイス構成
    ///
    /// 同一URLでも異なる構成の要求には再利用してはならない
    ///
    /// - Note: 再利用可否の判定はZenz.canReuseが行う
    ///
    /// - Note: [Hazkey Community Patch]
    package let deviceConfig: ZenzaiDeviceConfig
    /// 要求されたバックエンドの種別
    ///
    /// Linuxでは推論経路をこの値ではなく、読み込んだモデルが再帰型かどうかで決める
    ///
    /// - Note: [Hazkey Community Patch]
    let backend: ZenzaiBackend
    private var zenzContext: ZenzContext?
    private let inferenceLock = NSLock()

    /// 要求されたモデルURLとデバイス構成に対応する共有Zenzを返す
    ///
    /// 再帰型モデル (Nagamochi) は共有キャッシュへ登録しない (SharedZenzCache.zenz参照)
    ///
    /// - Parameters:
    ///   - resourceURL: モデルファイルの位置
    ///   - deviceConfig: GGMLバックエンドデバイスの構成 (省略時はCPU構成)
    ///   - backend: 要求されたバックエンドの種別 (省略時はzenz)
    /// - Returns: 要求に対応する共有Zenz
    /// - Throws: モデルやコンテキストの読み込みに失敗した場合
    ///
    /// - Note: [Hazkey Community Patch]
    package static func shared(
        resourceURL: URL,
        deviceConfig: ZenzaiDeviceConfig = ZenzaiDeviceConfig(),
        backend: ZenzaiBackend = .zenz
    ) throws -> Zenz {
        try SharedZenzCache.shared.zenz(resourceURL: resourceURL, deviceConfig: deviceConfig, backend: backend)
    }

    /// キャッシュ済みのZenzを要求に対して再利用してよいか判定する
    ///
    /// KanaKanjiConverter.getModelのキャッシュ判定から抽出した純粋な述語であり、実llama.cppコンテキストを構築せずにデバイス構成分離をテストできる
    ///
    /// - Parameters:
    ///   - cachedURL: キャッシュ済みモデルのURL
    ///   - cachedDeviceConfig: キャッシュ済みモデルのデバイス構成
    ///   - requestedURL: 要求されたモデルのURL
    ///   - requestedDeviceConfig: 要求されたデバイス構成
    ///   - cachedBackend: キャッシュ済みモデルのバックエンド種別 (省略時はzenz)
    ///   - requestedBackend: 要求されたバックエンド種別 (省略時はzenz)
    /// - Returns: URLとデバイス構成とバックエンド種別が全て一致すればtrue
    ///
    /// - Note: [Hazkey Community Patch]
    package static func canReuse(
        cachedURL: URL,
        cachedDeviceConfig: ZenzaiDeviceConfig,
        requestedURL: URL,
        requestedDeviceConfig: ZenzaiDeviceConfig,
        cachedBackend: ZenzaiBackend = .zenz,
        requestedBackend: ZenzaiBackend = .zenz
    ) -> Bool {
        cachedURL == requestedURL && cachedDeviceConfig == requestedDeviceConfig && cachedBackend == requestedBackend
    }

    /// 指定されたモデルとデバイス構成でZenzを構築する
    ///
    /// - Parameters:
    ///   - resourceURL: モデルファイルの位置
    ///   - deviceConfig: GGMLバックエンドデバイスの構成 (省略時はCPU構成)
    ///   - backend: 要求されたバックエンドの種別 (省略時はzenz)
    /// - Throws: モデルやコンテキストの読み込みに失敗した場合
    ///
    /// - Note: [Hazkey Community Patch]
    init(resourceURL: URL, deviceConfig: ZenzaiDeviceConfig = ZenzaiDeviceConfig(), backend: ZenzaiBackend = .zenz) throws {
        self.resourceURL = resourceURL
        self.deviceConfig = deviceConfig
        self.backend = backend
        // macOS 13〜15 の path(percentEncoded:) は相対 URL を baseURL に対して解決しない。
        let absoluteURL = resourceURL.absoluteURL
        do {
            #if canImport(Darwin)
            if #available(iOS 16, macOS 13, *) {
                self.zenzContext = try ZenzContext.createContext(path: absoluteURL.path(percentEncoded: false), deviceConfig: deviceConfig)
            } else {
                // this is not percent-encoded
                self.zenzContext = try ZenzContext.createContext(path: absoluteURL.path, deviceConfig: deviceConfig)
            }
            #else
            // this is not percent-encoded
            self.zenzContext = try ZenzContext.createContext(path: absoluteURL.path, deviceConfig: deviceConfig)
            #endif
            debug("Loaded model \(resourceURL.lastPathComponent)")
        } catch {
            throw error
        }
    }

    /// 読み込み中のモデルがjinen (Qwen3) 系かどうか
    ///
    /// Kana2Kanji.all_zenzaiが辞書表記との制約比較をNFKC正規化で行うために参照する
    ///
    /// - Note: [Hazkey Community Patch]
    package var isJinenModel: Bool {
        self.zenzContext?.isJinenModel ?? false
    }

    /// 読み込み中のモデルが再帰型 (RWKV-7等のNagamochi) かどうか
    ///
    /// 再帰型モデルは共有キャッシュへ登録しない (SharedZenzCache.zenz参照)
    ///
    /// - Note: [Hazkey Community Patch]
    package var isRecurrent: Bool {
        self.zenzContext?.isRecurrent ?? false
    }

    // [Hazkey Community Patch]
    // Nagamochiの訂正履歴 (推論と同じロックで直列化する)

    /// 読み込んだモデルのファイルの同一性
    var modelFileIdentity: NagamochiHistoryDisk.FileIdentity? {
        self.zenzContext?.modelFileIdentity
    }

    /// 訂正を最新の訂正履歴へ追記する
    func recordHistory(
        _ records: [KanaKanjiConverter.ZenzaiHistoryRecord],
        checkpointContext: KanaKanjiConverter.ZenzaiCheckpointContext?
    ) throws -> Bool {
        try self.inferenceLock.withLock {
            try self.zenzContext?.appendHistory(records, checkpointContext: checkpointContext) ?? false
        }
    }

    /// 保存した一覧と索引から、積み直す訂正の一覧を返す
    func pendingCorrections(in listed: ZenzCorrectionCheckpoints.Index?) -> ZenzCorrectionCheckpoints.Index? {
        self.inferenceLock.withLock {
            self.zenzContext?.pendingCorrections(in: listed)
        }
    }

    /// 語の削除で残した訂正を積み直す
    func replayCorrection(_ entry: ZenzCorrectionCheckpoints.Entry) throws -> Bool {
        try self.inferenceLock.withLock {
            try self.zenzContext?.replayCorrection(entry) ?? false
        }
    }

    /// 指定の場所のチェックポイントの索引を開く
    func configureCorrectionCheckpoints(directoryURL: URL, compressesStates: Bool) throws -> Bool {
        try self.inferenceLock.withLock {
            try self.zenzContext?.configureCorrectionCheckpoints(
                directoryURL: directoryURL, compressesStates: compressesStates
            ) ?? false
        }
    }

    func flushCorrectionCheckpoints(includeNewScopes: Bool) throws {
        try self.inferenceLock.withLock {
            try self.zenzContext?.flushCorrectionCheckpoints(includeNewScopes: includeNewScopes)
        }
    }

    func checkpointTerms() -> Set<ZenzaiCheckpointTerm> {
        self.inferenceLock.withLock {
            self.zenzContext?.checkpointTerms ?? []
        }
    }

    /// 訂正履歴を使用しない評価へ切り替える (学習を使用しない要求と、再帰型でないモデル)
    func selectNoHistory() -> ZenzHistorySelection {
        self.inferenceLock.withLock {
            self.zenzContext?.selectNoHistory() ?? .init()
        }
    }

    func selectHistoryCheckpoint(
        reading: String,
        context: KanaKanjiConverter.ZenzaiCheckpointContext?,
        learnedTerms: Set<ZenzaiCheckpointTerm>,
        userDictionaryTerms: [ZenzaiCheckpointTerm],
        learnedCorrectionTerms: [ZenzaiCheckpointTerm]
    ) -> ZenzHistorySelection {
        self.inferenceLock.withLock {
            self.zenzContext?.selectHistoryCheckpoint(
                reading: reading,
                context: context,
                learnedTerms: learnedTerms,
                userDictionaryTerms: userDictionaryTerms,
                learnedCorrectionTerms: learnedCorrectionTerms
            ) ?? .init()
        }
    }

    func snapshotCorrectionHistory() -> Data? {
        self.inferenceLock.withLock {
            self.zenzContext?.snapshotCorrectionHistory()
        }
    }

    func restoreCorrectionHistory(_ data: Data) -> Bool {
        self.inferenceLock.withLock {
            self.zenzContext?.restoreCorrectionHistory(data) ?? false
        }
    }

    /// メモリ上の訂正履歴と索引を捨てる (ファイルは変更しない)
    func discardCorrectionHistory() {
        self.inferenceLock.withLock {
            self.zenzContext?.discardCorrectionHistory()
        }
    }

    /// 状態を消せずに最新の訂正履歴を失ったか
    var lostCorrectionHistory: Bool {
        self.inferenceLock.withLock {
            self.zenzContext?.lostCorrectionHistory ?? false
        }
    }

    /// lostCorrectionHistoryを返してfalseへ戻す
    func consumeLostCorrectionHistory() -> Bool {
        self.inferenceLock.withLock {
            self.zenzContext?.consumeLostCorrectionHistory() ?? false
        }
    }

    // [Hazkey Community Patch]
    /// 左文脈の後に続く読みとして、firstがsecondより自然な度合いを返す (採点できない場合はnil)
    ///
    /// 再帰型は採点用のシーケンスを持たず、jinenは読みの採点の傾向がzenzと異なるため対象にしない
    func readingPreference(of first: String, over second: String, leftSideContext: String) -> Float? {
        self.inferenceLock.withLock {
            guard let context = self.zenzContext, !context.isRecurrent, !context.isJinenModel else { return nil }
            return context.readingPreference(of: first, over: second, leftSideContext: leftSideContext)
        }
    }

    // [Hazkey Community Patch]
    // Nagamochiの読みの状態の先読み (推論と同じロックで直列化する)

    var hasReadingReservation: Bool {
        self.inferenceLock.withLock {
            self.zenzContext?.hasReadingReservation ?? false
        }
    }

    /// 予約した先読みを実行するか破棄する
    func prepareReadingState(isCurrent: (UInt64) -> Bool) {
        self.inferenceLock.withLock {
            self.zenzContext?.prepareReadingState(isCurrent: isCurrent)
        }
    }

    func cancelReadingReservation(composition: UInt64) {
        self.inferenceLock.withLock {
            self.zenzContext?.cancelReadingReservation(composition: composition)
        }
    }

    func releaseReadingStates(composition: UInt64) {
        self.inferenceLock.withLock {
            self.zenzContext?.releaseReadingStates(composition: composition)
        }
    }

    package func endSession() {
        // contextはモデル単位で共有される。各呼び出し時にtoken prefixを照合して
        // 不一致範囲を除去するため、Converter単位のnative context再生成は不要。
    }

    func candidateEvaluate(
        convertTarget: String,
        convertTargetCursorPosition: Int? = nil,
        candidates: [Candidate],
        requestRichCandidates: Bool,
        prefixConstraint: Kana2Kanji.PrefixConstraint,
        personalizationMode: (mode: ConvertRequestOptions.ZenzaiMode.PersonalizationMode, base: EfficientNGram, personal: EfficientNGram)?,
        versionDependentConfig: ConvertRequestOptions.ZenzaiVersionDependentMode,
        memoizationCache: ZenzaiMemoizationCache,
        wordProtection: Kana2Kanji.ZenzaiWordProtection = Kana2Kanji.ZenzaiWordProtection(),
        readingComposition: UInt64? = nil,
        previousEvaluationPrompt: inout String?
    ) -> CandidateEvaluationResult {
        self.inferenceLock.withLock {
            guard let zenzContext else {
                return .error
            }
            for candidate in candidates {
                // [Hazkey Community Patch]
                // 利用者の組成の評価でのみ読みの状態を使用する
                return zenzContext.withReadingStates(composition: readingComposition) {
                    ZenzCandidateEvaluator.evaluate(
                        context: zenzContext,
                        input: convertTarget.toKatakana(),
                        inputCursorPosition: convertTargetCursorPosition,
                        candidate: candidate,
                        requestRichCandidates: requestRichCandidates,
                        prefixConstraint: prefixConstraint,
                        personalizationMode: personalizationMode,
                        versionDependentConfig: versionDependentConfig,
                        memoizationCache: memoizationCache,
                        wordProtection: wordProtection,
                        previousEvaluationPrompt: &previousEvaluationPrompt
                    )
                }
            }
            return .error
        }
    }

    func predictNextInputText(
        leftSideContext: String,
        composingText: String,
        count: Int,
        minLength: Int = 1,
        maxEntropy: Float?,
        versionDependentConfig: ConvertRequestOptions.ZenzaiVersionDependentMode,
        possibleNexts: [String] = []
    ) -> String {
        self.inferenceLock.withLock {
            guard let zenzContext else {
                return ""
            }
            return ZenzInputTextGenerator.generate(
                context: zenzContext,
                leftSideContext: leftSideContext,
                composingText: composingText,
                count: count,
                minLength: minLength,
                maxEntropy: maxEntropy,
                versionDependentConfig: versionDependentConfig,
                possibleNexts: possibleNexts
            )
        }
    }

    package func pureGreedyDecoding(pureInput: String, maxCount: Int = .max) -> String {
        self.inferenceLock.withLock {
            guard let zenzContext else {
                return ""
            }
            // [Hazkey Community Patch]
            // 候補評価の土台を変えずに、訂正履歴なしで生成する
            return zenzContext.withoutHistory {
                ZenzPureGreedyDecoder.decode(
                    context: zenzContext,
                    leftSideContext: pureInput,
                    maxCount: maxCount
                )
            }
        }
    }

    func generateTypoCandidates(
        leftSideContext: String,
        composingText: ComposingText,
        inputStyle: InputStyle,
        experimentalConfig: ExperimentalTypoCorrectionConfig,
        cache: ZenzaiTypoGenerationCache
    ) -> [ZenzaiTypoCandidate] {
        self.inferenceLock.withLock {
            guard let zenzContext else {
                return []
            }
            // [Hazkey Community Patch]
            // 候補評価の土台を変えずに、訂正履歴なしで生成する
            return zenzContext.withoutHistory {
                ZenzaiTypoCandidateGenerator.generate(
                    context: zenzContext,
                    leftSideContext: leftSideContext,
                    composingText: composingText,
                    inputStyle: inputStyle,
                    experimentalConfig: experimentalConfig,
                    cache: cache
                )
            }
        }
    }
}
