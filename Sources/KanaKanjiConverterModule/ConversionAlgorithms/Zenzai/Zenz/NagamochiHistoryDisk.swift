import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The directory and state.bin format used by the Desktop trial.
struct NagamochiHistoryDisk {
    static let rootDirectoryName = "nagamochi-history-v2"
    static let legacyDirectoryName = "nagamochi-corrections-v1"
    // [Hazkey Community Patch]
    // 状態の意味が変わる llama.cpp の更新で上げる
    static let llamaStateBackendID = "hazkey-llama-state-v1"
    static let maxStateSize = 16 * 1024 * 1024

    // [Hazkey Community Patch]
    // 消去待ちの印と排他ロックのファイル名
    static let erasePendingMarkerName = ".nagamochi-history-erase-pending"
    static let lockFileName = ".nagamochi-history.lock"
    static let deletingPrefix = ".nagamochi-deleting-"
    static let replacementPrefix = ".nagamochi-replacement-"
    private static let learnedCorrectionDirectoryName = "learned-corrections"
    static let pendingFileName = "pending-v1.plist"

    enum HistoryError: Error, LocalizedError {
        case erasePending
        case cannotRecordErasePending(URL)
        case modelReplaced(URL)

        var errorDescription: String? {
            switch self {
            case .erasePending:
                return "Nagamochi history is waiting for a pending erase."
            case .cannotRecordErasePending(let url):
                return "Could not record the pending Nagamochi history erase at \(url.path)."
            case .modelReplaced(let url):
                return "The model file at \(url.path) was replaced after it was loaded; reload the model."
            }
        }
    }

    enum Restored {
        case none
        case corrupted
        case state(Data)
    }

    private static let header = Data("azooKey.goose-state.v1\n".utf8)
    private static let digestSize = 32

    let root: URL
    let directory: URL
    private let modelDigest: Data

    init(root: URL, model: URL, backendID: String) throws {
        guard root.isFileURL, model.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        guard !backendID.isEmpty, backendID != ".", backendID != "..",
              backendID.unicodeScalars.allSatisfy({
                  CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" || $0 == "."
              }) else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        try Self.recoverPendingEraseIfNeeded(root: root)
        let modelID = try Self.fingerprint(file: model)
        self.root = root
        self.directory = root.appendingPathComponent(Self.rootDirectoryName, isDirectory: true)
            .appendingPathComponent(modelID, isDirectory: true)
            .appendingPathComponent(backendID, isDirectory: true)
        self.modelDigest = Self.bytes(fromHex: modelID)
    }

    private var liveFile: URL { self.directory.appendingPathComponent("state.bin") }
    private var markerURL: URL { self.root.appendingPathComponent(Self.erasePendingMarkerName) }
    var checkpointDirectory: URL {
        self.directory.appendingPathComponent("checkpoints", isDirectory: true)
    }
    // [Hazkey Community Patch]
    // 訂正語の辞書の保存先をモデルとバックエンドの履歴と同じ場所に置く
    var learnedCorrectionDirectory: URL {
        self.directory.appendingPathComponent(Self.learnedCorrectionDirectoryName, isDirectory: true)
    }
    // [Hazkey Community Patch]
    // 語の削除の後で積み直す訂正の一覧
    private var pendingFile: URL { self.directory.appendingPathComponent(Self.pendingFileName) }

    func restore() -> Restored {
        if Self.exists(self.markerURL) { return .none }
        guard Self.exists(self.liveFile) else { return .none }
        let checksumStart = Self.header.count + Self.digestSize
        let snapshotStart = checksumStart + Self.digestSize
        guard let size = try? self.liveFile.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size > snapshotStart, size <= snapshotStart + Self.maxStateSize,
              let data = try? Data(contentsOf: self.liveFile, options: .mappedIfSafe),
              data.count == size, data.starts(with: Self.header),
              data[Self.header.count..<checksumStart] == self.modelDigest else { return .corrupted }
        let snapshot = data[snapshotStart...]
        guard Self.digest(Data(snapshot)) == data[checksumStart..<snapshotStart] else { return .corrupted }
        return .state(Data(snapshot))
    }

