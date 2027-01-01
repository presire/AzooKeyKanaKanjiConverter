// [Hazkey Community Patch]
// 誤字訂正の案の絞り込み
// 1打鍵違いの読みを1件ずつ変換すると打鍵に間に合わないため、元の読みの計算を再利用してまとめて採点する
import SwiftUtils

/// 読みの一部の書き換え
public struct ReadingEdit: Sendable, Hashable {
    /// 書き換える範囲 (元の読みの文字の位置)
    public var range: Range<Int>
    /// 書き換えた後の文字列
    public var replacement: String

    public init(range: Range<Int>, replacement: String) {
        self.range = range
        self.replacement = replacement
    }
}

/// 読みの採点に使用する語を、辞書の木の節ごとに保持する
///
/// 節の語は読みの前後によらず同じため、打鍵をまたいで再利用できる。辞書が変わった時は作り直す
///
/// 学習した語は含まない (誤字のまま確定した履歴があっても、元の読みと案を同じ条件で比べるため)
final class ReadingVariantDictionary {
    /// 接続に必要な品詞と値のみを残した語
    struct Word {
        var lcid: Int
        var rcid: Int
        var value: PValue
    }

    /// 1つの辞書ファイルの木
    final class Trie {
        let identifier: String
        let louds: LOUDS
        fileprivate var words: [Int: [Word]] = [:]

        fileprivate init(identifier: String, louds: LOUDS) {
            self.identifier = identifier
            self.louds = louds
        }
    }

    private struct GeneratedKey: Hashable {
        var characters: ArraySlice<Character>
        var isNextToNumber: Bool
        var keyboardLanguage: KeyboardLanguage
    }

    /// 保持する節と文字列の数の上限 (超えた時は全て捨てる)
    private static let capacity = 50_000
    /// 複数の文字からなる数の読みに使用される文字
    private static let numberReadingCharacters = Set("イウオキクゴサシジセゼチッナニハヒビピマャュョヨルレロン")

    let store: DicdataStore
    let state: DicdataStoreState
    private var tries: [Character: [Trie]] = [:]
    private var generatedWords: [GeneratedKey: [Word]] = [:]
    private var count = 0

    init(store: DicdataStore, state: DicdataStoreState) {
        self.store = store
        self.state = state
    }

    /// 保持する量が上限を超えていれば捨てる (読みの採点の途中では呼ばない)
    func trimIfNeeded() {
        if self.count > Self.capacity {
            self.tries = [:]
            self.generatedWords = [:]
            self.count = 0
        }
    }

    /// 指定した文字で始まる語を収めた木を返す
    func tries(startingWith first: Character) -> [Trie] {
        if let cached = self.tries[first] {
            return cached
        }
        let tries = self.store.wordSearchLOUDS(startingWith: first, state: self.state).map { Trie(identifier: $0.identifier, louds: $0.louds) }
        self.tries[first] = tries
        return tries
    }

    /// 木の節で終わる語を返す
    func words(at node: Int, of trie: Trie) -> [Word] {
        if let cached = trie.words[node] {
            return cached
        }
        let words = self.reduced(self.store.getDicdataFromLoudstxt3(identifier: trie.identifier, indices: CollectionOfOne(node), state: self.state))
        trie.words[node] = words
        self.count += 1
        return words
    }

    /// 動的ユーザ辞書で、読みが一致する語を返す
    func userWords(reading: ArraySlice<Character>) -> [Word] {
        self.reduced(self.store.getMatchDynamicUserDict(String(reading), state: self.state))
    }

    /// 辞書に無くても機械的に作られる語 (1文字・数・記号) の長さの上限を返す
    func generatedLength(in characters: ArraySlice<Character>) -> Int {
        max(1, characters.prefix { Self.numberReadingCharacters.contains($0) || !("ァ" ... "ヺ").contains($0) }.count)
    }

    /// 辞書に無くても機械的に作られる語を返す
    ///
    /// - Parameters:
    ///   - range: 語の範囲
    ///   - reading: 読みの全体 (隣が数字の場合は数を作らない)
    func generatedWords(in range: Range<Int>, of reading: [Character]) -> [Word] {
        let isNextToNumber = range.lowerBound > 0 && reading[range.lowerBound - 1].isNumber
            || range.upperBound < reading.count && reading[range.upperBound].isNumber
        var key = GeneratedKey(characters: reading[range], isNextToNumber: isNextToNumber, keyboardLanguage: self.state.keyboardLanguage)
        if let cached = self.generatedWords[key] {
            return cached
        }
        let words = self.reduced(self.store.getWiseDicdata(
            convertTarget: String(reading[range]),
            surfaceRange: range,
            fullText: reading,
            keyboardLanguage: self.state.keyboardLanguage
        ))
        // 読みの全体を保持し続けないように、該当する部分のみを複写する
        key.characters = ArraySlice(Array(key.characters))
        self.generatedWords[key] = words
        self.count += 1
        return words
    }

