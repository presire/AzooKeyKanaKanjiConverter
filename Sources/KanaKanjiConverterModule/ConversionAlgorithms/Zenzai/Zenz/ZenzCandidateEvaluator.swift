
import Algorithms
import EfficientNGram
import Foundation
import SwiftUtils

enum CandidateEvaluationResult: Sendable, Equatable, Hashable {
    case error
    case pass(score: Float, alternativeConstraints: [AlternativeConstraint])
    case fixRequired(prefixConstraint: [UInt8])
    case wholeResult(String)

    struct AlternativeConstraint: Sendable, Equatable, Hashable {
        var probabilityRatio: Float
        var prefixConstraint: [UInt8]
    }
}

struct ZenzEvaluationCacheKey: Sendable, Equatable, Hashable {
    struct CandidateSegment: Sendable, Equatable, Hashable {
        var word: String
        var ruby: String
        var isLearned: Bool
        // [Hazkey Community Patch]
        // ユーザ辞書の語の範囲のトークンは評価で常に受け入れるため、評価結果はこのフラグに依存する
        // jinenは辞書をプロンプトに入れないので、プロンプトだけではユーザ辞書の語を区別できない
        var isFromUserDictionary: Bool
        // [Hazkey Community Patch]
        // 要求で保護を指定された学習語も評価で常に受け入れるため、評価結果はこのフラグにも依存する
        var isProtectedLearnedWord: Bool

        init(word: String, ruby: String, isLearned: Bool, isFromUserDictionary: Bool = false, isProtectedLearnedWord: Bool = false) {
            self.word = word
            self.ruby = ruby
            self.isLearned = isLearned
            self.isFromUserDictionary = isFromUserDictionary
            self.isProtectedLearnedWord = isProtectedLearnedWord
        }

        init(_ element: DicdataElement) {
            self.init(element, protection: Kana2Kanji.ZenzaiWordProtection())
        }

        init(_ element: DicdataElement, protection: Kana2Kanji.ZenzaiWordProtection) {
            self.init(
                word: element.word,
                ruby: element.ruby,
                isLearned: element.metadata.contains(.isLearned),
                isFromUserDictionary: element.metadata.contains(.isFromUserDictionary),
                isProtectedLearnedWord: protection.protectsLearnedWord(element)
            )
        }
    }

    var prompt: String
    var candidateTextForEvaluation: String
    var originalCandidateText: String
    var prefixConstraint: Kana2Kanji.PrefixConstraint
    var requestRichCandidates: Bool
    var reusesAddressedPrefix: Bool
    var candidateSegments: [CandidateSegment]
}

/// モデル評価結果を少量だけ保持する、スレッドセーフなLRUキャッシュ。
final class ZenzEvaluationCache: @unchecked Sendable {
    private struct Entry {
        var result: CandidateEvaluationResult
        var accessIndex: UInt64
    }

    init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    func value(for key: ZenzEvaluationCacheKey) -> CandidateEvaluationResult? {
        self.lock.withLock {
            guard var entry = self.entries[key] else {
                return nil
            }
            self.accessIndex &+= 1
            entry.accessIndex = self.accessIndex
            self.entries[key] = entry
            return entry.result
        }
    }

    func insert(_ result: CandidateEvaluationResult, for key: ZenzEvaluationCacheKey) {
        self.lock.withLock {
            self.accessIndex &+= 1
            if self.entries[key] == nil, self.entries.count >= self.capacity,
               let leastRecentlyUsedKey = self.entries.min(by: {
                   $0.value.accessIndex < $1.value.accessIndex
               })?.key {
                self.entries[leastRecentlyUsedKey] = nil
            }
            self.entries[key] = Entry(result: result, accessIndex: self.accessIndex)
        }
    }

    private let capacity: Int
    private var entries: [ZenzEvaluationCacheKey: Entry] = [:]
    private var accessIndex: UInt64 = 0
    private let lock = NSLock()
}

