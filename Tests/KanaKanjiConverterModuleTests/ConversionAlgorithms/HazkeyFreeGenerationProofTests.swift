@testable import KanaKanjiConverterModule
import XCTest

// [Hazkey Community Patch]

/// 自由生成の証明・引き継ぎ・統合の純粋関数を実モデルなしで検証する
final class HazkeyFreeGenerationProofTests: XCTestCase {
    private let prompt: [NeuralToken] = [1, 2]
    private let otherPrompt: [NeuralToken] = [1, 3]
    private let eos: NeuralToken = 99
    private let tokenA: NeuralToken = 10
    private let tokenB: NeuralToken = 20
    private let tokenC: NeuralToken = 30
    private let tokenX: NeuralToken = 40

    private func makeProof(
        promptTokens: [NeuralToken]? = nil,
        candidateTokens: [NeuralToken],
        chainTokens: [NeuralToken],
        coversCandidate: Bool = false,
        endsWithEOS: Bool = false
    ) -> HazkeyArgmaxProof {
        HazkeyArgmaxProof(
            promptTokens: promptTokens ?? self.prompt,
            candidateTokens: candidateTokens,
            chainTokens: chainTokens,
            coversCandidate: coversCandidate,
            endsWithEOS: endsWithEOS
        )
    }