    /// 同じ品詞の組は最良の1件のみを残す
    private func reduced(_ elements: [DicdataElement]) -> [Word] {
        var best: [Int: Word] = [:]
        for element in elements where !self.store.shouldBeRemoved(data: element) {
            let word = Word(lcid: element.lcid, rcid: element.rcid, value: element.value())
            let key = word.lcid * self.store.cidCount + word.rcid
            if best[key].map({ $0.value < word.value }) ?? true {
                best[key] = word
            }
        }
        return Array(best.values)
    }
}

/// 元の読みと、その一部を書き換えた読みについて、辞書の最良の値をまとめて計算する
///
/// 元の読みで前向きと後ろ向きの最良値を1回計算し、書き換えた範囲をまたぐ語のみを引いてつなぐ
///
/// 書き換えた位置より前から始まる語は、元の読みでたどった木の節から探索を再開する
///
/// 値は案どうしの比較用で、変換結果の値とは一致しない (文節の意味の連接の値と、上位以外の品詞の経路を含まない)
struct ReadingVariantValues {
    /// 各位置で残す品詞の数
    static let beamWidth = 24

    private typealias Word = ReadingVariantDictionary.Word
    /// 位置ごとの、品詞と最良値の組 (値の降順)
    private typealias States = [(cid: Int, value: PValue)]

    /// 位置と品詞ごとの計算済みの値 (未計算はNaN、経路が無い場合は負の無限大)
    private struct Memo {
        private var rows: [[PValue]]
        private let width: Int

        init(positions: Int, width: Int) {
            self.rows = Array(repeating: [], count: positions)
            self.width = width
        }

        mutating func value(at position: Int, cid: Int, _ compute: () -> PValue) -> PValue {
            if self.rows[position].isEmpty {
                self.rows[position] = Array(repeating: .nan, count: self.width)
            }
            let cached = self.rows[position][cid]
            if !cached.isNaN {
                return cached
            }
            let value = compute()
            self.rows[position][cid] = value
            return value
        }
    }

    private struct Reading {
        var characters: [Character]
        var charIDs: [UInt8]
    }

    /// 元の読みのある位置から始まる語の探索の記録
    private struct Path {
        /// 木ごとの、たどった節 (1文字目から順)
        var nodes: [(trie: ReadingVariantDictionary.Trie, nodes: [Int])] = []
        /// 動的ユーザ辞書の読みと一致した文字数
        var userLength = 0

        /// 指定した文字数まで続く語があり得るか
        func reaches(_ length: Int) -> Bool {
            self.userLength >= length || self.nodes.contains { $0.nodes.count >= length }
        }
    }

    private let dictionary: ReadingVariantDictionary
    private let store: DicdataStore
    private let base: Reading
    private var paths: [Path] = []
    /// 先頭から各位置までの最良値 (品詞は直前の語の右側)
    private var forward: [States]
    /// 各位置から末尾までの最良値 (品詞は次の語の左側)
    private var backward: [States]
    /// forwardの続きに語をつなぐまでの最良値 (品詞は語の左側)
    private var connected: Memo
    /// 語の直後から末尾までの最良値 (品詞は語の右側)
    private var remainders: Memo