struct ZenzCandidateEvaluator {
    static func evaluate(
        context: ZenzContext,
        input: String,
        inputCursorPosition: Int? = nil,
        candidate: Candidate,
        requestRichCandidates: Bool,
        prefixConstraint: Kana2Kanji.PrefixConstraint,
        personalizationMode: (mode: ConvertRequestOptions.ZenzaiMode.PersonalizationMode, base: EfficientNGram, personal: EfficientNGram)?,
        versionDependentConfig: ConvertRequestOptions.ZenzaiVersionDependentMode,
        memoizationCache: ZenzaiMemoizationCache,
        wordProtection: Kana2Kanji.ZenzaiWordProtection = Kana2Kanji.ZenzaiWordProtection(),
        previousEvaluationPrompt: inout String?,
        // [Hazkey Community Patch] 自由生成用の証明収集器 (nilなら無効)
        argmaxCollector: HazkeyArgmaxCollector? = nil
    ) -> CandidateEvaluationResult {
        // 固定された部分は、表記を左文脈に移し、読みを入力から除いて、残りだけを評価する。
        // モデルは固定された表記が読みを消費したことを知らないので、残したまま評価すると続きの判断がずれる。
        guard let fixedPrefix = prefixConstraint.fixedPrefix,
              candidate.text.utf8.count >= fixedPrefix.byteCount,
              input.count >= fixedPrefix.rubyCount else {
            return self.evaluateAsIs(
                context: context,
                input: input,
                inputCursorPosition: inputCursorPosition,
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
        let fixed = Array(prefixConstraint.constraint.prefix(fixedPrefix.byteCount))
        var remainingCandidate = candidate
        remainingCandidate.text = String(decoding: candidate.text.utf8.dropFirst(fixedPrefix.byteCount), as: UTF8.self)
        remainingCandidate.data = self.droppingFixedData(candidate.data, byteCount: fixedPrefix.byteCount)
        var remainingConstraint = prefixConstraint
        remainingConstraint.constraint = Array(prefixConstraint.constraint.dropFirst(fixedPrefix.byteCount))
        remainingConstraint.fixedPrefix = nil
        let result = self.evaluateAsIs(
            context: context,
            input: String(input.dropFirst(fixedPrefix.rubyCount)),
            inputCursorPosition: inputCursorPosition.map { $0 - fixedPrefix.rubyCount },
            candidate: remainingCandidate,
            requestRichCandidates: requestRichCandidates,
            prefixConstraint: remainingConstraint,
            personalizationMode: personalizationMode,
            versionDependentConfig: self.appendingLeftSideContext(String(decoding: fixed, as: UTF8.self), to: versionDependentConfig),
            memoizationCache: memoizationCache,
            wordProtection: wordProtection,
            previousEvaluationPrompt: &previousEvaluationPrompt,
            argmaxCollector: argmaxCollector,
            recordsArgmaxProof: false
        )
        return self.prepending(fixed, to: result)
    }

    private static func evaluateAsIs(
        context: ZenzContext,
        input: String,
        inputCursorPosition: Int? = nil,
        candidate: Candidate,
        requestRichCandidates: Bool,
        prefixConstraint: Kana2Kanji.PrefixConstraint,
        personalizationMode: (mode: ConvertRequestOptions.ZenzaiMode.PersonalizationMode, base: EfficientNGram, personal: EfficientNGram)?,
        versionDependentConfig: ConvertRequestOptions.ZenzaiVersionDependentMode,
        memoizationCache: ZenzaiMemoizationCache,
        wordProtection: Kana2Kanji.ZenzaiWordProtection = Kana2Kanji.ZenzaiWordProtection(),
        previousEvaluationPrompt: inout String?,
        // [Hazkey Community Patch] 評価ごとにrecordを必ず1回呼ぶ
        argmaxCollector: HazkeyArgmaxCollector? = nil,
        // プロンプトが異なる評価では証明を作らず有限性だけ確認する
        recordsArgmaxProof: Bool = true
    ) -> CandidateEvaluationResult {
        // [Hazkey Community Patch] 早期return時も含め1回記録する
        var argmaxProofToRecord: HazkeyArgmaxProof?
        defer {
            argmaxCollector?.record(argmaxProofToRecord)
        }
        let checksFiniteness = argmaxCollector != nil
            && !(argmaxCollector?.isNonFinite ?? false)
        let scansArgmax = checksFiniteness && personalizationMode == nil
        let tracksArgmax = scansArgmax && recordsArgmaxProof
        debug("Evaluate", candidate)
        var userDictionaryPrompt = ""
        if !context.isJinenModel {
            // [Hazkey Community Patch]
            // jinen (Qwen3) は「辞書:」条件プロンプト (U+EE03-EE06体系) を学習していないため条件を付与しない
            for item in candidate.data where item.metadata.contains(.isFromUserDictionary) {
                userDictionaryPrompt += "\(item.word)(\(item.ruby.toHiragana()))"
            }
        }
        // [Hazkey Community Patch]
        // jinenではprofile/topic/style/preferenceと右文脈とalignment separatorを落としprofileは左文脈の先頭へ畳み込む
        // zenz v3と同一のタグ構造 (EE02/EE00/EE01) にする
        let effectiveConfig = context.isJinenModel
            ? Self.jinenEvaluationMode(versionDependentConfig)
            : versionDependentConfig
        // [Hazkey Community Patch]
        // jinenでは左文脈が空の場合でもコンテキストタグU+EE02を常時付与する
        let prompt = ZenzPromptBuilder.candidateEvaluationPrompt(
            input: input,
            inputCursorPosition: inputCursorPosition,
            userDictionaryPrompt: userDictionaryPrompt,
            versionDependentConfig: effectiveConfig,
            alwaysEmitContextTag: context.isJinenModel
        )
        let candidateTextForEvaluation = self.candidateTextForEvaluation(
            candidateText: candidate.text,
            input: input,
            inputCursorPosition: inputCursorPosition,
            versionDependentConfig: effectiveConfig
        )
        let normalizedPrompt = context.normalizeForModel(prompt)
        let reusesAddressedPrefix = previousEvaluationPrompt == normalizedPrompt && !requestRichCandidates
        // A cache hit must produce the same subsequent incremental-evaluation state
        // as a model evaluation.
        defer {
            previousEvaluationPrompt = normalizedPrompt
        }
        let cacheKey: ZenzEvaluationCacheKey? = if personalizationMode == nil {
            ZenzEvaluationCacheKey(
                prompt: prompt,
                candidateTextForEvaluation: candidateTextForEvaluation,
                originalCandidateText: candidate.text,
                prefixConstraint: prefixConstraint,
                requestRichCandidates: requestRichCandidates,
                reusesAddressedPrefix: reusesAddressedPrefix,
                candidateSegments: candidate.data.map { ZenzEvaluationCacheKey.CandidateSegment($0, protection: wordProtection) }
            )
        } else {
            nil
        }
        if let cacheKey, let cached = memoizationCache.cachedEvaluation(for: cacheKey) {
            return cached
        }

        let promptTokens = context.encodeEvaluationPrompt(
            prompt,
            memoizationCache: memoizationCache
        )
        // [Hazkey Community Patch]
        // addBOS=falseのJinen経路でトークン化失敗時に空配列が返った場合でもstartOffset=-1の不正添字を防ぐ
        guard !promptTokens.isEmpty else {
            debug("promptTokens is empty")
            return .error
        }
        let candidateTokens = context.encode(candidateTextForEvaluation, addBOS: false, addEOS: false)
        // [Hazkey Community Patch]
        // 評価済み接頭辞の再利用、学習語の加点、ユーザ辞書の語・指定学習語の保護のいずれかが必要なときだけ
        // candidateTokenPiecesを1回だけ生成して共有する
        let needsLearnedPriorities = candidate.data.contains(where: { $0.metadata.contains(.isLearned) })
        let needsUserDictionaryProtection = candidate.data.contains(where: wordProtection.protects)
        var candidateTokenPieces: [[UInt8]] = if reusesAddressedPrefix || needsLearnedPriorities || needsUserDictionaryProtection {
            candidateTokens.map { context.tokenToPiece(token: $0).map { UInt8(bitPattern: $0) } }
        } else {
            []
        }
        let addressedTokenCount = if reusesAddressedPrefix {
            Self.reusableAddressedTokenCount(
                candidateTokenPieces: candidateTokenPieces,
                prefixConstraint: prefixConstraint,
                normalize: context.normalizeForModel
            )
        } else {
            0
        }

        var tokens = promptTokens + candidateTokens
        // [Hazkey Community Patch] 評価中の最大トークン列
        var argmaxChain: HazkeyArgmaxChain?
        if tracksArgmax {
            // 省いた先頭が前のchainTokensと一致する場合だけ引き継ぐ
            if addressedTokenCount > 0 {
                if let inherited = HazkeyArgmaxProofRules.inheritedPrefix(
                    previous: argmaxCollector?.lastProof,
                    promptTokens: promptTokens,
                    skippedTokens: Array(candidateTokens.prefix(addressedTokenCount))
                ) {
                    argmaxChain = HazkeyArgmaxChain(inherited: inherited)
                } else {
                    argmaxChain = nil
                }
            } else {
                argmaxChain = HazkeyArgmaxChain()
            }
        }
        func finish(_ result: CandidateEvaluationResult) -> CandidateEvaluationResult {
            if let argmaxChain, result != .error, !(argmaxCollector?.isNonFinite ?? false) {
                argmaxProofToRecord = argmaxChain.proof(
                    promptTokens: promptTokens,
                    candidateTokens: Array(tokens[promptTokens.count...])
                )
            }
            if let cacheKey, result != .error {
                memoizationCache.cacheEvaluation(result, for: cacheKey)
            }
            return result
        }
        let startOffset = promptTokens.count - 1 + addressedTokenCount
        let n_vocab = Int(context.vocabSize)
        var learnedTokenPriorities: [Float]? = if needsLearnedPriorities {
            Self.learnedTokenPriorities(
                candidateText: candidate.text,
                data: candidate.data,
                candidateTokenPieces: candidateTokenPieces,
                normalize: context.normalizeForModel
            )
        } else {
            nil
        }
        // [Hazkey Community Patch]
        // ユーザ辞書の語の範囲に収まる候補のトークン。位置は実際の candidateTokens の復号結果で決める
        // 要求で指定された学習語も、ユーザ辞書の語と同じく保護する (Kana2Kanji.ZenzaiWordProtection)
        var userDictionaryProtection: UserDictionaryProtection? = if needsUserDictionaryProtection {
            Self.userDictionaryProtection(
                candidateText: candidate.text,
                data: candidate.data,
                candidateTokenPieces: candidateTokenPieces,
                normalize: context.normalizeForModel,
                isProtected: wordProtection.protects
            )
        } else {
            nil
        }

        var score: Float = 0

        struct AlternativeHighProbToken: Comparable {
            static func < (lhs: AlternativeHighProbToken, rhs: AlternativeHighProbToken) -> Bool {
                lhs.probabilityRatioToMaxProb < rhs.probabilityRatioToMaxProb
            }

            var token: NeuralToken
            var constraint: [UInt8]
            var probabilityRatioToMaxProb: Float
        }

        struct TokenAndLogit: Comparable {
            static func < (lhs: TokenAndLogit, rhs: TokenAndLogit) -> Bool {
                lhs.logit < rhs.logit
            }
            var token: NeuralToken
            var logit: Float
        }

        var altTokens = FixedSizeHeap<AlternativeHighProbToken>(size: requestRichCandidates ? 5 : 0)
        // [Hazkey Community Patch]
        // 候補側のトークンだけを復号する
        // jinenのU+EE00〜EE02はCONTROLトークンでllama_token_to_piece(special: false)が空文字列に復号するため、
        // プロンプトを含めて復号しdropFirst(normalizedPrompt)で落とす旧方式は生成の先頭を欠落させた
        // zenzでは復号結果がnormalizedPromptとバイト同一なので結果は変わらない
        // 同じトークンスライスの先例はpersonalization分岐 (tokens[..<i].dropFirst(promptTokens.count)) にある
        // [Hazkey Community Patch] 候補の先頭部分の復号を積み上げ式にする。
        // i は評価ループで単調増加するため、前回までの復号結果に tokens[decodedCandidateEnd ..< i] だけを足す。
        // 呼ばれた時にだけ伸ばすので、非 rich 経路の復号量は従来と変わらず、学習優先で次へ進む経路も自然に含まれる。
        var decodedCandidateBytes: [UInt8] = []
        var decodedCandidateEnd = promptTokens.count
        func appendPieces(of slice: ArraySlice<NeuralToken>, to bytes: inout [UInt8]) {
            for token in slice {
                bytes.append(contentsOf: context.tokenToPiece(token: token).map { UInt8(bitPattern: $0) })
            }
        }
        func decodeCandidatePieces(upTo i: Int) -> [UInt8] {
            guard i >= decodedCandidateEnd else {
                var bytes: [UInt8] = []
                appendPieces(of: tokens[promptTokens.count ..< i], to: &bytes)
                return bytes
            }
            appendPieces(of: tokens[decodedCandidateEnd ..< i], to: &decodedCandidateBytes)
            decodedCandidateEnd = i
            return decodedCandidateBytes
        }

        var vocabScanNanoseconds: UInt64 = 0
        defer {
            if vocabScanNanoseconds > 0 {
                ZenzInferencePerf.shared.count { $0.vocabScanNanoseconds &+= vocabScanNanoseconds }
            }
        }

        // [Hazkey Community Patch]
        // 予測トークンが候補の続きと一致するときは、候補を不合格にせず、予測トークンの区切りに合わせて評価を続ける
        // Jinenのように複数文字のトークンを持つモデルでは、予測「短」と候補「短期」のように、文字は合っていて区切りだけが違うことがある
        // ここで不合格にすると、同じ候補が新しい制約も満たすので、zenzai.swiftの制約ループが打ち切ってしまう
        // 区切り直しは回数だけで制限し、経過時間は見ない (評価結果をキャッシュするため、同じ入力には同じ結果を返す)
        var retokenizationCount = 0
        var retokenizedIndex: Int? = nil
        var normalizedEvaluationBytes: [UInt8]? = nil
        func piece(_ token: NeuralToken) -> [UInt8] {
            context.tokenToPiece(token: token).map { UInt8(bitPattern: $0) }
        }
        func retokenizedTail(at i: Int, maxPiece: [UInt8]) -> [NeuralToken]? {
            let evaluationBytes = normalizedEvaluationBytes ?? Array(context.normalizeForModel(candidateTextForEvaluation).utf8)
            normalizedEvaluationBytes = evaluationBytes
            let decoded = decodeCandidatePieces(upTo: i)
            guard evaluationBytes.starts(with: decoded) else {
                return nil
            }
            guard case .retokenize(let rest) = Self.argmaxPieceAlignment(
                candidateRemainder: Array(evaluationBytes[decoded.count...]),
                candidatePiece: piece(tokens[i]),
                maxPiece: maxPiece
            ) else {
                return nil
            }
            if rest.isEmpty {
                return []
            }
            // 残りは正規化済みなので、encodeRawでそのままトークンに分ける
            // 分けたトークンを戻した文字列が残りと一致しない場合 (先頭に空白が付くなど) は区切り直さない
            let tail = context.encodeRaw(rest, addBOS: false, addEOS: false)
            guard !tail.isEmpty, tail.flatMap(piece) == Array(rest.utf8) else {
                return nil
            }
            // トークンが増えて、評価に渡す数 (末尾の1個を除く) がモデルの上限を超える場合は区切り直さない
            guard i + tail.count <= context.maxEvaluationTokenCount else {
                return nil
            }
            return tail
        }
        func applyRetokenization(at i: Int, maxToken: NeuralToken, tail: [NeuralToken]) {
            tokens = Array(tokens[..<i]) + [maxToken] + tail
            guard needsLearnedPriorities || needsUserDictionaryProtection else {
                return
            }
            candidateTokenPieces = tokens[promptTokens.count...].map(piece)
            if needsLearnedPriorities {
                learnedTokenPriorities = Self.learnedTokenPriorities(
                    candidateText: candidate.text,
                    data: candidate.data,
                    candidateTokenPieces: candidateTokenPieces,
                    normalize: context.normalizeForModel
                )
            }
            if needsUserDictionaryProtection {
                userDictionaryProtection = Self.userDictionaryProtection(
                    candidateText: candidate.text,
                    data: candidate.data,
                    candidateTokenPieces: candidateTokenPieces,
                    normalize: context.normalizeForModel,
                    isProtected: wordProtection.protects
                )
            }
        }

        func evaluateTokenRange(
            _ range: Range<Int>,
            logits: UnsafeMutablePointer<Float>,
            logitsStartIndex: Int
        ) -> CandidateEvaluationResult? {
            for i in range {
                let tokenID = tokens[i]
                let startIndex = (i - 1 - logitsStartIndex) * n_vocab
                let endIndex = startIndex + n_vocab
                var tokenHeap = FixedSizeHeap<TokenAndLogit>(size: requestRichCandidates ? 3 : 0)
                let maxItem: TokenAndLogit
                var argmaxResult: (token: NeuralToken, isFinite: Bool)?
                let vocabScanStartedAt = ZenzInferencePerf.shared.now()

                if let (mode, baseLM, personalLM) = personalizationMode, mode.alpha > 0 {
                    let prefix = tokens[..<i].dropFirst(promptTokens.count).map(Int.init)
                    let baseProb: [Float]
                    let personalProb: [Float]
                    if !prefix.isEmpty {
                        baseProb = baseLM.bulkPredict(prefix).map { logf(Float($0) + 1e-7) }
                        personalProb = personalLM.bulkPredict(prefix).map { logf(Float($0) + 1e-7) }
                    } else {
                        baseProb = Array(repeating: 0, count: n_vocab)
                        personalProb = baseProb
                    }
                    if requestRichCandidates {
                        for (vocabIndex, (lpb, lpp)) in zip(
                            0 ..< n_vocab,
                            zip(baseProb, personalProb)
                        ) {
                            let personalizedLogit = logits[startIndex + vocabIndex]
                                + mode.alpha * (lpp - lpb)
                            tokenHeap.insertIfPossible(
                                TokenAndLogit(
                                    token: NeuralToken(vocabIndex),
                                    logit: personalizedLogit
                                )
                            )
                        }
                        guard let maximum = tokenHeap.max else {
                            debug("Max Item could not be found for unknown reason")
                            return .error
                        }
                        maxItem = maximum
                    } else {
                        var maximum = TokenAndLogit(
                            token: 0,
                            logit: logits[startIndex] + mode.alpha * (personalProb[0] - baseProb[0])
                        )
                        for vocabIndex in 1 ..< n_vocab {
                            let personalizedLogit = logits[startIndex + vocabIndex]
                                + mode.alpha * (personalProb[vocabIndex] - baseProb[vocabIndex])
                            if personalizedLogit > maximum.logit {
                                maximum = TokenAndLogit(
                                    token: NeuralToken(vocabIndex),
                                    logit: personalizedLogit
                                )
                            }
                        }
                        maxItem = maximum
                    }
                } else if requestRichCandidates {
                    if scansArgmax {
                        // [Hazkey Community Patch] ヒープは同点をID順で選ばないため、小さいIDの最大と有限性も同時に求める
                        var maximumToken = 0
                        var maximumLogit = logits[startIndex]
                        var isFinite = maximumLogit.isFinite
                        for index in startIndex ..< endIndex {
                            let logit = logits[index]
                            tokenHeap.insertIfPossible(
                                TokenAndLogit(
                                    token: NeuralToken(index - startIndex),
                                    logit: logit
                                )
                            )
                            isFinite = isFinite && logit.isFinite
                            if logit > maximumLogit {
                                maximumToken = index - startIndex
                                maximumLogit = logit
                            }
                        }
                        argmaxResult = (NeuralToken(maximumToken), isFinite)
                    } else {
                        for index in startIndex ..< endIndex {
                            tokenHeap.insertIfPossible(
                                TokenAndLogit(
                                    token: NeuralToken(index - startIndex),
                                    logit: logits[index]
                                )
                            )
                        }
                    }
                    guard let maximum = tokenHeap.max else {
                        debug("Max Item could not be found for unknown reason")
                        return .error
                    }
                    maxItem = maximum
                } else if scansArgmax {
                    // [Hazkey Community Patch] 同点は小さいIDを選びつつ有限性も確認する
                    let scan = HazkeyArgmaxScan.scan(
                        UnsafePointer(logits.advanced(by: startIndex)),
                        count: n_vocab
                    )
                    argmaxResult = scan
                    maxItem = TokenAndLogit(
                        token: scan.token,
                        logit: logits[startIndex + Int(scan.token)]
                    )
                } else {
                    var maximumToken = 0
                    var maximumLogit = logits[startIndex]
                    for vocabIndex in 1 ..< n_vocab {
                        let logit = logits[startIndex + vocabIndex]
                        if logit > maximumLogit {
                            maximumToken = vocabIndex
                            maximumLogit = logit
                        }
                    }
                    maxItem = TokenAndLogit(
                        token: NeuralToken(maximumToken),
                        logit: maximumLogit
                    )
                }
                if checksFiniteness, argmaxResult == nil {
                    // [Hazkey Community Patch] 個人化経路でも元logitsの有限性を確認する
                    argmaxResult = HazkeyArgmaxScan.scan(
                        UnsafePointer(logits.advanced(by: startIndex)),
                        count: n_vocab
                    )
                }
                vocabScanNanoseconds &+= ZenzInferencePerf.shared.elapsed(since: vocabScanStartedAt)
                if let argmaxResult, !argmaxResult.isFinite {
                    // [Hazkey Community Patch] 非有限値があれば要求全体の自由生成とこの証明を止める
                    argmaxCollector?.markNonFinite()
                    argmaxChain = nil
                }

                // [Hazkey Community Patch]
                // トークンの判定は candidateTokenDecision(...) にまとめ、ユーザ辞書の語の範囲のトークンは常に受け入れる
                let candidateTokenIndex = i - promptTokens.count
                let learnedPriority = learnedTokenPriorities.map {
                    candidateTokenIndex < $0.count ? $0[candidateTokenIndex] : 0
                } ?? 0
                let isUserDictionaryToken = userDictionaryProtection.map {
                    candidateTokenIndex < $0.tokenMask.count && $0.tokenMask[candidateTokenIndex]
                } ?? false
                // 返す制約では、ユーザ辞書の語の範囲を元の表記へ戻す
                func constraintPrefix() -> [UInt8] {
                    let decoded = decodeCandidatePieces(upTo: i)
                    return userDictionaryProtection?.restoringSurface(decoded) ?? decoded
                }
                switch Self.candidateTokenDecision(
                    candidateToken: tokenID,
                    candidateLogit: logits[startIndex + Int(tokenID)],
                    maxToken: maxItem.token,
                    maxLogit: maxItem.logit,
                    eosToken: context.eosToken,
                    learnedPriority: learnedPriority,
                    isUserDictionaryToken: isUserDictionaryToken
                ) {
                case .wholeResult:
                    if let argmaxToken = argmaxResult?.token {
                        argmaxChain?.record(adoptedToken: nil, argmaxToken: argmaxToken, eosToken: context.eosToken)
                    }
                    let data = Data(constraintPrefix())
                    let wholeResult = String(data: data, encoding: .utf8) ?? ""
                    return finish(.wholeResult(wholeResult))
                case .fixRequired:
                    let maxPiece = piece(maxItem.token)
                    if retokenizationCount < Self.maxArgmaxRetokenizations,
                       let tail = retokenizedTail(at: i, maxPiece: maxPiece) {
                        if let argmaxToken = argmaxResult?.token {
                            argmaxChain?.record(adoptedToken: maxItem.token, argmaxToken: argmaxToken, eosToken: context.eosToken)
                        }
                        applyRetokenization(at: i, maxToken: maxItem.token, tail: tail)
                        retokenizationCount += 1
                        retokenizedIndex = i
                        score += maxItem.logit
                        return nil
                    }
                    if let argmaxToken = argmaxResult?.token {
                        argmaxChain?.record(adoptedToken: nil, argmaxToken: argmaxToken, eosToken: context.eosToken)
                    }
                    let bytes = constraintPrefix() + maxPiece
                    return finish(
                        .fixRequired(
                            prefixConstraint: bytes
                        )
                    )
                case .accept(let collectsAlternatives):
                    if let argmaxToken = argmaxResult?.token {
                        argmaxChain?.record(adoptedToken: tokenID, argmaxToken: argmaxToken, eosToken: context.eosToken)
                    }
                    if collectsAlternatives && requestRichCandidates {
                        tokenHeap.removeMax()
                        let prefix = constraintPrefix()

                        for item in tokenHeap.unordered {
                            altTokens.insertIfPossible(
                                AlternativeHighProbToken(
                                    token: item.token,
                                    constraint: prefix
                                        + context.tokenToPiece(token: item.token).map { UInt8(bitPattern: $0) },
                                    probabilityRatioToMaxProb: expf(item.logit - maxItem.logit)
                                )
                            )
                        }
                    }
                }
                // この値は順位付けには使われない。正規化項の全語彙走査を避けるため、
                // 等価な順位を持つ未正規化logitを蓄積する。
                score += maxItem.logit
            }
            return nil
        }

        // [Hazkey Community Patch]
        // 区切り直した後は、その位置のlogitsを取り直して続きを評価する
        // 前回のlogitsは次の呼び出しで無効になるため使わない
        var logitsStartIndex = startOffset
        var firstTokenIndex = startOffset + 1
        // [Hazkey Community Patch] 再帰型モデルは打鍵の間で変わらない接頭辞の状態を使い回す
        let stablePrefixCount = context.stablePrefixTokenCount(
            prompt: prompt,
            promptTokens: promptTokens,
            memoizationCache: memoizationCache
        )
        while firstTokenIndex < tokens.endIndex {
            // token iの判定に必要なのはtoken i - 1のlogitsまでなので、
            // 最終候補token自体はdecodeしない
            let evaluationTokens = Array(tokens.dropLast())
            guard let logits = context.evaluationLogits(
                tokens: evaluationTokens,
                startOffset: logitsStartIndex,
                isRichEvaluation: requestRichCandidates,
                stablePrefixCount: stablePrefixCount
            ) else {
                debug("logits unavailable")
                return .error
            }
            retokenizedIndex = nil
            if let result = evaluateTokenRange(
                firstTokenIndex ..< tokens.endIndex,
                logits: logits,
                logitsStartIndex: logitsStartIndex
            ) {
                return result
            }
            guard let index = retokenizedIndex else {
                break
            }
            logitsStartIndex = index
            firstTokenIndex = index + 1
        }
        return finish(
            .pass(
                score: score,
                alternativeConstraints: altTokens.unordered.sorted(by: >).map {
                    .init(probabilityRatio: $0.probabilityRatioToMaxProb, prefixConstraint: $0.constraint)
                }
            )
        )
    }

    /// jinen (Qwen3) 用にv3条件 (profile/topic/style/preference) と右文脈とalignment separatorを除いたモードを返す
    ///
    /// 既存zenzのモードは無変更
    ///
    /// - Parameter config: 条件を取り除く対象のバージョン別モード
    /// - Returns: jinen向けに調整したバージョン別モード
    /// - Note: [Hazkey Community Patch]
    static func jinenAdjustedMode(
        _ config: ConvertRequestOptions.ZenzaiVersionDependentMode
    ) -> ConvertRequestOptions.ZenzaiVersionDependentMode {
        switch config {
        case .v2:
            return config
        case .v3(var mode):
            mode.profile = nil
            mode.topic = nil
            mode.style = nil
            mode.preference = nil
            mode.rightSideContext = nil
            mode.enableAlignmentSeparator = false
            return .v3(mode)
        }
    }

    /// jinen用の区切り文字
    ///
    /// karukan (jinen作者のIME、karukan-im/core/src/core/engine/model.rs) はペルソナと文脈を半角空白でつなぐが、
    /// hazkeyが使うllama.cpp内蔵トークナイザではNFKC後のU+0020がバイトフォールバック (230,154,133) になり学習時のHF符号化 (260) と食い違うことをtodo 1の判定ゲートで実測した (S=" "は0/12一致、S="。"は12/12一致)
    ///
    /// そのため既定は句点とする
    ///
    /// - Note: [Hazkey Community Patch]
    static let jinenPersonaSeparator = "。"

    /// jinen (Qwen3) の候補評価用モード
    ///
    /// jinenAdjustedModeの結果に元のv3 profileを左文脈の先頭へ「P + S + C」として畳み込む
    ///
    /// PはNFKC→trim→末尾25文字→trim (karukanのpersona正規化と同じ順序に切り口のtrimを加えたもの)
    ///
    /// SはjinenPersonaSeparator (Pが既に文末記号。、.!?で終わるときは空にする)
    ///
    /// Cは従来の切り詰め (mode.maxLeftSideContextLength ?? 40、40の出所はZenzPromptBuilder.trimmedModeContextの既定値) を先に適用した左文脈
    ///
    /// 畳み込み後の全体長をmaxLeftSideContextLengthに固定するためペルソナは別枠で残り後段のsuffixで切られない
    ///
    /// profileが空なら調整済みモードをそのまま返す
    ///
    /// - Parameter config: 畳み込み元のバージョン別モード
    /// - Returns: profileを左文脈へ畳み込んだバージョン別モード
    /// - Note: [Hazkey Community Patch]
    static func jinenEvaluationMode(
        _ config: ConvertRequestOptions.ZenzaiVersionDependentMode
    ) -> ConvertRequestOptions.ZenzaiVersionDependentMode {
        switch config {
        case .v2:
            return config
        case .v3(let original):
            let adjusted = Self.jinenAdjustedMode(config)
            guard case .v3(var mode) = adjusted else {
                return adjusted
            }
            guard let rawProfile = original.profile else {
                return adjusted
            }
            let trimmed = rawProfile.hazkeyNFKC
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                return adjusted
            }
            let persona = String(trimmed.suffix(25))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !persona.isEmpty else {
                return adjusted
            }
            let separator: String
            if Self.jinenPersonaSeparator == "。",
               persona.hasSuffix("。") || persona.hasSuffix(".") || persona.hasSuffix("!")
                || persona.hasSuffix("?") {
                separator = ""
            } else {
                separator = Self.jinenPersonaSeparator
            }
            let context = String((mode.leftSideContext ?? "").suffix(mode.maxLeftSideContextLength ?? 40))
            let combined = persona + separator + context
            mode.leftSideContext = combined
            mode.maxLeftSideContextLength = combined.count
            return .v3(mode)
        }
    }

    static func candidateTextForEvaluation(
        candidateText: String,
        input: String,
        inputCursorPosition: Int?,
        versionDependentConfig: ConvertRequestOptions.ZenzaiVersionDependentMode
    ) -> String {
        switch versionDependentConfig {
        case .v2:
            return candidateText
        case .v3(let mode):
            if mode.enableAlignmentSeparator,
               ZenzPromptBuilder.shouldInsertAlignmentSeparator(input: input, cursorPosition: inputCursorPosition) {
                return candidateText + ZenzPromptBuilder.alignmentSeparator
            }
            return candidateText
        }
    }

    /// `data` の先頭から、表記全体が固定部分に収まる要素だけを落とす
    static func droppingFixedData(_ data: [DicdataElement], byteCount: Int) -> [DicdataElement] {
        var coveredByteCount = 0
        return Array(
            data.drop { element in
                let nextCoveredByteCount = coveredByteCount + element.word.utf8.count
                guard nextCoveredByteCount <= byteCount else {
                    return false
                }
                coveredByteCount = nextCoveredByteCount
                return true
            }
        )
    }

    private static func appendingLeftSideContext(_ text: String, to config: ConvertRequestOptions.ZenzaiVersionDependentMode) -> ConvertRequestOptions.ZenzaiVersionDependentMode {
        switch config {
        case .v2(var mode):
            mode.leftSideContext = (mode.leftSideContext ?? "") + text
            return .v2(mode)
        case .v3(var mode):
            mode.leftSideContext = (mode.leftSideContext ?? "") + text
            return .v3(mode)
        }
    }

    /// 固定された表記を除いて評価した結果の制約に、その表記を戻す
    private static func prepending(_ fixed: [UInt8], to result: CandidateEvaluationResult) -> CandidateEvaluationResult {
        switch result {
        case .error:
            return .error
        case .pass(let score, let alternativeConstraints):
            return .pass(
                score: score,
                alternativeConstraints: alternativeConstraints.map {
                    .init(probabilityRatio: $0.probabilityRatio, prefixConstraint: fixed + $0.prefixConstraint)
                }
            )
        case .fixRequired(let prefixConstraint):
            return .fixRequired(prefixConstraint: fixed + prefixConstraint)
        case .wholeResult(let wholeResult):
            return .wholeResult(String(decoding: fixed, as: UTF8.self) + wholeResult)
        }
    }

    /// 1回の候補評価で、予測トークンに合わせて区切り直す回数の上限
    ///
    /// - Note: [Hazkey Community Patch]
    static let maxArgmaxRetokenizations = 8

    /// 予測トークンと候補の続きの関係
    ///
    /// - Note: [Hazkey Community Patch]
    enum ArgmaxPieceAlignment: Equatable {
        /// 予測トークンが候補の続きの先頭と一致する
        ///
        /// remainderは、予測トークンの後に残る候補の文字列
        case retokenize(remainder: String)
        /// 予測トークンが候補の続きと一致しない
        case mismatch
    }

    /// 不合格になった位置で、予測トークンに合わせて候補を区切り直せるかを判定する
    ///
    /// 予測トークンが候補のトークンと異なり、候補の続きの先頭と一致するときだけ区切り直す
    /// 予測トークンの後に残る部分が文字の途中で始まる場合は区切り直さない
    ///
    /// - Parameters:
    ///   - candidateRemainder: 不合格になった位置から後ろの候補 (正規化済みのバイト列)
    ///   - candidatePiece: 不合格になった位置の候補のトークン (バイト列)
    ///   - maxPiece: モデルが予測したトークン (バイト列)
    /// - Returns: 区切り直せるときは残りの文字列を持つretokenize、それ以外はmismatch
    /// - Note: [Hazkey Community Patch]
    static func argmaxPieceAlignment(
        candidateRemainder: [UInt8],
        candidatePiece: [UInt8],
        maxPiece: [UInt8]
    ) -> ArgmaxPieceAlignment {
        guard !maxPiece.isEmpty, maxPiece != candidatePiece, candidateRemainder.starts(with: maxPiece) else {
            return .mismatch
        }
        guard let remainder = String(validating: candidateRemainder.dropFirst(maxPiece.count), as: UTF8.self) else {
            return .mismatch
        }
        return .retokenize(remainder: remainder)
    }

    // [Hazkey Community Patch]
    // 候補のトークン1つの判定。evaluateAsIs(...) のループから切り出し、モデルなしで検証できるようにする
    enum CandidateTokenDecision: Equatable {
        /// 候補のトークンを受け入れる。`collectsAlternatives` はリッチな候補の代替の制約を集めてよいか
        case accept(collectsAlternatives: Bool)
        case wholeResult
        case fixRequired
    }

    static func candidateTokenDecision(
        candidateToken: NeuralToken,
        candidateLogit: Float,
        maxToken: NeuralToken,
        maxLogit: Float,
        eosToken: NeuralToken,
        learnedPriority: Float,
        isUserDictionaryToken: Bool
    ) -> CandidateTokenDecision {
        // 保護対象のトークン (ユーザ辞書の語の範囲に完全に収まるトークン) は、モデルが別のトークンや文末記号を選んでも受け入れる
        // 代替の制約は保護した範囲を別の表記へ変えるため集めない
        if isUserDictionaryToken {
            return .accept(collectsAlternatives: false)
        }
        if maxToken == candidateToken {
            return .accept(collectsAlternatives: true)
        }
        if maxToken == eosToken {
            return .wholeResult
        }
        // softmaxの正規化項は両辺で相殺されるため、logitのまま比較できる。
        if learnedPriority > 0 && candidateLogit + learnedPriority > maxLogit {
            return .accept(collectsAlternatives: false)
        }
        return .fixRequired
    }

    /// 候補の中のユーザ辞書の語の範囲
    struct UserDictionaryProtection: Equatable {
        var tokenMask: [Bool]
        /// モデル用に正規化した表記での範囲と、その範囲の元の表記
        var surfaceRanges: [SurfaceRange]

        struct SurfaceRange: Equatable {
            var normalized: Range<Int>
            var surface: [UInt8]
        }

        /// 候補のトークンを復号した列のうち、完全に含まれるユーザ辞書の語の範囲を元の表記へ戻す
        ///
        /// 返す制約はラティスの語の表記と照合されるため、正規化で表記が変わる語 (jinenのNFKC、zenzの空白) は元の表記でないと一致しない
        func restoringSurface(_ decoded: [UInt8]) -> [UInt8] {
            var restored: [UInt8] = []
            var copiedEnd = 0
            for range in self.surfaceRanges where range.normalized.upperBound <= decoded.count {
                restored.append(contentsOf: decoded[copiedEnd ..< range.normalized.lowerBound])
                restored.append(contentsOf: range.surface)
                copiedEnd = range.normalized.upperBound
            }
            restored.append(contentsOf: decoded[copiedEnd...])
            return restored
        }
    }

    // [Hazkey Community Patch]
    /// 候補文字列と要素列とトークン復号片の整合を検証して位置合わせに必要な情報を返す
    ///
    /// 固定部分の除去でdataの先頭要素が固定部分を含む場合でも、先頭の余剰バイト数leadingDropCountを算出する
    ///
    /// 復号バイト列が正規化後の候補表記で始まらない場合は不整合としてnilを返す
    ///
    /// - Parameters:
    ///   - candidateText: 評価対象の候補表記
    ///   - data: 候補を構成する辞書要素列
    ///   - candidateTokenPieces: 候補トークンごとの復号バイト列
    ///   - normalize: モデルの比較空間へ文字列を正規化する関数
    /// - Returns: 整合した場合は候補バイト列、先頭余剰バイト数、連結復号バイト列の組、不整合ならnil
    private static func validatedTokenAlignment(
        candidateText: String,
        data: [DicdataElement],
        candidateTokenPieces: [[UInt8]],
        normalize: (String) -> String
    ) -> (textBytes: [UInt8], leadingDropCount: Int, concatenatedPieces: [UInt8])? {
        let joinedWords = Array(data.map(\.word).joined().utf8)
        let textBytes = Array(candidateText.utf8)
        guard joinedWords.count >= textBytes.count,
              joinedWords.suffix(textBytes.count).elementsEqual(textBytes) else {
            return nil
        }
        let leadingDropCount = joinedWords.count - textBytes.count
        let concatenatedPieces = candidateTokenPieces.flatMap { $0 }
        guard concatenatedPieces.starts(with: normalize(candidateText).utf8) else {
            return nil
        }
        return (textBytes, leadingDropCount, concatenatedPieces)
    }

    // [Hazkey Community Patch]
    /// 候補表記のUTF-8バイト位置をモデル用に正規化した復号バイト列の位置へ変換する
    ///
    /// 書記素の途中や、正規化が前後の語をまたいで復号列の先頭と一致しない位置はnilを返す
    ///
    /// - Parameters:
    ///   - offset: 候補表記内のUTF-8バイト位置
    ///   - candidateText: 評価対象の候補表記
    ///   - concatenatedPieces: 候補トークンの復号バイト列を連結した配列
    ///   - normalize: モデルの比較空間へ文字列を正規化する関数
    /// - Returns: 正規化バイト列内の対応位置、対応させられない場合はnil
    private static func normalizedOffset(
        ofTextByteOffset offset: Int,
        in candidateText: String,
        concatenatedPieces: [UInt8],
        normalize: (String) -> String
    ) -> Int? {
        let utf8Index = candidateText.utf8.index(candidateText.utf8.startIndex, offsetBy: offset)
        guard let index = String.Index(utf8Index, within: candidateText) else {
            return nil
        }
        let normalizedPrefix = normalize(String(candidateText[..<index])).utf8
        guard concatenatedPieces.starts(with: normalizedPrefix) else {
            return nil
        }
        return normalizedPrefix.count
    }

    // [Hazkey Community Patch]
    /// 既存の先頭制約で評価済みとみなして省略できる候補トークン数を返す
    ///
    /// 制約文字列をモデルの正規化空間へ揃えた上で、実際のcandidateTokenPiecesの先頭から完全一致するトークンだけを数える
    ///
    /// サブワード分割の食い違いで未評価トークンを飛ばさないよう、部分一致や空ピースで直ちに打ち切る
    ///
    /// - Parameters:
    ///   - candidateTokenPieces: 候補トークンごとの復号バイト列
    ///   - prefixConstraint: 直前までに得られている先頭制約
    ///   - normalize: モデルの比較空間へ文字列を正規化する関数
    /// - Returns: 先頭から評価を省略できるトークン数 (0以上candidateTokenPieces.count以下)
    static func reusableAddressedTokenCount(
        candidateTokenPieces: [[UInt8]],
        prefixConstraint: Kana2Kanji.PrefixConstraint,
        normalize: (String) -> String
    ) -> Int {
        guard !prefixConstraint.constraint.isEmpty,
              let constraintString = String(bytes: prefixConstraint.constraint, encoding: .utf8) else {
            return 0
        }
        let normalizedConstraintBytes = Array(normalize(constraintString).utf8)
        var consumedBytes = 0
        var count = 0
        for piece in candidateTokenPieces {
            guard !piece.isEmpty,
                  consumedBytes + piece.count <= normalizedConstraintBytes.count,
                  normalizedConstraintBytes[consumedBytes ..< consumedBytes + piece.count].elementsEqual(piece) else {
                break
            }
            consumedBytes += piece.count
            count += 1
        }
        return count
    }

    // [Hazkey Community Patch]
    /// 候補トークン列の各位置へ適用する学習語の加点配列を返す
    ///
    /// サブワードトークナイザで単語境界をまたぐ結合が起きても位置がずれないよう、実際のcandidateTokenPiecesの復号バイト範囲で判定する
    ///
    /// 連続する学習要素の和集合に完全に収まるトークンへ加点し、複数の学習要素をまたぐ場合は過大な加点を防ぐため最小値を採る
    ///
    /// 学習要素がない場合や復号バイト列と正規化表記の整合が取れない場合はnilを返す
    ///
    /// - Parameters:
    ///   - candidateText: 評価対象の候補表記
    ///   - data: 候補を構成する辞書要素列
    ///   - candidateTokenPieces: 候補トークンごとの復号バイト列
    ///   - normalize: モデルの比較空間へ文字列を正規化する関数
    /// - Returns: 各トークンに対応する対数加点配列 (長さはcandidateTokenPieces.count)、適用不可ならnil
    static func learnedTokenPriorities(
        candidateText: String,
        data: [DicdataElement],
        candidateTokenPieces: [[UInt8]],
        normalize: (String) -> String
    ) -> [Float]? {
        guard data.contains(where: { $0.metadata.contains(.isLearned) }) else {
            return nil
        }
        guard let alignment = Self.validatedTokenAlignment(
            candidateText: candidateText,
            data: data,
            candidateTokenPieces: candidateTokenPieces,
            normalize: normalize
        ) else {
            return nil
        }
        struct LearnedRange {
            var normalized: Range<Int>
            var priority: Float
        }
        var learnedRanges: [LearnedRange] = []
        var wordEnd = 0
        for element in data {
            let wordStart = max(0, wordEnd - alignment.leadingDropCount)
            wordEnd += element.word.utf8.count
            let clampedEnd = max(0, wordEnd - alignment.leadingDropCount)
            guard element.metadata.contains(.isLearned),
                  clampedEnd > wordStart,
                  let lower = Self.normalizedOffset(
                      ofTextByteOffset: wordStart,
                      in: candidateText,
                      concatenatedPieces: alignment.concatenatedPieces,
                      normalize: normalize
                  ),
                  let upper = Self.normalizedOffset(
                      ofTextByteOffset: clampedEnd,
                      in: candidateText,
                      concatenatedPieces: alignment.concatenatedPieces,
                      normalize: normalize
                  ),
                  lower < upper else {
                continue
            }
            learnedRanges.append(
                LearnedRange(
                    normalized: lower ..< upper,
                    priority: logf(Self.learningPriority(data: element))
                )
            )
        }
        var pieceStart = 0
        return candidateTokenPieces.map { piece in
            let pieceRange = pieceStart ..< pieceStart + piece.count
            pieceStart += piece.count
            guard !piece.isEmpty else {
                return 0
            }
            // 途切れのない学習要素の並びでpieceRange全体が覆われる場合だけ加点を与える
            var coveredEnd = pieceRange.lowerBound
            var minPriority: Float?
            for range in learnedRanges {
                if range.normalized.upperBound <= coveredEnd {
                    continue
                }
                if range.normalized.lowerBound > coveredEnd {
                    break
                }
                coveredEnd = min(pieceRange.upperBound, range.normalized.upperBound)
                minPriority = minPriority.map { min($0, range.priority) } ?? range.priority
                if coveredEnd == pieceRange.upperBound {
                    break
                }
            }
            return coveredEnd == pieceRange.upperBound ? (minPriority ?? 0) : 0
        }
    }

    static func userDictionaryProtection(
        candidateText: String,
        data: [DicdataElement],
        candidateTokenPieces: [[UInt8]],
        normalize: (String) -> String,
        isProtected: (DicdataElement) -> Bool = { $0.metadata.contains(.isFromUserDictionary) }
    ) -> UserDictionaryProtection? {
        guard data.contains(where: isProtected) else {
            return nil
        }
        guard let alignment = Self.validatedTokenAlignment(
            candidateText: candidateText,
            data: data,
            candidateTokenPieces: candidateTokenPieces,
            normalize: normalize
        ) else {
            return nil
        }
        let textBytes = alignment.textBytes
        let leadingDropCount = alignment.leadingDropCount
        let concatenatedPieces = alignment.concatenatedPieces

        // 連続するユーザ辞書の語は1つの範囲にまとめ、語の間をまたぐトークンも保護する
        var protectedRanges: [UserDictionaryProtection.SurfaceRange] = []
        func appendProtectedRange(textByteRange: Range<Int>) {
            if let lower = Self.normalizedOffset(
                ofTextByteOffset: textByteRange.lowerBound,
                in: candidateText,
                concatenatedPieces: concatenatedPieces,
                normalize: normalize
            ),
               let upper = Self.normalizedOffset(
                ofTextByteOffset: textByteRange.upperBound,
                in: candidateText,
                concatenatedPieces: concatenatedPieces,
                normalize: normalize
               ),
               lower < upper {
                protectedRanges.append(.init(normalized: lower ..< upper, surface: Array(textBytes[textByteRange])))
            }
        }
        var runStart: Int?
        var wordEnd = 0
        for element in data {
            let wordStart = max(0, wordEnd - leadingDropCount)
            wordEnd += element.word.utf8.count
            let clampedEnd = max(0, wordEnd - leadingDropCount)
            if isProtected(element) {
                if runStart == nil, clampedEnd > wordStart {
                    runStart = wordStart
                }
            } else if let start = runStart {
                runStart = nil
                appendProtectedRange(textByteRange: start ..< wordStart)
            }
        }
        if let start = runStart {
            appendProtectedRange(textByteRange: start ..< textBytes.count)
        }

        var pieceStart = 0
        let tokenMask = candidateTokenPieces.map { piece in
            let pieceRange = pieceStart ..< pieceStart + piece.count
            pieceStart += piece.count
            return !piece.isEmpty && protectedRanges.contains {
                $0.normalized.lowerBound <= pieceRange.lowerBound && pieceRange.upperBound <= $0.normalized.upperBound
            }
        }
        return UserDictionaryProtection(tokenMask: tokenMask, surfaceRanges: protectedRanges)
    }

    static func learningPriority(data: DicdataElement) -> Float {
        // 文字数の長い候補ほど優先的に適用されるようにする
        // 積極的な複合語化の効果を期待
        if 1 <= data.ruby.count && data.ruby.count <= 4 {
            Float(data.ruby.count + 2)
        } else if 5 <= data.ruby.count && data.ruby.count <= 15 {
            Float(data.ruby.count * 2)
        } else {
            30
        }
    }
}
