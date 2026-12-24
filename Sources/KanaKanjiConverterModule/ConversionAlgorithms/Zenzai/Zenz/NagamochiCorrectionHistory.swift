import Foundation
import SwiftUtils
#if os(macOS)
import CryptoKit
import Darwin
// [Hazkey Community Patch]
// Linuxでも書き込みロック (flock) を使用する
#elseif canImport(Glibc)
import Glibc
#endif

struct NagamochiCorrectionTerm: Codable, Hashable {
    let reading: String
    let surface: String

    init?(reading: String, surface: String) {
        let reading = Self.normalize(reading)
        guard [reading, surface].allSatisfy({
            !$0.isEmpty && $0.utf8.count <= 1024 && !$0.contains(where: \.isNewline)
                && !$0.unicodeScalars.contains { (0xEE00...0xEE08).contains($0.value) }
        }) else { return nil }
        self.reading = reading
        self.surface = surface
    }

    static func normalize(_ reading: String) -> String {
        reading.hazkeyNFKC.toKatakana().filter { !$0.isWhitespace }
    }
}

final class NagamochiCorrectionHistory {
    struct Context: Codable, Equatable {
        let left: String
        let right: String

        init(_ mode: ConvertRequestOptions.ZenzaiVersionDependentMode) {
            if case let .v3(config) = mode {
                self.left = String((config.leftSideContext ?? "").suffix(40))
                self.right = String((config.rightSideContext ?? "").prefix(40))
            } else {
                self.left = ""
                self.right = ""
            }
        }

        func overlap(with other: Self) -> Int {
            func pairs(_ text: String) -> Set<String> {
                Set(zip(text, text.dropFirst()).map { String([$0, $1]) })
            }
            return pairs(self.left).intersection(pairs(other.left)).count
                + pairs(self.right).intersection(pairs(other.right)).count
        }
    }

    struct Entry: Codable {
        let id: UUID
        let term: NagamochiCorrectionTerm
        let aliases: [NagamochiCorrectionTerm]
        let context: Context
        let position: Int
        let size: Int
        let digest: Data

        var terms: Set<NagamochiCorrectionTerm> { Set([self.term] + self.aliases) }
    }

    private struct Index: Codable {
        let entries: [Entry]
    }

    static let maxStateSize = 16 * 1024 * 1024
    /// Linuxのllama.cpp直接経路で保存する状態形式の識別子
    ///
    /// llama.cppの再帰型の状態形式が互換性を失う変更を受けた時はバージョンを上げる (v2)
    ///
    /// - Note: [Hazkey Community Patch]
    ///   Nagamochiの訂正履歴 (Linux)
    static let llamaStateBackendID = "hazkey-llama-state-v1"
    private static let capacity = 256
    private static let maxIndexSize = 2 * 1024 * 1024
    private let directory: URL
    private var indexURL: URL { self.directory.appendingPathComponent("index-v1.plist") }
    private var entries: [Entry] = []
    private var indexModificationDate: Date?
    private(set) var terms: Set<NagamochiCorrectionTerm> = []

    /// 保存先のディレクトリを直接指定して開く
    ///
    /// - Parameter directory: モデルとバックエンドごとの訂正履歴のディレクトリ
    ///
    /// - Note: [Hazkey Community Patch]
    ///   学習データの削除で、全ての保存先を開くために追加
    init(directory: URL) {
        self.directory = directory
        self.refresh()
    }

    convenience init(root: URL, model: URL, library: URL) throws {
        guard library.isFileURL else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        // [Hazkey Community Patch]
        // バックエンドの識別子を受け取る初期化へ委ねる
        try self.init(root: root, model: model, backendID: Self.fingerprint(file: library))
    }

    /// モデルの指紋とバックエンドの識別子で保存先を決めて開く
    ///
    /// - Parameters:
    ///   - root: 訂正履歴の保存先の親ディレクトリ
    ///   - model: モデルの重みファイル
    ///   - backendID: 状態形式を区別するバックエンドの識別子 (パスの1要素として使用する)
    /// - Throws: URLがファイルでない時、識別子が不正な時、モデルを読めない時
    ///
    /// - Note: [Hazkey Community Patch]
    ///   Linuxのllama.cpp直接経路はライブラリの指紋の代わりに固定の識別子を使用する
    convenience init(root: URL, model: URL, backendID: String) throws {
        guard root.isFileURL, model.isFileURL else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        guard !backendID.isEmpty, backendID != ".", backendID != "..",
              backendID.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" || $0 == "." })
        else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let modelID = try Self.fingerprint(file: model)
        self.init(directory: root.appendingPathComponent(Self.rootDirectoryName, isDirectory: true)
            .appendingPathComponent(modelID, isDirectory: true)
            .appendingPathComponent(backendID, isDirectory: true))
    }

