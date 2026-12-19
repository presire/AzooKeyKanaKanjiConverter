import Algorithms
import EfficientNGram
import Foundation
import SwiftUtils

extension Kana2Kanji {
    struct ZenzaiCache {
        init(
            _ inputData: ComposingText,
            constraint: PrefixConstraint,
            satisfyingCandidate: Candidate?,
            evaluatedSatisfyingCandidate: Candidate? = nil,
            prefixCandidate: Candidate? = nil,
            lattice: Lattice? = nil
        ) {
            self.inputData = inputData
            self.prefixConstraint = constraint
            self.satisfyingCandidate = satisfyingCandidate
            self.evaluatedSatisfyingCandidate = evaluatedSatisfyingCandidate
            self.prefixCandidate = prefixCandidate
            self.cachedLattice = lattice
            self.cachedLatticeInputData = lattice == nil ? nil : inputData
        }

        private init(
            _ inputData: ComposingText,
            constraint: PrefixConstraint,
            satisfyingCandidate: Candidate?,
            evaluatedSatisfyingCandidate: Candidate?,
            prefixCandidate: Candidate?,
            cachedLattice: Lattice?,
            cachedLatticeInputData: ComposingText?,
            wordProtection: ZenzaiWordProtection
        ) {
            self.inputData = inputData
            self.prefixConstraint = constraint
            self.satisfyingCandidate = satisfyingCandidate
            self.evaluatedSatisfyingCandidate = evaluatedSatisfyingCandidate
            self.prefixCandidate = prefixCandidate
            self.cachedLattice = cachedLattice
            self.cachedLatticeInputData = cachedLatticeInputData
            self.wordProtection = wordProtection
        }

        private var prefixConstraint: PrefixConstraint
        private var satisfyingCandidate: Candidate?
        private(set) var evaluatedSatisfyingCandidate: Candidate?
        /// 入力の先頭が決まっている候補。読みが入力の先頭に残っている間、表記を固定部分にする。
        private(set) var prefixCandidate: Candidate?
        private var inputData: ComposingText
        private var cachedLattice: Lattice?
        private var cachedLatticeInputData: ComposingText?
        // [Hazkey Community Patch]
        // このキャッシュの制約と確定候補を作った要求で保護した学習語
        // 保護した語は評価せずに合格させ得るため、保護が異なる要求へ制約を引き継いではならない
        var wordProtection = ZenzaiWordProtection()

        /// 共有済みの変換結果を使う場合、現在の制約だけを更新し、直近の完全な
        /// ラティスは次の未キャッシュ入力の差分構築用アンカーとして保持する。
        func updatingResult(
            for newInputData: ComposingText,
            constraint: PrefixConstraint,
            satisfyingCandidate: Candidate
        ) -> ZenzaiCache {
            ZenzaiCache(
                newInputData,
                constraint: constraint,
                satisfyingCandidate: satisfyingCandidate,
                evaluatedSatisfyingCandidate: satisfyingCandidate,
                prefixCandidate: self.prefixCandidate(remainingIn: newInputData),
                cachedLattice: self.cachedLattice,
                cachedLatticeInputData: self.cachedLatticeInputData,
                wordProtection: self.wordProtection
            )
        }

        /// 先頭の候補を設定し、以降の変換で先頭の制約として使う。
        /// 直近のラティスは差分構築用に保持する。
        func settingPrefixCandidate(_ candidate: Candidate) -> ZenzaiCache {
            ZenzaiCache(
                self.inputData,
                constraint: self.prefixConstraint,
                satisfyingCandidate: candidate,
                evaluatedSatisfyingCandidate: candidate,
                prefixCandidate: candidate,
                cachedLattice: self.cachedLattice,
                cachedLatticeInputData: self.cachedLatticeInputData,
                wordProtection: self.wordProtection
            )
        }

        // Keep the dictionary lattice and any committed prefix. The new
        // recurrent state must evaluate the candidate again.
        func forDifferentHistory() -> ZenzaiCache {
            ZenzaiCache(
                self.inputData,
                constraint: self.prefixConstraint,
                satisfyingCandidate: self.satisfyingCandidate,
                evaluatedSatisfyingCandidate: nil,
                prefixCandidate: self.prefixCandidate,
                cachedLattice: self.cachedLattice,
                cachedLatticeInputData: self.cachedLatticeInputData,
                // [Hazkey Community Patch]
                // 学習語の保護は履歴と無関係なため、そのまま引き継ぐ。
                wordProtection: self.wordProtection
            )
        }

        /// 明示的に受け入れた先頭候補だけを残し他のキャッシュ内容を破棄したコピーを返す
        ///
        /// 補助辞書の切替などで辞書由来の変換結果が無効になる場合に使い制約と確定候補とラティスは捨てる
        ///
        /// - Returns: 受け入れた先頭候補だけを持つZenzaiCache
        func keepingOnlyAcceptedPrefix() -> ZenzaiCache {
            ZenzaiCache(
                self.inputData,
                constraint: PrefixConstraint([]),
                satisfyingCandidate: nil,
                evaluatedSatisfyingCandidate: nil,
                prefixCandidate: self.prefixCandidate,
                cachedLattice: nil,
                cachedLatticeInputData: nil,
                wordProtection: self.wordProtection
            )
        }

        // [Hazkey Community Patch]
        /// 今回の要求で保護する学習語に合わせたキャッシュを返す
        ///
        /// 保護が前回と異なる場合は、明示的に受け入れた先頭候補だけを残す (`keepingOnlyAcceptedPrefix()`)
        /// 前回だけ保護した語を含む制約を引き継ぐと、その語が評価されずに合格し得るため
        func adoptingWordProtection(_ protection: ZenzaiWordProtection) -> ZenzaiCache {
            guard self.wordProtection != protection else { return self }
            var cache = self.keepingOnlyAcceptedPrefix()
            cache.wordProtection = protection
            return cache
        }

        func getNewConstraint(
            for newInputData: ComposingText,
            userDictionary: [DicdataElement],
            protection: ZenzaiWordProtection = ZenzaiWordProtection(),
            normalizesUnfixedConstraintForJinen: Bool = false
        ) -> PrefixConstraint {
            self.getNewConstraint(
                for: newInputData,
                userDictionaryIndex: DynamicUserDictionaryIndex(rubies: userDictionary.lazy.map(\.ruby)),
                protection: protection,
                normalizesUnfixedConstraintForJinen: normalizesUnfixedConstraintForJinen
            )
        }

        // [Hazkey Community Patch]
        /// ユーザ辞書の索引 (DicdataStoreState.dynamicUserDictionaryIndex) を使って制約を作る
        ///
        /// 打鍵ごとにユーザ辞書の全件を走査しないため、変換ではこちらを使う
        func getNewConstraint(
            for newInputData: ComposingText,
            userDictionaryIndex: DynamicUserDictionaryIndex,
            protection: ZenzaiWordProtection = ZenzaiWordProtection(),
            normalizesUnfixedConstraintForJinen: Bool = false
        ) -> PrefixConstraint {
            self.fixingPrefix(
                self.getReplaceableConstraint(
                    for: newInputData,
                    userDictionaryIndex: userDictionaryIndex,
                    protection: protection,
                    normalizesUnfixedConstraintForJinen: normalizesUnfixedConstraintForJinen
                ),
                for: newInputData
            )
        }

