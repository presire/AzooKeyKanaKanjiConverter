// [Hazkey Community Patch]
// 誤字訂正の案を文脈で選ぶための、表記の採点
#if Zenzai || ZenzaiCPU
// Zenzai/ZenzaiCPUが有効でない場合、llama-mock.swiftの実装を利用する
import llama
#endif

import Foundation

/// 前後の文脈の中での表記の自然さ
public struct SurfaceScore: Sendable {
    /// 表記の対数確率 (同じ呼び出しの中の差にのみ意味がある)
    public var value: Float
    /// 表記の直後で文が終わる対数確率 (右の文脈がある場合と、句点が1トークンではないモデルではnil)
    ///
    /// 語の途中で途切れた表記 (「して下さ」) は、valueが高くてもこの値が低くなる
    public var ending: Float?

    public init(value: Float, ending: Float?) {
        self.value = value
        self.ending = ending
    }
}

/// 前後の文脈の中での表記の自然さを、読みを使わずにまとめて採点する
///
/// 主変換のKVキャッシュとロジット行を変えないため、重みのみを共有する専用のコンテキストを使用する
///
/// 採点した文をトークンの木で保持し、前回の採点と先頭から共通する枝はKVキャッシュとロジット行を再利用する
final class ZenzSurfaceScorer {
    /// 1回に採点できる表記の数
    static let capacity = 10
    /// コンテキストに必要なシーケンスの数 (前回の文と今回の文で半分ずつ使用する)
    static let sequenceCount = capacity * 2

    /// 採点した文のトークンの木の節
    private final class Node {
        let token: llama_token
        /// この節を通る文のシーケンス
        var sequences: [llama_seq_id] = []
        /// 直後のトークンのロジット (不要だった節では空)
        var logits: [Float]
        private var logTotal: Float?
        private var children: [Node] = []

        init(token: llama_token, reusing previous: Node?) {
            self.token = token
            self.logits = previous?.logits ?? []
            self.logTotal = previous?.logTotal
        }

        func child(_ token: llama_token) -> Node? {
            self.children.first { $0.token == token }
        }

        func append(_ child: Node) {
            self.children.append(child)
        }

        /// 直後にトークンが続く対数確率
        func logProbability(of token: llama_token) -> Float {
            let total: Float
            if let logTotal {
                total = logTotal
            } else {
                total = Self.logSumExp(self.logits)
                self.logTotal = total
            }
            return self.logits[Int(token)] - total
        }

        private static func logSumExp(_ values: [Float]) -> Float {
            var maximum = -Float.infinity
            for value in values where value > maximum {
                maximum = value
            }
            var sum: Float = 0
            for value in values {
                sum += expf(value - maximum)
            }
            return maximum + logf(sum)
        }
    }

    let context: OpaquePointer
    private let vocabSize: Int
    private let maxTokenCount: Int
    private var batch: llama_batch
    /// 前回採点した文 (KVキャッシュの内容と一致する)
    private var previousRoot: Node?
    /// 前回の文が使用しているシーケンスの先頭
    private var previousFirstSequence: llama_seq_id = 0

    /// - Parameter context: 専用のコンテキスト (解放はこの型が行う)
    init(context: OpaquePointer, vocabSize: Int, maxTokenCount: Int) {
        self.context = context
        self.vocabSize = vocabSize
        self.maxTokenCount = maxTokenCount
        self.batch = llama_batch_init(numericCast(maxTokenCount), 0, numericCast(Self.capacity))
    }

    deinit {
        llama_batch_free(self.batch)
        llama_free(self.context)
    }

