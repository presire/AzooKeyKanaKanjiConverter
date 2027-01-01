//
//  LearningMemory.swift
//  Keyboard
//
//  Created by ensan on 2021/02/01.
//  Copyright © 2021 ensan. All rights reserved.
//

public import Foundation
import SwiftUtils

private struct MetadataElement: CustomDebugStringConvertible {
    init(day: UInt16, count: UInt8) {
        self.lastUsedDay = day
        self.lastUpdatedDay = day
        self.count = count
    }

    var lastUsedDay: UInt16
    var lastUpdatedDay: UInt16
    var count: UInt8

    var debugDescription: String {
        "(lastUsedDay: \(lastUsedDay), lastUpdatedDay: \(lastUpdatedDay), count: \(count))"
    }
}

/// 長期記憶用の構造体
struct LongTermLearningMemory {
    private static func pauseFileURL(directoryURL: URL) -> URL {
        directoryURL.appendingPathComponent(".pause", isDirectory: false)
    }
    private static func loudsFileURL(asTemporaryFile: Bool, directoryURL: URL) -> URL {
        if asTemporaryFile {
            return directoryURL.appendingPathComponent("memory.louds.2", isDirectory: false)
        } else {
            return directoryURL.appendingPathComponent("memory.louds", isDirectory: false)
        }
    }
    private static func metadataFileURL(asTemporaryFile: Bool, directoryURL: URL) -> URL {
        if asTemporaryFile {
            return directoryURL.appendingPathComponent("memory.memorymetadata.2", isDirectory: false)
        } else {
            return directoryURL.appendingPathComponent("memory.memorymetadata", isDirectory: false)
        }
    }
    private static func loudsCharsFileURL(asTemporaryFile: Bool, directoryURL: URL) -> URL {
        if asTemporaryFile {
            return directoryURL.appendingPathComponent("memory.loudschars2.2", isDirectory: false)
        } else {
            return directoryURL.appendingPathComponent("memory.loudschars2", isDirectory: false)
        }
    }
    private static func loudsTxt3FileURL(_ value: String, asTemporaryFile: Bool, directoryURL: URL) -> URL {
        if asTemporaryFile {
            return directoryURL.appendingPathComponent("memory\(value).loudstxt3.2", isDirectory: false)
        } else {
            return directoryURL.appendingPathComponent("memory\(value).loudstxt3", isDirectory: false)
        }
    }
    private static func fileExist(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }
    /// 上書きする関数
    /// - Parameters:
    ///   - fromURL: 上書きする内容を持ったファイル。消去はされない。
    ///   - toURL: 上書きされるファイル。元あったファイルは消去され、`fromURL`で指定された中身になる。
    private static func overwrite(from fromURL: URL, to toURL: URL) throws {
        // これは成功してもしなくても良い
        // - ファイルが存在して削除ができない場合はエラーにしたいが、その後のcopyが失敗するので問題ない。
        // - ファイルが存在せず削除ができない場合はエラーにしたくないが、その後のcopyが成功するので問題ない。
        try? FileManager.default.removeItem(at: toURL)
        // `.2`ファイルは残したままreplaceを実施する。
        try FileManager.default.copyItem(at: fromURL, to: toURL)
    }

    /// 学習が壊れた状態にあるか判定する関数
    ///  - note: 壊れている場合、一時的に学習をオフにすると良い。
    static func memoryCollapsed(directoryURL: URL) -> Bool {
        fileExist(pauseFileURL(directoryURL: directoryURL))
    }

    static var txtFileSplit: Int { DictionaryBuilder.entriesPerShard }

    /// - note:
    ///   この関数は出現数(`metadata.count`)と単語の長さ(`dicdata.ruby.count`)に基づいてvalueを決める。
    ///   出現数が大きいほどvalueは大きくなり、単語が長いほどvalueは大きくなる。
    ///   特に、単語の長さが1のとき、値域は`[-5, -8]`となる。一方単語の長さが2であれば値域は`[-3, -6]`であり、長さ4ならば`[-2, -5]`となる。
    fileprivate static func valueForData(metadata: MetadataElement, dicdata: DicdataElement) -> PValue {
        let d = 1 - Double(metadata.count) / 255
        return PValue(-1 - 4 / Double(dicdata.ruby.count) - 3 * pow(d, 3))
    }

    fileprivate struct MetadataBlock {
        var metadata: [MetadataElement]

        func makeBinary() -> Data {
            var data = Data()
            var metadata: [MetadataElement] = self.metadata.map { MetadataElement(day: $0.lastUsedDay, count: $0.count) }
            // エントリのカウントを1byteでエンコード
            var count = UInt8(metadata.count)
            data.append(contentsOf: Data(bytes: &count, count: MemoryLayout<UInt8>.size))
            for i in metadata.indices {
                data.append(contentsOf: Data(bytes: &metadata[i], count: MemoryLayout<MetadataElement>.size))
            }
            return data
        }

        /// メタデータ全体をノードごとの並びとして厳密に読み出す
        ///
        /// 件数や長さが範囲外の入力は確保の前に棄却して列挙時のエラーを投げる
        ///
        /// 巨大な宣言件数でのメモリ確保による落ちを防ぐための検査である
        ///
        /// - Parameter data: メタデータファイル全体のバイナリ
        /// - Returns: ノードごとのメタデータの並び
        /// - Throws: 壊れた内容の場合はLearningMemoryEnumerationErrorのmalformedMetadata
        ///
        /// - Note: [Hazkey Community Patch]
        static func readAll(from data: Data) throws -> [MetadataBlock] {
            let nodeCountSize = MemoryLayout<UInt32>.size
            guard data.count >= nodeCountSize else {
                throw LearningMemoryEnumerationError.malformedMetadata
            }

            let nodeCount = data.withUnsafeBytes { buffer in
                buffer.loadUnaligned(fromByteOffset: 0, as: UInt32.self)
            }
            var offset = nodeCountSize
            // 各ノードは少なくとも件数の1バイトを持つ
            //
            // 残りのバイト数を超えるノード数は壊れているため、確保の前に棄却する
            guard Int(nodeCount) <= data.count - offset else {
                throw LearningMemoryEnumerationError.malformedMetadata
            }
            var blocks: [MetadataBlock] = []
            blocks.reserveCapacity(Int(nodeCount))

            for _ in 0 ..< Int(nodeCount) {
                guard offset < data.count else {
                    throw LearningMemoryEnumerationError.malformedMetadata
                }
                let itemCount = Int(data[data.startIndex + offset])
                offset += MemoryLayout<UInt8>.size
                let byteCount = itemCount * MemoryLayout<MetadataElement>.size
                guard byteCount <= data.count - offset else {
                    throw LearningMemoryEnumerationError.malformedMetadata
                }

                var metadata: [MetadataElement] = []
                metadata.reserveCapacity(itemCount)
                for _ in 0 ..< itemCount {
                    let element = data.withUnsafeBytes { buffer in
                        buffer.loadUnaligned(
                            fromByteOffset: offset,
                            as: MetadataElement.self
                        )
                    }
                    metadata.append(element)
                    offset += MemoryLayout<MetadataElement>.size
                }
                blocks.append(.init(metadata: metadata))
            }

            guard offset == data.count else {
                throw LearningMemoryEnumerationError.malformedMetadata
            }
            return blocks
        }

        /// 指定したノードのメタデータのみを読み出す (語の無いノードは結果に含めない)
        ///
        /// - Parameters:
        ///   - nodeIndices: ノード番号の一覧
        ///   - data: メタデータファイル全体のバイナリ
        /// - Returns: ノード番号ごとのメタデータ
        /// - Throws: 壊れた内容の場合はLearningMemoryEnumerationErrorのmalformedMetadata
        ///
        /// - Note: [Hazkey Community Patch]
        static func read(at nodeIndices: Set<Int>, from data: Data) throws -> [Int: MetadataBlock] {
            guard let last = nodeIndices.max() else {
                return [:]
            }
            return try data.withUnsafeBytes { buffer in
                var offset = MemoryLayout<UInt32>.size
                guard buffer.count >= offset, last < Int(buffer.loadUnaligned(as: UInt32.self)) else {
                    throw LearningMemoryEnumerationError.malformedMetadata
                }
                var blocks: [Int: MetadataBlock] = [:]
                for index in 0 ... last {
                    guard offset < buffer.count else {
                        throw LearningMemoryEnumerationError.malformedMetadata
                    }
                    let start = offset + MemoryLayout<UInt8>.size
                    let itemCount = Int(buffer[offset])
                    offset = start + itemCount * MemoryLayout<MetadataElement>.size
                    guard offset <= buffer.count else {
                        throw LearningMemoryEnumerationError.malformedMetadata
                    }
                    if itemCount > 0, nodeIndices.contains(index) {
                        blocks[index] = .init(metadata: (0 ..< itemCount).map {
                            buffer.loadUnaligned(fromByteOffset: start + $0 * MemoryLayout<MetadataElement>.size, as: MetadataElement.self)
                        })
                    }
                }
                return blocks
            }
        }
    }