        /// 先頭の候補の読みが入力の先頭にそのまま残っていればその候補。残っていなければ nil で、以降は引き継がない。
        func prefixCandidate(remainingIn newInputData: ComposingText) -> Candidate? {
            guard let prefixCandidate,
                  newInputData.convertTarget.toKatakana().hasPrefix(prefixCandidate.data.map(\.ruby).joined()) else {
                return nil
            }
            return prefixCandidate
        }

        /// 先頭の候補の読みが入力の先頭にそのまま残っている間、その表記を固定部分にする。
        /// 制約が表記で始まっていればその長さを固定し、始まっていなければ表記で置き換える。
        private func fixingPrefix(_ constraint: PrefixConstraint, for newInputData: ComposingText) -> PrefixConstraint {
            guard let prefixCandidate = self.prefixCandidate(remainingIn: newInputData) else {
                return constraint
            }
            let fixed = Array(prefixCandidate.data.map(\.word).joined().utf8)
            let fixedPrefix = PrefixConstraint.FixedPrefix(
                byteCount: fixed.count,
                rubyCount: prefixCandidate.data.map(\.ruby).joined().count
            )
            if constraint.constraint.hasPrefix(fixed) {
                var fixedConstraint = constraint
                fixedConstraint.fixedPrefix = fixedPrefix
                return fixedConstraint
            }
            return PrefixConstraint(
                fixed,
                fixedPrefix: fixedPrefix,
                normalizesUnfixedConstraintForJinen: constraint.normalizesUnfixedConstraintForJinen
            )
        }

        /// モデルの評価で置き換わりうる制約。
        private func getReplaceableConstraint(
            for newInputData: ComposingText,
            userDictionaryIndex: DynamicUserDictionaryIndex,
            protection: ZenzaiWordProtection,
            normalizesUnfixedConstraintForJinen: Bool
        ) -> PrefixConstraint {
            let newReading = Array(newInputData.convertTarget.toKatakana())
            // [Hazkey Community Patch]
            // 保護する学習語も、ユーザ辞書の語と同じく制約へ引き継がない
            // ユーザ辞書の語は索引で、件数の少ない学習語は全件で調べ、前にある方を使う
            let learnedWordElements = protection.learnedWordElements
            func wordStart(completedAfter evaluatedCount: Int) -> Int? {
                let starts = [
                    userDictionaryIndex.earliestWordStart(in: newReading, completedAfter: evaluatedCount),
                    Self.userDictionaryWordStart(in: newReading, completedAfter: evaluatedCount, userDictionary: learnedWordElements),
                ]
                return starts.compactMap { $0 }.min()
            }
            if let satisfyingCandidate {
                let evaluatedReading = satisfyingCandidate.data.map(\.ruby).joined()
                let cutoff = wordStart(completedAfter: Self.commonPrefixCount(newReading, evaluatedReading))
                var current = newReading[...]
                var consumedCount = 0
                var constraint = [UInt8]()
                for item in satisfyingCandidate.data {
                    if current.starts(with: item.ruby) {
                        // [Hazkey Community Patch]
                        // ユーザ辞書の語の範囲のトークンは評価で常に受け入れる (ZenzCandidateEvaluator.candidateTokenDecision) ため、
                        // 制約に引き継ぐと、語が以後の入力の制約として固定され得る
                        // 語の手前までを制約に残し、語を選ぶかは入力ごとにラティスへ任せる
                        if protection.protects(item) {
                            break
                        }
                        if let cutoff, consumedCount + item.ruby.count > cutoff {
                            break
                        }
                        constraint += item.word.utf8
                        current = current.dropFirst(item.ruby.count)
                        consumedCount += item.ruby.count
                    } else {
                        // [Hazkey Community Patch]
                        // 先頭側が一致しなくなった要素を飛ばして後ろの要素だけを制約先頭へ連結しないよう打ち切る
                        break
                    }
                }
                return PrefixConstraint(
                    constraint,
                    normalizesUnfixedConstraintForJinen: normalizesUnfixedConstraintForJinen
                )
            } else if newInputData.convertTarget.hasPrefix(inputData.convertTarget) {
                let evaluatedCount = inputData.convertTarget.count
                // [Hazkey Community Patch]
                // 制約を満たす候補が無い制約には、評価済みの読みの中で揃っていたユーザ辞書の語の表記も残り得る
                // 引き継ぐと上の分岐と同じく語が固定され得るため、評価済みの読みで始まる語も調べる (completedAfter: 0)
                if let cutoff = wordStart(completedAfter: 0),
                   cutoff < evaluatedCount {
                    // 制約の表記と読みの対応が分からないため、語の手前で切れない
                    return PrefixConstraint(
                        [],
                        normalizesUnfixedConstraintForJinen: normalizesUnfixedConstraintForJinen
                    )
                }
                // hasEOSの場合は落とすために改めて作り直す
                return PrefixConstraint(
                    self.prefixConstraint.constraint,
                    normalizesUnfixedConstraintForJinen: normalizesUnfixedConstraintForJinen || self.prefixConstraint.normalizesUnfixedConstraintForJinen
                )
            } else {
                return PrefixConstraint(
                    [],
                    normalizesUnfixedConstraintForJinen: normalizesUnfixedConstraintForJinen
                )
            }
        }

        // [Hazkey Community Patch]
        // 前回の評価の後で読みが揃ったユーザ辞書の語の開始位置 (該当する語が無ければ nil)
        // 前回の評価ではその語が候補に現れず、モデルに辞書の語として示されていない
        // そのまま前回の表記 (ひらがなのことが多い) を制約に残すと、制約がラティスからその語を締め出し、
        // 以後の評価でも語が候補に現れず、表記が固定される
        // 語の開始位置より前だけを制約に残し、語の部分はモデルに評価し直させる
        static func userDictionaryWordStart(in reading: [Character], completedAfter evaluatedCount: Int, userDictionary: [DicdataElement]) -> Int? {
            var earliest: Int?
            for element in userDictionary {
                let ruby = Array(element.ruby)
                guard !ruby.isEmpty, ruby.count <= reading.count else {
                    continue
                }
                // 語の終端が前回の評価済みの読みを越える開始位置だけを調べる
                let lowerBound = max(0, evaluatedCount - ruby.count + 1)
                let upperBound = min(reading.count - ruby.count, (earliest ?? reading.count) - 1)
                guard lowerBound <= upperBound else {
                    continue
                }
                for start in lowerBound ... upperBound where reading[start ..< start + ruby.count].elementsEqual(ruby) {
                    earliest = start
                    break
                }
            }
            return earliest
        }