    /// 連なりの記録規則と証明の互換性を検証する
    func testChainUpdateRulesAndMergeCompatibility() throws {
        // 一致して最後まで進めばcoversCandidateが立つ
        var covered = HazkeyArgmaxChain()
        covered.record(adoptedToken: self.tokenA, argmaxToken: self.tokenA, eosToken: self.eos)
        covered.record(adoptedToken: self.tokenB, argmaxToken: self.tokenB, eosToken: self.eos)
        XCTAssertEqual(
            covered.proof(promptTokens: self.prompt, candidateTokens: [self.tokenA, self.tokenB]),
            self.makeProof(
                candidateTokens: [self.tokenA, self.tokenB],
                chainTokens: [self.tokenA, self.tokenB],
                coversCandidate: true,
                endsWithEOS: false
            )
        )

        // 不一致なら最大を追加して止め、以降は無視する
        var diverged = HazkeyArgmaxChain()
        diverged.record(adoptedToken: self.tokenA, argmaxToken: self.tokenA, eosToken: self.eos)
        diverged.record(adoptedToken: nil, argmaxToken: self.tokenX, eosToken: self.eos)
        diverged.record(adoptedToken: self.tokenC, argmaxToken: self.tokenC, eosToken: self.eos)
        XCTAssertEqual(
            diverged.proof(promptTokens: self.prompt, candidateTokens: [self.tokenA, self.tokenB]),
            self.makeProof(
                candidateTokens: [self.tokenA, self.tokenB],
                chainTokens: [self.tokenA, self.tokenX],
                coversCandidate: false,
                endsWithEOS: false
            )
        )

        // EOSなら追加せず、endsWithEOSを立てて止める
        var endedWithEOS = HazkeyArgmaxChain()
        endedWithEOS.record(adoptedToken: self.tokenA, argmaxToken: self.tokenA, eosToken: self.eos)
        endedWithEOS.record(adoptedToken: nil, argmaxToken: self.eos, eosToken: self.eos)
        endedWithEOS.record(adoptedToken: self.tokenB, argmaxToken: self.tokenB, eosToken: self.eos)
        XCTAssertEqual(
            endedWithEOS.proof(promptTokens: self.prompt, candidateTokens: [self.tokenA, self.tokenB]),
            self.makeProof(
                candidateTokens: [self.tokenA, self.tokenB],
                chainTokens: [self.tokenA],
                coversCandidate: false,
                endsWithEOS: true
            )
        )

        // 保護語で非最大を受け入れたら最大を追加して止める
        var protectedMismatch = HazkeyArgmaxChain()
        protectedMismatch.record(adoptedToken: self.tokenA, argmaxToken: self.tokenA, eosToken: self.eos)
        protectedMismatch.record(adoptedToken: self.tokenB, argmaxToken: self.tokenX, eosToken: self.eos)
        protectedMismatch.record(adoptedToken: self.tokenC, argmaxToken: self.tokenC, eosToken: self.eos)
        XCTAssertEqual(
            protectedMismatch.proof(promptTokens: self.prompt, candidateTokens: [self.tokenA, self.tokenB, self.tokenC]),
            self.makeProof(
                candidateTokens: [self.tokenA, self.tokenB, self.tokenC],
                chainTokens: [self.tokenA, self.tokenX],
                coversCandidate: false,
                endsWithEOS: false
            )
        )

        // 同点でヒープと走査が割れたら走査側を追加して止める
        func scanLogits(_ logits: [Float]) throws -> (token: NeuralToken, isFinite: Bool) {
            try logits.withUnsafeBufferPointer { buffer in
                HazkeyArgmaxScan.scan(try XCTUnwrap(buffer.baseAddress), count: buffer.count)
            }
        }
        let scan = try scanLogits([0.0, 2.0, 2.0])
        XCTAssertEqual(scan.token, 1)
        XCTAssertTrue(scan.isFinite)
        // どの位置のNaN・無限大も非有限と判定する
        XCTAssertFalse(try scanLogits([Float.nan, 1.0, 0.0]).isFinite)
        XCTAssertFalse(try scanLogits([0.0, Float.infinity, 1.0]).isFinite)
        XCTAssertFalse(try scanLogits([0.0, 1.0, -Float.infinity]).isFinite)
        let heapMaxToken: NeuralToken = 2
        var retokenizedTieSplit = HazkeyArgmaxChain()
        retokenizedTieSplit.record(adoptedToken: self.tokenA, argmaxToken: self.tokenA, eosToken: self.eos)
        retokenizedTieSplit.record(adoptedToken: heapMaxToken, argmaxToken: scan.token, eosToken: self.eos)
        retokenizedTieSplit.record(adoptedToken: self.tokenC, argmaxToken: self.tokenC, eosToken: self.eos)
        XCTAssertEqual(
            retokenizedTieSplit.proof(promptTokens: self.prompt, candidateTokens: [self.tokenA, heapMaxToken, self.tokenC]),
            self.makeProof(
                candidateTokens: [self.tokenA, heapMaxToken, self.tokenC],
                chainTokens: [self.tokenA, 1],
                coversCandidate: false,
                endsWithEOS: false
            )
        )

        // 区切り直しでも最大と一致すれば続行する
        var retokenizedMatched = HazkeyArgmaxChain()
        retokenizedMatched.record(adoptedToken: self.tokenA, argmaxToken: self.tokenA, eosToken: self.eos)
        retokenizedMatched.record(adoptedToken: scan.token, argmaxToken: scan.token, eosToken: self.eos)
        XCTAssertEqual(
            retokenizedMatched.proof(promptTokens: self.prompt, candidateTokens: [self.tokenA, scan.token]),
            self.makeProof(
                candidateTokens: [self.tokenA, scan.token],
                chainTokens: [self.tokenA, scan.token],
                coversCandidate: true,
                endsWithEOS: false
            )
        )

        // 互換の5通り
        let shortOpen = self.makeProof(candidateTokens: [self.tokenA], chainTokens: [self.tokenA], endsWithEOS: false)
        let shortEOS = self.makeProof(candidateTokens: [self.tokenA], chainTokens: [self.tokenA], endsWithEOS: true)
        let longOpen = self.makeProof(candidateTokens: [self.tokenA, self.tokenB], chainTokens: [self.tokenA, self.tokenB], endsWithEOS: false)
        let longEOS = self.makeProof(candidateTokens: [self.tokenA, self.tokenB], chainTokens: [self.tokenA, self.tokenB], endsWithEOS: true)

        // 1) [A]未確定と[A, B]未確定
        XCTAssertEqual(HazkeyArgmaxProofRules.merged(shortOpen, longOpen), longOpen)
        XCTAssertEqual(HazkeyArgmaxProofRules.merged(longOpen, shortOpen), longOpen)
        // 2) [A]未確定と[A, B]EOS
        XCTAssertEqual(HazkeyArgmaxProofRules.merged(shortOpen, longEOS), longEOS)
        XCTAssertEqual(HazkeyArgmaxProofRules.merged(longEOS, shortOpen), longEOS)
        // 3) [A]未確定と[A]EOS
        XCTAssertEqual(HazkeyArgmaxProofRules.merged(shortOpen, shortEOS), shortEOS)
        XCTAssertEqual(HazkeyArgmaxProofRules.merged(shortEOS, shortOpen), shortEOS)
        // 4) [A]EOSと[A]EOS
        XCTAssertEqual(HazkeyArgmaxProofRules.merged(shortEOS, shortEOS), shortEOS)
        // 5) [A]EOSと[A, B] (非互換)
        XCTAssertNil(HazkeyArgmaxProofRules.merged(shortEOS, longOpen))
        XCTAssertNil(HazkeyArgmaxProofRules.merged(longOpen, shortEOS))
        XCTAssertNil(HazkeyArgmaxProofRules.merged(shortEOS, longEOS))
        XCTAssertNil(HazkeyArgmaxProofRules.merged(longEOS, shortEOS))

        // 非互換の後は互換な証明でも復活しない
        let collector = HazkeyArgmaxCollector()
        collector.record(shortEOS)
        collector.record(longOpen)
        XCTAssertTrue(collector.isNoProof)
        XCTAssertNil(collector.mergedProof)
        collector.record(shortEOS)
        XCTAssertTrue(collector.isNoProof)
        XCTAssertNil(collector.mergedProof)
    }

