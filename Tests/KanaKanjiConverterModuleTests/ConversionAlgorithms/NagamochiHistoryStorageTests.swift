import Foundation
import XCTest
@testable import KanaKanjiConverterModule
#if canImport(CZenzBackend)
import CZenzBackend
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Nagamochi の訂正履歴の保存層 (ディスク・チェックポイント索引・文書のまとまり・INT4) を確かめる
final class NagamochiHistoryStorageTests: XCTestCase {
    private let backendID = "test-backend"
    private let stateMagic: UInt32 = 0xaf143cd8
    private let nativeSize = 2_433_340
    private let int4Size = 342_468

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("nagamochi-storage-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock {
            try? self.restorePermissions(root)
            try? FileManager.default.removeItem(at: root)
        }
        return root
    }

    private func restorePermissions(_ root: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
    }

    private func makeModel(in root: URL, name: String, data: Data = Data("model".utf8)) throws -> URL {
        let url = root.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    private func permissions(_ url: URL) -> Int? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        return Int(info.st_mode & 0o777)
    }

    private func binFiles(in directory: URL) -> [URL] {
        let entries = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return entries.filter { $0.pathExtension == "bin" }
    }

    private func totalBinBytes(in directory: URL) -> Int {
        self.binFiles(in: directory).reduce(0) { total, url in
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return total + size
        }
    }

    private func snapshotWord(_ data: Data, at index: Int) -> UInt64 {
        let offset = index * MemoryLayout<UInt64>.size
        return data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self) }
    }

    /// 上流の Native 状態の形式に合う合成状態を作る
    private func makeNativeState(nonFiniteAt: Int? = nil) -> Data {
        var data = Data(count: self.nativeSize)
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            func write(_ value: UInt32, at offset: Int) {
                base.storeBytes(of: value.littleEndian, toByteOffset: offset, as: UInt32.self)
            }
            func write(_ value: UInt64, at offset: Int) {
                base.storeBytes(of: value.littleEndian, toByteOffset: offset, as: UInt64.self)
            }
            write(self.stateMagic, at: 0)
            write(UInt32(1), at: 8)
            write(UInt32(0), at: 16)
            write(UInt32(0), at: 20)
            write(UInt32(12), at: 24)
            var cursor = 28
            var payloadIndex = 0
            for tensor in 0..<24 {
                let values = tensor < 12 ? 1_536 : 49_152
                write(UInt32(0), at: cursor)
                write(UInt64(values * 4), at: cursor + 4)
                cursor += 12
                for index in 0..<values {
                    let value: Float
                    if let bad = nonFiniteAt, payloadIndex == bad {
                        value = .nan
                    } else {
                        value = Float((index + tensor) % 97 - 48) / 48
                    }
                    payloadIndex += 1
                    base.storeBytes(of: value, toByteOffset: cursor, as: Float.self)
                    cursor += 4
                }
            }
        }
        XCTAssertEqual(data.count, self.nativeSize)
        return data
    }

    private func relativeRMSError(original: Data, restored: Data) -> Double {
        // 状態ヘッダとテンソルのヘッダを飛ばし、float の並びだけを比べる
        var originalSum = 0.0
        var errorSum = 0.0
        var cursor = 28
        for tensor in 0..<24 {
            let values = tensor < 12 ? 1_536 : 49_152
            cursor += 12
            for index in 0..<values {
                let offset = cursor + index * 4
                let a = original.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: Float.self) }
                let b = restored.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: Float.self) }
                let difference = Double(a - b)
                originalSum += Double(a) * Double(a)
                errorSum += difference * difference
            }
            cursor += values * 4
        }
        guard originalSum > 0 else { return 0 }
        return (errorSum / originalSum).squareRoot()
    }

    func testDiskSaveRestoreIsolationPermissionsAndCorruption() throws {
        let root = try makeRoot()
        let modelA = try makeModel(in: root, name: "model-a.gguf", data: Data("abc".utf8))
        let modelB = try makeModel(in: root, name: "model-b.gguf", data: Data("def".utf8))

        let diskA = try NagamochiHistoryDisk(root: root, model: modelA, backendID: self.backendID)
        XCTAssertEqual(
            diskA.directory.standardizedFileURL.path,
            root.appendingPathComponent(NagamochiHistoryDisk.rootDirectoryName)
                .appendingPathComponent("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
                .appendingPathComponent(self.backendID).standardizedFileURL.path
        )
        XCTAssertEqual(diskA.checkpointDirectory.lastPathComponent, "checkpoints")
        XCTAssertEqual(diskA.learnedCorrectionDirectory.lastPathComponent, "learned-corrections")
        guard case .none = diskA.restore() else { return XCTFail("empty disk should restore none") }

        let snapshot = Data("snapshot-a".utf8)
        try diskA.save(snapshot)
        guard case .state(let restored) = diskA.restore() else { return XCTFail("saved state should restore") }
        XCTAssertEqual(restored, snapshot)
        XCTAssertEqual(self.permissions(diskA.directory), 0o700)
        XCTAssertEqual(self.permissions(diskA.directory.appendingPathComponent("state.bin")), 0o600)

        let diskB = try NagamochiHistoryDisk(root: root, model: modelB, backendID: self.backendID)
        guard case .none = diskB.restore() else { return XCTFail("another model must be isolated") }
        let otherBackend = try NagamochiHistoryDisk(root: root, model: modelA, backendID: "another-backend")
        guard case .none = otherBackend.restore() else { return XCTFail("another backend must be isolated") }

        XCTAssertThrowsError(try NagamochiHistoryDisk(root: root, model: modelA, backendID: ".."))
        XCTAssertThrowsError(try NagamochiHistoryDisk(root: root, model: modelA, backendID: "a/b"))
        XCTAssertThrowsError(try diskA.save(Data()))
        XCTAssertThrowsError(try diskA.save(Data(count: NagamochiHistoryDisk.maxStateSize + 1)))

        let live = diskA.directory.appendingPathComponent("state.bin")
        var corrupted = try Data(contentsOf: live)
        corrupted[corrupted.count - 1] ^= 0xff
        try corrupted.write(to: live)
        guard case .corrupted = diskA.restore() else { return XCTFail("modified state must be corrupted") }
        try Data().write(to: live)
        guard case .corrupted = diskA.restore() else { return XCTFail("empty state file must be corrupted") }

        let marker = root.appendingPathComponent(NagamochiHistoryDisk.erasePendingMarkerName)
        try Data("1".utf8).write(to: marker)
        guard case .none = diskA.restore() else { return XCTFail("pending erase must not restore") }
        XCTAssertThrowsError(try diskA.save(snapshot)) { error in
            guard case NagamochiHistoryDisk.HistoryError.erasePending = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
        try FileManager.default.removeItem(at: marker)
    }

    func testDiscardModelDirectoryDoesNotFollowSymlink() throws {
        let root = try makeRoot()
        let model = try makeModel(in: root, name: "model.gguf")
        let disk = try NagamochiHistoryDisk(root: root, model: model, backendID: self.backendID)
        try disk.save(Data("state".utf8))

        let outside = root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        let kept = outside.appendingPathComponent("kept", isDirectory: true)
        try FileManager.default.moveItem(at: disk.directory, to: kept)
        try FileManager.default.createSymbolicLink(at: disk.directory, withDestinationURL: kept)

        try disk.discardModelDirectory()
        XCTAssertFalse(FileManager.default.fileExists(atPath: disk.directory.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: kept.appendingPathComponent("state.bin").path))

        let normal = try NagamochiHistoryDisk(root: root, model: model, backendID: "normal")
        try normal.save(Data("normal".utf8))
        try normal.discardModelDirectory()
        XCTAssertFalse(FileManager.default.fileExists(atPath: normal.directory.path))
        guard case .none = normal.restore() else { return XCTFail("discarded model should be empty") }
    }

    /// 1つのモデルの破棄に失敗しても、全モデルの消去待ちにはしない
    func testFailedModelDiscardDoesNotRequestErasingEveryModel() throws {
        try XCTSkipIf(getuid() == 0, "rootでは権限による失敗を作れない")
        let root = try makeRoot()
        let broken = try NagamochiHistoryDisk(
            root: root, model: makeModel(in: root, name: "a.gguf", data: Data("a".utf8)), backendID: self.backendID)
        let other = try NagamochiHistoryDisk(
            root: root, model: makeModel(in: root, name: "b.gguf", data: Data("b".utf8)), backendID: self.backendID)
        try broken.save(Data("broken".utf8))
        try other.save(Data("other".utf8))
        let parent = broken.directory.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: parent.path)
        defer { try? self.restorePermissions(parent) }

        XCTAssertThrowsError(try broken.discardModelDirectory())
        try NagamochiHistoryDisk.cleanUpLeftovers(root: root)
        guard case .state(let restored) = other.restore() else { return XCTFail("other model must be kept") }
        XCTAssertEqual(restored, Data("other".utf8))
    }

    /// 書き込めない訂正は失敗を返し、索引へ加えない
    func testStoreFailureIsReportedAndNotIndexed() throws {
        let root = try makeRoot()
        let directory = root.appendingPathComponent("checkpoints", isDirectory: true)
        let checkpoints = try ZenzCorrectionCheckpoints(directoryURL: directory, livePosition: 10, scopes: GooseDocumentScopes())
        try? FileManager.default.removeItem(at: directory)
        try Data().write(to: directory)
        let context = KanaKanjiConverter.ZenzaiCheckpointContext(documentID: "doc")
        XCTAssertThrowsError(try checkpoints.store(reading: "よみ", surface: "語", state: Data([1]), position: 1,
                                                   context: context, scope: nil))
        XCTAssertTrue(checkpoints.terms.isEmpty)
    }

    func testEraseRecoversFromRenameFailureAndCleansLeftovers() throws {
        let root = try makeRoot()
        let model = try makeModel(in: root, name: "model.gguf")
        let disk = try NagamochiHistoryDisk(root: root, model: model, backendID: self.backendID)
        try disk.save(Data("state".utf8))
        let top = root.appendingPathComponent(NagamochiHistoryDisk.rootDirectoryName)
        let legacy = root.appendingPathComponent(NagamochiHistoryDisk.legacyDirectoryName)
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: false)
        try Data("legacy".utf8).write(to: legacy.appendingPathComponent("old.bin"))
        let leftover = root.appendingPathComponent(NagamochiHistoryDisk.deletingPrefix + "old")
        try FileManager.default.createDirectory(at: leftover, withIntermediateDirectories: false)
        try Data("trash".utf8).write(to: leftover.appendingPathComponent("trash.bin"))

        XCTAssertThrowsError(try NagamochiHistoryDisk.erase(root: root, rename: { _, _ in throw CocoaError(.fileWriteUnknown) }))
        let marker = root.appendingPathComponent(NagamochiHistoryDisk.erasePendingMarkerName)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: top.path))
        guard case .none = disk.restore() else { return XCTFail("pending erase must block restore") }
        XCTAssertThrowsError(try disk.save(Data("blocked".utf8)))

        // init が消去待ちの印を見て消去をやり直す
        let reopened = try NagamochiHistoryDisk(root: root, model: model, backendID: self.backendID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: top.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: leftover.path))
        guard case .none = reopened.restore() else { return XCTFail("erased history must be empty") }

        // 残骸の掃除は有効な nagamochi-history-v2 を保ち、シンボリックリンクの外を消さない
        let fresh = try NagamochiHistoryDisk(root: root, model: model, backendID: self.backendID)
        try fresh.save(Data("fresh".utf8))
        let stale = root.appendingPathComponent(NagamochiHistoryDisk.deletingPrefix + "stale")
        try FileManager.default.createDirectory(at: stale, withIntermediateDirectories: false)
        let legacy2 = root.appendingPathComponent(NagamochiHistoryDisk.legacyDirectoryName)
        try FileManager.default.createDirectory(at: legacy2, withIntermediateDirectories: false)
        let outside = root.appendingPathComponent("outside-victim", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        let victim = outside.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: victim)
        let link = root.appendingPathComponent(NagamochiHistoryDisk.deletingPrefix + "link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        try NagamochiHistoryDisk.cleanUpLeftovers(root: root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy2.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: link.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: victim.path))
        guard case .state(let restored) = fresh.restore(), restored == Data("fresh".utf8) else {
            return XCTFail("cleanup must keep valid history")
        }

        try NagamochiHistoryDisk.erase(root: root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: top.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    func testEraseAndCleanupRejectSymlinkRootAndReportMarkerFailure() throws {
        let root = try makeRoot()
        let outside = try makeRoot()
        let victim = outside.appendingPathComponent("victim.txt")
        try Data("victim".utf8).write(to: victim)
        let link = root.appendingPathComponent("linked-root")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        XCTAssertThrowsError(try NagamochiHistoryDisk.erase(root: link))
        XCTAssertThrowsError(try NagamochiHistoryDisk.cleanUpLeftovers(root: link))
        XCTAssertTrue(FileManager.default.fileExists(atPath: victim.path))

        #if canImport(Glibc) || canImport(Darwin)
        if getuid() != 0 {
            let readOnly = try makeRoot()
            let lock = readOnly.appendingPathComponent(NagamochiHistoryDisk.lockFileName)
            try Data().write(to: lock)
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: readOnly.path)
            defer { try? self.restorePermissions(readOnly) }
            XCTAssertThrowsError(try NagamochiHistoryDisk.erase(root: readOnly)) { error in
                guard case NagamochiHistoryDisk.HistoryError.cannotRecordErasePending = error else {
                    return XCTFail("unexpected error: \(error)")
                }
            }
        }
        #endif
    }

    func testFingerprintCacheIsReusedUntilModelChanges() throws {
        NagamochiHistoryDisk.FingerprintCache.shared.removeAll()
        addTeardownBlock { NagamochiHistoryDisk.FingerprintCache.shared.removeAll() }
        let root = try makeRoot()
        let model = try makeModel(in: root, name: "model.gguf", data: Data("abc".utf8))
        let identity = try XCTUnwrap(NagamochiHistoryDisk.FileIdentity(model))
        let disk = try NagamochiHistoryDisk(root: root, model: model, backendID: self.backendID)
        XCTAssertEqual(
            NagamochiHistoryDisk.FingerprintCache.shared.value(for: identity),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )
        XCTAssertEqual(disk.directory.deletingLastPathComponent().lastPathComponent,
                       "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")

        // 同じ大きさの内容へ書き換え、ファイル時刻の刻みに左右されないよう更新時刻を明示する
        let handle = try FileHandle(forWritingTo: model)
        try handle.write(contentsOf: Data("abd".utf8))
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: model.path)
        XCTAssertNotEqual(NagamochiHistoryDisk.FileIdentity(model), identity)
        let updated = try NagamochiHistoryDisk(root: root, model: model, backendID: self.backendID)
        XCTAssertEqual(updated.directory.deletingLastPathComponent().lastPathComponent,
                       "a52d159f262b2c6ddb724a61840befc36eb30c88877a4030b65cbe86298449c9")
    }

    func testCheckpointIndexIsPublishedOnlyByFlushAndDiscardDoesNotTouchFiles() throws {
        let root = try makeRoot()
        let directory = root.appendingPathComponent("checkpoints", isDirectory: true)
        let scopes = GooseDocumentScopes()
        let checkpoints = try ZenzCorrectionCheckpoints(directoryURL: directory, livePosition: 20, scopes: scopes)
        let context = KanaKanjiConverter.ZenzaiCheckpointContext(documentID: "doc-1", left: "きょうはとても", right: "を確認")
        let term = ZenzaiCheckpointTerm(reading: "かたがく", surface: "型学")
        let alias = ZenzaiCheckpointTerm(reading: "がく", surface: "学")
        let state = Data([1, 2, 3, 4])

        try checkpoints.store(reading: "かたがく", surface: "型学", state: state, position: 12,
                          context: context, scope: nil, aliases: [alias])
        XCTAssertTrue(checkpoints.terms.contains(term))
        XCTAssertTrue(checkpoints.terms.contains(alias))
        XCTAssertEqual(self.permissions(directory), 0o700)
        let indexURL = directory.appendingPathComponent("index-v1.plist")
        XCTAssertFalse(FileManager.default.fileExists(atPath: indexURL.path))
        XCTAssertEqual(self.binFiles(in: directory).count, 1)
        let entry = try XCTUnwrap(checkpoints.select(terms: [term], context: context, scopes: scopes))
        XCTAssertEqual(checkpoints.load(entry), state)

        checkpoints.discardInMemory()
        XCTAssertTrue(checkpoints.terms.isEmpty)
        XCTAssertEqual(self.binFiles(in: directory).count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: indexURL.path))

        // discardInMemory の後でも、同じインスタンスの flush は保存済み索引を公開する
        try checkpoints.store(reading: "かたがく", surface: "型学", state: state, position: 12,
                          context: context, scope: nil, aliases: [alias])
        try checkpoints.flush(scopes: scopes, includeNewScopes: false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: indexURL.path))
        XCTAssertEqual(self.binFiles(in: directory).count, 1)

        let reloaded = try ZenzCorrectionCheckpoints(directoryURL: directory, livePosition: 20,
                                                     scopes: GooseDocumentScopes())
        XCTAssertTrue(reloaded.terms.contains(term))
        let reloadedEntry = try XCTUnwrap(reloaded.select(reading: "かたがく", context: context,
                                                           scopes: GooseDocumentScopes()))
        XCTAssertEqual(reloaded.load(reloadedEntry), state)

        let stale = try ZenzCorrectionCheckpoints(directoryURL: directory, livePosition: 5,
                                                  scopes: GooseDocumentScopes())
        XCTAssertTrue(stale.terms.isEmpty)
        XCTAssertTrue(self.binFiles(in: directory).isEmpty)
    }

    /// 語を含む訂正があるモデルの履歴のみを、残りの訂正の一覧へ入れ替える
    func testForgetReplacesOnlyHistoriesContainingTheWord() throws {
        let root = try makeRoot()
        let context = KanaKanjiConverter.ZenzaiCheckpointContext(documentID: "doc")
        let word = ZenzaiCheckpointTerm(reading: "キカイ", surface: "奇怪")
        func makeHistory(_ name: String, corrections: [(String, String, [ZenzaiCheckpointTerm])]) throws -> NagamochiHistoryDisk {
            let disk = try NagamochiHistoryDisk(
                root: root, model: self.makeModel(in: root, name: name, data: Data(name.utf8)), backendID: self.backendID)
            try disk.save(Data(name.utf8))
            let scopes = GooseDocumentScopes()
            let checkpoints = try ZenzCorrectionCheckpoints(directoryURL: disk.checkpointDirectory, livePosition: 99, scopes: scopes)
            for (offset, item) in corrections.enumerated() {
                try checkpoints.store(reading: item.0, surface: item.1, state: Data([1]), position: offset + 1,
                                      context: context, scope: nil, aliases: item.2)
            }
            try checkpoints.flush(scopes: scopes, includeNewScopes: true)
            return disk
        }
        func pending(_ disk: NagamochiHistoryDisk) throws -> [String]? {
            try disk.loadPendingCorrections()?.entries.map(\.key.surface)
        }
        let changed = try makeHistory("a", corrections: [("ヤマ", "耶麻", []), ("キカイナ", "奇怪な", [word]), ("カワ", "佳話", [])])
        let untouched = try makeHistory("b", corrections: [("キカイ", "機械", [])])

        var learnedTerms: [Set<ZenzaiCheckpointTerm>] = []
        try FileManager.default.createDirectory(at: changed.learnedCorrectionDirectory, withIntermediateDirectories: false)
        XCTAssertEqual(try NagamochiHistoryDisk.forget([word], root: root) { terms, _ in learnedTerms.append(terms) }, [changed.directory])
        XCTAssertEqual(learnedTerms, [[word, .init(reading: "キカイナ", surface: "奇怪な")]])
        XCTAssertEqual(try pending(changed), ["耶麻", "佳話"])
        guard case .none = changed.restore() else { return XCTFail("状態が残っている") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: changed.checkpointDirectory.path))
        XCTAssertNil(try pending(untouched))
        guard case .state = untouched.restore() else { return XCTFail("別のモデルの履歴が消えた") }

        // 積み直しが終わる前の削除は、残りの一覧からも除く
        XCTAssertEqual(try NagamochiHistoryDisk.forget([.init(reading: "ヤマ", surface: "耶麻")], root: root) { _, _ in }, [changed.directory])
        XCTAssertEqual(try pending(changed), ["佳話"])

        // 辞書から消せない場合は、元の履歴を変えずに失敗する
        XCTAssertThrowsError(try NagamochiHistoryDisk.forget([.init(reading: "カワ", surface: "佳話")], root: root) { _, _ in
            throw CocoaError(.fileWriteUnknown)
        })
        XCTAssertEqual(try pending(changed), ["佳話"])

        // 入れ替えの途中で終了した場合は、用意した一覧への入れ替えを終える
        let replacement = changed.directory.deletingLastPathComponent()
            .appendingPathComponent(NagamochiHistoryDisk.replacementPrefix + self.backendID)
        let trash = changed.directory.deletingLastPathComponent().appendingPathComponent(NagamochiHistoryDisk.deletingPrefix + "old")
        try FileManager.default.copyItem(at: changed.directory, to: trash)
        try FileManager.default.moveItem(at: changed.directory, to: replacement)
        try NagamochiHistoryDisk.cleanUpLeftovers(root: root)
        XCTAssertEqual(try pending(changed), ["佳話"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: trash.path))

        // 元の履歴が残っている場合は、作りかけの一覧を使用しない
        try FileManager.default.createDirectory(at: replacement, withIntermediateDirectories: false)
        try NagamochiHistoryDisk.cleanUpLeftovers(root: root)
        XCTAssertEqual(try pending(changed), ["佳話"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: replacement.path))
    }

    func testCorruptedOrInvalidCheckpointIndexIsDiscardedWithoutTrap() throws {
        let root = try makeRoot()
        let directory = root.appendingPathComponent("checkpoints", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let indexURL = directory.appendingPathComponent("index-v1.plist")
        try Data("not a plist".utf8).write(to: indexURL)
        let orphan = directory.appendingPathComponent("7.bin")
        try Data([1, 2]).write(to: orphan)

        let broken = try ZenzCorrectionCheckpoints(directoryURL: directory, livePosition: 20,
                                                   scopes: GooseDocumentScopes())
        XCTAssertTrue(broken.terms.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
        try broken.flush(scopes: GooseDocumentScopes(), includeNewScopes: false)
        XCTAssertNoThrow(try PropertyListSerialization.propertyList(from: Data(contentsOf: indexURL),
                                                                    options: [], format: nil))

        // 桁違いや範囲外の値を持つ索引でもトラップせず捨てる
        let key: [String: Any] = ["reading": "かたがく", "surface": "型学"]
        let entries: [[String: Any]] = [
            ["key": key, "id": 1, "position": 5, "size": -10, "digest": Data(repeating: 0, count: 32),
             "bigrams": [UInt64(1)], "lastAccess": 1],
            ["key": key, "id": Int.max, "position": Int.max, "size": Int.max,
             "digest": Data(repeating: 0, count: 3), "bigrams": [], "lastAccess": Int.max]
        ]
        let plist: [String: Any] = ["entries": entries]
        let crafted = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
        try crafted.write(to: indexURL)
        let invalid = try ZenzCorrectionCheckpoints(directoryURL: directory, livePosition: 20,
                                                    scopes: GooseDocumentScopes())
        XCTAssertTrue(invalid.terms.isEmpty)
    }

    func testStoreRetiresOldBinOnlyAfterFlushAndCrashStagesRemainConsistent() throws {
        let root = try makeRoot()
        let model = try makeModel(in: root, name: "model.gguf")
        let disk = try NagamochiHistoryDisk(root: root, model: model, backendID: self.backendID)
        try disk.save(Data("state-1".utf8))
        let scopes = GooseDocumentScopes()
        let context = KanaKanjiConverter.ZenzaiCheckpointContext(documentID: "doc", left: "きょうは", right: "です")
        let directory = disk.checkpointDirectory
        let checkpoints = try ZenzCorrectionCheckpoints(directoryURL: directory, livePosition: 10, scopes: scopes)
        let term = ZenzaiCheckpointTerm(reading: "よみいち", surface: "語一")
        let indexURL = directory.appendingPathComponent("index-v1.plist")

        // .bin だけ書いて止まった場合、索引は無く、孤立した .bin は読み直しで消える
        try checkpoints.store(reading: "よみいち", surface: "語一", state: Data([1]), position: 4,
                          context: context, scope: nil)
        XCTAssertFalse(FileManager.default.fileExists(atPath: indexURL.path))
        let afterBinCrash = try ZenzCorrectionCheckpoints(directoryURL: directory, livePosition: 10,
                                                          scopes: GooseDocumentScopes())
        XCTAssertTrue(afterBinCrash.terms.isEmpty)
        XCTAssertTrue(self.binFiles(in: directory).isEmpty)

        // 通常の公開と、同じ鍵の置き換え: 古い .bin は新しい索引の公開後まで残る
        try checkpoints.store(reading: "よみいち", surface: "語一", state: Data([1]), position: 4,
                          context: context, scope: nil)
        try checkpoints.flush(scopes: scopes, includeNewScopes: false)
        let published = try Data(contentsOf: indexURL)
        let firstBin = try XCTUnwrap(self.binFiles(in: directory).first)
        try checkpoints.store(reading: "よみいち", surface: "語一", state: Data([2, 2]), position: 6,
                          context: context, scope: nil)
        XCTAssertEqual(self.binFiles(in: directory).count, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: firstBin.path))
        XCTAssertEqual(try Data(contentsOf: indexURL), published)
        try checkpoints.flush(scopes: scopes, includeNewScopes: false)
        XCTAssertEqual(self.binFiles(in: directory).count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: firstBin.path))
        let reloaded = try ZenzCorrectionCheckpoints(directoryURL: directory, livePosition: 10,
                                                     scopes: GooseDocumentScopes())
        let entry = try XCTUnwrap(reloaded.select(terms: [term], context: context, scopes: GooseDocumentScopes()))
        XCTAssertEqual(reloaded.load(entry), Data([2, 2]))

        // .bin を書いた後、state.bin を書いた後、索引の公開前にそれぞれ止めても矛盾しない
        try checkpoints.store(reading: "よみに", surface: "語二", state: Data([3]), position: 14,
                          context: context, scope: nil)
        try disk.save(Data("state-2".utf8))
        let afterStateCrash = try ZenzCorrectionCheckpoints(directoryURL: directory, livePosition: 15,
                                                            scopes: GooseDocumentScopes())
        XCTAssertTrue(afterStateCrash.terms.contains(term))
        XCTAssertEqual(afterStateCrash.terms.count, 1)
        XCTAssertEqual(self.binFiles(in: directory).count, 1)
        guard case .state(let restoredState) = disk.restore() else {
            return XCTFail("state.bin should restore")
        }
        XCTAssertEqual(restoredState, Data("state-2".utf8))
        let kept = try XCTUnwrap(afterStateCrash.select(terms: [term], context: context, scopes: GooseDocumentScopes()))
        XCTAssertEqual(afterStateCrash.load(kept), Data([2, 2]))
    }

    func testCheckpointCountLimitEvictsOldest() throws {
        let root = try makeRoot()
        let directory = root.appendingPathComponent("checkpoints", isDirectory: true)
        let scopes = GooseDocumentScopes()
        let checkpoints = try ZenzCorrectionCheckpoints(directoryURL: directory, livePosition: 1_000, scopes: scopes)
        let context = KanaKanjiConverter.ZenzaiCheckpointContext(documentID: "doc", left: "れんしゅう", right: "です")
        for index in 0..<260 {
            let reading = String(format: "よみ%03d", index)
            try checkpoints.store(reading: reading, surface: "語\(index)", state: Data([UInt8(truncatingIfNeeded: index), 1]),
                              position: 1, context: context, scope: nil)
        }
        try checkpoints.flush(scopes: scopes, includeNewScopes: false)
        XCTAssertEqual(self.binFiles(in: directory).count, 256)
        let reloaded = try ZenzCorrectionCheckpoints(directoryURL: directory, livePosition: 1_000,
                                                     scopes: GooseDocumentScopes())
        XCTAssertEqual(reloaded.terms.count, 256)
        for index in 0..<4 {
            let term = ZenzaiCheckpointTerm(reading: String(format: "よみ%03d", index), surface: "語\(index)")
            XCTAssertFalse(reloaded.terms.contains(term))
        }
        let newest = ZenzaiCheckpointTerm(reading: "よみ259", surface: "語259")
        XCTAssertTrue(reloaded.terms.contains(newest))
    }

    func testCheckpointTotalBytesLimitCoversMixedCompression() throws {
        let root = try makeRoot()
        let directory = root.appendingPathComponent("checkpoints", isDirectory: true)
        let scopes = GooseDocumentScopes()
        let context = KanaKanjiConverter.ZenzaiCheckpointContext(documentID: "doc", left: "しりょう", right: "です")
        let checkpoints = try ZenzCorrectionCheckpoints(directoryURL: directory, livePosition: 1_000,
                                                        scopes: scopes, compressesStates: true)
        let maxTotal = 160 * 1024 * 1024
        let huge = Data(count: NagamochiHistoryDisk.maxStateSize)
        for index in 0..<10 {
            try checkpoints.store(reading: String(format: "よみ%02d", index), surface: "語\(index)", state: huge,
                              position: 1, context: context, scope: nil)
        }
        XCTAssertEqual(self.totalBinBytes(in: directory), maxTotal)

        let native = self.makeNativeState()
        #if canImport(CZenzBackend)
        guard azk_rwkv7_int4_size(native.count) > 0 else {
            throw XCTSkip("INT4 is not supported on this platform")
        }
        #else
        throw XCTSkip("CZenzBackend is unavailable")
        #endif
        try checkpoints.store(reading: "よみさいご", surface: "語最後", state: native,
                          position: 2, context: context, scope: nil)
        try checkpoints.flush(scopes: scopes, includeNewScopes: false)
        XCTAssertEqual(self.binFiles(in: directory).count, 10)
        XCTAssertLessThanOrEqual(self.totalBinBytes(in: directory), maxTotal)
        XCTAssertFalse(checkpoints.terms.contains(ZenzaiCheckpointTerm(reading: "よみ00", surface: "語0")))
        XCTAssertTrue(checkpoints.terms.contains(ZenzaiCheckpointTerm(reading: "よみさいご", surface: "語最後")))

        let reloaded = try ZenzCorrectionCheckpoints(directoryURL: directory, livePosition: 1_000,
                                                     scopes: GooseDocumentScopes())
        XCTAssertEqual(reloaded.terms.count, 10)
        XCTAssertLessThanOrEqual(self.totalBinBytes(in: directory), maxTotal)
        let newest = ZenzaiCheckpointTerm(reading: "よみさいご", surface: "語最後")
        let entry = try XCTUnwrap(reloaded.select(terms: [newest], context: context,
                                                   scopes: GooseDocumentScopes()))
        let loaded = try XCTUnwrap(reloaded.load(entry))
        XCTAssertEqual(loaded.count, self.nativeSize)
        XCTAssertLessThanOrEqual(self.relativeRMSError(original: native, restored: loaded), 0.08)
    }

    func testINT4CompressionRoundTripAndNonFiniteFallback() throws {
        #if canImport(CZenzBackend)
        let native = self.makeNativeState()
        XCTAssertEqual(native.count, self.nativeSize)
        guard azk_rwkv7_int4_size(native.count) == self.int4Size else {
            throw XCTSkip("INT4 is not supported on this platform")
        }
        XCTAssertEqual(azk_rwkv7_int4_size(native.count - 1), 0)
        var packed = Data(count: self.int4Size)
        let packedOK = native.withUnsafeBytes { source -> Bool in
            guard let input = source.bindMemory(to: UInt8.self).baseAddress else { return false }
            return packed.withUnsafeMutableBytes { destination -> Bool in
                guard let output = destination.bindMemory(to: UInt8.self).baseAddress else { return false }
                return azk_rwkv7_pack_int4(input, native.count, output, self.int4Size)
            }
        }
        XCTAssertTrue(packedOK)
        packed.withUnsafeBytes { bytes in
            guard let pointer = bytes.bindMemory(to: UInt8.self).baseAddress else { return }
            XCTAssertTrue(azk_rwkv7_is_int4(pointer, packed.count))
            XCTAssertEqual(azk_rwkv7_native_size(pointer, packed.count), self.nativeSize)
        }
        var restored = Data(count: self.nativeSize)
        let unpackedOK = packed.withUnsafeBytes { source -> Bool in
            guard let input = source.bindMemory(to: UInt8.self).baseAddress else { return false }
            return restored.withUnsafeMutableBytes { destination -> Bool in
                guard let output = destination.bindMemory(to: UInt8.self).baseAddress else { return false }
                return azk_rwkv7_unpack_int4(input, packed.count, output, self.nativeSize)
            }
        }
        XCTAssertTrue(unpackedOK)
        XCTAssertLessThanOrEqual(self.relativeRMSError(original: native, restored: restored), 0.08)

        let short = Data([0x41, 0x5a, 0x4b, 0x34])
        short.withUnsafeBytes { bytes in
            guard let pointer = bytes.bindMemory(to: UInt8.self).baseAddress else { return }
            XCTAssertEqual(azk_rwkv7_native_size(pointer, short.count), 0)
            XCTAssertFalse(azk_rwkv7_unpack_int4(pointer, short.count, nil, self.nativeSize))
        }
        let nonFinite = self.makeNativeState(nonFiniteAt: 17)
        var rejected = Data(count: self.int4Size)
        let nonFiniteAccepted = nonFinite.withUnsafeBytes { source -> Bool in
            guard let input = source.bindMemory(to: UInt8.self).baseAddress else { return false }
            return rejected.withUnsafeMutableBytes { destination -> Bool in
                guard let output = destination.bindMemory(to: UInt8.self).baseAddress else { return false }
                return azk_rwkv7_pack_int4(input, nonFinite.count, output, self.int4Size)
            }
        }
        XCTAssertFalse(nonFiniteAccepted)

        // チェックポイントは圧縮を自動判別して読み込み、非有限値は圧縮せずに保存する
        let root = try makeRoot()
        let directory = root.appendingPathComponent("checkpoints", isDirectory: true)
        let scopes = GooseDocumentScopes()
        let context = KanaKanjiConverter.ZenzaiCheckpointContext(documentID: "doc", left: "ぶんみゃく", right: "です")
        let checkpoints = try ZenzCorrectionCheckpoints(directoryURL: directory, livePosition: 10,
                                                        scopes: scopes, compressesStates: true)
        try checkpoints.store(reading: "かたがく", surface: "型学", state: native, position: 5,
                          context: context, scope: nil)
        try checkpoints.store(reading: "ふせい", surface: "非正", state: nonFinite, position: 6,
                          context: context, scope: nil)
        let bins = self.binFiles(in: directory)
        XCTAssertEqual(bins.count, 2)
        let sizes = bins.compactMap { try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize }.sorted()
        XCTAssertEqual(sizes, [self.int4Size, self.nativeSize].sorted())
        try checkpoints.flush(scopes: scopes, includeNewScopes: false)

        // 圧縮なしの設定で開き直しても自動で判別する
        let reloaded = try ZenzCorrectionCheckpoints(directoryURL: directory, livePosition: 10,
                                                     scopes: GooseDocumentScopes())
        let compressedTerm = ZenzaiCheckpointTerm(reading: "かたがく", surface: "型学")
        let compressedEntry = try XCTUnwrap(reloaded.select(terms: [compressedTerm], context: context,
                                                             scopes: GooseDocumentScopes()))
        let decoded = try XCTUnwrap(reloaded.load(compressedEntry))
        XCTAssertEqual(decoded.count, self.nativeSize)
        XCTAssertLessThanOrEqual(self.relativeRMSError(original: native, restored: decoded), 0.08)
        let plainTerm = ZenzaiCheckpointTerm(reading: "ふせい", surface: "非正")
        let plainEntry = try XCTUnwrap(reloaded.select(terms: [plainTerm], context: context,
                                                        scopes: GooseDocumentScopes()))
        XCTAssertEqual(reloaded.load(plainEntry), nonFinite)
        #else
        throw XCTSkip("CZenzBackend is unavailable")
        #endif
    }

    func testGooseDocumentScopesSnapshotOmitsTail() throws {
        let scopes = GooseDocumentScopes()
        let left = "これは長い文章ですとても長い文章なので文書のまとまりを正しく見つけられます"
        let scope = scopes.append(left: left, surface: "晴れ")
        XCTAssertGreaterThan(scope, 0)
        let snapshot = scopes.snapshot()
        let wordSize = MemoryLayout<UInt64>.size
        XCTAssertEqual(snapshot.count % wordSize, 0)
        XCTAssertGreaterThanOrEqual(snapshot.count, 5 * wordSize)
        XCTAssertEqual(self.snapshotWord(snapshot, at: 0), 1)
        XCTAssertEqual(self.snapshotWord(snapshot, at: 1), scope)
        XCTAssertEqual(self.snapshotWord(snapshot, at: 4), 0, "tail must not be saved")
        XCTAssertEqual((snapshot.count - 5 * wordSize) % 16, 0)

        let restored = GooseDocumentScopes()
        XCTAssertTrue(restored.restore(snapshot))
        XCTAssertEqual(restored.lookup(left: left, right: ""), scope)
        XCTAssertEqual(self.snapshotWord(restored.snapshot(), at: 4), 0)

        XCTAssertFalse(restored.restore(Data(count: 7)))
        var broken = snapshot
        broken.withUnsafeMutableBytes { $0.storeBytes(of: UInt64(2), toByteOffset: 0, as: UInt64.self) }
        XCTAssertFalse(restored.restore(broken))
        XCTAssertEqual(restored.lookup(left: left, right: ""), scope)
    }
}
