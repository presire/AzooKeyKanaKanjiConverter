@testable import KanaKanjiConverterModule
import XCTest

// [Hazkey Community Patch]
/// Zenzaiの候補評価で、ユーザ辞書の語のトークンを不合格にしないことを検証する
///
/// 実モデルは使用せず、トークンごとの判定 (ZenzCandidateEvaluator.candidateTokenDecision(...))、
/// 保護するトークンの範囲と、返す制約での元の表記への復元 (ZenzCandidateEvaluator.userDictionaryProtection(...))、
/// 評価キャッシュのキー (ZenzEvaluationCacheKey.CandidateSegment) を直接検証する
final class HazkeyZenzaiUserDictionaryTokenTests: XCTestCase {
    private let identity: (String) -> String = { $0 }
    /// jinen (ZenzContext.normalizeForModel(_:)) と同じNFKC
    private let nfkc: (String) -> String = { $0.hazkeyNFKC }
    /// zenz (ZenzContext.normalizeForModel(_:)) と同じ空白と改行の置換
    private let zenzNormalize: (String) -> String = {
        $0.replacingOccurrences(of: " ", with: "\u{3000}").replacingOccurrences(of: "\n", with: "")
    }

    private func element(_ word: String, _ ruby: String, _ metadata: DicdataElementMetadata = .empty) -> DicdataElement {
        DicdataElement(word: word, ruby: ruby, cid: CIDData.固有名詞.cid, mid: 100, value: -5, metadata: metadata)
    }

    private func userDictionary(_ word: String, _ ruby: String) -> DicdataElement {
        element(word, ruby, .isFromUserDictionary)
    }

    private func pieces(_ parts: [String]) -> [[UInt8]] {
        parts.map { Array($0.utf8) }
    }

    private func protection(
        _ text: String,
        _ data: [DicdataElement],
        _ pieces: [[UInt8]],
        normalize: ((String) -> String)? = nil
    ) -> ZenzCandidateEvaluator.UserDictionaryProtection? {
        ZenzCandidateEvaluator.userDictionaryProtection(
            candidateText: text,
            data: data,
            candidateTokenPieces: pieces,
            normalize: normalize ?? identity
        )
    }

    private func mask(
        _ text: String,
        _ data: [DicdataElement],
        _ pieces: [[UInt8]],
        normalize: ((String) -> String)? = nil
    ) -> [Bool]? {
        protection(text, data, pieces, normalize: normalize)?.tokenMask
    }

    /// 先頭から指定数のトークンを復号した列から作成する制約 (評価で不合格になった位置までの表記)
    private func restoredPrefix(_ protection: ZenzCandidateEvaluator.UserDictionaryProtection?, _ pieces: [[UInt8]], tokenCount: Int) -> String {
        let decoded = pieces.prefix(tokenCount).flatMap { $0 }
        return String(decoding: protection?.restoringSurface(decoded) ?? decoded, as: UTF8.self)
    }

    // MARK: - 保護するトークンの範囲

    func testMaskProtectsOnlyTokensInsideUserDictionaryWords() {
        let normalAround = [element("今日は", "キョウハ"), userDictionary("間桐臓硯", "マトウゾウケン"), element("です", "デス")]
        let normalBeside = [element("今日", "キョウ"), userDictionary("正確", "セイカク"), element("な", "ナ")]
        let adjacent = [userDictionary("間桐", "マトウ"), userDictionary("臓硯", "ゾウケン")]
        let learnedBeside = [element("今日", "キョウ", .isLearned), userDictionary("正確", "セイカク")]
        // 固定表記 (間桐) を除いた残りを評価する場合、候補の先頭の語は固定部分を含む
        let partiallyFixed = [userDictionary("間桐臓硯", "マトウゾウケン"), element("です", "デス")]
        let normalPartiallyFixed = [element("今日は", "キョウハ"), userDictionary("正確", "セイカク")]
        let single = [userDictionary("正確", "セイカク")]
        let cases: [(label: String, text: String, data: [DicdataElement], tokens: [String], expected: [Bool])] = [
            ("語の中のトークン", "今日は間桐臓硯です", normalAround, ["今日", "は", "間桐", "臓", "硯", "です"], [false, false, true, true, true, false]),
            ("通常の語をまたぐトークン", "今日正確な", normalBeside, ["今日", "正", "確な"], [false, true, false]),
            ("隣り合うユーザ辞書の語をまたぐトークン", "間桐臓硯", adjacent, ["間", "桐臓", "硯"], [true, true, true]),
            ("学習語との混在", "今日正確", learnedBeside, ["今日", "正確"], [false, true]),
            ("固定部分を除いたユーザ辞書の語の残り", "臓硯です", partiallyFixed, ["臓", "硯", "です"], [true, true, false]),
            ("固定部分を除いた通常の語の残り", "は正確", normalPartiallyFixed, ["は", "正確"], [false, true]),
            ("アラインメント区切りのトークン", "正確", single, ["正確", ZenzPromptBuilder.alignmentSeparator], [true, false]),
            // 制御トークンは空の表記に復号される
            ("空の表記のトークン", "正確", single, ["正確", ""], [true, false]),
            ("区切りと結合したトークン", "正確", single, ["正確" + ZenzPromptBuilder.alignmentSeparator], [false]),
        ]
        for (label, text, data, tokens, expected) in cases {
            XCTAssertEqual(mask(text, data, pieces(tokens)), expected, label)
        }
    }