        private static func commonPrefixCount(_ lhs: [Character], _ rhs: String) -> Int {
            zip(lhs, rhs).prefix { $0 == $1 }.count
        }

        func getPreprocessedLattice(for newInputData: ComposingText, kanaKanji: Kana2Kanji, dicdataStoreState: DicdataStoreState) -> Lattice? {
            guard let cachedLattice, let cachedLatticeInputData else { return nil }

            // 同じComposingTextなら既存のlatticeをそのまま返す
            if newInputData.input == cachedLatticeInputData.input
                && newInputData.convertTarget == cachedLatticeInputData.convertTarget {
                cachedLattice.resetNodeStates()
                return cachedLattice
            }

            // 逐次入力の場合は差分更新でlatticeを構築
            return kanaKanji.buildLatticeWithIncrementalCache(
                inputData: newInputData,
                inputCount: newInputData.input.count,
                surfaceCount: newInputData.convertTarget.count,
                incrementalCacheInfo: (inputData: cachedLatticeInputData, lattice: cachedLattice),
                dicdataStoreState: dicdataStoreState
            )
        }
    }

    // [Hazkey Community Patch]
    /// Zenzaiの評価・再試行・制約の引き継ぎで、ユーザ辞書の語と同じく扱う語
    /// ユーザ辞書の語は常に、学習語は要求で指定された読みと表記のものだけを保護する
    struct ZenzaiWordProtection: Sendable, Hashable {
        var learnedWords: Set<ConvertRequestOptions.ZenzaiMode.ProtectedLearnedWord> = []

        func protects(_ element: DicdataElement) -> Bool {
            element.metadata.contains(.isFromUserDictionary) || self.protectsLearnedWord(element)
        }

        func protectsLearnedWord(_ element: DicdataElement) -> Bool {
            !self.learnedWords.isEmpty
                && element.metadata.contains(.isLearned)
                && self.learnedWords.contains(.init(ruby: element.ruby, word: element.word))
        }

        var learnedWordElements: [DicdataElement] {
            self.learnedWords.map {
                DicdataElement(word: $0.word, ruby: $0.ruby, cid: CIDData.一般名詞.cid, mid: MIDData.一般.mid, value: 0, metadata: .isLearned)
            }
        }
    }

    struct PrefixConstraint: Sendable, Equatable, Hashable, CustomStringConvertible {
        /// 先頭の決まっている部分。モデルはこの表記を左文脈、この読みを入力済みとして扱い、評価しない。
        struct FixedPrefix: Sendable, Equatable, Hashable {
            /// `constraint` の先頭のうち、固定された表記の byte 数
            var byteCount: Int
            /// 入力 (カタカナ) の先頭のうち、その表記が読んだ文字数
            var rubyCount: Int
        }

        init(
            _ constraint: [UInt8],
            hasEOS: Bool = false,
            ignoreMemoryAndUserDictionary: Bool = false,
            fixedPrefix: FixedPrefix? = nil,
            normalizesUnfixedConstraintForJinen: Bool = false
        ) {
            self.constraint = constraint
            self.hasEOS = hasEOS
            self.ignoreMemoryAndUserDictionary = ignoreMemoryAndUserDictionary
            self.fixedPrefix = fixedPrefix
            self.normalizesUnfixedConstraintForJinen = normalizesUnfixedConstraintForJinen
        }

        var constraint: [UInt8]
        var hasEOS: Bool
        var ignoreMemoryAndUserDictionary: Bool
        var fixedPrefix: FixedPrefix?
        // [Hazkey Community Patch]
        /// Jinenモデル由来の未固定制約をNFKC正規化空間で照合するか
        ///
        /// 既定はfalseで、Zenz系の生UTF-8比較を維持する
        var normalizesUnfixedConstraintForJinen: Bool

        var description: String {
            "PrefixConstraint(constraint: \"\(String(decoding: self.constraint, as: UTF8.self))\", hasEOS: \(self.hasEOS), ignoreMemoryAndUserDictionary: \(self.ignoreMemoryAndUserDictionary), fixedPrefix: \(String(describing: self.fixedPrefix)), normalizesUnfixedConstraintForJinen: \(self.normalizesUnfixedConstraintForJinen))"
        }

        var isEmpty: Bool {
            self.constraint.isEmpty && !self.hasEOS
        }
    }

