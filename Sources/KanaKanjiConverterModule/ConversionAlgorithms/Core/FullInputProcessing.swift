//
//  all.swift
//  Keyboard
//
//  Created by ensan on 2020/09/14.
//  Copyright © 2020 ensan. All rights reserved.
//

import Algorithms
import Foundation
import SwiftUtils

extension Kana2Kanji {
    /// カナを漢字に変換する関数, 前提はなくかな列が与えられた場合。
    /// - Parameters:
    ///   - inputData: 入力データ。
    ///   - N_best: N_best。
    ///   - reusesForwardStates: 渡されたラティスの各ノードに残る前回の計算結果を再利用する
    ///
    ///     結果は再利用しない場合と同じになる
    ///
    ///     渡すラティスは、同じ入力のラティスかbuildLatticeWithIncrementalCacheで更新したラティスに限る (残したノードより手前へノードを加除したラティスでは古い結果を復元する)
    /// - Returns:
    ///   変換候補。
    /// ### 実装状況
    /// (0)多用する変数の宣言。
    ///
    /// (1)まず、追加された一文字に繋がるノードを列挙する。
    ///
    /// (2)次に、計算済みノードから、(1)で求めたノードにつながるようにregisterして、N_bestを求めていく。
    ///
    /// (3)(1)のregisterされた結果をresultノードに追加していく。この際EOSとの連接計算を行っておく。
    ///
    /// (4)ノードをアップデートした上で返却する。
    ///
    /// - Note: [Hazkey Community Patch]
    func kana2lattice_all(
        _ inputData: ComposingText,
        N_best: Int,
        needTypoCorrection: Bool,
        preprocessedLattice: Lattice? = nil,
        reusesForwardStates: Bool = false,
        dicdataStoreState: DicdataStoreState
    ) -> (result: LatticeNode, lattice: Lattice) {
        debug("新規に計算を行います。inputされた文字列は\(inputData.input.count)文字分の\(inputData.convertTarget)")
        let result: LatticeNode = LatticeNode.EOSNode
        let inputCount: Int = inputData.input.count
        let surfaceCount = inputData.convertTarget.count
        let indexMap = LatticeDualIndexMap(inputData)
        let latticeIndices = indexMap.indices(inputCount: inputCount, surfaceCount: surfaceCount)
        let lattice: Lattice
        if let preprocessedLattice {
            lattice = preprocessedLattice
        } else {
            let rawNodes = latticeIndices.map { index in
                let inputRange: (startIndex: Int, endIndexRange: Range<Int>?)? = if let iIndex = index.inputIndex {
                    (iIndex, nil)
                } else {
                    nil
                }
                let surfaceRange: (startIndex: Int, endIndexRange: Range<Int>?)? = if let sIndex = index.surfaceIndex {
                    (sIndex, nil)
                } else {
                    nil
                }
                return dicdataStore.lookupDicdata(
                    composingText: inputData,
                    inputRange: inputRange,
                    surfaceRange: surfaceRange,
                    needTypoCorrection: needTypoCorrection,
                    state: dicdataStoreState
                )
            }
            lattice = Lattice(
                inputCount: inputCount,
                surfaceCount: surfaceCount,
                rawNodes: rawNodes
            )
        }
        // [Hazkey Community Patch]
        if reusesForwardStates {
            self.searchReusingForwardStates(
                lattice: lattice,
                latticeIndices: latticeIndices,
                indexMap: indexMap,
                inputCount: inputCount,
                surfaceCount: surfaceCount,
                nBest: N_best,
                resultNode: result
            )
            return (result: result, lattice: lattice)
        }
        var transitions = self.transitions(to: lattice, nBest: N_best)
        // 「i文字目から始まるnodes」に対して
        for (isHead, nodeArray) in lattice.indexedNodes(indices: latticeIndices) {
            // それぞれのnodeに対して
            for node in nodeArray {
                if node.prevs.isEmpty {
                    continue
                }
                if self.dicdataStore.shouldBeRemoved(data: node.data) {
                    continue
                }
                // 生起確率を取得する。
                let wValue: PValue = node.data.value()
                if isHead {
                    // valuesを更新する
                    node.values = node.prevs.map {$0.totalValue + wValue + self.dicdataStore.getCCValue($0.data.rcid, node.data.lcid)}
                } else {
                    // valuesを更新する
                    node.values = node.prevs.map {$0.totalValue + wValue}
                }
                // 後続ノードのindex（正規化する）
                let nextIndex = indexMap.dualIndex(for: node.range.endIndex)
                // 文字数がcountと等しい場合登録する
                if nextIndex.surfaceIndex == surfaceCount {
                    self.updateResultNode(with: node, resultNode: result)
                } else {
                    self.updateNextNodes(with: node, at: nextIndex, transitions: &transitions)
                }
            }
        }
        return (result: result, lattice: lattice)
    }

