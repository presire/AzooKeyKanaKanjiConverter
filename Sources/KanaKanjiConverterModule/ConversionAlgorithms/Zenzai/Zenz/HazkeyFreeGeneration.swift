import Foundation

// [Hazkey Community Patch]
// Jinenの自由生成で使う型と、llama.cpp不要で検証する純粋関数

/// 候補評価で確認できた、最も確率の高いトークンの連なり (証明)
///
/// 候補の各トークンがモデルの選択と一致するかを示す
///
/// - Note: [Hazkey Community Patch]
struct HazkeyArgmaxProof: Sendable, Equatable {
    /// 評価プロンプトのトークンID列
    var promptTokens: [NeuralToken]
    /// 区切り直し後の候補トークンID列
    var candidateTokens: [NeuralToken]
    /// 最も確率の高いトークン列 (EOSは含めない)
    var chainTokens: [NeuralToken]
    /// 候補の全トークンがchainTokensと一致したか (EOSは未確認)
    var coversCandidate: Bool
    /// chainTokensの次の位置で最大がEOSか
    var endsWithEOS: Bool
}

/// 1回の評価中に最大トークンの連なりを組み立てる
///
/// - Note: [Hazkey Community Patch]
struct HazkeyArgmaxChain: Sendable, Equatable {
    /// 組み立てたトークン列 (EOSは含めない)
    private(set) var chainTokens: [NeuralToken]
    /// 記録を止めたか
    private(set) var isStopped = false
    /// 停止位置の最大がEOSか
    private(set) var endsWithEOS = false

    /// 引き継いだ列から記録を始める
    ///
    /// - Parameter inherited: 前の証明から引き継ぐ列
    init(inherited: [NeuralToken] = []) {
        self.chainTokens = inherited
    }

    /// 1位置分の走査結果を記録する
    ///
    /// 最大がEOSなら停止し、それ以外は採用トークンと一致したときだけ続行する
    ///
    /// - Parameters:
    ///   - adoptedToken: 採用したトークン (区切り直し後、終了時はnil)
    ///   - argmaxToken: 最大トークン (同点は小さいID)
    ///   - eosToken: EOSのトークンID
    mutating func record(adoptedToken: NeuralToken?, argmaxToken: NeuralToken, eosToken: NeuralToken) {
        guard !self.isStopped else {
            return
        }
        if argmaxToken == eosToken {
            self.endsWithEOS = true
            self.isStopped = true
            return
        }
        self.chainTokens.append(argmaxToken)
        if adoptedToken != argmaxToken {
            self.isStopped = true
        }
    }

    /// 現在の記録から証明を作る
    ///
    /// - Parameters:
    ///   - promptTokens: 評価プロンプトのトークンID列
    ///   - candidateTokens: 評価後の候補トークンID列
    /// - Returns: 作成した証明
    func proof(promptTokens: [NeuralToken], candidateTokens: [NeuralToken]) -> HazkeyArgmaxProof {
        HazkeyArgmaxProof(
            promptTokens: promptTokens,
            candidateTokens: candidateTokens,
            chainTokens: self.chainTokens,
            coversCandidate: !self.isStopped && self.chainTokens == candidateTokens,
            endsWithEOS: self.endsWithEOS
        )
    }
}

/// 証明の引き継ぎと統合の規則
///
/// - Note: [Hazkey Community Patch]
enum HazkeyArgmaxProofRules {
    /// 評価の先頭を省いたときに引き継ぐトークン列を返す
    ///
    /// 同じプロンプトで前のchainTokensの先頭と一致するときだけ引き継ぐ (candidateTokensは非最大を含み得るため比べない)
    ///
    /// - Parameters:
    ///   - previous: 直前の評価の証明
    ///   - promptTokens: 今回のプロンプト
    ///   - skippedTokens: 省いた先頭のトークン列
    /// - Returns: 引き継ぐトークン列 (不可ならnil)
    static func inheritedPrefix(
        previous: HazkeyArgmaxProof?,
        promptTokens: [NeuralToken],
        skippedTokens: [NeuralToken]
    ) -> [NeuralToken]? {
        guard let previous, previous.promptTokens == promptTokens,
              previous.chainTokens.count >= skippedTokens.count,
              previous.chainTokens.starts(with: skippedTokens) else {
            return nil
        }
        return skippedTokens
    }

    /// 2つの証明を矛盾しないときだけ統合する
    ///
    /// - Parameters:
    ///   - lhs: 1つ目の証明
    ///   - rhs: 2つ目の証明
    /// - Returns: 統合した証明 (非互換ならnil)
    static func merged(_ lhs: HazkeyArgmaxProof, _ rhs: HazkeyArgmaxProof) -> HazkeyArgmaxProof? {
        guard lhs.promptTokens == rhs.promptTokens else {
            return nil
        }
        if lhs.chainTokens.count == rhs.chainTokens.count {
            guard lhs.chainTokens == rhs.chainTokens else {
                return nil
            }
            return rhs.endsWithEOS ? rhs : lhs
        }
        let (shorter, longer) = lhs.chainTokens.count < rhs.chainTokens.count ? (lhs, rhs) : (rhs, lhs)
        guard !shorter.endsWithEOS, longer.chainTokens.starts(with: shorter.chainTokens) else {
            return nil
        }
        return longer
    }
}

/// 1回の要求で評価ごとの証明を集めて統合する
///
/// - Note: [Hazkey Community Patch]
final class HazkeyArgmaxCollector {
    private enum MergedState {
        case none
        case chain(HazkeyArgmaxProof)
        case noProof
    }