    init(base: String, dictionary: ReadingVariantDictionary) {
        self.dictionary = dictionary
        self.store = dictionary.store
        let characters = Array(base.toKatakana())
        self.base = Reading(characters: characters, charIDs: characters.map(dictionary.store.character2charId(_:)))
        let count = characters.count
        self.forward = Array(repeating: [], count: count + 1)
        self.backward = Array(repeating: [], count: count + 1)
        self.connected = Memo(positions: count + 1, width: dictionary.store.cidCount)
        self.remainders = Memo(positions: count + 1, width: dictionary.store.cidCount)
        self.paths.reserveCapacity(count)

        var reached = [[Int: PValue]](repeating: [:], count: count + 1)
        reached[0] = [CIDData.BOS.cid: 0]
        var wordsByStart: [[(end: Int, words: [Word])]] = []
        wordsByStart.reserveCapacity(count)
        for start in 0 ..< count {
            self.forward[start] = Self.best(reached[start])
            var path = Path()
            var found: [(end: Int, words: [Word])] = []
            self.search(in: self.base, from: start, endingAtOrAfter: start + 1, resuming: nil, recording: &path) { found.append(($0, $1)) }
            self.paths.append(path)
            for (end, words) in found {
                for word in words {
                    let value = self.connectedValue(at: start, lcid: word.lcid) + word.value
                    reached[end].keepMaximum(value, for: word.rcid)
                }
            }
            wordsByStart.append(found)
        }
        self.forward[count] = Self.best(reached[count])

        for start in (0 ..< count).reversed() {
            var values: [Int: PValue] = [:]
            for (end, words) in wordsByStart[start] {
                for word in words {
                    values.keepMaximum(word.value + self.remainder(after: word.rcid, at: end), for: word.lcid)
                }
            }
            self.backward[start] = Self.best(values)
        }
    }

    /// 元の読みの最良の値 (つながる経路が無い場合は負の無限大)
    var baseValue: PValue {
        self.forward[self.base.characters.count].first?.value ?? -.infinity
    }

    /// 元の読みの一部を書き換えた読みの最良の値を返す
    ///
    /// - Returns: 最良の値 (つながる経路が無い場合は負の無限大)
    mutating func value(of edit: ReadingEdit) -> PValue {
        var replacement = Array(edit.replacement.toKatakana())[...]
        var removed = edit.range
        // 実際に変わる文字のみに縮める
        while let first = replacement.first, !removed.isEmpty, first == self.base.characters[removed.lowerBound] {
            replacement.removeFirst()
            removed = removed.lowerBound + 1 ..< removed.upperBound
        }
        while let last = replacement.last, !removed.isEmpty, last == self.base.characters[removed.upperBound - 1] {
            replacement.removeLast()
            removed = removed.lowerBound ..< removed.upperBound - 1
        }
        if replacement.isEmpty, removed.isEmpty {
            return self.baseValue
        }
        var reading = self.base
        reading.characters.replaceSubrange(removed, with: replacement)
        reading.charIDs.replaceSubrange(removed, with: replacement.map(self.store.character2charId(_:)))
        let editStart = removed.lowerBound
        let editEnd = editStart + replacement.count
        // 書き換えた範囲より後の位置を、元の読みの位置へ直す差
        let baseOffset = removed.count - replacement.count

        var best = -PValue.infinity
        if editStart == editEnd {
            // 文字を取り除いた位置がそのまま語の境界になる経路
            for state in self.forward[editStart] {
                best = max(best, state.value + self.remainder(after: state.cid, at: editStart + baseOffset))
            }
        }
        /// 書き換えた範囲の中の位置までの最良値
        var reached = [[Int: PValue]](repeating: [:], count: replacement.count)
        func extend(from start: Int, _ values: inout Self, _ connect: (inout Self, Int) -> PValue) {
            let resumed = start < editStart ? values.paths[start] : nil
            var path = Path()
            var found: [(end: Int, words: [Word])] = []
            values.search(in: reading, from: start, endingAtOrAfter: max(editStart, start) + 1, resuming: resumed, recording: &path) { found.append(($0, $1)) }
            for (end, words) in found {
                for word in words {
                    let value = connect(&values, word.lcid) + word.value
                    if end < editEnd {
                        reached[end - editStart].keepMaximum(value, for: word.rcid)
                    } else {
                        best = max(best, value + values.remainder(after: word.rcid, at: end + baseOffset))
                    }
                }
            }
        }
        let lastBaseStart = editStart == editEnd ? editStart : editStart + 1
        for start in max(0, editStart - self.store.maxlength + 1) ..< lastBaseStart where !self.forward[start].isEmpty {
            // 書き換えた位置の手前で途切れる語は、書き換えた範囲をまたがない
            if start < editStart, !self.paths[start].reaches(editStart - start), self.dictionary.generatedLength(in: reading.characters[start...]) <= editStart - start {
                continue
            }
            extend(from: start, &self) { $0.connectedValue(at: start, lcid: $1) }
        }
        for start in editStart + 1 ..< max(editStart + 1, editEnd) {
            let states = Self.best(reached[start - editStart])
            if !states.isEmpty {
                extend(from: start, &self) { $0.connection(of: states, to: $1) }
            }
        }
        return best
    }

