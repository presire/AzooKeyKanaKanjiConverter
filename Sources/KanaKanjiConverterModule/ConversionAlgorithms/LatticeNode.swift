//
//  LatticeNode.swift
//  Keyboard
//
//  Created by ensan on 2020/09/11.
//  Copyright © 2020 ensan. All rights reserved.
//

import Foundation

/// ラティスのノード。これを用いて計算する。
public final class LatticeNode {
    /// このノードが保持する辞書データ
    public let data: DicdataElement
    /// このノードの前に来ているノード。`N_best`の分だけ保存する
    var prevs: [RegisteredNode] = []
    /// `prevs`の各要素に対応するスコアのデータ
    var values: [PValue] = []
    /// inputData.input内のrange
    var range: Lattice.LatticeRange {
        didSet {
            self.registeredNodePayload = nil
            self.unconstrainedForward = nil
        }
    }
    private var registeredNodePayload: RegisteredNodePayload?
    // [Hazkey Community Patch]
    /// 制約なしの探索で確定した、このノードへ至る経路
    ///
    /// 手前の文字と辞書データが変わらない限り、文末へ文字を加えても同じ値になる
    var unconstrainedForward: UnconstrainedForward?

    // [Hazkey Community Patch]
    struct UnconstrainedForward {
        /// 計算した時の開始位置
        var startIndex: LatticeDualIndexMap.DualIndex
        var nBest: Int
        var prevs: [RegisteredNode]
    }

    /// `EOS`に対応するノード。
    static var EOSNode: LatticeNode {
        LatticeNode(data: DicdataElement.EOSData, range: .zero)
    }

    init(data: DicdataElement, range: Lattice.LatticeRange) {
        self.data = data
        self.values = [data.value()]
        self.range = range
    }

    /// `LatticeNode`の持っている情報を反映した`RegisteredNode`を作成する
    /// `LatticeNode`は複数の過去のノードを持つことができるが、`RegisteredNode`は1つしか持たない。
    func getRegisteredNode(
        _ index: Int,
        value: PValue,
        constraintState: (matched: Int, total: Int)? = nil
    ) -> RegisteredNode {
        let payload: RegisteredNodePayload
        if let registeredNodePayload {
            payload = registeredNodePayload
        } else {
            payload = RegisteredNodePayload(data: self.data, range: self.range)
            self.registeredNodePayload = payload
        }
        return RegisteredNode(
            payload: payload,
            registered: self.prevs[index],
            totalValue: value,
            constraintState: constraintState
        )
    }

    /// 再帰的にノードを遡り、`CandidateData`を構築する関数
    /// - Returns: 文節単位の区切り情報を持った変換候補データのリスト。
    /// - Note: 最終的に`EOS`ノードにおいて実行する想定のAPIになっている。
    func getCandidateData() -> [CandidateData] {
        self.prevs.map {$0.getCandidateData()}
    }
}
