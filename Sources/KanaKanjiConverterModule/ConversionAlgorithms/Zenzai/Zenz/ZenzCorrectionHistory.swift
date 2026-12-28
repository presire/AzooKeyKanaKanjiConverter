import Foundation

// [Hazkey Community Patch]
// Nagamochiの訂正履歴のうち、ネイティブのコンテキストに依存しない型と判定

/// 評価の土台にした訂正履歴の鍵
///
/// 鍵が同じ評価のみが、系列の状態と評価の結果を再利用できる
enum ZenzEvaluationHistoryKey: Hashable, Sendable {
    /// 履歴なし
    case none
    /// 最新の状態 (追記・復元・消去のたびに新しい番号)
    case live(UInt64)
    /// チェックポイント (storeは索引を開くたびに新しい番号、idは索引の中の番号)
    case checkpoint(store: UInt64, id: UInt64)
    /// ユーザ辞書の語などを再生した状態 (再生のたびに新しい番号)
    case userDictionary(UInt64)
}

/// 鍵に使用する、プロセスの中で重複しない通し番号
final class ZenzHistorySerial: @unchecked Sendable {
    private static let shared = ZenzHistorySerial()
    private let lock = NSLock()
    private var last: UInt64 = 0

    static func next() -> UInt64 {
        Self.shared.lock.withLock {
            Self.shared.last &+= 1
            return Self.shared.last
        }
    }
}

struct ZenzHistorySelection {
    var matched = false
    var restored = false
    var checkpointID: ZenzEvaluationHistoryKey = .none
    var userDictionaryTerms: [ZenzaiCheckpointTerm] = []
    var preferredLearnedTerms: Set<ZenzaiCheckpointTerm> = []
}

/// 検索の結果から、評価の土台と再生する語を決める
struct ZenzHistoryPlan: Equatable {
    /// 過去の訂正と一致したか
    var matched: Bool
    /// 一致したチェックポイントを復元して土台にするか (falseの場合、一致があれば最新の状態、無ければ履歴なし)
    var usesCheckpoint: Bool
    /// 土台の後ろへ再生する語
    var hints: [ZenzaiCheckpointTerm]
    /// 下書きで優先する学習語
    var preferredLearnedTerms: Set<ZenzaiCheckpointTerm>

    /// - Parameters:
    ///   - matchedTerms: 一致したチェックポイントの検索キー (本体の語と別名、一致が無ければnil)
    ///   - matchedPosition: 一致したチェックポイントの位置
    ///   - lastLength: 最新の状態の長さ
    init(
        matchedTerms: [ZenzaiCheckpointTerm]?,
        matchedPosition: Int?,
        lastLength: Int,
        learnedTerms: Set<ZenzaiCheckpointTerm>,
        userDictionaryTerms: [ZenzaiCheckpointTerm],
        learnedCorrectionTerms: [ZenzaiCheckpointTerm],
        checkpointTerms: Set<ZenzaiCheckpointTerm>
    ) {
        // 最新の状態より後の位置は、状態を消した後に残った索引のため使用しない
        var terms = matchedTerms
        var position = matchedPosition
        if let matchedPosition, matchedPosition > lastLength {
            terms = nil
            position = nil
        }
        self.matched = terms != nil
        // 最新の状態と同じ位置の場合は、最新の状態をそのまま使用する
        self.usesCheckpoint = terms != nil && position.map { $0 != lastLength } == true

        // 学習した表記は、同じ読みの辞書の語より優先する
        var learnedReadings = Set(learnedTerms.map(\.reading))
        learnedReadings.formUnion((terms ?? []).map(\.reading))
        let competingReadings = Set(userDictionaryTerms.map(\.reading))
        self.preferredLearnedTerms = Set((terms ?? []).filter {
            competingReadings.contains($0.reading) && learnedTerms.contains($0)
        })
        let recovered = terms == nil
            ? learnedCorrectionTerms.filter { !checkpointTerms.contains($0) && !learnedReadings.contains($0.reading) }
            : []
        let recoveredReadings = Set(recovered.map(\.reading))
        self.hints = recovered + userDictionaryTerms.filter {
            !learnedReadings.contains($0.reading) && !recoveredReadings.contains($0.reading)
        }
    }
}