    func testMaskHandlesByteFallbackPieces() {
        let data = [userDictionary("正確", "セイカク"), element("に", "ニ")]
        // 正 = E6 AD A3、確 = E7 A2 BA、に = E3 81 AB
        XCTAssertEqual(
            mask("正確に", data, [[0xE6], [0xAD, 0xA3], [0xE7, 0xA2, 0xBA], [0xE3, 0x81, 0xAB]]),
            [true, true, true, false]
        )
        XCTAssertEqual(
            mask("正確に", data, [[0xE6, 0xAD, 0xA3], [0xE7, 0xA2, 0xBA, 0xE3], [0x81, 0xAB]]),
            [true, false, false]
        )
    }

    func testMaskUsesNormalizedOffsets() {
        // jinenはNFKCで㍻を平成 (3バイト→6バイト) に展開してから符号化する
        let expandedFirst = [userDictionary("㍻", "ヘイセイ"), element("元年", "ガンネン")]
        let expandedLast = [element("元年", "ガンネン"), userDictionary("㍻", "ヘイセイ")]
        // zenzは半角空白 (1バイト) を全角空白 (3バイト) に置換してから符号化する
        let spaced = [userDictionary("Hazkey Community", "ハズキーコミュニティ"), element("です", "デス")]
        // ｶ + ﾞは1文字 (書記素) なので、その間にある語の境界は符号化後の列に対応させない
        // (NFKCはｶﾞをガへ合成するため、正規化後の先頭部分の比較のみでは境界を検出できない)
        let insideCharacter = [userDictionary("ｶ", "カ"), element("ﾞｰ", "ー")]
        let cases: [(label: String, text: String, data: [DicdataElement], tokens: [String], normalize: (String) -> String, expected: [Bool])] = [
            ("NFKCで展開する語が先頭", "㍻元年", expandedFirst, ["平成", "元年"], nfkc, [true, false]),
            ("NFKCで展開する語が末尾", "元年㍻", expandedLast, ["元年", "平", "成"], nfkc, [false, true, true]),
            ("zenzの空白の置換", "Hazkey Communityです", spaced, ["Haz", "key", "\u{3000}", "Community", "です"], zenzNormalize, [true, true, true, true, false]),
            ("固定部分を除いた残りの空白の置換", " Communityです", spaced, ["\u{3000}", "Community", "で", "す"], zenzNormalize, [true, true, false, false]),
            ("語の境界が書記素の途中 (NFKC)", "ｶﾞｰ", insideCharacter, ["ガ", "ー"], nfkc, [false, false]),
            ("語の境界が書記素の途中 (先頭部分が一致する正規化)", "ｶﾞｰ", insideCharacter, ["ガ", "ー"], { _ in "ガー" }, [false, false]),
        ]
        for (label, text, data, tokens, normalize, expected) in cases {
            XCTAssertEqual(mask(text, data, pieces(tokens), normalize: normalize), expected, label)
        }
    }

    func testMaskIsNilWithoutUsableUserDictionaryWord() {
        let learnedOnly = [element("今日", "キョウ", .isLearned), element("正確", "セイカク")]
        let single = [userDictionary("正確", "セイカク")]
        let cases: [(label: String, text: String, data: [DicdataElement], tokens: [String])] = [
            ("ユーザ辞書の語がない", "今日正確", learnedOnly, ["今日", "正確"]),
            ("トークンの表記が候補と異なる", "正確", single, [" 正確"]),
            ("トークンが候補より短い", "正確", single, ["正"]),
            ("辞書の要素が候補と異なる", "性格", single, ["性格"]),
        ]
        for (label, text, data, tokens) in cases {
            XCTAssertNil(mask(text, data, pieces(tokens)), label)
        }
    }

    // MARK: - 返す制約での元の表記への復元