    /// zenzaiシステムによる完全変換。
    func all_zenzai(
        _ inputData: ComposingText,
        zenz: Zenz,
        zenzaiCache: ZenzaiCache?,
        zenzaiMemoizationCache: ZenzaiMemoizationCache,
        inferenceLimit: Int,
        requestRichCandidates: Bool,
        personalizationMode: (mode: ConvertRequestOptions.ZenzaiMode.PersonalizationMode, base: EfficientNGram, personal: EfficientNGram)?,
        versionDependentConfig: ConvertRequestOptions.ZenzaiVersionDependentMode,
        dicdataStoreState: DicdataStoreState,
        wordProtection: ZenzaiWordProtection = ZenzaiWordProtection(),
        freeGeneration: Bool = false
    ) -> (result: LatticeNode, lattice: Lattice, cache: ZenzaiCache, freeGeneration: HazkeyFreeGenerationResult?) {
        // [Hazkey Community Patch]
        // 任意のCPU遅延期限 (HAZKEY_ZENZAI_DEADLINE_MS) の監視窓を開く
        ZenzInferencePerf.shared.beginDeadlineWindow()
        // [Hazkey Community Patch]
        // jinen (Qwen3) はNFKC正規化空間で出力するため、辞書表記との制約比較をNFKC正規化して行う (fixRequired/wholeResultの空振り防止)
        let isJinen = zenz.isJinenModel
        let latticeInputData = Self.zenzaiLatticeInputData(for: inputData)
        let zenzInputCursorPosition = Self.zenzaiInputCursorPosition(for: inputData)
        let inputStyle = inputData.input.last?.inputStyle ?? .direct
        // [Hazkey Community Patch] 自由生成の可否を要求開始時に確定する (推論期限ありはOFFと同じ経路)
        let freeGenerationSkipReason: HazkeyFreeGenerationResult.SkipReason? = if !freeGeneration {
            nil
        } else if !isJinen {
            .unsupportedModel
        } else if ZenzInferencePerf.shared.deadlineNanoseconds != nil {
            .deadlineConfigured
        } else {
            nil
        }
        let freeGenerationCollector: HazkeyArgmaxCollector? = freeGeneration && freeGenerationSkipReason == nil
            ? HazkeyArgmaxCollector()
            : nil

        // [Hazkey Community Patch]
        /// 集めた証明で自由生成を実行する
        ///
        /// - Parameters:
        ///   - bestCandidateText: ドラフトに渡す最良候補 (候補尽きは空)
        ///   - trigger: 通常評価の終了理由
        /// - Returns: 自由生成の結果 (未要求時はnil)
        func hazkeyRunFreeGeneration(bestCandidateText: String, trigger: HazkeyFreeGenerationResult.Trigger) -> HazkeyFreeGenerationResult? {
            guard freeGeneration else {
                return nil
            }
            if let freeGenerationSkipReason {
                return HazkeyFreeGenerationResult.skipped(freeGenerationSkipReason)
            }
            guard let collector = freeGenerationCollector else {
                return nil
            }
            if collector.isNonFinite {
                var result = HazkeyFreeGenerationResult.skipped(.nonFinite)
                result.collectedProof = collector.evaluationCount > 0
                result.trigger = trigger
                return result
            }
            // 最良候補の全トークンが最大と一致するなら生成しない (EOSは未確認)
            if trigger == .satisfied, !collector.isNoProof,
               let lastProof = collector.lastProof, lastProof.coversCandidate {
                var result = HazkeyFreeGenerationResult.skipped(.coveredWithoutEOS)
                result.collectedProof = true
                result.trigger = trigger
                return result
            }
            let proof = collector.isNoProof ? nil : collector.mergedProof
            var result = zenz.hazkeyFreeGenerate(
                convertTarget: inputData.convertTarget,
                convertTargetCursorPosition: zenzInputCursorPosition,
                versionDependentConfig: versionDependentConfig,
                proof: proof,
                draftText: bestCandidateText
            )
            result.collectedProof = collector.evaluationCount > 0
            result.trigger = trigger
            return result
        }

        // [Hazkey Community Patch]
        /// 自由生成を実行しなかった結果を作る
        ///
        /// - Parameter reason: 未実行の理由
        /// - Returns: 未実行の結果 (未要求時はnil)
        func hazkeySkippedFreeGeneration(_ reason: HazkeyFreeGenerationResult.SkipReason) -> HazkeyFreeGenerationResult? {
            guard freeGeneration else {
                return nil
            }
            if let freeGenerationSkipReason {
                return HazkeyFreeGenerationResult.skipped(freeGenerationSkipReason)
            }
            var result = HazkeyFreeGenerationResult.skipped(reason)
            result.collectedProof = (freeGenerationCollector?.evaluationCount ?? 0) > 0
            return result
        }
        // [Hazkey Community Patch]
        // 保護する学習語が前回と異なる場合は、前回の制約を引き継がない
        let zenzaiCache = zenzaiCache?.adoptingWordProtection(wordProtection)
        let defersEvaluationForPendingInput = !requestRichCandidates
            && personalizationMode == nil
            && self.resolvePredictiveInputSource(
                composingText: inputData,
                inputStyle: inputStyle
            ).droppedSuffixCount > 0
        var constraint = zenzaiCache?.getNewConstraint(
            for: latticeInputData,
            userDictionaryIndex: dicdataStoreState.dynamicUserDictionaryIndex,
            protection: wordProtection,
            normalizesUnfixedConstraintForJinen: isJinen
        ) ?? PrefixConstraint([], normalizesUnfixedConstraintForJinen: isJinen)
        let prefixCandidate = zenzaiCache?.prefixCandidate(remainingIn: latticeInputData)
        let resolvedConversionCacheKey: ZenzResolvedConversionCacheKey? =
            if !requestRichCandidates,
               personalizationMode == nil,
               dicdataStoreState.canShareStaticConversionResults() {
                Self.resolvedConversionCacheKey(
                    for: inputData,
                    keyboardLanguage: dicdataStoreState.keyboardLanguage,
                    versionDependentConfig: versionDependentConfig,
                    prefixConstraint: constraint,
                    inferenceLimit: inferenceLimit
                )
            } else {
                nil
        }
        if let resolvedConversionCacheKey,
           let cached = zenzaiMemoizationCache.cachedResolvedConversion(
               for: resolvedConversionCacheKey
           ) {
            // 全文経路とは別にprocessResultが参照する先頭辞書ノードだけを復元する。
            // 可変な探索状態を持つラティス本体は共有しない。
            let lattice = Lattice(
                inputCount: latticeInputData.input.count,
                surfaceCount: latticeInputData.convertTarget.count,
                rawNodes: [
                    cached.resultLatticeHead.nodes.map {
                        LatticeNode(data: $0.data, range: $0.range)
                    }
                ]
            )
            let eosNode = LatticeNode.EOSNode
            eosNode.prevs = cached.resultPrevs
            let nextCache = zenzaiCache?.updatingResult(
                for: latticeInputData,
                constraint: cached.prefixConstraint,
                satisfyingCandidate: cached.satisfyingCandidate
            ) ?? ZenzaiCache(
                latticeInputData,
                constraint: cached.prefixConstraint,
                satisfyingCandidate: cached.satisfyingCandidate,
                evaluatedSatisfyingCandidate: cached.satisfyingCandidate
            )
            // [Hazkey Community Patch]
            // 次の要求で保護の違いを判定できるよう、今回の保護を記録する
            var protectedNextCache = nextCache
            protectedNextCache.wordProtection = wordProtection
            return (
                eosNode,
                lattice,
                protectedNextCache,
                hazkeyRunFreeGeneration(bestCandidateText: cached.satisfyingCandidate.text, trigger: .resolvedCache)
            )
        }
        debug("initial constraint", constraint)
        let eosNode = LatticeNode.EOSNode
        var lattice: Lattice = Lattice()
        var latticeIsComplete = true
        var constructedCandidates: [(RegisteredNode, Candidate)] = []
        var insertedCandidates: [(RegisteredNode, Candidate)] = []
        func makeCache(
            constraint: PrefixConstraint,
            satisfyingCandidate: Candidate?,
            evaluatedSatisfyingCandidate: Candidate? = nil
        ) -> ZenzaiCache {
            var cache = ZenzaiCache(
                latticeInputData,
                constraint: constraint,
                satisfyingCandidate: satisfyingCandidate,
                evaluatedSatisfyingCandidate: evaluatedSatisfyingCandidate,
                prefixCandidate: prefixCandidate,
                lattice: latticeIsComplete ? lattice : nil
            )
            // [Hazkey Community Patch]
            // 次の要求で保護の違いを判定できるよう、今回の保護を記録する
            cache.wordProtection = wordProtection
            return cache
        }
        defer {
            eosNode.prevs = insertedCandidates.map(\.0)
        }
        var inferenceLimit = inferenceLimit
        var draftIteration = 0
        // Only reuse an evaluated prefix within this search. Prediction can evaluate the
        // same reading under a different constraint using the same model context.
        var previousEvaluationPrompt: String?
        while true {
            let start = Date()
            // 学習・ユーザ辞書・personalizationの影響がなく、入力と制約が完全一致する
            // 初回draftだけを共有する。後続draftは直前の探索状態に依存するため対象外。
            let draftCacheKey: ZenzDraftConversionCacheKey? = if draftIteration == 0,
                                                                 !requestRichCandidates,
                                                                 personalizationMode == nil,
                                                                 dicdataStoreState.canShareStaticConversionResults() {
                ZenzDraftConversionCacheKey(
                    input: latticeInputData.input,
                    convertTarget: latticeInputData.convertTarget,
                    convertTargetCursorPosition: zenzInputCursorPosition,
                    keyboardLanguage: dicdataStoreState.keyboardLanguage,
                    versionDependentConfig: versionDependentConfig,
                    prefixConstraint: constraint
                )
            } else {
                nil
            }
            let cachedDraft = draftCacheKey.flatMap {
                zenzaiMemoizationCache.cachedDraftConversion(for: $0)
            }
            let preprocessedLattice: Lattice?
            if cachedDraft != nil {
                preprocessedLattice = nil
            } else if !lattice.isEmpty {
                // 今回の`all_zenzai`の呼び出し内部で使われているキャッシュ（lattice）が存在する場合はそちらを優先する
                lattice.resetNodeStates()
                preprocessedLattice = lattice
            } else {
                // latticeがまだemptyの場合、zenzaiCache側に存在するキャッシュの活用を試みる
                preprocessedLattice = zenzaiCache?.getPreprocessedLattice(
                    for: latticeInputData,
                    kanaKanji: self,
                    dicdataStoreState: dicdataStoreState
                )
            }
            let draftResult: (result: LatticeNode, lattice: Lattice)
            let draftStartedAt = ZenzInferencePerf.shared.now()
            if let cachedDraft {
                let cachedLattice = Lattice(
                    inputCount: latticeInputData.input.count,
                    surfaceCount: latticeInputData.convertTarget.count,
                    rawNodes: [
                        cachedDraft.resultLatticeHead.nodes.map {
                            LatticeNode(data: $0.data, range: $0.range)
                        }
                    ]
                )
                let cachedResult = LatticeNode.EOSNode
                cachedResult.prevs = cachedDraft.resultPrevs
                draftResult = (cachedResult, cachedLattice)
                // processResultが参照する先頭ノードだけを復元しているため、
                // 後続draftのpreprocessed latticeとしては利用できない。
                latticeIsComplete = false
            } else if constraint.isEmpty {
                draftResult = self.kana2lattice_all(
                    latticeInputData,
                    N_best: 2,
                    needTypoCorrection: false,
                    preprocessedLattice: preprocessedLattice,
                    dicdataStoreState: dicdataStoreState
                )
            } else {
                // rich候補を要求しない通常モードでは最良経路しか消費しない。
                // rich候補用の代替制約探索では従来どおり3-bestを保持する。
                let constrainedNBest = requestRichCandidates ? 3 : 1
                draftResult = self.kana2lattice_all_with_prefix_constraint(
                    latticeInputData,
                    N_best: constrainedNBest,
                    constraint: constraint,
                    preprocessedLattice: preprocessedLattice,
                    dicdataStoreState: dicdataStoreState
                )
            }
            if cachedDraft == nil {
                let draftNanoseconds = ZenzInferencePerf.shared.elapsed(since: draftStartedAt)
                ZenzInferencePerf.shared.count {
                    $0.draftCount += 1
                    $0.draftNanoseconds &+= draftNanoseconds
                }
            }
            if let draftCacheKey, cachedDraft == nil {
                zenzaiMemoizationCache.cacheDraftConversion(
                    ZenzDraftConversion(
                        resultPrevs: draftResult.result.prevs,
                        resultLatticeHead: ZenzResolvedLatticeHead(
                            nodes: draftResult.lattice[
                                index: .bothIndex(inputIndex: 0, surfaceIndex: 0)
                            ].map {
                                ZenzResolvedLatticeNode(data: $0.data, range: $0.range)
                            }
                        )
                    ),
                    for: draftCacheKey
                )
            }
            if lattice.isEmpty {
                // 初回のみ
                lattice = draftResult.lattice
            }
            let candidates = draftResult.result.getCandidateData().map(self.processClauseCandidate)
            constructedCandidates.append(contentsOf: zip(draftResult.result.prevs, candidates))
            var best: (Int, Candidate)?
            for (i, cand) in candidates.enumerated() {
                if let (_, c) = best, cand.value > c.value {
                    best = (i, cand)
                } else if best == nil {
                    best = (i, cand)
                }
            }
            draftIteration += 1
            guard var (index, candidate) = best else {
                debug("best was not found!")
                // Emptyの場合
                // 制約が満たせない場合は無視する
                return (
                    eosNode,
                    lattice,
                    makeCache(
                        constraint: PrefixConstraint([], normalizesUnfixedConstraintForJinen: isJinen),
                        satisfyingCandidate: nil
                    ),
                    // [Hazkey Community Patch] 評価後に候補が尽きたら自由生成し、評価前から無ければ見送る
                    draftIteration > 1
                        ? hazkeyRunFreeGeneration(bestCandidateText: "", trigger: .candidatesExhausted)
                        : hazkeySkippedFreeGeneration(.noCandidates)
                )
            }

            debug("Constrained draft modeling", -start.timeIntervalSinceNow)
            reviewLoop: while true {
                // resultsを更新
                // ここでN-Bestも並び変えていることになる
                insertedCandidates.insert((draftResult.result.prevs[index], candidate), at: 0)
                if inferenceLimit == 0 {
                    debug("inference limit! \(candidate.text) is used for excuse")
                    // When inference occurs more than maximum times, then just return result at this point
                    // [Hazkey Community Patch] 推論上限時も期限内なら自由生成する
                    let freeGenerationResult: HazkeyFreeGenerationResult?
                    if !freeGeneration {
                        freeGenerationResult = nil
                    } else if ZenzInferencePerf.shared.deadlineExpired() {
                        freeGenerationResult = hazkeySkippedFreeGeneration(.deadlineExpired)
                    } else {
                        freeGenerationResult = hazkeyRunFreeGeneration(bestCandidateText: candidate.text, trigger: .inferenceLimit)
                    }
                    return (eosNode, lattice, makeCache(constraint: constraint, satisfyingCandidate: candidate), freeGenerationResult)
                }
                // [Hazkey Community Patch]
                // 任意のCPU遅延期限 (HAZKEY_ZENZAI_DEADLINE_MS) が切れたら非ニューラル候補へフォールバックする
                // 直前のinferenceLimit==0分岐と同じ早期復帰の形を取る
                if ZenzInferencePerf.shared.deadlineExpired() {
                    debug("HAZKEY_ZENZAI_DEADLINE_MS exceeded! \(candidate.text) is used for excuse")
                    return (eosNode, lattice, makeCache(constraint: constraint, satisfyingCandidate: candidate), hazkeySkippedFreeGeneration(.deadlineExpired))
                }
                if defersEvaluationForPendingInput {
                    // ローマ字表で未確定のsuffixは、次のキーでかなへ置換される。
                    // モデルが未確定ASCIIを評価しても結果を再利用できないため、
                    // かな列が確定するまで評価を省略する。未評価のdraftは制約へ
                    // 昇格させず、現在の入力にも適用できた直前のLM承認候補だけを
                    // stable prefixとして引き継ぐ。
                    let evaluatedCandidate = constraint.isEmpty
                        ? nil
                        : zenzaiCache?.evaluatedSatisfyingCandidate
                    return (
                        eosNode,
                        lattice,
                        makeCache(
                            constraint: constraint,
                            satisfyingCandidate: evaluatedCandidate,
                            evaluatedSatisfyingCandidate: evaluatedCandidate
                        ),
                        hazkeySkippedFreeGeneration(.pendingInput)
                    )
                }
                let reviewResult = zenz.candidateEvaluate(
                    convertTarget: inputData.convertTarget,
                    convertTargetCursorPosition: zenzInputCursorPosition,
                    candidates: [candidate],
                    requestRichCandidates: requestRichCandidates,
                    prefixConstraint: constraint,
                    personalizationMode: personalizationMode,
                    versionDependentConfig: versionDependentConfig,
                    memoizationCache: zenzaiMemoizationCache,
                    wordProtection: wordProtection,
                    previousEvaluationPrompt: &previousEvaluationPrompt,
                    argmaxCollector: freeGenerationCollector
                )
                inferenceLimit -= 1
                ZenzInferencePerf.shared.count { $0.evaluationCount += 1 }
                let nextAction = self.review(
                    candidateIndex: index,
                    candidates: candidates,
                    reviewResult: reviewResult,
                    constraint: &constraint,
                    isJinen: isJinen,
                    wordProtection: wordProtection
                )
                switch nextAction {
                case .return(let constraint, let alternativeConstraints, let kind):
                    if requestRichCandidates {
                        // alternativeConstraintsに従い、insertedCandidatesにデータを追加する
                        for alternativeConstraint in alternativeConstraints.reversed() where alternativeConstraint.probabilityRatio > 0.25 {
                            let normalizedAlternativeConstraint = Self.normalizedZenzConstraint(
                                alternativeConstraint.prefixConstraint,
                                defaultHasEOS: false,
                                ignoreMemoryAndUserDictionary: false,
                                normalizesUnfixedConstraintForJinen: isJinen
                            )
                            // constructed candidatesのうちalternativeConstraint.prefixConstraintを満たすものを列挙する
                            let mostLiklyCandidate = constructedCandidates.filter {
                                self.candidate($0.1, satisfies: normalizedAlternativeConstraint, isJinen: isJinen)
                            }.max {
                                $0.1.value < $1.1.value
                            }
                            if let mostLiklyCandidate {
                                // 0番目は最良候補
                                insertedCandidates.insert(mostLiklyCandidate, at: 1)
                            } else if alternativeConstraint.probabilityRatio > 0.5 {
                                // 十分に高い確率の場合、変換器を実際に呼び出して候補を作ってもらう
                                lattice.resetNodeStates()
                                let alternativeDraftStartedAt = ZenzInferencePerf.shared.now()
                                let draftResult = self.kana2lattice_all_with_prefix_constraint(
                                    latticeInputData,
                                    N_best: 3,
                                    constraint: normalizedAlternativeConstraint,
                                    preprocessedLattice: lattice,
                                    dicdataStoreState: dicdataStoreState
                                )
                                let alternativeDraftNanoseconds = ZenzInferencePerf.shared.elapsed(since: alternativeDraftStartedAt)
                                ZenzInferencePerf.shared.count {
                                    $0.alternativeDraftCount += 1
                                    $0.draftNanoseconds &+= alternativeDraftNanoseconds
                                }
                                let candidates = draftResult.result.getCandidateData().map(self.processClauseCandidate)
                                let best: (Int, Candidate)? = candidates.enumerated().reduce(into: (Int, Candidate)?.none) { best, pair in
                                    if let (_, c) = best, pair.1.value > c.value {
                                        best = pair
                                    } else if best == nil {
                                        best = pair
                                    }
                                }
                                if let (index, candidate) = best {
                                    insertedCandidates.insert((draftResult.result.prevs[index], candidate), at: 1)
                                }
                            }
                        }
                    }
                    switch kind {
                    case .satisfied:
                        if let resolvedConversionCacheKey,
                           insertedCandidates.allSatisfy({
                               $0.1.data.allSatisfy {
                                   $0.metadata.isDisjoint(
                                       with: [.isLearned, .isFromUserDictionary]
                                   )
                               }
                           }) {
                            zenzaiMemoizationCache.cacheResolvedConversion(
                                ZenzResolvedConversion(
                                    resultPrevs: insertedCandidates.map(\.0),
                                    resultLatticeHead: ZenzResolvedLatticeHead(
                                        nodes: lattice[
                                            index: .bothIndex(inputIndex: 0, surfaceIndex: 0)
                                        ].map {
                                            ZenzResolvedLatticeNode(
                                                data: $0.data,
                                                range: $0.range
                                            )
                                        }
                                    ),
                                    prefixConstraint: constraint,
                                    satisfyingCandidate: candidate
                                ),
                                for: resolvedConversionCacheKey
                            )
                        }
                        return (
                            eosNode,
                            lattice,
                            makeCache(
                                constraint: constraint,
                                satisfyingCandidate: candidate,
                                evaluatedSatisfyingCandidate: candidate
                            ),
                            hazkeyRunFreeGeneration(bestCandidateText: candidate.text, trigger: .satisfied)
                        )
                    case .sameConstraint:
                        // [Hazkey Community Patch] 同じ制約の打ち切りでも自由生成する
                        return (
                            eosNode,
                            lattice,
                            makeCache(constraint: constraint, satisfyingCandidate: nil),
                            hazkeyRunFreeGeneration(bestCandidateText: candidate.text, trigger: .sameConstraint)
                        )
                    case .evaluationError:
                        // [Hazkey Community Patch] 評価失敗時は自由生成しない
                        return (
                            eosNode,
                            lattice,
                            makeCache(constraint: constraint, satisfyingCandidate: nil),
                            hazkeySkippedFreeGeneration(.evaluationError)
                        )
                    }
                case .continue:
                    ZenzInferencePerf.shared.count { $0.redraftCount += 1 }
                    if !latticeIsComplete {
                        lattice = Lattice()
                        latticeIsComplete = true
                    }
                    break reviewLoop
                case .retry(let candidateIndex):
                    ZenzInferencePerf.shared.count { $0.retryCount += 1 }
                    index = candidateIndex
                    candidate = candidates[candidateIndex]
                }
            }
        }
    }