    fileprivate struct DataBlock {
        var count: Int {
            data.count
        }
        var ruby: String
        var data: [(word: String, lcid: Int, rcid: Int, mid: Int, score: PValue)]

        init(dicdata: [DicdataElement]) {
            self.ruby = ""
            self.data = []

            for element in dicdata {
                if self.ruby.isEmpty {
                    self.ruby = element.ruby
                }
                self.data.append((element.word, element.lcid, element.rcid, element.mid, element.value()))
            }
        }

        func makeLoudstxt3Entry() -> Data {
            var data = Data()
            // エントリのカウントを2byteでエンコード
            var count = UInt16(self.count)
            data.append(contentsOf: Data(bytes: &count, count: MemoryLayout<UInt16>.size))

            // 数値データ部をエンコード
            // 10byteが1つのエントリに対応するので、10*count byte
            for (_, lcid, rcid, mid, score) in self.data {
                assert(0 <= lcid && lcid <= UInt16.max)
                assert(0 <= rcid && rcid <= UInt16.max)
                assert(0 <= mid && mid <= UInt16.max)
                var lcid = UInt16(lcid)
                var rcid = UInt16(rcid)
                var mid = UInt16(mid)
                data.append(contentsOf: Data(bytes: &lcid, count: MemoryLayout<UInt16>.size))
                data.append(contentsOf: Data(bytes: &rcid, count: MemoryLayout<UInt16>.size))
                data.append(contentsOf: Data(bytes: &mid, count: MemoryLayout<UInt16>.size))
                var score = Float32(score)
                data.append(contentsOf: Data(bytes: &score, count: MemoryLayout<Float32>.size))
            }
            // wordをエンコード
            // 最先頭の要素はrubyになる
            let text = ([self.ruby] + self.data.map { $0.word == self.ruby ? "" : $0.word }).joined(separator: "\t")
            data.append(contentsOf: text.data(using: .utf8, allowLossyConversion: false)!)
            return data
        }
    }

    /// 関連するファイルを全て削除する
    static func reset(directoryURL: URL) throws {
        // 全削除する
        let fileURLs = try FileManager.default.contentsOfDirectory(at: directoryURL, includingPropertiesForKeys: nil)
        for file in fileURLs {
            if file.isFileURL && (
                // 学習データファイル
                file.path.hasSuffix(".loudstxt3")
                    || file.path.hasSuffix(".loudschars2")
                    || file.path.hasSuffix(".memorymetadata")
                    || file.path.hasSuffix(".louds")
                    // 一時ファイル
                    || file.path.hasSuffix(".loudstxt3.2")
                    || file.path.hasSuffix(".loudschars2.2")
                    || file.path.hasSuffix(".memorymetadata.2")
                    || file.path.hasSuffix(".louds.2")
                    // .pauseファイル
                    || file.path.hasSuffix(".pause")
                    // 古い学習機能のデータファイル
                    || file.path.hasSuffix("learningMemory.txt")
            ) {
                try FileManager.default.removeItem(at: file)
            }
        }
    }

    /// 永続化済み学習メモリから指定した読みに完全一致する行のキーを取得する
    ///
    /// 変換経路が持つ学習データのLOUDSで各読みをノード番号へ解決する
    ///
    /// 番号をシャード別にまとめることで、シャードの読み出しを1回の呼び出しで高々1回に抑える
    ///
    /// 一時記憶は参照しない
    ///
    /// - Parameters:
    ///   - directoryURL: 学習データの置き場
    ///   - louds: 変換経路が持つ学習データのLOUDS
    ///   - char2UInt8: 文字から文字IDへの対応表
    ///   - exactReadings: 完全一致で探す読みの一覧
    /// - Returns: 読みと表記と品詞IDのキーの一覧
    /// - Throws: 停止中や壊れたシャードの場合は列挙時のエラー
    ///
    /// - Note: [Hazkey Community Patch]
    static func persistedLearningMemoryKeys(
        directoryURL: URL,
        louds: LOUDS,
        char2UInt8: [Character: UInt8],
        exactReadings: some Sequence<String>
    ) throws -> [PersistedLearningMemoryKey] {
        guard !fileExist(pauseFileURL(directoryURL: directoryURL)) else {
            throw LearningMemoryEnumerationError.pausedSnapshot
        }
        var nodeIndices: Set<Int> = []
        for reading in exactReadings where !reading.isEmpty {
            // 未知文字を含む読みは木に存在し得ないため、シャードの読み出しなしで棄却する
            guard let chars = LearningManager.keyToChars(reading, char2UInt8: char2UInt8),
                  let nodeIndex = louds.searchNodeIndex(chars: chars) else {
                continue
            }
            nodeIndices.insert(nodeIndex)
        }
        guard !nodeIndices.isEmpty else {
            return []
        }
        var keys: [PersistedLearningMemoryKey] = []
        let indicesByShard = [Int: [Int]](grouping: nodeIndices, by: { $0 >> DictionaryBuilder.shardShift })
        for (shardIndex, indices) in indicesByShard {
            let shardURL = loudsTxt3FileURL("\(shardIndex)", asTemporaryFile: false, directoryURL: directoryURL)
            let shardData: Data
            do {
                shardData = try Data(contentsOf: shardURL)
            } catch {
                throw LearningMemoryEnumerationError.malformedShard
            }
            let rows = try LOUDS.parsePersistedMemoryRows(
                binary: shardData,
                localIndices: indices.map { $0 & DictionaryBuilder.localMask }
            )
            keys.append(
                contentsOf: rows.map {
                    PersistedLearningMemoryKey(reading: $0.ruby, word: $0.word, lcid: $0.lcid, rcid: $0.rcid)
                }
            )
        }
        return keys
    }

    /// 永続化済み学習メモリから、指定した読みに完全一致する語を学習回数とともに取得する
    ///
    /// どの読みも学習した語の先頭と一致しない場合は、メタデータとシャードを読み出さない
    ///
    /// - Parameters:
    ///   - directoryURL: 学習データの置き場
    ///   - louds: 変換経路が持つ学習データのLOUDS
    ///   - exactReadings: 読みの文字ID列の一覧
    /// - Returns: 学習した語の一覧
    /// - Throws: 停止中や壊れた内容の場合は列挙時のエラー
    ///
    /// - Note: [Hazkey Community Patch]
    static func learningMemoryEntries(
        directoryURL: URL,
        louds: LOUDS,
        exactReadings: some Sequence<[UInt8]>
    ) throws -> [LearningMemoryEntry] {
        guard !fileExist(pauseFileURL(directoryURL: directoryURL)) else {
            throw LearningMemoryEnumerationError.pausedSnapshot
        }
        let nodeIndices = Set(exactReadings.lazy.compactMap { louds.searchNodeIndex(chars: $0) })
        guard !nodeIndices.isEmpty else {
            return []
        }
        let metadata = try Data(contentsOf: metadataFileURL(asTemporaryFile: false, directoryURL: directoryURL))
        let blocksByShard = Dictionary(grouping: try MetadataBlock.read(at: nodeIndices, from: metadata)) { $0.key >> DictionaryBuilder.shardShift }
        return try blocksByShard.flatMap { shardIndex, blocks in
            let shard = try Data(contentsOf: loudsTxt3FileURL("\(shardIndex)", asTemporaryFile: false, directoryURL: directoryURL))
            return try blocks.flatMap { nodeIndex, block in
                let data = LOUDS.parseLoudstxt3Binary(binary: shard, indices: [nodeIndex & DictionaryBuilder.localMask])
                guard data.count == block.metadata.count else {
                    throw LearningMemoryEnumerationError.inconsistentSnapshot
                }
                return zip(data, block.metadata).map(self.entry)
            }
        }
    }

    fileprivate static func entry(data: DicdataElement, metadata: MetadataElement) -> LearningMemoryEntry {
        .init(data: data, count: metadata.count, lastUsed: self.date(for: metadata.lastUsedDay), lastUpdated: self.date(for: metadata.lastUpdatedDay))
    }

    /// 永続化済み学習メモリを指定範囲のみ列挙する
    ///
    /// 末尾まで走査して件数の整合性を確認する
    ///
    /// - Parameters:
    ///   - directoryURL: 学習データの置き場
    ///   - offset: 先頭から数えた開始位置
    ///   - limit: 取得する上限件数
    /// - Returns: 指定範囲のエントリと総件数と次の開始位置
    /// - Throws: 壊れた内容の場合は列挙時のエラー
    ///
    /// - Note: [Hazkey Community Patch]
    static func learningMemoryEntries(
        directoryURL: URL,
        offset: Int,
        limit: Int
    ) throws -> LearningMemoryPage {
        try scanLearningMemoryEntries(
            directoryURL: directoryURL,
            offset: offset,
            limit: limit,
            stoppingWhenPageIsFull: false
        )
    }

