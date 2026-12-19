import EfficientNGram
package import Foundation
import SwiftUtils

/// 同一モデルのnative contextをConverter間で共有する。
///
/// CPU推論を直列化することで、複数Converterが同時に18 MiBのKV cacheを保持する
/// ことを避ける。context内のKV再利用は毎回完全なtoken prefixを照合するため、
/// セッションを跨いでも推論結果には影響しない。
///
/// キャッシュキーはresourceURLとdeviceConfigの両方から構成する
///
/// URLだけをキーにすると同じモデルを異なるデバイス構成で要求した際に先に読み込まれた構成のZenzが誤って再利用されてしまう
///
/// アクセスレベルはテスト容易性のためfileprivateからinternalへ緩和している
///
/// (publicではないためモジュール外からは引き続き不可視)
final class SharedZenzCache: @unchecked Sendable {
    static let shared = SharedZenzCache()

    private init() {}

    /// 要求されたモデルURLとデバイス構成に対応するZenzを返す
    ///
    /// キャッシュにあれば再利用し、なければ新規構築して保持する
    ///
    /// 再帰型モデル (Nagamochi) は会話ごとの状態を持つため共有しない
    ///
    /// 再帰型と分かった時点で既存のエントリを捨ててから返し、zenzのモデルとコンテキストを同時に保持しないようにする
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
            // [Hazkey Community Patch] 再帰型モデルを共有キャッシュから外す (上流はbackendの指定だけで判定する)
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

    /// モデルURLとデバイス構成からキャッシュキーを作る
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

    // [Hazkey Community Patch] 最後に成功したZenzだけを1件保持する
    private var cache = ZenzSingleEntryCache<Zenz>()
    private let lock = NSLock()
}