    /// 直前の証明 (未作成ならnil)
    private(set) var lastProof: HazkeyArgmaxProof?
    /// NaNまたは無限大のロジットを検出したか
    private(set) var isNonFinite = false
    /// 記録した評価回数
    private(set) var evaluationCount = 0
    private var merged: MergedState = .none

    /// 互換でない証明の組が出たか
    var isNoProof: Bool {
        if case .noProof = self.merged {
            return true
        }
        return false
    }

    /// 統合した証明 (未作成または非互換ならnil)
    var mergedProof: HazkeyArgmaxProof? {
        if case .chain(let proof) = self.merged {
            return proof
        }
        return nil
    }

    /// 1回の評価の証明を記録する
    ///
    /// 証明が無い評価はnilを渡し、一度非互換になると以降は証明なしのままにする
    ///
    /// - Parameter proof: 記録する証明
    func record(_ proof: HazkeyArgmaxProof?) {
        self.evaluationCount += 1
        self.lastProof = proof
        guard let proof else {
            return
        }
        switch self.merged {
        case .none:
            self.merged = .chain(proof)
        case .chain(let current):
            self.merged = HazkeyArgmaxProofRules.merged(current, proof).map { .chain($0) } ?? .noProof
        case .noProof:
            break
        }
    }

    /// 非有限ロジットの検出を記録する
    func markNonFinite() {
        self.isNonFinite = true
    }
}

/// 最も確率の高いトークンを走査する
///
/// - Note: [Hazkey Community Patch]
enum HazkeyArgmaxScan {
    /// 最大トークンと全値の有限性を返す (同点は小さいID)
    ///
    /// - Parameters:
    ///   - logits: 走査する行の先頭
    ///   - count: 語彙数
    /// - Returns: 最大トークンと有限性
    static func scan(_ logits: UnsafePointer<Float>, count: Int) -> (token: NeuralToken, isFinite: Bool) {
        var maximumToken = 0
        var maximumLogit = logits[0]
        var isFinite = maximumLogit.isFinite
        for index in 1 ..< count {
            let logit = logits[index]
            isFinite = isFinite && logit.isFinite
            if logit > maximumLogit {
                maximumToken = index
                maximumLogit = logit
            }
        }
        return (NeuralToken(maximumToken), isFinite)
    }
}

/// Jinenの自由生成の結果
///
/// - Note: [Hazkey Community Patch]
public struct HazkeyFreeGenerationResult: Sendable, Equatable {
    /// 生成を止めた理由
    public enum StopReason: String, Sendable, Equatable {
        /// EOSを観測した (採用)
        case eos
        /// トークン数の上限に達した
        case tokenLimit
        /// 時間予算 (40ms) を超えた
        case timeBudget
        /// 推論期限 (HAZKEY_ZENZAI_DEADLINE_MS) を超えた
        case deadline
        /// logitsに非有限値があった
        case nonFinite
        /// decodeまたはlogitsの取得に失敗した
        case decodeFailed
        /// EOS以外の制御トークンが出た
        case controlToken
    }

    /// 自由生成を呼んだ経路
    public enum Trigger: String, Sendable, Equatable {
        /// 解決済みキャッシュに命中
        case resolvedCache
        /// 制約を満たす候補が見つかった
        case satisfied
        /// 同じ制約で打ち切り
        case sameConstraint
        /// 推論上限に到達
        case inferenceLimit
        /// 制約確定後に候補が尽きた
        case candidatesExhausted
    }

    /// 生成しなかった理由
    public enum SkipReason: String, Sendable, Equatable {
        /// Jinen以外のモデル
        case unsupportedModel
        /// 推論期限が設定されている
        case deadlineConfigured
        /// 推論期限を超えた
        case deadlineExpired
        /// 評価に失敗した
        case evaluationError
        /// 候補がない
        case noCandidates
        /// 未確定入力のため評価を保留
        case pendingInput
        /// 最良候補が最大トークン列と一致 (EOSは未確認)
        case coveredWithoutEOS
        /// 評価で非有限値を検出
        case nonFinite
        /// 専用コンテキストの作成に失敗 (同一モデル・デバイスでは再試行しない)
        case contextCreationFailed
        /// 専用コンテキストの容量を超過
        case capacity
    }

    /// 採用した表記 (EOS停止時のみ)
    public var text: String?
    /// 専用コンテキストでのdecode回数
    public var decodeCount: Int = 0
    /// 生成時間 (ナノ秒)
    public var elapsedNanoseconds: UInt64 = 0
    /// 停止理由 (未実行時はnil)
    public var stopReason: StopReason?
    /// 未実行の理由 (実行時はnil)
    public var skipReason: SkipReason?
    /// 証明の連なりを使ったか (falseはドラフト検証)
    public var usedVerifiedChain = false
    /// 評価で証明を収集したか
    public var collectedProof = false
    /// 呼び出し経路 (未実行時はnil)
    public var trigger: Trigger?
    /// 専用コンテキストの作成を試みたか
    public var attemptedContextCreation = false
    /// 専用コンテキストを作成したか
    public var createdContext = false

    /// 未実行の結果を作る
    ///
    /// - Parameter reason: 未実行の理由
    /// - Returns: 未実行の結果
    public static func skipped(_ reason: SkipReason) -> Self {
        Self(skipReason: reason)
    }
}