    /// 永続化済み学習メモリを先頭から上限まで1回の走査で取得する
    ///
    /// 末尾まで走査した場合は整合性を確認する
    ///
    /// 上限で打ち切った場合は件数のみを報告する
    ///
    /// - Parameters:
    ///   - directoryURL: 学習データの置き場
    ///   - limit: 取得する上限件数
    /// - Returns: 先頭からのエントリと総件数と次の開始位置
    /// - Throws: 壊れた内容の場合は列挙時のエラー
    ///
    /// - Note: [Hazkey Community Patch]
    static func learningMemoryEntriesSinglePass(
        directoryURL: URL,
        limit: Int
    ) throws -> LearningMemoryPage {
        try scanLearningMemoryEntries(
            directoryURL: directoryURL,
            offset: 0,
            limit: limit,
            stoppingWhenPageIsFull: true
        )
    }

    /// 永続化済み学習メモリの走査の実体
    ///
    /// ページ取得では上限に達しても末尾まで走査して件数の整合性を確認する
    ///
    /// 単回取得では上限に達した時点で走査を打ち切り、件数のみを報告する
    ///
    /// - Parameters:
    ///   - directoryURL: 学習データの置き場
    ///   - offset: 先頭から数えた開始位置
    ///   - limit: 取得する上限件数
    ///   - stoppingWhenPageIsFull: 上限で打ち切る場合はtrue
    /// - Returns: 指定範囲のエントリと総件数と次の開始位置
    /// - Throws: 壊れた内容の場合は列挙時のエラー
    ///
    /// - Note: [Hazkey Community Patch]
    private static func scanLearningMemoryEntries(
        directoryURL: URL,
        offset: Int,
        limit: Int,
        stoppingWhenPageIsFull: Bool
    ) throws -> LearningMemoryPage {
        guard offset >= 0 else {
            throw LearningMemoryEnumerationError.invalidOffset
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directoryURL.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw LearningMemoryEnumerationError.directoryMissing
        }
        guard !fileExist(pauseFileURL(directoryURL: directoryURL)) else {
            throw LearningMemoryEnumerationError.pausedSnapshot
        }

        let metadataURL = metadataFileURL(asTemporaryFile: false, directoryURL: directoryURL)
        guard fileExist(metadataURL) else {
            return .init(entries: [], totalCount: 0, nextOffset: nil)
        }

        let metadataBlocks = try MetadataBlock.readAll(from: Data(contentsOf: metadataURL))
        let totalCount = metadataBlocks.reduce(into: 0) { $0 += $1.metadata.count }
        let pageStart = min(offset, totalCount)
        let pageEnd = pageStart + min(limit, totalCount - pageStart)
        let pageRange = pageStart ..< pageEnd
        var entries: [LearningMemoryEntry] = []
        entries.reserveCapacity(pageRange.count)
        var rowIndex = 0
        var stoppedEarly = false

        shardLoop: for shardIndex in 0 ..< (metadataBlocks.count + txtFileSplit - 1) / txtFileSplit {
            let shardURL = loudsTxt3FileURL("\(shardIndex)", asTemporaryFile: false, directoryURL: directoryURL)
            guard fileExist(shardURL) else {
                throw LearningMemoryEnumerationError.malformedShard
            }
            let shardData = try Data(contentsOf: shardURL)
            guard shardData.count >= MemoryLayout<UInt16>.size else {
                throw LearningMemoryEnumerationError.malformedShard
            }
            let nodeCount = shardData.withUnsafeBytes { buffer in
                Int(buffer.loadUnaligned(fromByteOffset: 0, as: UInt16.self))
            }
            let firstNode = shardIndex * txtFileSplit
            let nodesInShard = min(txtFileSplit, metadataBlocks.count - firstNode)
            guard nodeCount >= nodesInShard else {
                throw LearningMemoryEnumerationError.malformedShard
            }

            for localNodeIndex in 0 ..< nodesInShard {
                let data = LOUDS.getMemoryDataForLoudstxt3(
                    "\(shardIndex)",
                    indices: [localNodeIndex],
                    cache: shardData,
                    memoryURL: directoryURL
                )
                let metadata = metadataBlocks[firstNode + localNodeIndex].metadata
                guard data.count == metadata.count else {
                    throw LearningMemoryEnumerationError.inconsistentSnapshot
                }
                for (element, elementMetadata) in zip(data, metadata) {
                    if pageRange.contains(rowIndex) {
                        entries.append(self.entry(data: element, metadata: elementMetadata))
                    }
                    rowIndex += 1
                }
                if stoppingWhenPageIsFull, rowIndex >= pageEnd, pageEnd < totalCount {
                    stoppedEarly = true
                    break shardLoop
                }
            }
        }

        guard stoppedEarly || rowIndex == totalCount else {
            throw LearningMemoryEnumerationError.inconsistentSnapshot
        }
        let nextOffset = offset + entries.count < totalCount ? offset + entries.count : nil
        return .init(entries: entries, totalCount: totalCount, nextOffset: nextOffset)
    }

    private static func date(for day: UInt16) -> Date {
        Date(timeIntervalSince1970: TimeInterval(Int(day) + 19000) * 86400)
    }

    /// 一時記憶と長期記憶の学習データをマージする
    static func merge(tempTrie: consuming TemporalLearningMemoryTrie, forgetTargets: [DicdataElement] = [], directoryURL: URL, maxMemoryCount: Int, char2UInt8: [Character: UInt8]) throws {
        // [Hazkey Community Patch]
        let forgetTargetWords = Set(forgetTargets.map { $0.word })
        try merge(
            tempTrie: tempTrie,
            forgetPolicy: .words(forgetTargetWords),
            directoryURL: directoryURL,
            maxMemoryCount: maxMemoryCount,
            char2UInt8: char2UInt8
        )
    }

    /// 一時記憶と長期記憶を統合し、指定したキーに一致する学習のみを正確に削除する
    ///
    /// 表記のみが一致する別品詞の語は削除しない
    ///
    /// - Parameters:
    ///   - tempTrie: 統合する一時記憶
    ///   - target: 削除対象の読みと表記と品詞ID
    ///   - directoryURL: 学習データの置き場
    ///   - maxMemoryCount: 保持する上限件数
    ///   - char2UInt8: 文字から文字IDへの対応表
    /// - Throws: 書き込みに失敗した場合はファイル操作のエラー
    ///
    /// - Note: [Hazkey Community Patch]
    static func mergeExactlyForgetting(tempTrie: consuming TemporalLearningMemoryTrie, target: LearningMemoryKey, directoryURL: URL, maxMemoryCount: Int, char2UInt8: [Character: UInt8]) throws {
        try merge(
            tempTrie: tempTrie,
            forgetPolicy: .exact(target),
            directoryURL: directoryURL,
            maxMemoryCount: maxMemoryCount,
            char2UInt8: char2UInt8
        )
    }

    /// 統合時に取り除く学習データの選び方
    ///
    /// - Note: [Hazkey Community Patch]
    private enum ForgetPolicy {
        /// 表記が一致する語を全て取り除く選び方
        case words(Set<String>)
        /// 読みと表記と品詞IDが一致するもののみを取り除く選び方
        case exact(LearningMemoryKey)

        /// 指定した語が取り除き対象の場合にtrueを返す
        ///
        /// - Parameter element: 調べる語
        /// - Returns: 対象の場合はtrue
        func matches(_ element: DicdataElement) -> Bool {
            switch self {
            case .words(let words):
                words.contains(element.word)
            case .exact(let target):
                target.matches(element)
            }
        }
    }