package final class Zenz {
    package var resourceURL: URL
    /// このZenzを構築したときのGGMLバックエンドデバイス構成
    ///
    /// 同一URLでも異なる構成の要求には再利用してはならない
    ///
    /// - Note: 再利用可否の判定はZenz.canReuseが行う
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

    /// 読み込み中のモデルが再帰型 (RWKV-7などのNagamochi) かどうか
    ///
    /// 再帰型モデルは共有キャッシュへ登録しない (SharedZenzCache.zenz参照)
    ///
    /// - Note: [Hazkey Community Patch]
    package var isRecurrent: Bool {
        self.zenzContext?.isRecurrent ?? false
    }

    func makeCorrectionCheckpoint(
        term: NagamochiCorrectionTerm,
        previous: NagamochiCorrectionHistory.Entry?,
        store: NagamochiCorrectionHistory
    ) -> (state: Data, position: Int)? {
        self.inferenceLock.withLock {
            self.zenzContext?.makeCorrectionCheckpoint(term: term, previous: previous, store: store)
        }
    }

    func selectCorrectionCheckpoint(
        _ entry: NagamochiCorrectionHistory.Entry?, store: NagamochiCorrectionHistory? = nil
    ) -> UUID? {
        self.inferenceLock.withLock {
            self.zenzContext?.selectCorrectionCheckpoint(entry, store: store)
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
        previousEvaluationPrompt: inout String?,
        argmaxCollector: HazkeyArgmaxCollector? = nil
    ) -> CandidateEvaluationResult {
        self.inferenceLock.withLock {
            guard let zenzContext else {
                return .error
            }
            for candidate in candidates {
                return ZenzCandidateEvaluator.evaluate(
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
                    previousEvaluationPrompt: &previousEvaluationPrompt,
                    argmaxCollector: argmaxCollector
                )
            }
            return .error
        }
    }

    /// 候補評価と同じプロンプトで自由生成し、EOSで止まったときだけ文字列を返す
    ///
    /// - Parameters:
    ///   - convertTarget: 変換する読み
    ///   - convertTargetCursorPosition: 変換する位置 (省略時は全体)
    ///   - versionDependentConfig: モデルのバージョン別の条件
    ///   - proof: 候補評価で得たHazkeyArgmaxProof (プロンプトが一致しないときは使わず、draftTextを下書きにする)
    ///   - draftText: 下書きに使う候補の表記
    /// - Returns: 自由生成の結果
    /// - Note: [Hazkey Community Patch]
    func hazkeyFreeGenerate(
        convertTarget: String,
        convertTargetCursorPosition: Int? = nil,
        versionDependentConfig: ConvertRequestOptions.ZenzaiVersionDependentMode,
        proof: HazkeyArgmaxProof?,
        draftText: String
    ) -> HazkeyFreeGenerationResult {
        self.inferenceLock.withLock {
            guard let zenzContext else {
                return .skipped(.contextCreationFailed)
            }
            guard self.isJinenModel else {
                return .skipped(.unsupportedModel)
            }
            guard ZenzInferencePerf.shared.deadlineNanoseconds == nil else {
                return .skipped(.deadlineConfigured)
            }
            guard !ZenzInferencePerf.shared.deadlineExpired() else {
                return .skipped(.deadlineExpired)
            }
            let effectiveConfig = ZenzCandidateEvaluator.jinenEvaluationMode(versionDependentConfig)
            let prompt = ZenzPromptBuilder.candidateEvaluationPrompt(
                input: convertTarget.toKatakana(),
                inputCursorPosition: convertTargetCursorPosition,
                userDictionaryPrompt: "",
                versionDependentConfig: effectiveConfig,
                alwaysEmitContextTag: true
            )
            let promptTokens = zenzContext.encodeEvaluationPrompt(
                prompt,
                memoizationCache: ZenzaiMemoizationCache()
            )
            let matchingProof = proof.flatMap {
                (candidate: HazkeyArgmaxProof) -> HazkeyArgmaxProof? in
                candidate.promptTokens == promptTokens ? candidate : nil
            }
            let draftTokens = matchingProof == nil
                ? zenzContext.encode(draftText, addBOS: false, addEOS: false)
                : []
            let result = zenzContext.hazkeyFreeGenerate(
                promptTokens: promptTokens,
                proof: matchingProof,
                draftTokens: draftTokens,
                maxNewTokens: convertTarget.count + 8
            )
            return result
        }
    }

    /// 自由生成専用コンテキストを先に作り、短い読みのプロンプトを1回decodeしておく
    ///
    /// - Parameter versionDependentConfig: モデルのバージョン別の条件
    /// - Returns: decodeできたときはtrue
    /// - Note: [Hazkey Community Patch]
    func hazkeyWarmUpFreeGeneration(
        versionDependentConfig: ConvertRequestOptions.ZenzaiVersionDependentMode
    ) -> Bool {
        self.inferenceLock.withLock {
            guard let zenzContext,
                  self.isJinenModel,
                  ZenzInferencePerf.shared.deadlineNanoseconds == nil else {
                return false
            }
            let prompt = ZenzPromptBuilder.candidateEvaluationPrompt(
                input: "ア",
                userDictionaryPrompt: "",
                versionDependentConfig: ZenzCandidateEvaluator.jinenEvaluationMode(versionDependentConfig),
                alwaysEmitContextTag: true
            )
            let promptTokens = zenzContext.encodeEvaluationPrompt(
                prompt,
                memoizationCache: ZenzaiMemoizationCache()
            )
            return zenzContext.hazkeyWarmUpFreeGeneration(promptTokens: promptTokens)
        }
    }

    /// 自由生成専用コンテキストを解放する
    ///
    /// - Returns: 解放したときはtrue
    /// - Note: [Hazkey Community Patch]
    func hazkeyReleaseFreeGenerationContext() -> Bool {
        self.inferenceLock.withLock {
            self.zenzContext?.hazkeyReleaseFreeGenerationContext() ?? false
        }
    }

    /// 自由生成専用コンテキストを持っているか
    ///
    /// - Note: [Hazkey Community Patch]
    var hazkeyHasFreeGenerationContext: Bool {
        self.inferenceLock.withLock {
            self.zenzContext?.hasFreeGenerationContext ?? false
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
            _ = zenzContext.selectCorrectionCheckpoint(nil, store: nil)
            return ZenzPureGreedyDecoder.decode(
                context: zenzContext,
                leftSideContext: pureInput,
                maxCount: maxCount
            )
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
            _ = zenzContext.selectCorrectionCheckpoint(nil, store: nil)
            return ZenzaiTypoCandidateGenerator.generate(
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