    /// 訂正履歴の最上位ディレクトリの名前
    ///
    /// - Note: [Hazkey Community Patch]
    static let rootDirectoryName = "nagamochi-corrections-v1"

    /// 保存先に存在する全ての訂正履歴のディレクトリを列挙する
    ///
    /// - Parameter root: 訂正履歴の保存先の親ディレクトリ
    /// - Returns: 索引ファイルを持つモデル・バックエンドごとのディレクトリ
    ///
    /// - Note: [Hazkey Community Patch]
    ///   学習データの削除で使用する
    static func storedDirectories(root: URL) -> [URL] {
        let manager = FileManager.default
        let top = root.appendingPathComponent(Self.rootDirectoryName, isDirectory: true)
        guard let models = try? manager.contentsOfDirectory(at: top, includingPropertiesForKeys: nil) else { return [] }
        return models.flatMap { model -> [URL] in
            guard let backends = try? manager.contentsOfDirectory(at: model, includingPropertiesForKeys: nil) else { return [] }
            return backends.filter {
                manager.fileExists(atPath: $0.appendingPathComponent("index-v1.plist").path)
            }
        }.sorted { $0.path < $1.path }
    }

    func refresh() {
        let updated = try? self.indexURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        guard updated != self.indexModificationDate else { return }
        self.loadIndex()
    }

    func previous(term: NagamochiCorrectionTerm, context: Context) -> Entry? {
        self.entries.last { $0.term == term && $0.context == context }
    }

    func select(matching terms: Set<NagamochiCorrectionTerm>, context: Context) -> Entry? {
        // Reactivate a state only when the matching dictionary spans agree.
        let matches = Set(terms.map(\.reading)).compactMap { reading in
            self.entries.enumerated().filter { item in
                item.element.terms.contains { $0.reading == reading }
            }.max {
                ($0.element.context.overlap(with: context), $0.offset)
                    < ($1.element.context.overlap(with: context), $1.offset)
            }?.element
        }
        guard let first = matches.first, matches.allSatisfy({ $0.id == first.id }) else { return nil }
        return first
    }

    func load(_ entry: Entry) -> Data? {
        let url = self.file(entry.id)
        guard (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) == entry.size,
              let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              data.count == entry.size, (try? Self.digest(data)) == entry.digest else { return nil }
        return data
    }

    func store(term: NagamochiCorrectionTerm, aliases: [NagamochiCorrectionTerm], context: Context,
               state: Data, position: Int) throws {
        guard !state.isEmpty, state.count <= Self.maxStateSize,
              position > 0, position < Int(Int32.max) - 512 else {
            throw CocoaError(.fileWriteUnknown)
        }
        try self.withWriteLock {
            self.loadIndex()
            let entry = try Entry(id: UUID(), term: term, aliases: Array(aliases.prefix(16)), context: context,
                                  position: position, size: state.count, digest: Self.digest(state))
            let payload = self.file(entry.id)
            try state.write(to: payload, options: .atomic)
            var next = self.entries.filter { $0.term != term || $0.context != context }
            next.append(entry)
            do {
                try self.writeIndex(Array(next.suffix(Self.capacity)))
            } catch {
                try? FileManager.default.removeItem(at: payload)
                throw error
            }
        }
    }

    /// 条件に合う語を含む記録を消す
    ///
    /// 記録した訂正と別名のどれかが条件に合えば、その記録を消す
    ///
    /// - Parameter shouldForget: 消す語の条件
    /// - Returns: 消した記録の件数 (0件の時は索引を書き換えない)
    /// - Throws: 書き込みロックや索引の書き込みに失敗した時
    ///
    /// - Note: [Hazkey Community Patch]
    ///   学習データの削除と連動させるために追加
    func forget(where shouldForget: (NagamochiCorrectionTerm) -> Bool) throws -> Int {
        try self.withWriteLock {
            self.loadIndex()
            let kept = self.entries.filter { !$0.terms.contains(where: shouldForget) }
            let removed = self.entries.count - kept.count
            if removed > 0 {
                try self.writeIndex(kept)
            }
            return removed
        }
    }

    func clear() throws {
        try self.withWriteLock {
            try self.writeIndex([])
        }
    }

    private func loadIndex() {
        let attributes = try? self.indexURL.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        self.indexModificationDate = attributes?.contentModificationDate
        guard let size = attributes?.fileSize, size <= Self.maxIndexSize,
              let bytes = try? Data(contentsOf: self.indexURL), bytes.count <= Self.maxIndexSize,
              let index = try? PropertyListDecoder().decode(Index.self, from: bytes) else {
            self.entries = []
            self.terms = []
            return
        }
        self.entries = index.entries.suffix(Self.capacity).filter {
            (1...Self.maxStateSize).contains($0.size) && $0.position > 0 && $0.position < Int(Int32.max) - 512
                && $0.digest.count == 32
        }
        self.terms = Set(self.entries.flatMap(\.terms))
    }

