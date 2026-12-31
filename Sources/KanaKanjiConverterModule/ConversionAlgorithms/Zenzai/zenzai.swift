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
            // [Hazkey Community Patch]
            prefixCandidates: [Candidate] = [],
            lattice: Lattice? = nil
        ) {
            self.inputData = inputData
            self.prefixConstraint = constraint
            self.satisfyingCandidate = satisfyingCandidate
            self.evaluatedSatisfyingCandidate = evaluatedSatisfyingCandidate
            // [Hazkey Community Patch]
            self.prefixCandidates = prefixCandidates
            self.cachedLattice = lattice
            self.cachedLatticeInputData = lattice == nil ? nil : inputData
        }

        // [Hazkey Community Patch]
        private init(
            _ inputData: ComposingText,
            constraint: PrefixConstraint,
            satisfyingCandidate: Candidate?,
            evaluatedSatisfyingCandidate: Candidate?,
            prefixCandidates: [Candidate],
            cachedLattice: Lattice?,
            cachedLatticeInputData: ComposingText?,
            wordProtection: ZenzaiWordProtection
        ) {
            self.inputData = inputData
            self.prefixConstraint = constraint
            self.satisfyingCandidate = satisfyingCandidate
            self.evaluatedSatisfyingCandidate = evaluatedSatisfyingCandidate
            self.prefixCandidates = prefixCandidates
            self.cachedLattice = cachedLattice
            self.cachedLatticeInputData = cachedLatticeInputData
            self.wordProtection = wordProtection
        }

        private var prefixConstraint: PrefixConstraint
        private var satisfyingCandidate: Candidate?
        private(set) var evaluatedSatisfyingCandidate: Candidate?
        // [Hazkey Community Patch]
        /// 固定した候補の段
        ///
        /// 後ろほど長く、各段の読みと表記は次の段の先頭に一致する
        private(set) var prefixCandidates: [Candidate]
        /// 入力の先頭が決まっている候補 (最も長い段)。読みが入力の先頭に残っている間、表記を固定部分にする。
        var prefixCandidate: Candidate? {
            self.prefixCandidates.last
        }
        private var inputData: ComposingText
        private var cachedLattice: Lattice?
        private var cachedLatticeInputData: ComposingText?
        // [Hazkey Community Patch]
        // このキャッシュの制約と確定候補を作成した要求で保護した学習語
        // 保護した語は評価せずに合格させ得るため、保護が異なる要求へ制約を引き継いではならない
        var wordProtection = ZenzaiWordProtection()
        // [Hazkey Community Patch]
        /// 候補が、探索を打ち切った時にモデルが認めていた先頭のみかどうか
        ///
        /// 入力全体の評価を終えていないため、末尾へ入力を加えた場合に限り引き継ぐ
        private(set) var isGiveUpPrefix = false

        // [Hazkey Community Patch]
        private func canCarryCandidate(to newInputData: ComposingText) -> Bool {
            !self.isGiveUpPrefix || newInputData.input.starts(with: self.inputData.input)
        }

        // [Hazkey Community Patch]
        /// 探索を打ち切った時に、最後に評価した候補のうちモデルが認めた先頭のみを持つコピーを返す
        ///
        /// - Parameters:
        ///   - candidate: 最後に評価した候補
        ///   - constraint: その評価でモデルが返した制約
        func givingUp(lastEvaluated candidate: Candidate?, constraint: PrefixConstraint) -> ZenzaiCache {
            let accepted = candidate.flatMap { Kana2Kanji.acceptedPrefix(of: $0, constraint: constraint) }
            var cache = self
            cache.satisfyingCandidate = accepted
            cache.evaluatedSatisfyingCandidate = accepted
            cache.isGiveUpPrefix = true
            return cache
        }

        // [Hazkey Community Patch]
        /// 評価を保留した時に、前回のキャッシュからモデルが認めた候補を引き継いだコピーを返す
        func carryingEvaluatedCandidate(from previous: ZenzaiCache?) -> ZenzaiCache {
            guard let previous,
                  let candidate = previous.evaluatedSatisfyingCandidate,
                  previous.canCarryCandidate(to: self.inputData) else {
                return self
            }
            var cache = self
            cache.satisfyingCandidate = candidate
            cache.evaluatedSatisfyingCandidate = candidate
            cache.isGiveUpPrefix = previous.isGiveUpPrefix
            return cache
        }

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
                // [Hazkey Community Patch]
                prefixCandidates: self.prefixCandidates(remainingIn: newInputData),
                cachedLattice: self.cachedLattice,
                cachedLatticeInputData: self.cachedLatticeInputData,
                // [Hazkey Community Patch]
                wordProtection: self.wordProtection
            )
        }

        /// 先頭の候補を設定し、以降の変換で先頭の制約として使う。
        /// 直近のラティスは差分構築用に保持する。
        ///
        /// - Note: [Hazkey Community Patch]
        ///   読みが新しい候補より短く、読みと表記が新しい候補の先頭に一致する段は残す
        func settingPrefixCandidate(_ candidate: Candidate) -> ZenzaiCache {
            // [Hazkey Community Patch]
            let reading = candidate.data.map(\.ruby).joined()
            let surface = candidate.data.map(\.word).joined()
            let earlierStages = self.prefixCandidates.filter {
                let stageReading = $0.data.map(\.ruby).joined()
                return stageReading.count < reading.count
                    && reading.hasPrefix(stageReading)
                    && surface.hasPrefix($0.data.map(\.word).joined())
            }
            return ZenzaiCache(
                self.inputData,
                constraint: self.prefixConstraint,
                satisfyingCandidate: candidate,
                evaluatedSatisfyingCandidate: candidate,
                prefixCandidates: earlierStages + [candidate],
                cachedLattice: self.cachedLattice,
                cachedLatticeInputData: self.cachedLatticeInputData,
                // [Hazkey Community Patch]
                wordProtection: self.wordProtection
            )
        }

        // [Hazkey Community Patch]
        /// 指定した段以外の固定と、外した表記を含み得る制約・評価済みの候補を捨てたコピーを返す
        ///
        /// 直近のラティスは差分構築用に保持する
        ///
        /// - Parameter keptStages: 残す段 (指定しない場合は全ての段を外す)
        func removingPrefixCandidate(keeping keptStages: [Candidate] = []) -> ZenzaiCache {
            ZenzaiCache(
                self.inputData,
                constraint: PrefixConstraint([]),
                satisfyingCandidate: nil,
                evaluatedSatisfyingCandidate: nil,
                prefixCandidates: keptStages,
                cachedLattice: self.cachedLattice,
                cachedLatticeInputData: self.cachedLatticeInputData,
                wordProtection: self.wordProtection
            )
        }

        // [Hazkey Community Patch]
        // 前のモデル状態で得た暫定制約と候補を捨てたコピーを返す
        // 固定した段、辞書ラティス、学習語の保護はそのまま再利用する
        func forDifferentHistory() -> ZenzaiCache {
            self.removingPrefixCandidate(keeping: self.prefixCandidates)
        }

        /// 明示的に受け入れた先頭候補のみを残し、他のキャッシュ内容を破棄したコピーを返す
        ///
        /// 補助辞書の切替等で辞書由来の変換結果が無効になる場合に使用し、制約と確定候補とラティスは捨てる
        ///
        /// - Returns: 受け入れた先頭候補のみを持つZenzaiCache
        /// - Note: [Hazkey Community Patch]
        func keepingOnlyAcceptedPrefix() -> ZenzaiCache {
            ZenzaiCache(
                self.inputData,
                constraint: PrefixConstraint([]),
                satisfyingCandidate: nil,
                evaluatedSatisfyingCandidate: nil,
                // [Hazkey Community Patch]
                prefixCandidates: self.prefixCandidates,
                cachedLattice: nil,
                cachedLatticeInputData: nil,
                wordProtection: self.wordProtection
            )
        }

        // [Hazkey Community Patch]
        /// 今回の要求で保護する学習語に合わせたキャッシュを返す
        ///
        /// 保護が前回と異なる場合は、明示的に受け入れた先頭候補のみを残す (keepingOnlyAcceptedPrefix())
        ///
        /// 前回のみ保護した語を含む制約を引き継ぐと、その語が評価されずに合格し得るため
        func adoptingWordProtection(_ protection: ZenzaiWordProtection) -> ZenzaiCache {
            guard self.wordProtection != protection else { return self }
            var cache = self.keepingOnlyAcceptedPrefix()
            cache.wordProtection = protection
            return cache
        }

        // [Hazkey Community Patch]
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
        /// DicdataStoreStateの持つユーザ辞書の索引を使用して制約を作成する
        ///
        /// 打鍵ごとにユーザ辞書の全件を走査しないため、変換ではこちらを使用する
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

        // [Hazkey Community Patch]
        /// 固定した候補の段のうち、読みが入力の先頭にそのまま残っているものを返す
        func prefixCandidates(remainingIn newInputData: ComposingText) -> [Candidate] {
            let reading = newInputData.convertTarget.toKatakana()
            return self.prefixCandidates.filter { reading.hasPrefix($0.data.map(\.ruby).joined()) }
        }

        /// 読みが入力の先頭にそのまま残っている最も長い段の候補。どの段も残っていなければ nil で、残っていない段は以降は引き継がない。
        func prefixCandidate(remainingIn newInputData: ComposingText) -> Candidate? {
            // [Hazkey Community Patch]
            self.prefixCandidates(remainingIn: newInputData).last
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
            // [Hazkey Community Patch]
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
            // ユーザ辞書の語は索引で、件数の少ない学習語は全件で調べ、前にある方を使用する
            let learnedWordElements = protection.learnedWordElements
            func wordStart(completedAfter evaluatedCount: Int) -> Int? {
                let starts = [
                    userDictionaryIndex.earliestWordStart(in: newReading, completedAfter: evaluatedCount),
                    Self.userDictionaryWordStart(in: newReading, completedAfter: evaluatedCount, userDictionary: learnedWordElements),
                ]
                return starts.compactMap { $0 }.min()
            }
            if let satisfyingCandidate, self.canCarryCandidate(to: newInputData) {
                let evaluatedReading = satisfyingCandidate.data.map(\.ruby).joined()
                // [Hazkey Community Patch]
                // 打ち切った探索では辞書の語を選ぶかの評価を終えていないため、評価済みの読みで始まる語も調べる
                let evaluatedCount = self.isGiveUpPrefix ? 0 : Self.commonPrefixCount(newReading, evaluatedReading)
                let cutoff = wordStart(completedAfter: evaluatedCount)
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
                        // 先頭側が一致しなくなった要素を飛ばして後ろの要素のみを制約先頭へ連結しないため、打ち切る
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
                // 制約を満たす候補が無い場合、制約には評価済みの読みの中で揃っていたユーザ辞書の語の表記も残り得る
                // 引き継ぐと上の分岐と同じく語が固定され得るため、評価済みの文字数を0として、評価済みの読みで始まる語も調べる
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
        // 前回の評価の後で読みが揃ったユーザ辞書の語の開始位置 (該当する語が無ければnil)
        // 前回の評価ではその語が候補に現れず、モデルに辞書の語として示されていない
        // そのまま前回の表記 (ひらがなのことが多い) を制約に残すと、制約がラティスからその語を締め出し、
        // 以後の評価でも語が候補に現れず、表記が固定される
        // 語の開始位置より前のみを制約に残し、語の部分はモデルに再評価させる
        static func userDictionaryWordStart(in reading: [Character], completedAfter evaluatedCount: Int, userDictionary: [DicdataElement]) -> Int? {
            var earliest: Int?
            for element in userDictionary {
                let ruby = Array(element.ruby)
                guard !ruby.isEmpty, ruby.count <= reading.count else {
                    continue
                }
                // 語の終端が前回の評価済みの読みを越える開始位置のみを調べる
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

        // [Hazkey Community Patch]
        /// 前回の入力とラティスから、新しい入力と一致する先頭の部分を切り出す
        ///
        /// 切る位置は、前回の入力でかなが完成している打鍵の境界に限る
        ///
        /// 数の語は直後が数字かどうかで変わるため、数字の直後では切らない
        private static func commonDraft(
            inputData: ComposingText, lattice: Lattice, newInputData: ComposingText
        ) -> (inputData: ComposingText, lattice: Lattice) {
            let commonInputCount = zip(inputData.input, newInputData.input).prefix { $0 == $1 }.count
            guard commonInputCount < inputData.input.count else { return (inputData, lattice) }
            let boundaries = inputData.inputIndexToSurfaceIndexMap()
            let surface = Array(inputData.convertTarget)
            for inputCount in stride(from: commonInputCount, to: 0, by: -1) {
                guard let surfaceCount = boundaries[inputCount], surfaceCount > 0,
                      !surface[surfaceCount - 1].isNumber else { continue }
                var common = ComposingText()
                common.insertAtCursorPosition(Array(inputData.input.prefix(inputCount)))
                if common.convertTarget == inputData.convertTarget.prefix(surfaceCount) {
                    return (common, lattice.prefix(inputCount: inputCount, surfaceCount: surfaceCount))
                }
            }
            return (inputData, lattice)
        }

        func getPreprocessedLattice(for newInputData: ComposingText, kanaKanji: Kana2Kanji, dicdataStoreState: DicdataStoreState) -> Lattice? {
            guard let cachedLattice, let cachedLatticeInputData else { return nil }

            // 同じComposingTextなら既存のlatticeをそのまま返す
            if newInputData.input == cachedLatticeInputData.input
                && newInputData.convertTarget == cachedLatticeInputData.convertTarget {
                cachedLattice.resetNodeStates()
                return cachedLattice
            }

            // [Hazkey Community Patch]
            // 途中の打鍵が変わった場合は、変わらない先頭のラティスのみを引き継ぐ
            let common = Self.commonDraft(
                inputData: cachedLatticeInputData, lattice: cachedLattice, newInputData: newInputData
            )

            // 逐次入力の場合は差分更新でlatticeを構築
            return kanaKanji.buildLatticeWithIncrementalCache(
                inputData: newInputData,
                inputCount: newInputData.input.count,
                surfaceCount: newInputData.convertTarget.count,
                incrementalCacheInfo: common,
                dicdataStoreState: dicdataStoreState
            )
        }
    }

    // [Hazkey Community Patch]
    /// Zenzaiの評価・再試行・制約の引き継ぎで、ユーザ辞書の語と同じく扱う語
    ///
    /// ユーザ辞書の語は常に、学習語は要求で指定された読みと表記のもののみを保護する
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

        // [Hazkey Community Patch]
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
        defersEvaluationForPendingInput: Bool,
        personalizationMode: (mode: ConvertRequestOptions.ZenzaiMode.PersonalizationMode, base: EfficientNGram, personal: EfficientNGram)?,
        versionDependentConfig: ConvertRequestOptions.ZenzaiVersionDependentMode,
        dicdataStoreState: DicdataStoreState,
        wordProtection: ZenzaiWordProtection = ZenzaiWordProtection(),
        checkpointID: ZenzEvaluationHistoryKey = .none,
        preferredLearnedTerms: Set<ZenzaiCheckpointTerm> = [],
        readingComposition: UInt64? = nil
    ) -> (result: LatticeNode, lattice: Lattice, cache: ZenzaiCache) {
        // [Hazkey Community Patch]
        // 任意のCPU遅延期限 (HAZKEY_ZENZAI_DEADLINE_MS) の監視窓を開く
        ZenzInferencePerf.shared.beginDeadlineWindow()
        // [Hazkey Community Patch]
        // 長文で遅くなる箇所を切り分けるための計測
        let searchStartedAt = ZenzInferencePerf.shared.now()
        defer {
            let nanoseconds = ZenzInferencePerf.shared.elapsed(since: searchStartedAt)
            ZenzInferencePerf.shared.count {
                $0.readingLength = max($0.readingLength, inputData.convertTarget.count)
                $0.zenzaiSearchNanoseconds &+= nanoseconds
            }
        }
        // [Hazkey Community Patch]
        // jinen (Qwen3) はNFKC正規化空間で出力するため、辞書表記との制約比較をNFKC正規化して行う (評価で返る先頭部分の制約と全文の制約の空振り防止)
        let isJinen = zenz.isJinenModel
        let latticeInputData = Self.zenzaiLatticeInputData(for: inputData)
        let zenzInputCursorPosition = Self.zenzaiInputCursorPosition(for: inputData)
        // [Hazkey Community Patch]
        // 保護する学習語が前回と異なる場合は、前回の制約を引き継がない
        let zenzaiCache = zenzaiCache?.adoptingWordProtection(wordProtection)
        let constraintStartedAt = ZenzInferencePerf.shared.now()
        var constraint = zenzaiCache?.getNewConstraint(
            for: latticeInputData,
            userDictionaryIndex: dicdataStoreState.dynamicUserDictionaryIndex,
            protection: wordProtection,
            normalizesUnfixedConstraintForJinen: isJinen
        ) ?? PrefixConstraint([], normalizesUnfixedConstraintForJinen: isJinen)
        let constraintNanoseconds = ZenzInferencePerf.shared.elapsed(since: constraintStartedAt)
        ZenzInferencePerf.shared.count { $0.constraintNanoseconds &+= constraintNanoseconds }
        // [Hazkey Community Patch]
        let prefixCandidates = zenzaiCache?.prefixCandidates(remainingIn: latticeInputData) ?? []
        // [Hazkey Community Patch]
        // 鍵は優先する訂正語を含まないため、優先語がある要求はキャッシュを使用しない
        let resolvedConversionCacheKey: ZenzResolvedConversionCacheKey? =
            if !requestRichCandidates,
               preferredLearnedTerms.isEmpty,
               personalizationMode == nil,
               dicdataStoreState.canShareStaticConversionResults() {
                Self.resolvedConversionCacheKey(
                    for: inputData,
                    keyboardLanguage: dicdataStoreState.keyboardLanguage,
                    versionDependentConfig: versionDependentConfig,
                    prefixConstraint: constraint,
                    inferenceLimit: inferenceLimit,
                    checkpointID: checkpointID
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
            // 次の要求で保護の違いを判定するため、今回の保護を記録する
            var protectedNextCache = nextCache
            protectedNextCache.wordProtection = wordProtection
            return (
                eosNode,
                lattice,
                protectedNextCache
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
                // [Hazkey Community Patch]
                prefixCandidates: prefixCandidates,
                lattice: latticeIsComplete ? lattice : nil
            )
            // [Hazkey Community Patch]
            // 次の要求で保護の違いを判定するため、今回の保護を記録する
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
        // [Hazkey Community Patch]
        // モデルの制約を満たす候補を作成できない場合に、最後に評価した候補のうちモデルが認めた先頭を次の入力へ引き継ぐ
        // 制約を全て捨てると、長文では次の入力から先頭の評価をやり直し続ける
        var lastEvaluatedCandidate: Candidate?
        func makeGiveUpCache() -> ZenzaiCache {
            makeCache(
                constraint: PrefixConstraint([], normalizesUnfixedConstraintForJinen: isJinen),
                satisfyingCandidate: nil
            ).givingUp(lastEvaluated: lastEvaluatedCandidate, constraint: constraint)
        }
        while true {
            let start = Date()
            // 学習・ユーザ辞書・personalizationの影響がなく、入力と制約が完全一致する
            // 初回draftだけを共有する。後続draftは直前の探索状態に依存するため対象外。
            // [Hazkey Community Patch]
            // 優先する訂正語がある要求は辞書の状態が異なるため、下書きを共有しない
            let draftCacheKey: ZenzDraftConversionCacheKey? = if draftIteration == 0,
                                                                 !requestRichCandidates,
                                                                 preferredLearnedTerms.isEmpty,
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
            let prepareStartedAt = ZenzInferencePerf.shared.now()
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
            let prepareNanoseconds = ZenzInferencePerf.shared.elapsed(since: prepareStartedAt)
            ZenzInferencePerf.shared.count { $0.latticePrepareNanoseconds &+= prepareNanoseconds }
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
                // [Hazkey Community Patch]
                draftResult = self.kana2lattice_all(
                    latticeInputData,
                    N_best: preferredLearnedTerms.isEmpty ? 2 : 3,
                    needTypoCorrection: false,
                    preprocessedLattice: preprocessedLattice,
                    reusesForwardStates: true,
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
            let buildStartedAt = ZenzInferencePerf.shared.now()
            let candidates = draftResult.result.getCandidateData().map(self.processClauseCandidate)
            let buildNanoseconds = ZenzInferencePerf.shared.elapsed(since: buildStartedAt)
            ZenzInferencePerf.shared.count { $0.candidateBuildNanoseconds &+= buildNanoseconds }
            constructedCandidates.append(contentsOf: zip(draftResult.result.prevs, candidates))
            // 最初の下書きは適用できる訂正語の表記を優先し、文脈での評価はモデルが行う
            let preferLearned = !preferredLearnedTerms.isEmpty && draftIteration == 0 && constraint.isEmpty
            var best: (Int, Candidate)?
            var bestPriority = false
            for (i, cand) in candidates.enumerated() {
                let preferred = preferLearned && cand.data.contains {
                    preferredLearnedTerms.contains(.init(reading: $0.ruby, surface: $0.word))
                }
                if let (_, c) = best {
                    if (preferred && !bestPriority) || (preferred == bestPriority && cand.value > c.value) {
                        best = (i, cand)
                        bestPriority = preferred
                    }
                } else {
                    best = (i, cand)
                    bestPriority = preferred
                }
            }
            draftIteration += 1
            guard var (index, candidate) = best else {
                debug("best was not found!")
                if !constraint.isEmpty {
                    ZenzInferencePerf.shared.count { $0.constraintGiveUpCount += 1 }
                }
                // Emptyの場合
                // 制約が満たせない場合は無視する
                return (eosNode, lattice, makeGiveUpCache())
            }

            debug("Constrained draft modeling", -start.timeIntervalSinceNow)
            reviewLoop: while true {
                // resultsを更新
                // ここでN-Bestも並び変えていることになる
                insertedCandidates.insert((draftResult.result.prevs[index], candidate), at: 0)
                if inferenceLimit == 0 {
                    debug("inference limit! \(candidate.text) is used for excuse")
                    // When inference occurs more than maximum times, then just return result at this point
                    return (eosNode, lattice, makeCache(constraint: constraint, satisfyingCandidate: candidate))
                }
                // [Hazkey Community Patch]
                // 任意のCPU遅延期限 (HAZKEY_ZENZAI_DEADLINE_MS) が切れたら非ニューラル候補へフォールバックする
                // 直前の推論回数の残りが0の場合の分岐と同じ早期復帰の形を取る
                if ZenzInferencePerf.shared.deadlineExpired() {
                    debug("HAZKEY_ZENZAI_DEADLINE_MS exceeded! \(candidate.text) is used for excuse")
                    return (eosNode, lattice, makeCache(constraint: constraint, satisfyingCandidate: candidate))
                }
                if defersEvaluationForPendingInput {
                    // ローマ字表で未確定のsuffixは、次のキーでかなへ置換される。
                    // モデルが未確定ASCIIを評価しても結果を再利用できないため、
                    // かな列が確定するまで評価を省略する。未評価のdraftは制約へ
                    // 昇格させず、現在の入力にも適用できた直前のLM承認候補だけを
                    // stable prefixとして引き継ぐ。
                    // [Hazkey Community Patch]
                    let cache = makeCache(constraint: constraint, satisfyingCandidate: nil)
                    return (
                        eosNode,
                        lattice,
                        constraint.isEmpty ? cache : cache.carryingEvaluatedCandidate(from: zenzaiCache)
                    )
                }
                let evaluationStartedAt = ZenzInferencePerf.shared.now()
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
                    readingComposition: readingComposition,
                    previousEvaluationPrompt: &previousEvaluationPrompt
                )
                inferenceLimit -= 1
                lastEvaluatedCandidate = candidate
                let evaluationNanoseconds = ZenzInferencePerf.shared.elapsed(since: evaluationStartedAt)
                ZenzInferencePerf.shared.count {
                    $0.evaluationCount += 1
                    $0.evaluationNanoseconds &+= evaluationNanoseconds
                }
                let nextAction = self.review(
                    candidateIndex: index,
                    candidates: candidates,
                    reviewResult: reviewResult,
                    constraint: &constraint,
                    isJinen: isJinen,
                    wordProtection: wordProtection
                )
                switch nextAction {
                case .return(let constraint, let alternativeConstraints, let satisfied):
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
                                let alternativeBuildStartedAt = ZenzInferencePerf.shared.now()
                                let candidates = draftResult.result.getCandidateData().map(self.processClauseCandidate)
                                let alternativeBuildNanoseconds = ZenzInferencePerf.shared.elapsed(since: alternativeBuildStartedAt)
                                ZenzInferencePerf.shared.count { $0.candidateBuildNanoseconds &+= alternativeBuildNanoseconds }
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
                    if satisfied {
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
                            )
                        )
                    } else {
                        return (eosNode, lattice, makeCache(constraint: constraint, satisfyingCandidate: nil))
                    }
                case .giveUp:
                    return (eosNode, lattice, makeGiveUpCache())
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

    private enum NextAction {
        case `return`(constraint: PrefixConstraint, alternativeConstraints: [CandidateEvaluationResult.AlternativeConstraint], satisfied: Bool)
        case `continue`
        /// モデルの制約を満たす候補を作成できないため、探索を打ち切る
        ///
        /// - Note: [Hazkey Community Patch]
        case giveUp
        case `retry`(candidateIndex: Int)
    }

    static func zenzaiLatticeInputData(for inputData: ComposingText) -> ComposingText {
        inputData.isAtEndIndex ? inputData : inputData.prefixToCursorPosition()
    }

    static func zenzaiInputCursorPosition(for inputData: ComposingText) -> Int? {
        inputData.isAtEndIndex ? nil : inputData.convertTargetCursorPosition
    }

    /// 解決済み変換キャッシュのキーを組み立てる
    ///
    /// ラティス入力 (カーソルまで) のみをキーにすると、カーソルより前の読みが同じで右側の読みが違う入力が同じ結果を共有するため、評価に使用した全文の読みも含める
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
        inferenceLimit: Int,
        checkpointID: ZenzEvaluationHistoryKey = .none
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
            evaluationConvertTarget: inputData.convertTarget,
            checkpointID: checkpointID
        )
    }

    // [Hazkey Community Patch]
    /// 同じ制約が2回返った時、学習語の制約免除を外して再試行するか
    ///
    /// 保護する語 (ユーザ辞書の語と、要求で指定された学習語) を含む候補は再試行せず、既存の諦めの経路を使用する
    static func retriesWithoutMemory(_ candidate: Candidate, constraint: PrefixConstraint, protection: ZenzaiWordProtection) -> Bool {
        !constraint.ignoreMemoryAndUserDictionary
            && candidate.data.contains(where: { $0.metadata.contains(.isLearned) })
            && !candidate.data.contains(where: protection.protects)
    }

    // [Hazkey Community Patch]
    /// 評価した候補のうち、モデルの制約と表記が一致する先頭の語のみを残す
    ///
    /// - Parameters:
    ///   - candidate: 最後に評価した候補
    ///   - constraint: その評価でモデルが返した制約
    /// - Returns: 制約と一致する先頭の語のみの候補 (1語も一致しない場合はnil)
    static func acceptedPrefix(of candidate: Candidate, constraint: PrefixConstraint) -> Candidate? {
        let fixedByteCount = min(constraint.fixedPrefix?.byteCount ?? 0, constraint.constraint.count)
        let expected = Self.effectiveConstraintBytes(for: constraint, fixedByteCount: fixedByteCount)
        var matchedCount = 0
        let data = Array(candidate.data.prefix { item in
            let segment = constraint.normalizesUnfixedConstraintForJinen
                ? Self.normalizedComparisonSegment(prevTotal: matchedCount, word: item.word, fixedByteCount: fixedByteCount)
                : Array(item.word.utf8)
            guard expected.dropFirst(matchedCount).starts(with: segment) else { return false }
            matchedCount += segment.count
            return true
        })
        guard !data.isEmpty else { return nil }
        var accepted = candidate
        accepted.text = data.map(\.word).joined()
        accepted.data = data
        return accepted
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
            return .return(constraint: constraint, alternativeConstraints: [], satisfied: false)
        case .pass(let score, let alternativeConstraints):
            // 合格
            debug("passed:", score)
            return .return(constraint: constraint, alternativeConstraints: alternativeConstraints, satisfied: true)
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
                    // 同じ制約が繰り返された場合、ユーザ辞書エントリを含む候補は既存の諦め経路を使用する
                    // このリトライは学習エントリにのみ残す
                    // 学習語の免除を外す指定が無い場合、学習候補がモデルにリジェクトされた可能性を検討する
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
                    ZenzInferencePerf.shared.count { $0.constraintGiveUpCount += 1 }
                    return .giveUp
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
                    // 同じ制約が繰り返された場合、ユーザ辞書エントリを含む候補は既存の諦め経路を使用する
                    // このリトライは学習エントリにのみ残す
                    // 学習語の免除を外す指定が無い場合、学習候補がモデルにリジェクトされた可能性を検討する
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
                    ZenzInferencePerf.shared.count { $0.constraintGiveUpCount += 1 }
                    return .giveUp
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

    // [Hazkey Community Patch]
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
    /// Zenz系は生UTF-8で比較し、Jinen系は固定表記の区間のみ生UTF-8、残りのモデル制約区間をNFKC正規化して比較する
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
            // zenzは従来どおり生バイト比較 (挙動不変)
            if constraint.hasEOS {
                return candidate.text.utf8.elementsEqual(constraint.constraint)
            } else {
                return candidate.text.utf8.hasPrefix(constraint.constraint)
            }
        }
        // [Hazkey Community Patch]
        // jinen (Qwen3) はNFKC正規化空間で出力するため、未固定部分のみNFKC正規化して比較し、固定表記は生UTF-8を保持する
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