    func save(_ snapshot: Data) throws {
        guard !snapshot.isEmpty, snapshot.count <= Self.maxStateSize else { throw CocoaError(.fileWriteUnknown) }
        try Self.withRootLock(root: self.root, createRoot: true) {
            if Self.exists(self.markerURL) { throw HistoryError.erasePending }
            let top = self.root.appendingPathComponent(Self.rootDirectoryName, isDirectory: true)
            try Self.createPrivateDirectory(top)
            let modelDirectory = self.directory.deletingLastPathComponent()
            try Self.createPrivateDirectory(modelDirectory)
            try Self.createPrivateDirectory(self.directory)
            var data = Self.header
            data.append(self.modelDigest)
            data.append(Self.digest(snapshot))
            data.append(snapshot)
            try Self.writeAtomically(data, to: self.liveFile)
        }
    }

    // [Hazkey Community Patch]
    // 破損したモデルの履歴を rename してから消す
    // 失敗しても消去待ちの印は残さず (他のモデルの履歴も消えるため)、次に開く時にやり直す
    func discardModelDirectory() throws {
        guard Self.exists(self.directory) else { return }
        try Self.withRootLock(root: self.root, createRoot: false) {
            if Self.exists(self.markerURL) { throw HistoryError.erasePending }
            let top = self.root.appendingPathComponent(Self.rootDirectoryName, isDirectory: true)
            let modelDirectory = self.directory.deletingLastPathComponent()
            guard Self.isRealDirectory(top), Self.isRealDirectory(modelDirectory),
                  Self.exists(self.directory) else { return }
            let trash = Self.trashURL(for: self.directory)
            try Self.defaultRename(from: self.directory, to: trash)
            try Self.removeItem(at: trash)
        }
    }

    // [Hazkey Community Patch]
    /// 積み直す訂正の一覧を読み込む (読めない一覧は消す)
    func loadPendingCorrections() throws -> ZenzCorrectionCheckpoints.Index? {
        do {
            return try ZenzCorrectionCheckpoints.readIndex(at: self.pendingFile)
        } catch {
            try self.removePendingCorrections()
            throw error
        }
    }

    func savePendingCorrections(_ index: ZenzCorrectionCheckpoints.Index) throws {
        try Self.writeAtomically(ZenzCorrectionCheckpoints.encode(index), to: self.pendingFile)
    }

    func removePendingCorrections() throws {
        try Self.removeItem(at: self.pendingFile)
    }

    // [Hazkey Community Patch]
    /// 全モデルの履歴から、指定した語を含む訂正を除く
    ///
    /// 訂正の状態は積み重ねで1語のみを除けないため、残りの訂正の一覧のみを置いたディレクトリへ入れ替え、次に開いた時に積み直す
    ///
    /// - Parameters:
    ///   - terms: 除く語
    ///   - root: 学習の保存先
    ///   - forgetLearnedTerms: 訂正語の辞書から語を消す処理
    /// - Returns: 訂正を除いた履歴のディレクトリ
    /// - Throws: 履歴を読めない場合か、入れ替えに失敗した場合
    static func forget(
        _ terms: Set<ZenzaiCheckpointTerm>, root: URL,
        forgetLearnedTerms: (_ terms: Set<ZenzaiCheckpointTerm>, _ directory: URL) throws -> Void
    ) throws -> Set<URL> {
        let top = root.appendingPathComponent(self.rootDirectoryName, isDirectory: true)
        guard self.exists(top) else { return [] }
        return try self.withRootLock(root: root, createRoot: false) {
            if self.exists(root.appendingPathComponent(self.erasePendingMarkerName)) { throw HistoryError.erasePending }
            var changed: Set<URL> = []
            for directory in try self.subdirectories(of: top).flatMap(self.subdirectories(of:)) {
                let learned = directory.appendingPathComponent(self.learnedCorrectionDirectoryName, isDirectory: true)
                guard let result = try ZenzCorrectionCheckpoints.removing(
                    terms, directoryURL: directory.appendingPathComponent("checkpoints", isDirectory: true),
                    pendingURL: directory.appendingPathComponent(self.pendingFileName)
                ) else {
                    if self.exists(learned) { try forgetLearnedTerms(terms, learned) }
                    continue
                }
                let replacement = directory.deletingLastPathComponent()
                    .appendingPathComponent(self.replacementPrefix + directory.lastPathComponent, isDirectory: true)
                let trash = self.trashURL(for: directory)
                do {
                    try self.removeItem(at: replacement)
                    try self.createPrivateDirectory(replacement)
                    if self.exists(learned) {
                        let copy = replacement.appendingPathComponent(self.learnedCorrectionDirectoryName, isDirectory: true)
                        try FileManager.default.copyItem(at: learned, to: copy)
                        try forgetLearnedTerms(result.forgottenTerms, copy)
                    }
                    if let remaining = result.remaining {
                        try self.writeAtomically(remaining, to: replacement.appendingPathComponent(self.pendingFileName))
                    }
                    // この間に終了した場合は、cleanUpLeftoversが入れ替えを終える
                    try self.defaultRename(from: directory, to: trash)
                    try self.defaultRename(from: replacement, to: directory)
                } catch {
                    try? self.removeItem(at: replacement)
                    throw error
                }
                try self.removeItem(at: trash)
                changed.insert(directory)
            }
            return changed
        }
    }