    // [Hazkey Community Patch]
    /// reviewが返す次の操作
    private enum NextAction {
        /// 探索を終えて結果を返す
        ///
        /// - Parameters:
        ///   - constraint: キャッシュに記録する制約
        ///   - alternativeConstraints: rich候補用の代替制約
        ///   - kind: 終了理由
        case `return`(constraint: PrefixConstraint, alternativeConstraints: [CandidateEvaluationResult.AlternativeConstraint], kind: ReturnKind)
        /// 制約を更新してやり直す
        case `continue`
        /// 別の候補を評価し直す
        case `retry`(candidateIndex: Int)
    }

    // [Hazkey Community Patch]
    /// 探索の終了理由 (自由生成の要否を分けるため評価失敗と同一制約打ち切りを区別する)
    private enum ReturnKind {
        /// 制約を満たす候補を採用
        case satisfied
        /// 評価に失敗
        case evaluationError
        /// 同じ制約が繰り返され打ち切り
        case sameConstraint
    }

    static func zenzaiLatticeInputData(for inputData: ComposingText) -> ComposingText {
        inputData.isAtEndIndex ? inputData : inputData.prefixToCursorPosition()
    }

    static func zenzaiInputCursorPosition(for inputData: ComposingText) -> Int? {
        inputData.isAtEndIndex ? nil : inputData.convertTargetCursorPosition
    }

