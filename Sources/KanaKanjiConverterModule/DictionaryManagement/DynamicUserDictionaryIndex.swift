// [Hazkey Community Patch]
// 動的ユーザ辞書の読みの索引
// 検索のたびに全件を走査すると、1打鍵の処理時間が辞書の件数に比例して伸びるため、注入時に索引を作成する
// 照合の規則は従来の全件走査と同じにする
// 完全一致はStringの== (正準等価) と同じ規則の辞書で引き、前方一致はCharacter単位のトライで引く

/// 動的ユーザ辞書の読みから、配列の添字を引く索引
///
/// 検索結果は元の配列の添字の昇順で返す
///
/// 予測は同じ値の語を元の順に並べるため、順序を変えない
struct DynamicUserDictionaryIndex: Sendable {
    /// トライの1節
    private struct Node: Sendable {
        /// 次の1文字から子の節の位置への対応
        var children: [Character: Int32] = [:]
        /// この節で読みが終わる要素の添字 (昇順)
        var terminals: [Int32] = []
    }

    /// 読みから添字 (昇順) への対応
    private var exactMatches: [String: [Int32]] = [:]
    /// トライの節の一覧
    ///
    /// 先頭は根とする
    private var nodes: [Node] = [Node()]

    /// 空の索引を作成する
    init() {}

    /// 要素の読みから索引を作成する
    ///
    /// - Parameter rubies: 動的ユーザ辞書の要素の読み (配列の順)
    init(rubies: some Sequence<String>) {
        for (index, ruby) in rubies.enumerated() {
            let index = Int32(index)
            self.exactMatches[ruby, default: []].append(index)
            var node = 0
            for character in ruby {
                if let child = self.nodes[node].children[character] {
                    node = Int(child)
                } else {
                    self.nodes.append(Node())
                    let child = self.nodes.count - 1
                    self.nodes[node].children[character] = Int32(child)
                    node = child
                }
            }
            self.nodes[node].terminals.append(index)
        }
    }

    /// 照合する読みと等しい要素の添字を返す
    ///
    /// - Parameter ruby: 照合する読み
    /// - Returns: 添字 (昇順)
    func exactMatchIndices(_ ruby: some StringProtocol) -> [Int32] {
        self.exactMatches[String(ruby)] ?? []
    }

    /// 前方一致で探す読みで始まる要素の添字を返す
    ///
    /// - Parameter prefix: 前方一致で探す読み
    /// - Returns: 添字 (昇順)
    func prefixMatchIndices(_ prefix: some StringProtocol) -> [Int32] {
        guard let node = self.node(reaching: prefix) else {
            return []
        }
        var result: [Int32] = []
        self.collectTerminals(from: node, into: &result)
        result.sort()
        return result
    }

    /// 前方一致で探す読みのいずれかで始まる要素の添字を返す
    ///
    /// 複数の読みに一致する要素も1回のみ返す
    ///
    /// - Parameter prefixes: 前方一致で探す読みの一覧
    /// - Returns: 添字 (昇順、重複なし)
    func prefixMatchIndices(anyOf prefixes: [some StringProtocol]) -> [Int32] {
        var result: [Int32] = []
        for prefix in prefixes {
            if let node = self.node(reaching: prefix) {
                self.collectTerminals(from: node, into: &result)
            }
        }
        result.sort()
        var unique: [Int32] = []
        unique.reserveCapacity(result.count)
        for index in result where unique.last != index {
            unique.append(index)
        }
        return unique
    }

    /// 前方一致で探す読みで始まり、それより長い読みがあるかを返す
    ///
    /// - Parameter prefix: 前方一致で探す読み
    /// - Returns: より長い読みがあればtrue
    func hasLongerReading(withPrefix prefix: some StringProtocol) -> Bool {
        guard let node = self.node(reaching: prefix) else {
            return false
        }
        // 節は登録した読みからのみ作成するため、子があればその先で終わる読みがある
        return !self.nodes[node].children.isEmpty
    }

    /// いずれかの読みと先頭から一致する最長の文字数を返す
    ///
    /// - Parameter characters: 照合する文字の列
    /// - Returns: 一致した文字数、一致する読みが無い場合は0
    func longestPrefixMatchCount(_ characters: some Sequence<Character>) -> Int {
        var node = 0
        var depth = 0
        for character in characters {
            guard let child = self.nodes[node].children[character] else {
                break
            }
            node = Int(child)
            depth += 1
        }
        return depth
    }

    /// 照合する読みの中で、終端が前回の評価で揃っていた文字数を越える語の最も早い開始位置を返す
    ///
    /// 空の読みは対象外とする
    ///
    /// - Parameters:
    ///   - reading: 照合する読み
    ///   - evaluatedCount: 前回の評価で揃っていた読みの文字数
    /// - Returns: 開始位置、該当する語が無ければnil
    func earliestWordStart(in reading: [Character], completedAfter evaluatedCount: Int) -> Int? {
        for start in reading.indices {
            var node = 0
            var end = start
            while end < reading.count, let child = self.nodes[node].children[reading[end]] {
                node = Int(child)
                end += 1
                if end > evaluatedCount, !self.nodes[node].terminals.isEmpty {
                    return start
                }
            }
        }
        return nil
    }

    /// 前方一致で探す読みをたどった先の節の位置を返す
    private func node(reaching prefix: some StringProtocol) -> Int? {
        var node = 0
        for character in prefix {
            guard let child = self.nodes[node].children[character] else {
                return nil
            }
            node = Int(child)
        }
        return node
    }

    /// 指定した節以下の節で終わる要素の添字を結果へ追加する
    private func collectTerminals(from node: Int, into result: inout [Int32]) {
        var stack = [node]
        while let current = stack.popLast() {
            result.append(contentsOf: self.nodes[current].terminals)
            stack.append(contentsOf: self.nodes[current].children.values.lazy.map { Int($0) })
        }
    }
}