    private static func subdirectories(of directory: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).compactMap {
            guard ![self.deletingPrefix, self.replacementPrefix].contains(where: $0.lastPathComponent.hasPrefix),
                  self.isRealDirectory($0) else { return nil }
            return directory.appendingPathComponent($0.lastPathComponent, isDirectory: true)
        }
    }

    // [Hazkey Community Patch]
    // 全モデルの履歴と旧形式を rename してから消し、失敗時は消去待ちの印を残す
    static func erase(root: URL) throws {
        try self.erase(root: root, rename: { try self.defaultRename(from: $0, to: $1) })
    }

    static func erase(root: URL, rename: (URL, URL) throws -> Void) throws {
        guard root.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        guard self.exists(root) else { return }
        try self.withRootLock(root: root, createRoot: false) {
            try self.markErasePending(root: root)
            try self.eraseLocked(root: root, rename: rename)
            try self.removeItem(at: root.appendingPathComponent(self.erasePendingMarkerName))
        }
    }

    // [Hazkey Community Patch]
    // 起動時に残った消去の残骸と旧形式を消し、中断した入れ替えを終え、消去待ちの印があれば消去をやり直す
    static func cleanUpLeftovers(root: URL) throws {
        guard root.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        guard self.exists(root) else { return }
        try self.withRootLock(root: root, createRoot: false) {
            let marker = root.appendingPathComponent(self.erasePendingMarkerName)
            if self.exists(marker) {
                try self.eraseLocked(root: root, rename: { try self.defaultRename(from: $0, to: $1) })
                try self.removeItem(at: marker)
                return
            }
            let manager = FileManager.default
            if let entries = try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
                for entry in entries where entry.lastPathComponent.hasPrefix(self.deletingPrefix) {
                    try self.removeItem(at: entry)
                }
            }
            let legacy = root.appendingPathComponent(self.legacyDirectoryName)
            if self.exists(legacy) {
                let trash = self.trashURL(for: legacy)
                try self.defaultRename(from: legacy, to: trash)
                try self.removeItem(at: trash)
            }
            let top = root.appendingPathComponent(self.rootDirectoryName, isDirectory: true)
            guard self.isRealDirectory(top),
                  let models = try? manager.contentsOfDirectory(at: top, includingPropertiesForKeys: nil) else { return }
            for model in models where self.isRealDirectory(model) {
                guard let entries = try? manager.contentsOfDirectory(at: model, includingPropertiesForKeys: nil) else { continue }
                for entry in entries where entry.lastPathComponent.hasPrefix(self.replacementPrefix) {
                    let directory = model.appendingPathComponent(
                        String(entry.lastPathComponent.dropFirst(self.replacementPrefix.count)), isDirectory: true)
                    if self.exists(directory) {
                        // 元の履歴を退避する前に中断したため、作りかけの可能性がある
                        try self.removeItem(at: entry)
                    } else {
                        try self.defaultRename(from: entry, to: directory)
                    }
                }
                for entry in entries where entry.lastPathComponent.hasPrefix(self.deletingPrefix) {
                    try self.removeItem(at: entry)
                }
            }
        }
    }

    // [Hazkey Community Patch]
    // モデルやバックエンドの指紋の計算に使用する
    static func fingerprint(file: URL) throws -> String {
        guard file.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        let before = FileIdentity(file)
        if let before, let cached = FingerprintCache.shared.value(for: before) {
            return cached
        }
        let data = try Data(contentsOf: file, options: .mappedIfSafe)
        let value = self.digest(data).map { String(format: "%02x", $0) }.joined()
        if let before, FileIdentity(file) == before {
            FingerprintCache.shared.store(value, for: before)
        }
        return value
    }

    /// 指紋を再利用してよいかを判定するためのファイルの同一性
    ///
    /// - Note: [Hazkey Community Patch]
    ///   Nagamochiの訂正履歴 (Linux)
    struct FileIdentity: Hashable {
        let device: UInt64
        let inode: UInt64
        let size: Int64
        let modified: [Int]
        let changed: [Int]

        init?(_ url: URL) {
            #if os(macOS) || canImport(Glibc)
            var info = stat()
            guard url.isFileURL, stat(url.path, &info) == 0 else { return nil }
            self.device = UInt64(info.st_dev)
            self.inode = UInt64(info.st_ino)
            self.size = Int64(info.st_size)
            #if os(macOS)
            self.modified = [Int(info.st_mtimespec.tv_sec), Int(info.st_mtimespec.tv_nsec)]
            self.changed = [Int(info.st_ctimespec.tv_sec), Int(info.st_ctimespec.tv_nsec)]
            #else
            self.modified = [Int(info.st_mtim.tv_sec), Int(info.st_mtim.tv_nsec)]
            self.changed = [Int(info.st_ctim.tv_sec), Int(info.st_ctim.tv_nsec)]
            #endif
            #else
            return nil
            #endif
        }
    }

    /// プロセスの中でのみ指紋を覚えておく表 (ファイルには保存しない)
    ///
    /// - Note: [Hazkey Community Patch]
    ///   Nagamochiの訂正履歴 (Linux)
    final class FingerprintCache: @unchecked Sendable {
        static let shared = FingerprintCache()
        static let capacity = 8

        private let lock = NSLock()
        private var values: [FileIdentity: String] = [:]

        func value(for identity: FileIdentity) -> String? {
            self.lock.lock()
            defer { self.lock.unlock() }
            return self.values[identity]
        }

        func store(_ value: String, for identity: FileIdentity) {
            self.lock.lock()
            defer { self.lock.unlock() }
            if self.values[identity] == nil && self.values.count >= Self.capacity {
                self.values.removeAll()
            }
            self.values[identity] = value
        }

        var count: Int {
            self.lock.lock()
            defer { self.lock.unlock() }
            return self.values.count
        }

        func removeAll() {
            self.lock.lock()
            defer { self.lock.unlock() }
            self.values.removeAll()
        }
    }

    private static func digest(_ data: Data) -> Data {
        HazkeySHA256.hash(data)
    }

    private static func bytes(fromHex hex: String) -> Data {
        let characters = Array(hex.utf8)
        var bytes = Data(capacity: characters.count / 2)
        var index = 0
        while index + 1 < characters.count {
            let high = UInt8(String(decoding: characters[index..<(index + 1)], as: UTF8.self), radix: 16) ?? 0
            let low = UInt8(String(decoding: characters[(index + 1)..<(index + 2)], as: UTF8.self), radix: 16) ?? 0
            bytes.append(high << 4 | low)
            index += 2
        }
        return bytes
    }

    private static func recoverPendingEraseIfNeeded(root: URL) throws {
        let marker = root.appendingPathComponent(self.erasePendingMarkerName)
        guard self.exists(marker) else { return }
        try self.withRootLock(root: root, createRoot: false) {
            guard self.exists(marker) else { return }
            try self.eraseLocked(root: root, rename: { try self.defaultRename(from: $0, to: $1) })
            try self.removeItem(at: marker)
        }
    }

    private static func eraseLocked(root: URL, rename: (URL, URL) throws -> Void) throws {
        let manager = FileManager.default
        if let entries = try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            for entry in entries where entry.lastPathComponent.hasPrefix(self.deletingPrefix) {
                try self.removeItem(at: entry)
            }
        }
        for name in [self.rootDirectoryName, self.legacyDirectoryName] {
            let target = root.appendingPathComponent(name)
            guard self.exists(target) else { continue }
            let trash = self.trashURL(for: target)
            try rename(target, trash)
            try self.removeItem(at: trash)
        }
    }

    private static func markErasePending(root: URL) throws {
        let marker = root.appendingPathComponent(self.erasePendingMarkerName)
        do {
            try self.writeAtomically(Data("1".utf8), to: marker)
        } catch {
            throw HistoryError.cannotRecordErasePending(marker)
        }
    }

    private static func trashURL(for url: URL) -> URL {
        url.deletingLastPathComponent().appendingPathComponent("\(self.deletingPrefix)\(UUID().uuidString)")
    }

    private static func defaultRename(from source: URL, to destination: URL) throws {
        #if canImport(Darwin) || canImport(Glibc)
        let result = source.path.withCString { sourcePath in
            destination.path.withCString { destinationPath in
                rename(sourcePath, destinationPath)
            }
        }
        guard result == 0 else { throw CocoaError(.fileWriteUnknown) }
        #else
        let manager = FileManager.default
        if manager.fileExists(atPath: destination.path) { try manager.removeItem(at: destination) }
        try manager.moveItem(at: source, to: destination)
        #endif
    }

    private static func withRootLock<T>(root: URL, createRoot: Bool, _ body: () throws -> T) throws -> T {
        if createRoot {
            try self.createPrivateDirectory(root)
        }
        guard self.isRealDirectory(root) else { throw CocoaError(.fileWriteFileExists) }
        #if canImport(Darwin) || canImport(Glibc)
        let lockURL = root.appendingPathComponent(self.lockFileName)
        #if canImport(Darwin)
        let flags = O_CREAT | O_RDWR
        #else
        let flags = O_CREAT | O_RDWR | O_CLOEXEC
        #endif
        let descriptor = lockURL.path.withCString { open($0, flags, 0o600) }
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else { throw CocoaError(.fileWriteUnknown) }
        return try body()
        #else
        throw CocoaError(.featureUnsupported)
        #endif
    }

    private static func createPrivateDirectory(_ url: URL) throws {
        let manager = FileManager.default
        if self.exists(url) {
            guard self.isRealDirectory(url) else { throw CocoaError(.fileWriteFileExists) }
            return
        }
        try manager.createDirectory(at: url, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        guard self.isRealDirectory(url) else { throw CocoaError(.fileWriteFileExists) }
        try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    /// 一時ファイルへ書いて同期した後、置き換える
    static func writeAtomically(_ data: Data, to destination: URL) throws {
        let manager = FileManager.default
        try self.createPrivateDirectory(destination.deletingLastPathComponent())
        let temporary = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).tmp")
        do {
            try data.write(to: temporary, options: [])
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
            #if canImport(Darwin) || canImport(Glibc)
            let descriptor = temporary.path.withCString { open($0, O_RDONLY) }
            guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
            defer { close(descriptor) }
            guard fsync(descriptor) == 0 else { throw CocoaError(.fileWriteUnknown) }
            #endif
            try self.defaultRename(from: temporary, to: destination)
        } catch {
            try? self.removeItem(at: temporary)
            throw error
        }
    }

    private static func exists(_ url: URL) -> Bool {
        #if canImport(Darwin) || canImport(Glibc)
        var info = stat()
        return lstat(url.path, &info) == 0
        #else
        return FileManager.default.fileExists(atPath: url.path)
        #endif
    }

    private static func isRealDirectory(_ url: URL) -> Bool {
        #if canImport(Darwin) || canImport(Glibc)
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        return (info.st_mode & S_IFMT) == S_IFDIR
        #else
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
        #endif
    }

    // [Hazkey Community Patch]
    // シンボリックリンクを辿らずにファイルやディレクトリを消す
    static func removeItem(at url: URL) throws {
        #if canImport(Darwin) || canImport(Glibc)
        var info = stat()
        if lstat(url.path, &info) != 0 {
            if errno == ENOENT { return }
            throw CocoaError(.fileWriteUnknown)
        }
        if (info.st_mode & S_IFMT) == S_IFDIR {
            let entries = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
            for entry in entries {
                try self.removeItem(at: entry)
            }
            if rmdir(url.path) != 0 && errno != ENOENT {
                throw CocoaError(.fileWriteUnknown)
            }
        } else if unlink(url.path) != 0 && errno != ENOENT {
            throw CocoaError(.fileWriteUnknown)
        }
        #else
        let manager = FileManager.default
        var isDirectory: ObjCBool = false
        if manager.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
            let entries = try manager.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
            for entry in entries {
                try self.removeItem(at: entry)
            }
            try manager.removeItem(at: url)
        } else if manager.fileExists(atPath: url.path) {
            try manager.removeItem(at: url)
        }
        #endif
    }
}