    /// 解決済み変換キャッシュのキーを組み立てる
    ///
    /// ラティス入力 (カーソルまで) だけをキーにするとカーソルより前の読みが同じで右側の読みが違う入力が同じ結果を共有してしまうため評価に使った全文の読みも含める
    ///
    /// - Parameters:
    ///   - inputData: 変換対象の入力
    ///   - keyboardLanguage: キーボード言語
    ///   - versionDependentConfig: バージョン別モード
    ///   - prefixConstraint: 先頭制約
    ///   - inferenceLimit: 推論回数の上限
    /// - Returns: 解決済み変換キャッシュのキー
    /// - Note: [Hazkey Community Patch]
    static func resolvedConversionCacheKey(
        for inputData: ComposingText,
        keyboardLanguage: KeyboardLanguage,
        versionDependentConfig: ConvertRequestOptions.ZenzaiVersionDependentMode,
        prefixConstraint: PrefixConstraint,
        inferenceLimit: Int
    ) -> ZenzResolvedConversionCacheKey {
        let latticeInputData = Self.zenzaiLatticeInputData(for: inputData)
        return ZenzResolvedConversionCacheKey(
            input: latticeInputData.input,
            convertTarget: latticeInputData.convertTarget,
            convertTargetCursorPosition: Self.zenzaiInputCursorPosition(for: inputData),
            keyboardLanguage: keyboardLanguage,
            versionDependentConfig: versionDependentConfig,
            prefixConstraint: prefixConstraint,
            inferenceLimit: inferenceLimit,
            evaluationConvertTarget: inputData.convertTarget
        )
    }