    private static func merge(tempTrie: consuming TemporalLearningMemoryTrie, forgetPolicy: ForgetPolicy, directoryURL: URL, maxMemoryCount: Int, char2UInt8: [Character: UInt8]) throws {
        // MARK: `.pause`ファイルが存在する場合、`merge`を行う前に`.2`ファイルの復活を試み、失敗した場合は`merge`を諦める。
        if fileExist(pauseFileURL(directoryURL: directoryURL)) {
            debug("LongTermLearningMemory merge collapsion detected, trying recovery...")
            try overwriteTempFiles(
                directoryURL: directoryURL,
                loudsFileTemp: nil,
                loudsCharsFileTemp: nil,
                metadataFileTemp: nil,
                loudsTxt3FileCount: nil,
                removingRead2File: true
            )
        }

        // MARK: ここで、前回のファイルの更新は問題なく成功していることが確認できる
        let startTime = Date()
        let today = LearningManager.today
        var newTrie = consume tempTrie
        // 構造:
        // dataCount(UInt32), count, data*count, count, data*count, ...
        // MARK: 読み出しは、`metadataFile`が存在しなかった場合（学習が一切ない場合）に失敗する。
        // [Hazkey Community Patch]
        // 先頭4バイトの件数すら読めないメタデータも学習が一切ない場合と同じに扱う
        let storedMetadata = (try? Data(contentsOf: metadataFileURL(asTemporaryFile: false, directoryURL: directoryURL))) ?? Data()
        let ltMetadata = storedMetadata.count >= 4 ? storedMetadata : Data([.zero, .zero, .zero, .zero])
        var metadataOffset = ltMetadata.startIndex
        // 最初の4byteはentry countに対応する
        let declaredEntryCount = Int(ltMetadata[metadataOffset ..< metadataOffset + 4].toArray(of: UInt32.self)[0])
        // 各ノードは少なくとも1バイトを持つため、残りのバイト数を超える件数は壊れている
        //
        // 走査するシャードの数を抑えるために丸める
        let entryCount = min(declaredEntryCount, ltMetadata.count - 4)
        metadataOffset += 4

        debug("LongTermLearningMemory merge entryCount", entryCount, ltMetadata.count)

        // 1ノード分のメタデータを読む
        //
        // 範囲外の場合はnilを返し、以降のメタデータとの対応は取れないものとする
        func readMetadataBlock() -> [MetadataElement]? {
            guard metadataOffset < ltMetadata.endIndex else {
                return nil
            }
            // 1バイトで項目数を読む
            let itemCount = Int(ltMetadata[metadataOffset])
            let byteCount = itemCount * MemoryLayout<MetadataElement>.size
            guard byteCount <= ltMetadata.endIndex - (metadataOffset + 1) else {
                return nil
            }
            metadataOffset += 1
            let metadata = (0 ..< itemCount).map {
                let range = metadataOffset + $0 * MemoryLayout<MetadataElement>.size ..< metadataOffset + ($0 + 1) * MemoryLayout<MetadataElement>.size
                return ltMetadata[range].toArray(of: MetadataElement.self)[0]
            }
            metadataOffset += byteCount
            return metadata
        }

        // シャード内の索引を読む
        //
        // 件数や索引が範囲外の場合はnilを返す
        func readShardIndices(_ loudstxtData: Data) -> [UInt32]? {
            guard loudstxtData.count >= 2 else {
                return nil
            }
            let count = Int(loudstxtData[loudstxtData.startIndex ..< loudstxtData.startIndex + 2].toArray(of: UInt16.self)[0])
            guard 2 + 4 * count <= loudstxtData.count else {
                return nil
            }
            return loudstxtData[loudstxtData.startIndex + 2 ..< loudstxtData.startIndex + 2 + 4 * count].toArray(of: UInt32.self)
        }

        // それぞれのシャードに対して処理を行う
        //
        // 読めない壊れたシャードは飛ばし、そのシャードが持つはずのノード数分のメタデータのみを読み捨てる
        //
        // 後続のシャードとの対応を保つためである
        //
        // 書き出しは各シャードへ決まったノード数ずつ行うため、件数が異なるシャードも壊れている
        //
        // 壊れたメタデータ以降は対応が取れないため、そこで長期記憶の読み込みを打ち切る
        shardLoop: for loudstxtIndex in 0 ..< entryCount / txtFileSplit + 1 {
            let expectedNodeCount = max(0, min(txtFileSplit, declaredEntryCount - loudstxtIndex * txtFileSplit))
            guard let loudstxtData = try? Data(contentsOf: loudsTxt3FileURL("\(loudstxtIndex)", asTemporaryFile: false, directoryURL: directoryURL)),
                  let indices = readShardIndices(loudstxtData),
                  indices.count == expectedNodeCount else {
                debug("LongTermLearningMemory merge failed to read \(loudstxtIndex)")
                for _ in 0 ..< expectedNodeCount {
                    guard readMetadataBlock() != nil else {
                        break shardLoop
                    }
                }
                continue
            }
            for i in indices.indices {
                guard metadataOffset < ltMetadata.endIndex else {
                    break shardLoop
                }
                // メタデータの読み取り
                guard let metadata = readMetadataBlock() else {
                    break shardLoop
                }

                // バイナリ内部でのindex
                let startIndex = Int(indices[i])
                let endIndex = i == (indices.endIndex - 1) ? loudstxtData.endIndex : Int(indices[i + 1])
                guard loudstxtData.startIndex <= startIndex, startIndex <= endIndex, endIndex <= loudstxtData.endIndex else {
                    debug("LongTermLearningMemory merge skipped a node with an out-of-range entry", loudstxtIndex, i)
                    continue
                }
                let elements = LOUDS.parseLoudstxt3Binary(binary: loudstxtData, indices: [i])
                // 該当部分を取り出してメタデータに従ってフィルター、trieに追加
                guard let ruby = elements.first?.ruby,
                      let chars = LearningManager.keyToChars(ruby, char2UInt8: char2UInt8) else {
                    continue
                }
                guard elements.count == metadata.count else {
                    debug("LongTermLearningMemory merge skipped a node whose elements and metadata counts differ", elements.count, metadata.count)
                    continue
                }
                var newDicdata: [DicdataElement] = []
                var newMetadata: [MetadataElement] = []
                for (dicdataElement, metadataElement) in zip(elements, metadata) {
                    // 忘却対象である場合は弾く（粗いチェック）
                    if forgetPolicy.matches(dicdataElement) {
                        debug("LongTermLearningMemory merge stopped because it is a forget target", dicdataElement)
                        continue
                    }
                    if ruby != dicdataElement.ruby {
                        debug("LongTermLearningMemory merge stopped because dicdataElement has different ruby", dicdataElement, ruby)
                        continue
                    }
                    var metadataElement = metadataElement
                    if today < metadataElement.lastUpdatedDay || today < metadataElement.lastUsedDay {
                        // 変なデータが入っているとアンダーフローが起こるため、明示的に新しいデータを入れ直す
                        metadataElement = MetadataElement(day: today, count: 1)
                    }
                    guard today - metadataElement.lastUsedDay < 128 else {
                        // 128日以上使っていない単語は除外
                        debug("LongTermLearningMemory merge stopped because metadata is strange", dicdataElement, metadataElement, today)
                        continue
                    }
                    var dicdataElement = dicdataElement
                    // 32日ごとにカウントを半減させる
                    while today - metadataElement.lastUpdatedDay > 32 {
                        metadataElement.count >>= 1
                        metadataElement.lastUpdatedDay += 32
                    }
                    // カウントがゼロになる場合除外
                    guard metadataElement.count > 0 else {
                        debug("LongTermLearningMemory merge stopped because count is zero", dicdataElement, metadataElement)
                        continue
                    }
                    dicdataElement.baseValue = valueForData(metadata: metadataElement, dicdata: dicdataElement)
                    newDicdata.append(dicdataElement)
                    newMetadata.append(metadataElement)
                }
                newTrie.append(dicdata: newDicdata, chars: chars, metadata: newMetadata)
            }
            // メモリ数上限を超過した場合、長いものから捨てる
            if newTrie.dicdata.count > maxMemoryCount {
                break
            }
        }
        // newTrieのデータからLOUDSを作り書き出す
        try self.update(trie: newTrie, directoryURL: directoryURL)
        debug("LongTermLearningMemory merge ⏰", Date().timeIntervalSince(startTime), newTrie.dicdata.count)
    }

    fileprivate static func make_loudstxt3(lines: [DataBlock]) -> Data {
        Loudstxt3Builder.makeBinary(entries: lines.map { line in
            (
                ruby: line.ruby,
                rows: line.data.map { .init(word: $0.word, lcid: $0.lcid, rcid: $0.rcid, mid: $0.mid, score: Float32($0.score)) }
            )
        })
    }

    enum UpdateError: Error {
        /// `.pause`が存在するため更新を停止する場合
        case pauseFileExist
        /// 停止標識を書き出した後に失敗した場合
        ///
        /// 末尾に2を付けたファイルにはこの更新の内容が揃っている
        ///
        /// 次回の統合で元のファイルの位置へ復元する
        ///
        /// 呼び出し側は同じ一時記憶を再び統合してはいけない
        ///
        /// 回数が二重に数えられるためである
        ///
        /// 関連値は失敗の原因となったエラー
        ///
        /// - Note: [Hazkey Community Patch]
        case interruptedAfterPause(any Error)
    }

