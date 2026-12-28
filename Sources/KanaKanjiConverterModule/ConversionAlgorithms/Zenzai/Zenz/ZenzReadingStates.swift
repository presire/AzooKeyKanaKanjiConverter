import Foundation

// [Hazkey Community Patch]
// Nagamochiの読みの状態の先読みのうち、ネイティブのコンテキストに依存しない記録と選択

/// 読みの末尾まで読ませた状態と、先読みの予約の記録
///
/// 状態の実体は、番号に対応するZenzContextのシーケンスにある
struct ZenzReadingStates {
    /// 状態を再利用できる範囲を表す鍵
    struct Key: Equatable {
        /// 変換セッションの組成ごとの通し番号 (セッションと組成の世代の両方を区別する)
        var composition: UInt64
        /// 評価の土台の鍵
        var history: ZenzEvaluationHistoryKey
    }

    struct State {
        var tokens: [Int32]
        var key: Key
        var seqId: Int32
    }

    struct Reservation {
        var tokens: [Int32]
        var key: Key
    }

    /// 全接続で保持する状態の数 (1件では[BackSpace]の後に再利用できない)
    static let capacity = 8
    /// 1回の先読みで読ませるトークン数の上限 (次のキーを待たせないため)
    static let maxPreparedTokens = 16

    /// 使用できるシーケンスの番号
    let seqIds: [Int32]
    /// 新しく使用した順
    private(set) var states: [State] = []
    /// 最新の予約
    private(set) var reservation: Reservation?

    init(seqIds: [Int32]) {
        self.seqIds = seqIds
    }

    mutating func reserve(_ tokens: [Int32], key: Key) {
        guard !self.seqIds.isEmpty, !tokens.isEmpty else { return }
        self.reservation = .init(tokens: tokens, key: key)
    }

    /// 予約を取り出す (取り出した予約は残らない)
    mutating func takeReservation() -> Reservation? {
        defer { self.reservation = nil }
        return self.reservation
    }

    /// 鍵が同じで、トークン列の先頭と一致する最も長い状態を選ぶ
    ///
    /// - Parameters:
    ///   - tokens: 読ませるトークン列
    ///   - limit: 状態の長さの上限 (再帰型の状態は巻き戻せないため)
    ///   - key: 現在の鍵
    mutating func longestState(prefixing tokens: [Int32], limit: Int, key: Key) -> State? {
        let index = self.states.indices
            .filter { self.states[$0].key == key && self.states[$0].tokens.count <= limit && tokens.starts(with: self.states[$0].tokens) }
            .max { self.states[$0].tokens.count < self.states[$1].tokens.count }
        guard let index else { return nil }
        let state = self.states.remove(at: index)
        self.states.insert(state, at: 0)
        return state
    }

    /// 新しい状態を作成するシーケンスを返す (空きが無い場合は、最も長く使用していない状態を除く)
    mutating func takeSequence() -> Int32? {
        if let free = self.seqIds.first(where: { id in !self.states.contains { $0.seqId == id } }) {
            return free
        }
        return self.states.popLast()?.seqId
    }

    mutating func insert(_ state: State) {
        self.states.insert(state, at: 0)
    }

    /// 組成の予約のみを除く (状態は残す)
    mutating func cancelReservation(composition: UInt64) {
        if self.reservation?.key.composition == composition {
            self.reservation = nil
        }
    }

    /// 組成の状態と予約を除く
    ///
    /// - Returns: 除いた状態のシーケンス
    mutating func remove(composition: UInt64) -> [Int32] {
        self.cancelReservation(composition: composition)
        let removed = self.states.filter { $0.key.composition == composition }.map(\.seqId)
        self.states.removeAll { $0.key.composition == composition }
        return removed
    }

    mutating func removeAll() {
        self.states = []
        self.reservation = nil
    }
}