    /// 指定した位置から始まる語を、終端の位置ごとに渡す
    ///
    /// - Parameters:
    ///   - reading: 読み
    ///   - start: 語の開始位置
    ///   - minimumEnd: 語の終端の下限
    ///   - resumed: 同じ開始位置の探索の記録 (minimumEndの1文字前までの読みが同じ場合に、続きから探索する)
    ///   - path: 探索の記録先 (resumedがない場合のみ)
    ///   - body: 終端の位置と、そこで終わる語
    private func search(
        in reading: Reading,
        from start: Int,
        endingAtOrAfter minimumEnd: Int,
        resuming resumed: Path?,
        recording path: inout Path,
        _ body: (Int, [Word]) -> Void
    ) {
        let limit = min(reading.characters.count, start + self.store.maxlength)
        guard start < limit, minimumEnd <= limit else {
            return
        }
        func visit(_ trie: ReadingVariantDictionary.Trie, from nodes: inout [Int]) {
            while start + nodes.count < limit,
                  let node = trie.louds.searchCharNodeIndex(from: nodes.last ?? 1, char: reading.charIDs[start + nodes.count]) {
                nodes.append(node)
                if start + nodes.count >= minimumEnd {
                    let words = self.dictionary.words(at: node, of: trie)
                    if !words.isEmpty {
                        body(start + nodes.count, words)
                    }
                }
            }
        }
        let sharedLength = minimumEnd - 1 - start
        if let resumed {
            for (trie, nodes) in resumed.nodes where nodes.count >= sharedLength {
                var nodes = Array(nodes.prefix(sharedLength))
                visit(trie, from: &nodes)
            }
        } else {
            for trie in self.dictionary.tries(startingWith: reading.characters[start]) {
                var nodes: [Int] = []
                visit(trie, from: &nodes)
                path.nodes.append((trie, nodes))
            }
        }
        if !self.dictionary.state.dynamicUserDictionary.isEmpty, (resumed?.userLength ?? .max) >= sharedLength {
            let characters = reading.characters[start ..< limit]
            path.userLength = self.store.longestDynamicUserDictPrefixMatchCount(Array(characters), state: self.dictionary.state)
            for end in minimumEnd ..< max(minimumEnd, start + path.userLength + 1) {
                let words = self.dictionary.userWords(reading: reading.characters[start ..< end])
                if !words.isEmpty {
                    body(end, words)
                }
            }
        }
        let generatedEnd = start + self.dictionary.generatedLength(in: reading.characters[start ..< limit])
        for end in minimumEnd ..< max(minimumEnd, generatedEnd + 1) {
            let words = self.dictionary.generatedWords(in: start ..< end, of: reading.characters)
            if !words.isEmpty {
                body(end, words)
            }
        }
    }

    private func connection(of states: States, to lcid: Int) -> PValue {
        var best = -PValue.infinity
        for state in states {
            best = max(best, state.value + self.store.getCCValue(state.cid, lcid))
        }
        return best
    }

    private mutating func connectedValue(at position: Int, lcid: Int) -> PValue {
        let states = self.forward[position]
        let store = self.store
        return self.connected.value(at: position, cid: lcid) {
            states.reduce(-.infinity) { max($0, $1.value + store.getCCValue($1.cid, lcid)) }
        }
    }

    /// 語の直後から末尾までの最良値を返す (末尾で終わる語は0、つながる経路が無い場合は負の無限大)
    private mutating func remainder(after rcid: Int, at position: Int) -> PValue {
        if position == self.base.characters.count {
            return 0
        }
        let states = self.backward[position]
        let store = self.store
        return self.remainders.value(at: position, cid: rcid) {
            states.reduce(-.infinity) { max($0, store.getCCValue(rcid, $1.cid) + $1.value) }
        }
    }

    private static func best(_ values: [Int: PValue]) -> States {
        Array(values.map { (cid: $0.key, value: $0.value) }.sorted { ($0.value, $1.cid) > ($1.value, $0.cid) }.prefix(self.beamWidth))
    }
}

private extension Dictionary where Value == PValue {
    mutating func keepMaximum(_ value: PValue, for key: Key) {
        if self[key].map({ $0 < value }) ?? true {
            self[key] = value
        }
    }
}