    // [Hazkey Community Patch]
    /// 同じ制約が2回返ったとき、学習語の制約免除を外して再試行するか
    /// 保護する語 (ユーザ辞書の語と、要求で指定された学習語) を含む候補は再試行せず、既存の諦めの経路を使う
    static func retriesWithoutMemory(_ candidate: Candidate, constraint: PrefixConstraint, protection: ZenzaiWordProtection) -> Bool {
        !constraint.ignoreMemoryAndUserDictionary
            && candidate.data.contains(where: { $0.metadata.contains(.isLearned) })
            && !candidate.data.contains(where: protection.protects)
    }

    private func review(
        candidateIndex: Int,
        candidates: [Candidate],
        reviewResult: consuming CandidateEvaluationResult,
        constraint: inout PrefixConstraint,
        isJinen: Bool,
        wordProtection: ZenzaiWordProtection
    ) -> NextAction {
        switch reviewResult {
        case .error:
            // 何らかのエラーが発生
            debug("error")
            return .return(constraint: constraint, alternativeConstraints: [], kind: .evaluationError)
        case .pass(let score, let alternativeConstraints):
            // 合格
            debug("passed:", score)
            return .return(constraint: constraint, alternativeConstraints: alternativeConstraints, kind: .satisfied)
        case .fixRequired(let prefixConstraint):
            let newConstraint = Self.normalizedZenzConstraint(
                prefixConstraint,
                defaultHasEOS: false,
                ignoreMemoryAndUserDictionary: constraint.ignoreMemoryAndUserDictionary,
                fixedPrefix: constraint.fixedPrefix,
                normalizesUnfixedConstraintForJinen: isJinen
            )
            if constraint == newConstraint {
                if Self.retriesWithoutMemory(candidates[candidateIndex], constraint: constraint, protection: wordProtection) {
                    // [Hazkey Community Patch]
                    // 明示的に登録されたユーザ辞書候補を保持する
                    // 同じ制約の繰り返しはユーザ辞書エントリを含む場合既存の諦め経路を使い学習エントリだけがこのリトライを残す
                    // ignoreMemoryAndUserDictionaryでない場合、学習候補がモデルにリジェクトされた可能性を検討する
                    debug("same constraint (fixRequired), but retry without memory and user dictionary:", newConstraint)
                    constraint.ignoreMemoryAndUserDictionary = true
                    for (i, candidate) in candidates.indexed() where i != candidateIndex {
                        if self.candidate(candidate, satisfies: newConstraint, isJinen: isJinen) && self.heuristicRetryValidation(candidate.text) {
                            debug("found \(candidate.text) as another retry")
                            return .retry(candidateIndex: i)
                        }
                    }
                    return .continue
                } else {
                    // それ以外の場合で同じ制約が2回連続で出てきたら諦める
                    debug("same constraint (fixRequired):", newConstraint)
                    return .return(
                        constraint: PrefixConstraint([], normalizesUnfixedConstraintForJinen: isJinen),
                        alternativeConstraints: [],
                        kind: .sameConstraint
                    )
                }
            }
            // 制約が得られたので、更新する
            let isIncrementalUpdate = newConstraint.constraint.hasPrefix(constraint.constraint)
            constraint = newConstraint
            debug("update constraint:", constraint)
            if isIncrementalUpdate {
                // もし制約を満たす候補があるならそれを使って再レビューチャレンジを戦うことで、推論を減らせる
                // この処理の正当性は、prefix constraintが漸進的に更新され、candidatesの構築時に可能な候補がすべて確認されたことに由来する
                // このため、学習候補などが最終ドラフトとして採択され、prefix constraintが漸進的更新になっていない場合（!isIncrementalUpdate）この処理は行わない
                for (i, candidate) in candidates.indexed() where i != candidateIndex {
                    if self.candidate(candidate, satisfies: newConstraint, isJinen: isJinen) && self.heuristicRetryValidation(candidate.text) {
                        debug("found \(candidate.text) as another retry")
                        return .retry(candidateIndex: i)
                    }
                }
            }
            return .continue
        case .wholeResult(let wholeConstraint):
            let newConstraint = Self.normalizedZenzConstraint(
                Array(wholeConstraint.utf8),
                defaultHasEOS: true,
                ignoreMemoryAndUserDictionary: constraint.ignoreMemoryAndUserDictionary,
                fixedPrefix: constraint.fixedPrefix,
                normalizesUnfixedConstraintForJinen: isJinen
            )
            // 同じ制約が2回連続で出てきたら諦める
            if constraint == newConstraint {
                if Self.retriesWithoutMemory(candidates[candidateIndex], constraint: constraint, protection: wordProtection) {
                    // [Hazkey Community Patch]
                    // 明示的に登録されたユーザ辞書候補を保持する
                    // 同じ制約の繰り返しはユーザ辞書エントリを含む場合既存の諦め経路を使い学習エントリだけがこのリトライを残す
                    // ignoreMemoryAndUserDictionaryでない場合、学習候補がモデルにリジェクトされた可能性を検討する
                    debug("same constraint (wholeResult), but retry without memory and user dictionary:", constraint)
                    constraint.ignoreMemoryAndUserDictionary = true
                    for (i, candidate) in candidates.indexed() where i != candidateIndex {
                        if self.candidate(candidate, satisfies: newConstraint, isJinen: isJinen) && self.heuristicRetryValidation(candidate.text) {
                            debug("found \(candidate.text) as another retry")
                            return .retry(candidateIndex: i)
                        }
                    }
                    return .continue
                } else {
                    // それ以外の場合で同じ制約が2回連続で出てきたら諦める
                    debug("same constraint (wholeResult):", constraint)
                    return .return(
                        constraint: PrefixConstraint([], normalizesUnfixedConstraintForJinen: isJinen),
                        alternativeConstraints: [],
                        kind: .sameConstraint
                    )
                }
            }
            // 制約が得られたので、更新する
            debug("update whole constraint:", wholeConstraint)
            let isIncrementalUpdate = newConstraint.constraint.hasPrefix(constraint.constraint)
            constraint = newConstraint
            if isIncrementalUpdate {
                // もし制約を満たす候補があるならそれを使って再レビューチャレンジを戦うことで、推論を減らせる
                // 上記と同様に、prefix constraintが漸進的更新になっていない場合（!isIncrementalUpdate）この処理は行わない
                for (i, candidate) in candidates.indexed() where i != candidateIndex {
                    if self.candidate(candidate, satisfies: newConstraint, isJinen: isJinen) && self.heuristicRetryValidation(candidate.text) {
                        debug("found \(candidate.text) as another retry")
                        return .retry(candidateIndex: i)
                    }
                }
            }
            return .continue
        }
    }