    /// 省いた先頭の引き継ぎ規則を検証する
    func testInheritedPrefixRules() {
        // chainTokensの先頭と一致すれば引き継ぐ
        let matched = self.makeProof(
            candidateTokens: [self.tokenA, self.tokenB, self.tokenC],
            chainTokens: [self.tokenA, self.tokenB, self.tokenX]
        )
        XCTAssertEqual(
            HazkeyArgmaxProofRules.inheritedPrefix(
                previous: matched,
                promptTokens: self.prompt,
                skippedTokens: [self.tokenA, self.tokenB]
            ),
            [self.tokenA, self.tokenB]
        )

        // 保護受理で最大がXだった[A, B]は引き継がない
        let protectedCounterexample = self.makeProof(
            candidateTokens: [self.tokenA, self.tokenB],
            chainTokens: [self.tokenA, self.tokenX]
        )
        XCTAssertNil(
            HazkeyArgmaxProofRules.inheritedPrefix(
                previous: protectedCounterexample,
                promptTokens: self.prompt,
                skippedTokens: [self.tokenA, self.tokenB]
            )
        )

        // EOSが省いた範囲の外なら引き継げる
        let eosAtBoundary = self.makeProof(
            candidateTokens: [self.tokenA, self.tokenB],
            chainTokens: [self.tokenA, self.tokenB],
            endsWithEOS: true
        )
        XCTAssertEqual(
            HazkeyArgmaxProofRules.inheritedPrefix(
                previous: eosAtBoundary,
                promptTokens: self.prompt,
                skippedTokens: [self.tokenA, self.tokenB]
            ),
            [self.tokenA, self.tokenB]
        )

        // 省いた範囲がchainTokensより長ければ引き継がない
        XCTAssertNil(
            HazkeyArgmaxProofRules.inheritedPrefix(
                previous: eosAtBoundary,
                promptTokens: self.prompt,
                skippedTokens: [self.tokenA, self.tokenB, self.tokenC]
            )
        )

        // プロンプト不一致・直前の証明なしは引き継がない
        XCTAssertNil(
            HazkeyArgmaxProofRules.inheritedPrefix(
                previous: matched,
                promptTokens: self.otherPrompt,
                skippedTokens: [self.tokenA]
            )
        )
        XCTAssertNil(
            HazkeyArgmaxProofRules.inheritedPrefix(
                previous: nil,
                promptTokens: self.prompt,
                skippedTokens: [self.tokenA]
            )
        )
    }
}