    /// ラティスの語の表記は元の表記 (㍻等) なので、戻さないとユーザ辞書の語を含む経路が制約を満たせない
    func testConstraintRestoresUserDictionaryWordSurface() {
        // 語の途中までしか復号していない範囲と、通常の語は従来どおり正規化後の表記のまま
        let normalAround = [element("ＡＢ", "エービー"), userDictionary("㍻", "ヘイセイ"), element("です", "デス")]
        let twoRuns = [userDictionary("㍻", "ヘイセイ"), element("と", "ト"), userDictionary("㍼", "ショウワ"), element("だ", "ダ")]
        // 固定表記 (Hazkey) を除いた残り ( Community) は、元の表記の残りへ戻す
        let spaced = [userDictionary("Hazkey Community", "ハズキーコミュニティ"), element("です", "デス")]
        let cases: [(text: String, data: [DicdataElement], tokens: [String], normalize: (String) -> String, prefixes: [(count: Int, expected: String)])] = [
            ("ＡＢ㍻です", normalAround, ["AB", "平", "成", "です"], nfkc, [(2, "AB平"), (3, "AB㍻"), (4, "AB㍻です")]),
            ("㍻と㍼だ", twoRuns, ["平成", "と", "昭和", "だ"], nfkc, [(4, "㍻と㍼だ")]),
            (" Communityです", spaced, ["\u{3000}", "Community", "で", "す"], zenzNormalize, [(3, " Communityで")]),
        ]
        for (text, data, tokens, normalize, prefixes) in cases {
            let tokenPieces = pieces(tokens)
            let p = protection(text, data, tokenPieces, normalize: normalize)
            for (count, expected) in prefixes {
                XCTAssertEqual(restoredPrefix(p, tokenPieces, tokenCount: count), expected, "\(text): 先頭\(count)トークン")
            }
        }
    }

    // MARK: - トークンごとの判定

    private func decide(
        candidate: Int32 = 10,
        candidateLogit: Float = 1,
        max: Int32,
        maxLogit: Float = 5,
        eos: Int32 = 2,
        learnedPriority: Float = 0,
        userDictionary: Bool = false
    ) -> ZenzCandidateEvaluator.CandidateTokenDecision {
        ZenzCandidateEvaluator.candidateTokenDecision(
            candidateToken: candidate,
            candidateLogit: candidateLogit,
            maxToken: max,
            maxLogit: maxLogit,
            eosToken: eos,
            learnedPriority: learnedPriority,
            isUserDictionaryToken: userDictionary
        )
    }

    func testCandidateTokenDecision() {
        typealias Decision = ZenzCandidateEvaluator.CandidateTokenDecision
        let cases: [(label: String, actual: Decision, expected: Decision)] = [
            ("ユーザ辞書の語で、モデルが別のトークンを選ぶ", decide(max: 20, maxLogit: 100, userDictionary: true), .accept(collectsAlternatives: false)),
            ("ユーザ辞書の語で、モデルが文末を選ぶ", decide(max: 2, maxLogit: 100, eos: 2, userDictionary: true), .accept(collectsAlternatives: false)),
            // 候補一覧用の評価の代替の制約は、保護した範囲を別の表記へ変えてしまうため集めない
            ("ユーザ辞書の語が最大のトークン", decide(max: 10, maxLogit: 1, userDictionary: true), .accept(collectsAlternatives: false)),
            ("通常の語が最大のトークン", decide(max: 10, maxLogit: 1), .accept(collectsAlternatives: true)),
            ("通常の語で、モデルが文末を選ぶ", decide(max: 2, eos: 2), .wholeResult),
            ("通常の語で、モデルが別のトークンを選ぶ", decide(max: 20), .fixRequired),
            ("学習語の加点が最大を超える", decide(candidateLogit: 1, max: 20, maxLogit: 5, learnedPriority: 4.5), .accept(collectsAlternatives: false)),
            ("学習語の加点が最大と同じ", decide(candidateLogit: 1, max: 20, maxLogit: 5, learnedPriority: 4), .fixRequired),
            ("学習語で、モデルが文末を選ぶ", decide(candidateLogit: 1, max: 2, maxLogit: 5, eos: 2, learnedPriority: 100), .wholeResult),
            ("学習語が最大のトークン", decide(max: 10, maxLogit: 1, learnedPriority: 3), .accept(collectsAlternatives: true)),
        ]
        for (label, actual, expected) in cases {
            XCTAssertEqual(actual, expected, label)
        }
    }

    // MARK: - 評価キャッシュのキー

    private func cacheKey(_ data: [DicdataElement]) -> ZenzEvaluationCacheKey {
        ZenzEvaluationCacheKey(
            prompt: "",
            candidateTextForEvaluation: "正確",
            originalCandidateText: "正確",
            prefixConstraint: Kana2Kanji.PrefixConstraint([]),
            requestRichCandidates: false,
            reusesAddressedPrefix: false,
            candidateSegments: data.map(ZenzEvaluationCacheKey.CandidateSegment.init)
        )
    }

    func testEvaluationCacheDoesNotShareResultAcrossUserDictionaryFlag() {
        // jinenは辞書をプロンプトに入れないため、プロンプトが同じでもユーザ辞書の語かどうかで結果が変わる
        let cache = ZenzEvaluationCache(capacity: 4)
        cache.insert(.fixRequired(prefixConstraint: Array("性".utf8)), for: cacheKey([element("正確", "セイカク")]))
        XCTAssertNil(cache.value(for: cacheKey([userDictionary("正確", "セイカク")])))
        XCTAssertNotNil(cache.value(for: cacheKey([element("正確", "セイカク")])))
    }
}