    /// 文ごとの対数確率を、全ての文に共通する接頭辞を除いて求める
    ///
    /// 共通の接頭辞の値は全ての文で同じため、文どうしの差は変わらない
    ///
    /// - Parameters:
    ///   - texts: 文ごとのトークン列 (2件以上capacity件以下)
    ///   - endingToken: 文の直後に続く確率も求めるトークン
    /// - Returns: 文ごとの対数確率 (採点できない場合はnil)
    func scores(of texts: [[llama_token]], endingToken: llama_token?) -> [SurfaceScore]? {
        guard (2 ... Self.capacity).contains(texts.count), let first = texts.first, let memory = llama_get_memory(self.context) else {
            return nil
        }
        let prefixCount = texts.dropFirst().reduce(first.count) { count, tokens in
            zip(first.prefix(count), tokens).prefix { $0 == $1 }.count
        }
        guard prefixCount > 0 else {
            return nil
        }

        let firstSequence = llama_seq_id(Self.capacity) - self.previousFirstSequence
        let root = Node(token: 0, reusing: nil)
        var paths: [[Node]] = []
        // 前回の採点に無く、推論が必要な節
        var pending: [(node: Node, position: Int)] = []
        // 前回の採点から写すKVキャッシュ
        var copies: [(source: llama_seq_id, sequence: llama_seq_id, count: Int)] = []
        var nodeCount = 0
        for (index, tokens) in texts.enumerated() {
            let sequence = firstSequence + llama_seq_id(index)
            var path: [Node] = []
            path.reserveCapacity(tokens.count)
            var previous = self.previousRoot
            var copy: (source: llama_seq_id, sequence: llama_seq_id, count: Int)?
            for (position, token) in tokens.enumerated() {
                previous = previous?.child(token)
                if position >= prefixCount - 1, previous?.logits.isEmpty == true {
                    // 前回はロジットを求めていないため、ここから推論し直す
                    previous = nil
                }
                if let previous {
                    copy = (previous.sequences[0], sequence, position + 1)
                }
                let parent = path.last ?? root
                let node: Node
                if let shared = parent.child(token) {
                    node = shared
                } else {
                    node = Node(token: token, reusing: previous)
                    parent.append(node)
                    nodeCount += 1
                    if previous == nil {
                        pending.append((node, position))
                    }
                }
                node.sequences.append(sequence)
                path.append(node)
            }
            if let copy {
                copies.append(copy)
            }
            paths.append(path)
        }
        // 共通する枝は1つの節になるため、KVキャッシュに必要な量は節の数と等しい
        guard nodeCount <= self.maxTokenCount else {
            return nil
        }
        for copy in copies {
            llama_memory_seq_cp(memory, copy.source, copy.sequence, 0, llama_pos(copy.count))
        }
        for index in 0 ..< llama_seq_id(Self.capacity) {
            _ = llama_memory_seq_rm(memory, self.previousFirstSequence + index, -1, -1)
        }
        self.previousRoot = nil
        self.previousFirstSequence = firstSequence

        if !pending.isEmpty {
            self.batch.n_tokens = 0
            for (node, position) in pending {
                self.add(node.token, at: position, to: node.sequences, logits: position >= prefixCount - 1)
            }
            guard llama_decode(self.context, self.batch) == 0 else {
                _ = llama_memory_seq_rm(memory, -1, -1, -1)
                return nil
            }
            for (index, (node, position)) in pending.enumerated() where position >= prefixCount - 1 {
                guard let logits = llama_get_logits_ith(self.context, Int32(index)) else {
                    _ = llama_memory_seq_rm(memory, -1, -1, -1)
                    return nil
                }
                node.logits = Array(UnsafeBufferPointer(start: logits, count: self.vocabSize))
            }
        }
        self.previousRoot = root

        return zip(texts, paths).map { tokens, path in
            SurfaceScore(
                value: (prefixCount ..< tokens.count).reduce(0) { $0 + path[$1 - 1].logProbability(of: tokens[$1]) },
                ending: endingToken.flatMap { path.last?.logProbability(of: $0) }
            )
        }
    }

    private func add(_ token: llama_token, at position: Int, to sequences: [llama_seq_id], logits: Bool) {
        let index = Int(self.batch.n_tokens)
        self.batch.token[index] = token
        self.batch.pos[index] = llama_pos(position)
        self.batch.n_seq_id[index] = Int32(sequences.count)
        for (offset, sequence) in sequences.enumerated() {
            self.batch.seq_id[index]![offset] = sequence
        }
        self.batch.logits[index] = logits ? 1 : 0
        self.batch.n_tokens += 1
    }
}