    static func normalizedZenzConstraint(
        _ constraintBytes: [UInt8],
        defaultHasEOS: Bool,
        ignoreMemoryAndUserDictionary: Bool,
        fixedPrefix: PrefixConstraint.FixedPrefix? = nil,
        normalizesUnfixedConstraintForJinen: Bool = false
    ) -> PrefixConstraint {
        // fixedPrefixの byte 数をそのまま引き継げるのは、ZenzCandidateEvaluator.evaluate が結果の先頭に固定された表記を戻すため
        if let prefix = self.prefixBeforeAlignmentSeparator(in: constraintBytes) {
            return PrefixConstraint(
                prefix,
                hasEOS: true,
                ignoreMemoryAndUserDictionary: ignoreMemoryAndUserDictionary,
                fixedPrefix: fixedPrefix,
                normalizesUnfixedConstraintForJinen: normalizesUnfixedConstraintForJinen
            )
        }
        return PrefixConstraint(
            constraintBytes,
            hasEOS: defaultHasEOS,
            ignoreMemoryAndUserDictionary: ignoreMemoryAndUserDictionary,
            fixedPrefix: fixedPrefix,
            normalizesUnfixedConstraintForJinen: normalizesUnfixedConstraintForJinen
        )
    }

    private static func prefixBeforeAlignmentSeparator(in bytes: [UInt8]) -> [UInt8]? {
        let separator = Array(ZenzPromptBuilder.alignmentSeparator.utf8)
        guard bytes.count >= separator.count else {
            return nil
        }
        for index in 0 ... (bytes.count - separator.count) {
            if bytes[index ..< index + separator.count].elementsEqual(separator) {
                return Array(bytes[..<index])
            }
        }
        return nil
    }

    // [Hazkey Community Patch]
    /// 候補が指定された先頭制約を満たすかを判定する
    ///
    /// Zenz系は生UTF-8で比較し、Jinen系はfixedPrefix区間だけ生UTF-8、残りのモデル制約区間をNFKC正規化して比較する
    ///
    /// ラティス構築側の制約照合と判定契約を一致させる
    ///
    /// - Parameters:
    ///   - candidate: 判定対象の変換候補
    ///   - constraint: 適用する先頭制約
    ///   - isJinen: Jinenモデル向けの比較を行うか
    /// - Returns: 候補が制約を満たす場合はtrue
    func candidate(_ candidate: Candidate, satisfies constraint: PrefixConstraint, isJinen: Bool = false) -> Bool {
        if !isJinen {
            // zenz は従来どおり生バイト比較 (挙動不変)。
            if constraint.hasEOS {
                return candidate.text.utf8.elementsEqual(constraint.constraint)
            } else {
                return candidate.text.utf8.hasPrefix(constraint.constraint)
            }
        }
        // [Hazkey Community Patch]
        // jinen (Qwen3) はNFKC正規化空間で出力するため、未固定部分だけNFKC正規化して比較し、fixedPrefixは生UTF-8を保持する
        if let fixedPrefix = constraint.fixedPrefix, fixedPrefix.byteCount > 0 {
            let fixedByteCount = min(fixedPrefix.byteCount, constraint.constraint.count)
            let fixedRawBytes = constraint.constraint.prefix(fixedByteCount)
            guard candidate.text.utf8.hasPrefix(fixedRawBytes) else {
                return false
            }
            let candidateRemainder = Self.normalizedNFKCBytes(Array(candidate.text.utf8.dropFirst(fixedByteCount)))
            let constraintRemainder = Self.normalizedNFKCBytes(Array(constraint.constraint.dropFirst(fixedByteCount)))
            if constraint.hasEOS {
                return candidateRemainder.elementsEqual(constraintRemainder)
            } else {
                return candidateRemainder.hasPrefix(constraintRemainder)
            }
        }
        let candidateBytes = Self.normalizedNFKCBytes(Array(candidate.text.utf8))
        let constraintBytes = Self.normalizedNFKCBytes(constraint.constraint)
        if constraint.hasEOS {
            return candidateBytes.elementsEqual(constraintBytes)
        } else {
            return candidateBytes.hasPrefix(constraintBytes)
        }
    }

    /// リトライの候補に対して恣意的なバリデーションを実施する
    private func heuristicRetryValidation(_ text: String) -> Bool {
        // 合成濁点・半濁点
        if text.unicodeScalars.contains("\u{3099}") || text.unicodeScalars.contains("\u{309A}") {
            return false
        }
        return true
    }
}
