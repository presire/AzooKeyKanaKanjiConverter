// [Hazkey Community Patch]
// 探索の時間の大半は、評価値の比較で捨てられる接続が占める
// 接続先のノードに触れずに比較できるように、比較に必要な値のみを並べた表を使用する

/// 同じ位置から始まるノードの、接続の比較に必要な値を並べた表
private final class TransitionTargets {
    let nodes: [LatticeNode]
    let lcids: UnsafeMutableBufferPointer<Int>
    /// 各ノードに登録済みの経路のうち、最も低い評価値
    ///
    /// 登録数が上限に達していない場合はNaN (どの値との比較も偽になる)
    let lowestValues: UnsafeMutableBufferPointer<PValue>

    init(_ nodes: [LatticeNode], nBest: Int) {
        self.nodes = nodes
        self.lcids = .allocate(capacity: nodes.count)
        self.lowestValues = .allocate(capacity: nodes.count)
        _ = self.lcids.initialize(from: nodes.lazy.map(\.data.lcid))
        _ = self.lowestValues.initialize(from: nodes.lazy.map { $0.prevs.count < nBest ? .nan : $0.prevs[nBest - 1].totalValue })
    }

    deinit {
        self.lcids.deallocate()
        self.lowestValues.deallocate()
    }
}

/// 1回の探索で使用する、位置ごとの接続先の表
///
/// 表はその位置へ最初に接続する時に作成する
///
/// 探索の間は、接続先のノードの`prevs`をこの型のみが更新する
struct LatticeTransitions {
    private let lattice: Lattice
    private let nBest: Int
    private let isExcluded: ((LatticeNode) -> Bool)?
    private var inputTargets: [TransitionTargets?]
    private var surfaceTargets: [TransitionTargets?]

    /// - Parameters:
    ///   - lattice: 接続先のノードを収めたラティス
    ///   - nBest: 1つのノードに登録する経路の数の上限
    ///   - isExcluded: 接続先から除くノードの条件 (除かない場合はnil)
    init(to lattice: Lattice, nBest: Int, excluding isExcluded: ((LatticeNode) -> Bool)? = nil) {
        self.lattice = lattice
        self.nBest = nBest
        self.isExcluded = isExcluded
        self.inputTargets = .init(repeating: nil, count: lattice.inputCount)
        self.surfaceTargets = .init(repeating: nil, count: lattice.surfaceCount)
    }

    /// 1つのノードへ至る各経路を、続きのノードへ登録する
    ///
    /// 各ノードには評価値の高い順に上限の数まで残し、同点では先に登録した経路を優先する
    ///
    /// - Parameters:
    ///   - node: 接続元のノード
    ///   - values: 接続元の語までの経路ごとの評価値 (降順)
    ///   - nextIndex: 接続先の位置
    ///   - ccLatter: 接続元の語の右側の品詞からの連接の値
    ///   - constraintStates: 経路ごとの制約との一致の状態 (制約が無い場合はnil)
    ///   - isAllowed: 評価値で残る接続について、経路の番号と接続先から登録の可否を返す
    mutating func connect(
        from node: LatticeNode,
        values: [PValue],
        to nextIndex: LatticeDualIndexMap.DualIndex,
        ccLatter: borrowing DicdataStore.CCLatter,
        constraintStates: [(matched: Int, total: Int)]? = nil,
        where isAllowed: (Int, LatticeNode) -> Bool = { _, _ in true }
    ) {
        if let index = nextIndex.inputIndex {
            let targets: TransitionTargets
            if let existing = self.inputTargets[index] {
                targets = existing
            } else {
                targets = self.makeTargets(self.lattice[index: .inputIndex(index)].inputIndexedNodes)
                self.inputTargets[index] = targets
            }
            self.connect(from: node, values: values, to: targets, ccLatter: ccLatter, constraintStates: constraintStates, where: isAllowed)
        }
        if let index = nextIndex.surfaceIndex {
            let targets: TransitionTargets
            if let existing = self.surfaceTargets[index] {
                targets = existing
            } else {
                targets = self.makeTargets(self.lattice[index: .surfaceIndex(index)].surfaceIndexedNodes)
                self.surfaceTargets[index] = targets
            }
            self.connect(from: node, values: values, to: targets, ccLatter: ccLatter, constraintStates: constraintStates, where: isAllowed)
        }
    }

    private func makeTargets(_ nodes: [LatticeNode]) -> TransitionTargets {
        let nodes = if let isExcluded { nodes.filter { !isExcluded($0) } } else { nodes }
        return TransitionTargets(nodes, nBest: self.nBest)
    }

    private func connect(
        from node: LatticeNode,
        values: [PValue],
        to targets: TransitionTargets,
        ccLatter: borrowing DicdataStore.CCLatter,
        constraintStates: [(matched: Int, total: Int)]?,
        where isAllowed: (Int, LatticeNode) -> Bool
    ) {
        guard let bestValue = values.first else {
            return
        }
        let lcids = targets.lcids
        let lowestValues = targets.lowestValues
        for k in lcids.indices {
            let ccValue = ccLatter.get(lcids[k])
            // 大半の接続は、ノードに触れずにここで捨てる (評価値は降順のため、最良の経路が下限を超えなければ残りも超えない)
            if lowestValues[k] >= ccValue + bestValue {
                continue
            }
            let nextNode = targets.nodes[k]
            for index in values.indices {
                let newValue = ccValue + values[index]
                if lowestValues[k] >= newValue {
                    break
                }
                guard isAllowed(index, nextNode) else {
                    continue
                }
                let newNode = node.getRegisteredNode(index, value: newValue, constraintState: constraintStates?[index])
                lowestValues[k] = Self.insert(newNode, into: &nextNode.prevs, nBest: self.nBest)
            }
        }
    }

    /// 経路を評価値の高い順の位置へ加え、上限を超えた末尾の経路を捨てる
    ///
    /// - Returns: 登録済みの経路のうち、最も低い評価値 (登録数が上限に達していない場合はNaN)
    private static func insert(_ newNode: RegisteredNode, into prevs: inout [RegisteredNode], nBest: Int) -> PValue {
        var position = prevs.count
        if position >= nBest {
            position = nBest - 1
            prevs[position] = newNode
        } else {
            prevs.append(newNode)
        }
        // 同点では先に登録した経路を優先する
        while position > 0, prevs[position - 1].totalValue < newNode.totalValue {
            prevs.swapAt(position - 1, position)
            position -= 1
        }
        return prevs.count < nBest ? .nan : prevs[nBest - 1].totalValue
    }
}