    private func writeIndex(_ entries: [Entry]) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(Index(entries: entries))
        guard data.count <= Self.maxIndexSize else { throw CocoaError(.fileWriteOutOfSpace) }
        try data.write(to: self.indexURL, options: .atomic)
        self.loadIndex()
        let active = Set(entries.map(\.id))
        // Old states can be collected only after publishing the new index.
        if let files = try? FileManager.default.contentsOfDirectory(at: self.directory, includingPropertiesForKeys: nil) {
            for file in files where file.pathExtension == "bin" {
                if let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent), !active.contains(id) {
                    try? FileManager.default.removeItem(at: file)
                }
            }
        }
    }

    private func file(_ id: UUID) -> URL {
        self.directory.appendingPathComponent(id.uuidString + ".bin")
    }

    private func withWriteLock<T>(_ body: () throws -> T) throws -> T {
        #if os(macOS)
        try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let url = self.directory.appendingPathComponent("write.lock")
        let descriptor = url.path.withCString { open($0, O_CREAT | O_RDWR, 0o600) }
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else { throw CocoaError(.fileWriteUnknown) }
        return try body()
        #elseif canImport(Glibc)
        // [Hazkey Community Patch]
        // LinuxでもmacOSと同じ排他ロックで書き込む
        try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let url = self.directory.appendingPathComponent("write.lock")
        let descriptor = url.path.withCString { open($0, O_CREAT | O_RDWR | O_CLOEXEC, 0o600) }
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else { throw CocoaError(.fileWriteUnknown) }
        return try body()
        #else
        throw CocoaError(.featureUnsupported)
        #endif
    }

    private static func fingerprint(file: URL) throws -> String {
        // [Hazkey Community Patch]
        // 同じファイルの指紋はプロセスの中で再利用する (79MBのモデルで約200msかかるため)
        let before = FileIdentity(file)
        if let before, let cached = FingerprintCache.shared.value(for: before) {
            return cached
        }
        let value = try self.digest(Data(contentsOf: file, options: .mappedIfSafe)).map { String(format: "%02x", $0) }.joined()
        // 読み込み中に書き換えられたファイルの指紋は覚えない
        if let before, FileIdentity(file) == before {
            FingerprintCache.shared.store(value, for: before)
        }
        return value
    }

    /// 指紋を再利用してよいかを判定するためのファイルの同一性
    ///
    /// 内容を書き換えると更新時刻か状態変更時刻が変わるため、両方が同じなら同じ内容とみなす
    ///
    /// - Note: [Hazkey Community Patch]
    struct FileIdentity: Hashable {
        /// デバイス番号
        let device: UInt64
        /// iノード番号
        let inode: UInt64
        /// ファイルサイズ (バイト)
        let size: Int64
        /// 更新時刻 (秒とナノ秒)
        let modified: [Int]
        /// 状態変更時刻 (秒とナノ秒、利用者が任意の値へ戻せない)
        let changed: [Int]

        /// ファイルの同一性を読み取る (シンボリックリンクは辿る)
        ///
        /// - Parameter url: 対象のファイル
        /// - Returns: ファイルの同一性 (読み取れない時、対応しない環境ではnil)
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
    final class FingerprintCache: @unchecked Sendable {
        /// 共有インスタンス
        static let shared = FingerprintCache()
        /// 覚えておく指紋の上限
        static let capacity = 8

        /// 表の読み書きを直列化するロック
        private let lock = NSLock()
        /// ファイルの同一性ごとの指紋
        private var values: [FileIdentity: String] = [:]

        /// 覚えている指紋を返す
        ///
        /// - Parameter identity: ファイルの同一性
        /// - Returns: 指紋 (覚えていない時はnil)
        func value(for identity: FileIdentity) -> String? {
            self.lock.withLock { self.values[identity] }
        }

        /// 指紋を覚える
        ///
        /// 上限を超える時は全て忘れてから覚える
        ///
        /// - Parameters:
        ///   - value: 指紋
        ///   - identity: ファイルの同一性
        func store(_ value: String, for identity: FileIdentity) {
            self.lock.withLock {
                if self.values[identity] == nil && self.values.count >= Self.capacity {
                    self.values.removeAll()
                }
                self.values[identity] = value
            }
        }

        /// 覚えている件数 (試験用)
        var count: Int {
            self.lock.withLock { self.values.count }
        }

        /// 全て忘れる (試験用)
        func removeAll() {
            self.lock.withLock { self.values.removeAll() }
        }
    }

    private static func digest(_ data: Data) throws -> Data {
        #if os(macOS)
        return Data(SHA256.hash(data: data))
        #else
        // [Hazkey Community Patch]
        // CryptoKitが無い環境は純SwiftのSHA-256を使用する
        return HazkeySHA256.hash(data)
        #endif
    }
}