    /// ファイルを安全に書き出すため、以下の手順を取る
    ///
    /// 1. 各ファイルを`memory.louds.2`のように書き出す
    /// 2. `.pause`を書き出す
    /// 3. それぞれの`.2`を元ファイルの位置にコピーする
    /// 4. `.pause`を削除する
    ///
    /// このとき、読み出し側では
    /// * `.pause`がない場合、`.2`のつかないファイルを読み出す。
    /// * `.pause`がある場合、適当なタイミングで上記ステップの`3`以降を再実行する。また、`.pause`がある場合、学習機能を停止する。
    ///
    /// 上記手順では`.pause`がない間は`.2`のつかないファイルが整合性を保っており、`.pause`がある場合は`.2`のつくファイルが整合性を保っているため、常に整合性を保ったファイルを維持することができる。
    ///
    /// 例えば1のステップの実行中にエラーが生じた場合、次回キーボードを開いた際は単に更新前のファイルを読み込む。
    ///
    /// 3のステップの実行中にエラーが生じた場合、次回キーボードを開いた際は学習を停止状態にする。ついで閉じる際に再度ステップ3を実行することで、安全に全てのファイルを更新することができる。
    static func update(trie: TemporalLearningMemoryTrie, directoryURL: URL) throws {
        // MARK: `.pause`の存在を確認し、存在していれば失敗させる
        // この場合、先に復活作業を実施すべきである
        guard !fileExist(pauseFileURL(directoryURL: directoryURL)) else {
            throw UpdateError.pauseFileExist
        }

        // MARK: 各ファイルを`.2`で書き出す
        var nodes2Characters: [UInt8] = [0x0, 0x0]
        var dicdata: [DataBlock] = [.init(dicdata: []), .init(dicdata: [])]
        var metadata: [MetadataBlock] = [.init(metadata: []), .init(metadata: [])]
        var bits: [Bool] = [true, false]
        var currentNodes: [(UInt8, Int)] = trie.nodes[0].children.sorted(by: {$0.key < $1.key})
        bits += [Bool](repeating: true, count: currentNodes.count) + [false]
        while !currentNodes.isEmpty {
            currentNodes.forEach {char, nodeIndex in
                nodes2Characters.append(char)
                dicdata.append(DataBlock(dicdata: trie.nodes[nodeIndex].dataIndices.map {trie.dicdata[$0]}))
                metadata.append(MetadataBlock(metadata: trie.nodes[nodeIndex].dataIndices.map {trie.metadata[$0]}))

                bits += [Bool](repeating: true, count: trie.nodes[nodeIndex].children.count) + [false]
            }
            currentNodes = currentNodes.flatMap {(_, nodeIndex) in trie.nodes[nodeIndex].children.sorted(by: {$0.key < $1.key})}
        }

        let loudsFileTemp = loudsFileURL(asTemporaryFile: true, directoryURL: directoryURL)
        let loudsCharsFileTemp = loudsCharsFileURL(asTemporaryFile: true, directoryURL: directoryURL)
        do {
            try DictionaryBuilder.writeLOUDS(
                bits: bits,
                nodes2Characters: nodes2Characters,
                loudsURL: loudsFileTemp,
                loudsChars2URL: loudsCharsFileTemp
            )
        }
        let metadataFileTemp = metadataFileURL(asTemporaryFile: true, directoryURL: directoryURL)
        do {
            let binary = Data(bytes: [UInt32(metadata.count)], count: 4) // エントリ数をUInt32でマップ
            let result = metadata.reduce(into: binary) {
                $0.append(contentsOf: $1.makeBinary())
            }
            try result.write(to: metadataFileTemp)
        }

        let loudsTxt3FileCount: Int
        do {
            // Build sequential entries for loudstxt3
            let entries: [(ruby: String, rows: [Loudstxt3Builder.Row])] = dicdata.map { line in
                (
                    ruby: line.ruby,
                    rows: line.data.map { .init(word: $0.word, lcid: $0.lcid, rcid: $0.rcid, mid: $0.mid, score: Float32($0.score)) }
                )
            }
            loudsTxt3FileCount = try Loudstxt3Builder.writeSequentialShards(
                entries: entries,
                split: txtFileSplit,
                urlProvider: { loudsTxt3FileURL("\($0)", asTemporaryFile: true, directoryURL: directoryURL) }
            )
        }

        do {
            // [Hazkey Community Patch]
            // MARK: 停止標識ファイルを書き出す
            try Data().write(to: pauseFileURL(directoryURL: directoryURL))

            // MARK: 末尾に2を付けたファイルで元のファイルを上書きする
            try overwriteTempFiles(
                directoryURL: directoryURL,
                loudsFileTemp: loudsFileTemp,
                loudsCharsFileTemp: loudsCharsFileTemp,
                metadataFileTemp: metadataFileTemp,
                loudsTxt3FileCount: loudsTxt3FileCount,
                // MARK: 成功の場合、停止標識ファイルも削除する
                removingRead2File: true
            )
        } catch {
            // 冒頭で停止標識が無いことを確認している
            //
            // ここで残っている停止標識はこの更新が書き出したものである
            if fileExist(pauseFileURL(directoryURL: directoryURL)) {
                throw UpdateError.interruptedAfterPause(error)
            }
            throw error
        }
    }

    /// - note: 上書きが全て成功するまで、一時ファイルは削除してはいけない。安全のため、`.pause`を除きそもそも一時ファイルを一切削除しないようにする。
    private static func overwriteTempFiles(directoryURL: URL, loudsFileTemp: URL?, loudsCharsFileTemp: URL?, metadataFileTemp: URL?, loudsTxt3FileCount: Int?, removingRead2File: Bool) throws {
        try overwrite(
            from: loudsCharsFileTemp ?? loudsCharsFileURL(asTemporaryFile: true, directoryURL: directoryURL),
            to: loudsCharsFileURL(asTemporaryFile: false, directoryURL: directoryURL)
        )
        try overwrite(
            from: metadataFileTemp ?? metadataFileURL(asTemporaryFile: true, directoryURL: directoryURL),
            to: metadataFileURL(asTemporaryFile: false, directoryURL: directoryURL)
        )
        if let loudsTxt3FileCount {
            for i in  0 ..< loudsTxt3FileCount {
                try overwrite(
                    from: loudsTxt3FileURL("\(i)", asTemporaryFile: true, directoryURL: directoryURL),
                    to: loudsTxt3FileURL("\(i)", asTemporaryFile: false, directoryURL: directoryURL)
                )
            }
        } else {
            let fileURLs = try FileManager.default.contentsOfDirectory(at: directoryURL, includingPropertiesForKeys: nil)
            for file in fileURLs {
                if file.isFileURL && file.path.hasSuffix(".loudstxt3.2") {
                    try overwrite(from: file, to: URL(fileURLWithPath: String(file.path.dropLast(2))))
                }
            }
        }
        // 読み出し側で最初に読み出されるのは`.louds`なので、これを最後に書き出す方が安全
        try overwrite(
            from: loudsFileTemp ?? loudsFileURL(asTemporaryFile: true, directoryURL: directoryURL),
            to: loudsFileURL(asTemporaryFile: false, directoryURL: directoryURL)
        )
        if removingRead2File {
            try FileManager.default.removeItem(at: pauseFileURL(directoryURL: directoryURL))
        }
    }
}

/// 一時記憶用のデータなので、複雑な形状にしない。
struct TemporalLearningMemoryTrie {
    struct Node {
        var dataIndices: [Int] = []      // loudstxt3の中のデータのインデックスリスト
        var children: [UInt8: Int] = [:] // characterのIDからインデックスへのマッピング
    }

    fileprivate var nodes = [Node()]
    fileprivate var dicdata: [DicdataElement] = []
    fileprivate var metadata: [MetadataElement] = []

    var isEmpty: Bool {
        self.dicdata.isEmpty
    }

    /// 同じノードにあることがわかっているデータを一括で追加する場面で利用する関数
    /// 主にマージ時の利用を想定
    fileprivate mutating func append(dicdata: [DicdataElement], chars: [UInt8], metadata: [MetadataElement]) {
        assert(dicdata.count == metadata.count, "count of dicdata and metadata do not match")
        var index = 0
        for char in chars {
            if let nextIndex = nodes[index].children[char] {
                index = nextIndex
            } else {
                let nextIndex = nodes.endIndex
                nodes[index].children[char] = nextIndex
                nodes.append(Node())
                index = nextIndex
            }
        }
        for (dicdataElement, metadataElement) in zip(dicdata, metadata) {
            if let dataIndex = nodes[index].dataIndices.first(where: {Self.sameDicdataIfRubyIsEqual(left: self.dicdata[$0], right: dicdataElement)}) {
                // すでにnodes[index]に同じデータが存在している場合、カウントを加算し、最後に使った日を後の方に変更する
                withMutableValue(&self.metadata[dataIndex]) { currentMetadata in
                    currentMetadata.lastUsedDay = max(currentMetadata.lastUsedDay, metadataElement.lastUsedDay)
                    currentMetadata.lastUpdatedDay = max(currentMetadata.lastUpdatedDay, metadataElement.lastUpdatedDay)
                    currentMetadata.count += min(.max - currentMetadata.count, metadataElement.count)
                }
                self.dicdata[dataIndex] = dicdataElement
                // valueを更新する
                self.dicdata[dataIndex].baseValue = LongTermLearningMemory.valueForData(metadata: self.metadata[dataIndex], dicdata: dicdataElement)
                self.dicdata[dataIndex].metadata = .isLearned
            } else {
                // まだnodes[index]に同じデータが存在していない場合、data末尾に新しい要素を追加してnodes[index]を更新する
                let dataIndex = self.dicdata.endIndex
                self.dicdata.append(dicdataElement)
                self.metadata.append(metadataElement)
                nodes[index].dataIndices.append(dataIndex)
                self.dicdata[dataIndex].metadata = .isLearned
            }
        }
    }

    /// ルビが同じだとわかっている場合に2つのDicdataElementが同じものか判定する関数
    private static func sameDicdataIfRubyIsEqual(left: DicdataElement, right: DicdataElement) -> Bool {
        left.lcid == right.lcid && left.rcid == right.rcid && left.word == right.word
    }