    // [Hazkey Community Patch]
    /// 全体の探索のうち、前回から変わらないノードの計算を省く
    ///
    /// 遷移元が1つでも変わった位置は全て再計算し、残りの位置は新しいノードへの遷移のみを計算する
    private func searchReusingForwardStates(
        lattice: Lattice,
        latticeIndices: [LatticeDualIndexMap.DualIndex],
        indexMap: LatticeDualIndexMap,
        inputCount: Int,
        surfaceCount: Int,
        nBest: Int,
        resultNode: LatticeNode
    ) {
        /// 遷移先のうち計算が必要なノード
        var staleNodes: [LatticeNode] = []
        var changedInputIndices: Set<Int> = []
        var changedSurfaceIndices: Set<Int> = []
        for index in latticeIndices {
            let isChanged = index.inputIndex.map(changedInputIndices.contains) ?? false
                || index.surfaceIndex.map(changedSurfaceIndices.contains) ?? false
            for node in lattice[index: index] {
                if !isChanged, let forward = node.unconstrainedForward, forward.startIndex == index, forward.nBest == nBest {
                    node.prevs = forward.prevs
                    continue
                }
                node.unconstrainedForward = nil
                staleNodes.append(node)
                let nextIndex = indexMap.dualIndex(for: node.range.endIndex)
                if let i = nextIndex.inputIndex { changedInputIndices.insert(i) }
                if let i = nextIndex.surfaceIndex { changedSurfaceIndices.insert(i) }
            }
        }
        let staleLattice = Lattice(inputCount: inputCount, surfaceCount: surfaceCount, rawNodes: staleNodes.map { [$0] })
        var transitions = self.transitions(to: staleLattice, nBest: nBest)
        for index in latticeIndices {
            let isHead = index.inputIndex == 0 && index.surfaceIndex == 0
            for node in lattice[index: index] {
                // この位置へ至るノードは全て処理済みなので、このノードへ至る経路は以後変わらない
                if node.unconstrainedForward == nil {
                    node.unconstrainedForward = .init(startIndex: index, nBest: nBest, prevs: node.prevs)
                }
                if node.prevs.isEmpty || self.dicdataStore.shouldBeRemoved(data: node.data) {
                    continue
                }
                let nextIndex = indexMap.dualIndex(for: node.range.endIndex)
                let reachesEnd = nextIndex.surfaceIndex == surfaceCount
                if !reachesEnd, staleLattice[index: nextIndex].isEmpty {
                    continue
                }
                let wValue: PValue = node.data.value()
                node.values = node.prevs.map {
                    $0.totalValue + wValue + (isHead ? self.dicdataStore.getCCValue($0.data.rcid, node.data.lcid) : 0)
                }
                if reachesEnd {
                    self.updateResultNode(with: node, resultNode: resultNode)
                } else {
                    self.updateNextNodes(with: node, at: nextIndex, transitions: &transitions)
                }
            }
        }
    }

    func updateResultNode(with node: LatticeNode, resultNode: LatticeNode) {
        for index in node.prevs.indices {
            let newnode: RegisteredNode = node.getRegisteredNode(index, value: node.values[index])
            resultNode.prevs.append(newnode)
        }
    }
    // [Hazkey Community Patch]
    /// 無視すべき語を除いた、接続先の表を用意する
    func transitions(to lattice: Lattice, nBest: Int) -> LatticeTransitions {
        LatticeTransitions(to: lattice, nBest: nBest) { self.dicdataStore.shouldBeRemoved(data: $0.data) }
    }

    /// N-Best計算を高速に実行しつつ、遷移先ノードを更新する
    ///
    /// - Note: [Hazkey Community Patch]
    func updateNextNodes(with node: LatticeNode, at nextIndex: LatticeDualIndexMap.DualIndex, transitions: inout LatticeTransitions) {
        transitions.connect(from: node, values: node.values, to: nextIndex, ccLatter: self.dicdataStore.getCCLatter(node.data.rcid))
    }
}