    mutating func memorize(dicdataElement: DicdataElement, chars: [UInt8]) {
        // Reject before creating nodes or metadata, including synthesized phrase entries.
        guard Loudstxt3Builder.isValidText(ruby: dicdataElement.ruby, word: dicdataElement.word) else {
            return
        }
        var index = 0
        for char in chars {
            if let nextIndex = nodes[index].children[char] {
                index = nextIndex
            } else {
                let nextIndex = nodes.endIndex
                nodes[index].children[char] = nextIndex
                nodes.append(Node())
                index = nextIndex
            }
        }
        // 雑な設定だが200年くらいは持つのでヨシ。
        let day = LearningManager.today
        if let dataIndex = nodes[index].dataIndices.first(where: {Self.sameDicdataIfRubyIsEqual(left: self.dicdata[$0], right: dicdataElement)}) {
            withMutableValue(&self.metadata[dataIndex]) {
                $0.count += min(.max - $0.count, 1)
                $0.lastUsedDay = day
            }
            // adjustを更新する
            self.dicdata[dataIndex].adjust = LongTermLearningMemory.valueForData(metadata: self.metadata[dataIndex], dicdata: dicdataElement) - dicdataElement.baseValue
            self.dicdata[dataIndex].metadata = .isLearned
        } else {
            let dataIndex = self.dicdata.endIndex
            var dicdataElement = dicdataElement
            let metadataElement = MetadataElement(day: day, count: 1)
            // adjustを更新する
            dicdataElement.adjust = LongTermLearningMemory.valueForData(metadata: metadataElement, dicdata: dicdataElement) - dicdataElement.baseValue
            dicdataElement.metadata = .isLearned
            self.dicdata.append(dicdataElement)
            self.metadata.append(metadataElement)
            nodes[index].dataIndices.append(dataIndex)
        }
    }

    @discardableResult
    mutating func forget(dicdataElement: DicdataElement, chars: [UInt8]) -> Bool {
        var index = 0
        for char in chars {
            if let nextIndex = nodes[index].children[char] {
                index = nextIndex
            } else {
                // 存在しない場合
                return false
            }
        }
        // 存在する場合
        // 判定を緩めにする（表層形が一致すればすべて削除する）
        nodes[index].dataIndices.removeAll {
            self.dicdata[$0].word == dicdataElement.word
        }
        return true
    }

    /// 一時記憶から指定したキーに一致する学習のみを正確に取り除く
    ///
    /// 表記のみが一致する別品詞の語は残る
    ///
    /// - Parameters:
    ///   - target: 削除対象の読みと表記と品詞ID
    ///   - chars: 読みの文字ID列
    /// - Returns: 木をたどれた場合はtrue、存在しない読みの場合はfalse
    ///
    /// - Note: [Hazkey Community Patch]
    @discardableResult
    mutating func forget(exactly target: LearningMemoryKey, chars: [UInt8]) -> Bool {
        var index = 0
        for char in chars {
            if let nextIndex = nodes[index].children[char] {
                index = nextIndex
            } else {
                return false
            }
        }
        nodes[index].dataIndices.removeAll { target.matches(self.dicdata[$0]) }
        return true
    }

    /// 読みが完全一致する語を学習回数とともに取得する
    ///
    /// - Note: [Hazkey Community Patch]
    fileprivate func entries(chars: [UInt8]) -> [LearningMemoryEntry] {
        var index = 0
        for char in chars {
            guard let nextIndex = self.nodes[index].children[char] else {
                return []
            }
            index = nextIndex
        }
        return self.nodes[index].dataIndices.map { LongTermLearningMemory.entry(data: self.dicdata[$0], metadata: self.metadata[$0]) }
    }

    func perfectMatch(chars: [UInt8]) -> [DicdataElement] {
        var index = 0
        for char in chars {
            if let nextIndex = nodes[index].children[char] {
                index = nextIndex
            } else {
                return []
            }
        }
        return nodes[index].dataIndices.map {self.dicdata[$0]}
    }

    func movingTowardPrefixSearch(chars: [UInt8], depth: Range<Int>) -> (dicdata: [Int: [DicdataElement]], availableMaxIndex: Int) {
        var index = 0
        var availableMaxIndex = 0
        var indices: [Int: [Int]] = [:]
        for (offset, char) in chars.enumerated() {
            if let nextIndex = nodes[index].children[char] {
                availableMaxIndex = index
                index = nextIndex
                if depth.contains(offset) {
                    indices[offset] = nodes[index].dataIndices
                }
            } else {
                return (indices.mapValues { items in items.map { self.dicdata[$0] }}, availableMaxIndex)
            }
        }
        return (indices.mapValues { items in items.map { self.dicdata[$0] }}, availableMaxIndex)
    }

    func prefixMatch(chars: [UInt8]) -> [DicdataElement] {
        var index = 0
        for char in chars {
            if let nextIndex = nodes[index].children[char] {
                index = nextIndex
            } else {
                return []
            }
        }
        var nodeIndices: [Int] = Array(nodes[index].children.values)
        var indices: [Int] = nodes[index].dataIndices
        while let index = nodeIndices.popLast() {
            nodeIndices.append(contentsOf: nodes[index].children.values)
            indices.append(contentsOf: nodes[index].dataIndices)
        }
        return indices.map {self.dicdata[$0]}
    }

    func prefixMatch(charOptions: [[UInt8]], maxCount: Int) -> [DicdataElement] {
        guard maxCount > 0 else { return [] }
        var matchingNodes = [0]
        for options in charOptions {
            matchingNodes = matchingNodes.flatMap { parent in
                options.compactMap { self.nodes[parent].children[$0] }
            }
            if matchingNodes.isEmpty { return [] }
        }
        var indices = Array(matchingNodes.flatMap { self.nodes[$0].dataIndices }.prefix(maxCount))
        var pending = matchingNodes.flatMap { self.nodes[$0].children.values }
        while indices.count < maxCount, let index = pending.popLast() {
            indices.append(contentsOf: self.nodes[index].dataIndices.prefix(maxCount - indices.count))
            pending.append(contentsOf: self.nodes[index].children.values)
        }
        return indices.map { self.dicdata[$0] }
    }
}

public struct LearningConfig: Sendable, Equatable {
    var learningType: LearningType = .nothing
    var maxMemoryCount: Int = 0
    var memoryURL: URL?

    /// 学習の設定を作成する
    ///
    /// - Parameters:
    ///   - learningType: 学習の種類
    ///   - maxMemoryCount: 保持する上限件数
    ///   - memoryURL: 学習データの置き場
    ///
    /// - Note: [Hazkey Community Patch]
    public init(learningType: LearningType = .nothing, maxMemoryCount: Int = 0, memoryURL: URL? = nil) {
        self.learningType = learningType
        self.maxMemoryCount = maxMemoryCount
        self.memoryURL = memoryURL
    }
}

final class LearningManager {
    private static func updateChar2Int8(bundleURL: URL, target: inout [Character: UInt8]) {
        do {
            let chidURL = bundleURL.appendingPathComponent("louds/charID.chid", isDirectory: false)
            let string = try String(contentsOf: chidURL, encoding: .utf8)
            target = [Character: UInt8].init(uniqueKeysWithValues: string.enumerated().map {($0.element, UInt8($0.offset))})
        } catch {
            debug("Error: louds/charID.chidが存在しません。このエラーは深刻ですが、テスト時には無視できる場合があります。Description: \(error)")
        }
    }
    var char2UInt8: [Character: UInt8]

    static var today: UInt16 {
        UInt16(Int(Date().timeIntervalSince1970) / 86400) - 19000
    }

    static func keyToChars(_ key: some StringProtocol, char2UInt8: [Character: UInt8]) -> [UInt8]? {
        var chars: [UInt8] = []
        chars.reserveCapacity(key.count)
        for character in key {
            if let char = char2UInt8[character] {
                chars.append(char)
            } else {
                return nil
            }
        }
        return chars
    }

    private var temporaryMemory: TemporalLearningMemoryTrie = .init()
    private var options_: ConvertRequestOptions?
    private(set) var config = LearningConfig()
    private var memoryCollapsed: Bool = false

    var enabled: Bool {
        (!self.memoryCollapsed) && config.learningType.needUsingMemory
    }

    init(dictionaryURL: URL) {
        self.char2UInt8 = [:]
        Self.updateChar2Int8(bundleURL: dictionaryURL, target: &self.char2UInt8)
    }

    /// 学習に実際に使用する学習データの置き場を求める
    ///
    /// 学習が無効なら参照されないためnilとして扱う
    ///
    /// - Parameter config: 学習の設定
    /// - Returns: 使用する置き場、学習が無効な場合はnil
    ///
    /// - Note: [Hazkey Community Patch]
    private static func effectiveMemoryURL(of config: LearningConfig) -> URL? {
        config.learningType.needUsingMemory ? config.memoryURL : nil
    }

    /// - Returns: Whether cache should be reseted or not.
    func updateConfig(_ newConfig: LearningConfig) -> Bool {
        // [Hazkey Community Patch]
        // 学習データのLOUDS受け渡しは学習データの置き場に結び付く
        //
        // 置き場が変わったら受け渡しの破棄を要求しないと不整合が起きる
        //
        // 状態側の置き場のみが新しい置き場に切り替わり、古い置き場で作成した木の番号で新しい置き場の断片を読むことになる
        let memoryURLChanged = Self.effectiveMemoryURL(of: self.config) != Self.effectiveMemoryURL(of: newConfig)
        // 更新の必要がなければ何もしない
        if !newConfig.learningType.needUsingMemory {
            self.config = newConfig
            return memoryURLChanged
        }
        // ここで更新
        self.config = newConfig

        // 学習の壊れ状態を確認
        guard let memoryURL = newConfig.memoryURL else {
            debug(#function, "memoryURL is nil")
            return memoryURLChanged
        }
        self.memoryCollapsed = LongTermLearningMemory.memoryCollapsed(directoryURL: memoryURL)
        if self.memoryCollapsed && newConfig.learningType.needUsingMemory {
            do {
                try LongTermLearningMemory.merge(
                    tempTrie: TemporalLearningMemoryTrie(),
                    directoryURL: memoryURL,
                    maxMemoryCount: newConfig.maxMemoryCount,
                    char2UInt8: self.char2UInt8
                )
            } catch {
                debug(#file, #function, "automatic merge failed", error)
            }
            self.memoryCollapsed = LongTermLearningMemory.memoryCollapsed(directoryURL: memoryURL)
        }
        if self.memoryCollapsed {
            // 学習データが壊れている状態であることを警告する
            debug(#file, #function, "LearningManager init: Memory Collapsed")
        }

        switch newConfig.learningType {
        case .inputAndOutput, .onlyOutput: break
        case .nothing:
            self.temporaryMemory = TemporalLearningMemoryTrie()
        }
        return memoryURLChanged
    }

    func temporaryPerfectMatch(charIDs: [UInt8]) -> [DicdataElement] {
        guard self.config.learningType.needUsingMemory else {
            return []
        }
        return self.temporaryMemory.perfectMatch(chars: charIDs)
    }

    /// 一時記憶から指定した読みに完全一致する学習メモリのキーを取得する
    ///
    /// 永続化前の未確定の学習のみを対象とし、ディスクの読み出しは行わない
    ///
    /// 同じ読みが複数回指定されても結果は重複しない
    ///
    /// 未知文字を含む読みは木に存在し得ないため空になる
    ///
    /// - Parameter exactReadings: 完全一致で探す読みの一覧
    /// - Returns: 読みと表記と品詞IDのキーの一覧
    ///
    /// - Note: [Hazkey Community Patch]
    func pendingLearningMemoryKeys(exactReadings: [String]) -> [PersistedLearningMemoryKey] {
        guard self.enabled else {
            return []
        }
        var keys: [PersistedLearningMemoryKey] = []
        var seenReadings: Set<String> = []
        for reading in exactReadings where !reading.isEmpty {
            guard seenReadings.insert(reading).inserted else {
                continue
            }
            guard let chars = Self.keyToChars(reading, char2UInt8: self.char2UInt8) else {
                continue
            }
            keys.append(
                contentsOf: self.temporaryMemory.perfectMatch(chars: chars).map {
                    PersistedLearningMemoryKey(reading: $0.ruby, word: $0.word, lcid: $0.lcid, rcid: $0.rcid)
                }
            )
        }
        return keys
    }

    /// 指定した読みに完全一致する学習した語を、学習回数とともに取得する
    ///
    /// 永続化前と永続化済みの学習に同じ語がある場合は、学習回数を合計して1件にまとめる
    ///
    /// - Parameters:
    ///   - exactReadings: 完全一致で探す読みの一覧
    ///   - louds: 変換経路が持つ学習データのLOUDS (永続化済みの学習が無い場合はnil)
    ///   - memoryURL: 学習データの置き場
    /// - Returns: 学習した語の一覧 (学習が無効な場合は空)
    /// - Throws: 停止中や壊れた内容の場合は列挙時のエラー
    ///
    /// - Note: [Hazkey Community Patch]
    func learningMemoryEntries(exactReadings: [String], louds: LOUDS?, memoryURL: URL) throws -> [LearningMemoryEntry] {
        guard self.enabled else {
            return []
        }
        // 未知文字を含む読みは木に存在し得ない
        let readings = Set(exactReadings.lazy.filter { !$0.isEmpty }.compactMap { Self.keyToChars($0, char2UInt8: self.char2UInt8) })
        let persisted = try louds.map {
            try LongTermLearningMemory.learningMemoryEntries(directoryURL: memoryURL, louds: $0, exactReadings: readings)
        } ?? []
        var entries: [LearningMemoryKey: LearningMemoryEntry] = [:]
        for entry in persisted + readings.flatMap({ self.temporaryMemory.entries(chars: $0) }) {
            let key = LearningMemoryKey(reading: entry.data.ruby, word: entry.data.word, lcid: entry.data.lcid, rcid: entry.data.rcid)
            let known = entries[key]?.count ?? 0
            entries[key] = .init(data: entry.data, count: known + min(.max - known, entry.count), lastUsed: entry.lastUsed, lastUpdated: entry.lastUpdated)
        }
        return Array(entries.values)
    }

    func movingTowardPrefixSearchOnTemporaryMemory(charIDs: [UInt8], depth: Range<Int> = 0 ..< .max) -> (dicdata: [Int: [DicdataElement]], availableMaxIndex: Int) {
        guard self.config.learningType.needUsingMemory else {
            return ([:], 0)
        }
        return self.temporaryMemory.movingTowardPrefixSearch(chars: charIDs, depth: depth)
    }

    func temporaryPrefixMatch(charIDs: [UInt8]) -> [DicdataElement] {
        guard self.config.learningType.needUsingMemory else {
            return []
        }
        return self.temporaryMemory.prefixMatch(chars: charIDs)
    }

    func temporaryPrefixMatch(charOptions: [[UInt8]], maxCount: Int) -> [DicdataElement] {
        guard self.config.learningType.needUsingMemory else { return [] }
        return self.temporaryMemory.prefixMatch(charOptions: charOptions, maxCount: maxCount)
    }

    func update(data: [DicdataElement]) {
        self.update(data: [], updatePart: data)
    }

    /// `updatePart`のみを更新する。`data`の部分は更新しない。
    func update(data: [DicdataElement], updatePart: [DicdataElement]) {
        guard self.config.learningType.needUpdateMemory else {
            return
        }
        // 単語単位
        for datum in updatePart where DicdataStore.needWValueMemory(datum) {
            guard let chars = Self.keyToChars(datum.ruby, char2UInt8: char2UInt8) else {
                continue
            }
            self.temporaryMemory.memorize(dicdataElement: datum, chars: chars)
        }

        if data.count + updatePart.count == 1 {
            return
        }
        // 文節単位bigram
        do {
            var firstClause: DicdataElement?
            var secondClause: DicdataElement?
            for (datum, index) in zip(data.chained(updatePart), 0 ..< data.count + updatePart.count) {
                if var newFirstClause = firstClause {
                    if var newSecondClause = secondClause {
                        if DicdataStore.isClause(newFirstClause.rcid, datum.lcid) {
                            // 更新対象のindexでなければcontinueする
                            guard data.endIndex <= index else {
                                continue
                            }
                            // firstClauseとsecondClauseがあって文節境界である場合, bigramを作って学習に入れる
                            let element = DicdataElement(
                                word: newFirstClause.word + newSecondClause.word,
                                ruby: newFirstClause.ruby + newSecondClause.ruby,
                                lcid: newFirstClause.lcid,
                                rcid: newFirstClause.rcid,
                                mid: newSecondClause.mid,
                                value: newFirstClause.baseValue + newSecondClause.baseValue
                            )
                            // firstClauseを押し出す
                            firstClause = secondClause
                            secondClause = datum
                            guard let chars = Self.keyToChars(element.ruby, char2UInt8: char2UInt8) else {
                                continue
                            }
                            debug("LearningManager update first/second", element)
                            self.temporaryMemory.memorize(dicdataElement: element, chars: chars)
                        } else {
                            // firstClauseとsecondClauseがあって文節境界でない場合, secondClauseをアップデート
                            newSecondClause.word.append(contentsOf: datum.word)
                            newSecondClause.ruby.append(contentsOf: datum.ruby)
                            newSecondClause.rcid = datum.rcid
                            if DicdataStore.includeMMValueCalculation(datum) {
                                newSecondClause.mid = datum.mid
                            }
                            newSecondClause.baseValue += datum.baseValue
                            secondClause = newSecondClause
                        }
                    } else {
                        if DicdataStore.isClause(newFirstClause.rcid, datum.lcid) {
                            // firstClauseがあって文節境界である場合, secondClauseを作る
                            secondClause = datum
                        } else {
                            // firstClauseがあって文節境界でない場合, firstClauseをアップデート
                            newFirstClause.word.append(contentsOf: datum.word)
                            newFirstClause.ruby.append(contentsOf: datum.ruby)
                            newFirstClause.rcid = datum.rcid
                            if DicdataStore.includeMMValueCalculation(datum) {
                                newFirstClause.mid = datum.mid
                            }
                            newFirstClause.baseValue += datum.baseValue
                            firstClause = newFirstClause
                        }
                    }
                } else {
                    firstClause = datum
                }
            }
            if let firstClause, let secondClause {
                let element = DicdataElement(
                    word: firstClause.word + secondClause.word,
                    ruby: firstClause.ruby + secondClause.ruby,
                    lcid: firstClause.lcid,
                    rcid: firstClause.rcid,
                    mid: secondClause.mid,
                    value: firstClause.baseValue + secondClause.baseValue
                )
                if let chars = Self.keyToChars(element.ruby, char2UInt8: char2UInt8) {
                    debug("LearningManager update first/second rest", element)
                    self.temporaryMemory.memorize(dicdataElement: element, chars: chars)
                }
            }
        }
        // 全体
        let data = data.chained(updatePart)
        let element = DicdataElement(
            word: data.reduce(into: "") {$0.append(contentsOf: $1.word)},
            ruby: data.reduce(into: "") {$0.append(contentsOf: $1.ruby)},
            lcid: data.first?.lcid ?? CIDData.一般名詞.cid,
            rcid: data.last?.rcid ?? CIDData.一般名詞.cid,
            mid: data.last?.mid ?? MIDData.一般.mid,
            value: data.reduce(into: 0) {$0 += $1.baseValue}
        )
        guard let chars = Self.keyToChars(element.ruby, char2UInt8: char2UInt8) else {
            return
        }
        debug("LearningManager update all", element)
        self.temporaryMemory.memorize(dicdataElement: element, chars: chars)
    }

    /// データに含まれる語彙の学習をリセットする関数
    func forgetMemory(data: [DicdataElement]) {
        guard self.config.learningType.needUpdateMemory else {
            return
        }
        // 1. temporary memoryを削除する
        for element in data {
            guard let chars = Self.keyToChars(element.ruby, char2UInt8: char2UInt8) else {
                continue
            }
            self.temporaryMemory.forget(dicdataElement: element, chars: chars)
        }
        guard let memoryURL = config.memoryURL else {
            debug(#function, "memoryURL is nil")
            return
        }
        // 2. longterm memoryを削除する
        do {
            try LongTermLearningMemory.merge(tempTrie: self.temporaryMemory, forgetTargets: data, directoryURL: memoryURL, maxMemoryCount: self.config.maxMemoryCount, char2UInt8: char2UInt8)
            // マージが済んだので、temporaryMemoryを空にする
            self.temporaryMemory = TemporalLearningMemoryTrie()
        } catch LongTermLearningMemory.UpdateError.interruptedAfterPause(let error) {
            // [Hazkey Community Patch]
            // 一時記憶の内容は末尾に2を付けたファイルに含まれ、次回の統合で復元される
            //
            // 二重に学習されるのを防ぐため空にする
            self.temporaryMemory = TemporalLearningMemoryTrie()
            debug("LearningManager resetLearning: Failed to save LongTermLearningMemory", error)
        } catch {
            // アップデートに失敗した場合、そのまま諦める。
            debug("LearningManager resetLearning: Failed to save LongTermLearningMemory", error)
        }
        // 状態を更新する
        self.memoryCollapsed = LongTermLearningMemory.memoryCollapsed(directoryURL: memoryURL)
    }

    /// 一時記憶と永続化済みの双方から指定したキーに一致する学習のみを正確に削除する
    ///
    /// 永続化の統合は表記一致の古い取り除き方を使用せず、読みと表記と品詞IDの一致で行う
    ///
    /// 成功と失敗のいずれでも破壊状態の判定を更新する
    ///
    /// - Parameter target: 削除対象の読みと表記と品詞ID
    /// - Throws: 学習データの置き場が無い場合や書き込みに失敗した場合は列挙時やファイル操作のエラー
    /// - Note: 学習を更新しない設定でも永続化済みの学習は変換に使用されるため、明示的な削除は学習種別によらず実行する
    ///
    /// - Note: [Hazkey Community Patch]
    func forgetLearningMemory(exactly target: LearningMemoryKey) throws {
        guard let memoryURL = config.memoryURL else {
            throw LearningMemoryEnumerationError.memoryDirectoryUnavailable
        }
        if let chars = Self.keyToChars(target.reading, char2UInt8: char2UInt8) {
            self.temporaryMemory.forget(exactly: target, chars: chars)
        }
        // 保存処理と同じく、成功と失敗のいずれでも破壊状態の判定を更新する
        defer {
            self.memoryCollapsed = LongTermLearningMemory.memoryCollapsed(directoryURL: memoryURL)
        }
        do {
            try LongTermLearningMemory.mergeExactlyForgetting(
                tempTrie: self.temporaryMemory,
                target: target,
                directoryURL: memoryURL,
                maxMemoryCount: self.config.maxMemoryCount,
                char2UInt8: char2UInt8
            )
        } catch LongTermLearningMemory.UpdateError.interruptedAfterPause(let error) {
            // 一時記憶の内容は末尾に2を付けたファイルに含まれ、次回の統合で復元される
            //
            // 二重に学習されるのを防ぐため空にする
            self.temporaryMemory = TemporalLearningMemoryTrie()
            throw error
        }
        self.temporaryMemory = TemporalLearningMemoryTrie()
    }

    /// 永続化済み学習メモリを指定範囲のみ列挙する
    ///
    /// 末尾まで走査して件数の整合性を確認する
    ///
    /// - Parameters:
    ///   - offset: 先頭から数えた開始位置
    ///   - limit: 取得する上限件数
    /// - Returns: 指定範囲のエントリと総件数と次の開始位置
    /// - Throws: 学習データの置き場が無い場合や壊れた内容の場合は列挙時のエラー
    ///
    /// - Note: [Hazkey Community Patch]
    func learningMemoryEntries(offset: Int, limit: Int) throws -> LearningMemoryPage {
        guard let memoryURL = config.memoryURL else {
            throw LearningMemoryEnumerationError.memoryDirectoryUnavailable
        }
        return try LongTermLearningMemory.learningMemoryEntries(
            directoryURL: memoryURL,
            offset: offset,
            limit: limit
        )
    }

    /// 永続化済み学習メモリを先頭から上限まで1回の走査で取得する
    ///
    /// 学習履歴の選択削除ダイアログが全件取得に使用する入口である
    ///
    /// - Parameter limit: 取得する上限件数
    /// - Returns: 先頭からのエントリと総件数と次の開始位置
    /// - Throws: 学習データの置き場が無い場合や壊れた内容の場合は列挙時のエラー
    ///
    /// - Note: [Hazkey Community Patch]
    func learningMemoryEntriesSinglePass(limit: Int) throws -> LearningMemoryPage {
        guard let memoryURL = config.memoryURL else {
            throw LearningMemoryEnumerationError.memoryDirectoryUnavailable
        }
        return try LongTermLearningMemory.learningMemoryEntriesSinglePass(
            directoryURL: memoryURL,
            limit: limit
        )
    }

    /// 未保存の一時記憶を永続化する
    ///
    /// 失敗時は一時記憶を保持したままエラーを投げ直すため、呼び出し側は再試行できる
    ///
    /// 停止標識を書き出した後の失敗のみ例外である
    ///
    /// 内容が末尾に2を付けたファイルに揃い次回の統合で復元されるため、空にしてから投げ直す
    ///
    /// 停止標識が残っている場合は未保存が空でも統合して復元を試みる
    ///
    /// 成功と失敗のいずれでも破壊状態の判定を更新する
    ///
    /// - Returns: 保存した場合はtrue、何もしない場合はfalse
    /// - Throws: 書き込みに失敗した場合はファイル操作のエラー
    ///
    /// - Note: [Hazkey Community Patch]
    @discardableResult
    func save() throws -> Bool {
        guard self.config.learningType.needUpdateMemory,
              let memoryURL = config.memoryURL else {
            debug(#function, "config.learningType=\(self.config.learningType as _?)", "skip memory update")
            return false
        }
        // 停止標識が残っている場合は未保存が空でも統合して復元する
        guard !self.temporaryMemory.isEmpty || LongTermLearningMemory.memoryCollapsed(directoryURL: memoryURL) else {
            debug(#function, "skip because there is no pending memory")
            return false
        }
        // 成功と失敗のいずれでも破壊状態の判定を更新する
        //
        // 失敗時は未保存の一時記憶を保持したまま投げ直す
        defer {
            self.memoryCollapsed = LongTermLearningMemory.memoryCollapsed(directoryURL: memoryURL)
        }
        // 統合が済んだ場合のみ一時記憶を空にする
        //
        // 失敗時は保持して投げ直す
        //
        // 停止標識を書き出した後の失敗のみが例外である
        //
        // 未保存の内容は末尾に2を付けたファイルに含まれ次回の統合で復元される
        //
        // 保持すると投げ直し後の再試行で二重に学習されるため、この場合は空にしてから投げ直す
        do {
            try LongTermLearningMemory.merge(tempTrie: self.temporaryMemory, directoryURL: memoryURL, maxMemoryCount: self.config.maxMemoryCount, char2UInt8: char2UInt8)
        } catch LongTermLearningMemory.UpdateError.interruptedAfterPause(let error) {
            self.temporaryMemory = TemporalLearningMemoryTrie()
            throw error
        }
        self.temporaryMemory = TemporalLearningMemoryTrie()
        return true
    }

    func resetMemory() {
        self.temporaryMemory = TemporalLearningMemoryTrie()
        guard let memoryURL = config.memoryURL else {
            debug(#function, "memoryURL is nil")
            return
        }
        do {
            try LongTermLearningMemory.reset(directoryURL: memoryURL)
        } catch {
            debug("LearningManager reset failed", error)
        }
    }
}
