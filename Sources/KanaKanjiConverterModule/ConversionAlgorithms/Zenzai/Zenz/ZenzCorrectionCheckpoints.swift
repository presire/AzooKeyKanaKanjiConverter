import Foundation
import SwiftUtils
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
#if canImport(CZenzBackend)
import CZenzBackend
#endif
#if canImport(CryptoKit)
import CryptoKit
#endif

extension KanaKanjiConverter {
    /// The local text visible around the conversion before the span is committed.
    public struct ZenzaiCheckpointContext: Equatable, Sendable {
        public let documentID: String?
        public let left: String
        public let right: String
        public let previousSurface: String?
        public let inferDocumentScope: Bool
        public let useLearnedCandidates: Bool
        /// Additional search keys for each correction in the recorded batch.
        public var correctionTerms: [Int: [ZenzaiCheckpointTerm]]

        public init(documentID: String? = nil, left: String = "", right: String = "",
                    previousSurface: String? = nil, inferDocumentScope: Bool = false, useLearnedCandidates: Bool = false,
                    correctionTerms: [Int: [ZenzaiCheckpointTerm]] = [:]) {
            self.documentID = documentID
            self.left = String(left.suffix(40))
            self.right = String(right.prefix(40))
            self.previousSurface = previousSurface
            self.inferDocumentScope = inferDocumentScope
            self.useLearnedCandidates = useLearnedCandidates
            self.correctionTerms = correctionTerms
        }
    }

    public struct ZenzaiCheckpointLookup: Sendable {
        public let matched: Bool
        public let restored: Bool
        public let elapsedNanoseconds: UInt64
    }
}

public struct ZenzaiCheckpointTerm: Hashable, Codable, Sendable {
    // [Hazkey Community Patch]
    /// 訂正として記録できる読みと表記の最大の文字数
    public static let maxTextLength = 256

    public let reading: String
    public let surface: String

    public init(reading: String, surface: String) {
        self.reading = ZenzCorrectionCheckpoints.normalizedReading(reading)
        self.surface = surface
    }

    var canUseAsDictionaryHistory: Bool {
        [self.reading, self.surface].allSatisfy { text in
            !text.isEmpty && text.count <= ZenzCorrectionCheckpoints.maxReadingLength && !text.contains(where: \.isNewline)
                && !text.unicodeScalars.contains { (0xEE00...0xEE08).contains($0.value) }
        }
    }

    public static func fromConfirmedCandidate(_ candidate: Candidate, includeWords: Bool) -> [Self] {
        let reading = candidate.data.map(\.ruby).joined()
        guard candidate.isLearningTarget, !reading.isEmpty, !candidate.text.isEmpty else { return [] }
        let whole = Self(reading: reading, surface: candidate.text)
        guard includeWords else { return [whole] }
        return [whole] + candidate.data.filter(DicdataStore.needWValueMemory).map {
            .init(reading: $0.ruby, surface: $0.word)
        }
    }
}

/// A bounded, model-specific checkpoint index. State payloads live in separate files
/// so only the selected checkpoint and the small read cache need to be resident.
final class ZenzCorrectionCheckpoints {
    // 件数と容量の上限は索引に対するもので、公開前の入れ替えの間は退避したファイルが一時的に加わる
    static let capacity = 256
    private static let memoryCapacity = 8
    fileprivate static let maxReadingLength = ZenzaiCheckpointTerm.maxTextLength
    static let maxStateSize = NagamochiHistoryDisk.maxStateSize
    static let maxTotalBytes = 160 * 1024 * 1024
    private static let maxIndexSize = 8 * 1024 * 1024
    private static let maxPosition = Int(Int32.max)
    private static let digestSize = 32

    struct Key: Hashable, Codable {
        let documentID: String?
        let scope: UInt64?
        let unscopedContext: String?
        let reading: String
        let surface: String

        var term: ZenzaiCheckpointTerm { .init(reading: self.reading, surface: self.surface) }
    }

    struct Entry: Codable {
        let key: Key
        let id: UInt64
        let position: Int
        let size: Int
        let digest: Data
        let bigrams: Set<UInt64>
        let aliases: [ZenzaiCheckpointTerm]?
        var lastAccess: UInt64

        var scope: UInt64? { self.key.scope }
        // [Hazkey Community Patch]
        /// 訂正を探すための語 (訂正の全体と、変わった語)
        var terms: Set<ZenzaiCheckpointTerm> { Set([self.key.term] + (self.aliases ?? [])) }
    }

    struct Index: Codable {
        let entries: [Entry]
        let scopes: Data?
    }

    let directoryURL: URL
    private let compressesStates: Bool
    private static let indexFileName = "index-v1.plist"
    private var indexURL: URL { self.directoryURL.appendingPathComponent(Self.indexFileName) }
    private var clock: UInt64 = 0
    private var entries: [Key: Entry] = [:]
    private(set) var terms: Set<ZenzaiCheckpointTerm> = []
    private var keysByTerm: [ZenzaiCheckpointTerm: Set<Key>] = [:]
    private var readings: [String: Set<Key>] = [:]
    private var prefixes: [String: Set<Key>] = [:]
    private var states: [UInt64: Data] = [:]
    private var memoryLRU: [UInt64] = []
    private var retiredFiles: [UInt64: Int] = [:]
    private var savedScopes: Data?
    // [Hazkey Community Patch]
    // 索引を保存した後、最新の訂正履歴を保存する前に終了した訂正 (古い順)
    private var unsavedEntries: [Entry] = []
    private var indexChanged = false
    private var checkpointsChanged = false

    init(directoryURL: URL, livePosition: Int, scopes: GooseDocumentScopes, compressesStates: Bool = false) throws {
        self.directoryURL = directoryURL
        self.compressesStates = compressesStates
        try self.createDirectory()
        var indexChanged = false
        var checkpointsChanged = false
        if let size = try? self.indexURL.resourceValues(forKeys: [.fileSizeKey]).fileSize {
            if size >= 0, size <= Self.maxIndexSize,
               let data = try? Data(contentsOf: self.indexURL),
               let index = try? PropertyListDecoder().decode(Index.self, from: data) {
                var seenIDs: Set<UInt64> = []
                var acceptedCount = 0
                var acceptedBytes = 0
                let recent = index.entries.sorted {
                    if $0.lastAccess != $1.lastAccess { return $0.lastAccess > $1.lastAccess }
                    return $0.id > $1.id
                }
                for entry in recent {
                    if entry.position > livePosition, Self.isValid(entry, livePosition: Self.maxPosition) {
                        self.unsavedEntries.append(entry)
                        continue
                    }
                    guard Self.isValid(entry, livePosition: livePosition),
                          self.entries[entry.key] == nil,
                          seenIDs.insert(entry.id).inserted else {
                        indexChanged = true
                        checkpointsChanged = true
                        continue
                    }
                    guard acceptedCount < Self.capacity, acceptedBytes <= Self.maxTotalBytes - entry.size else {
                        indexChanged = true
                        checkpointsChanged = true
                        continue
                    }
                    self.insert(entry)
                    acceptedCount += 1
                    acceptedBytes += entry.size
                    self.clock = max(self.clock, entry.lastAccess)
                }
                if acceptedCount != index.entries.count {
                    indexChanged = true
                    checkpointsChanged = true
                }
                self.unsavedEntries.sort { ($0.position, $0.id) < ($1.position, $1.id) }
                if !index.entries.isEmpty, acceptedCount + self.unsavedEntries.count == index.entries.count,
                   let data = index.scopes, scopes.restore(data) {
                    self.savedScopes = data
                }
                scopes.reserveScopeIDs(through: self.entries.keys.compactMap(\.scope).max() ?? 0)
            } else {
                indexChanged = true
                checkpointsChanged = true
            }
        } else if FileManager.default.fileExists(atPath: self.indexURL.path) {
            indexChanged = true
            checkpointsChanged = true
        }
        self.indexChanged = indexChanged
        self.checkpointsChanged = checkpointsChanged
        if let files = try? FileManager.default.contentsOfDirectory(at: self.directoryURL, includingPropertiesForKeys: nil) {
            let ids = Set(self.entries.values.map(\.id))
            for file in files {
                let name = file.lastPathComponent
                if file.pathExtension == "bin" {
                    if let id = UInt64(file.deletingPathExtension().lastPathComponent) {
                        self.clock = max(self.clock, min(id, UInt64.max / 2 - 1))
                        if !ids.contains(id) { try? NagamochiHistoryDisk.removeItem(at: file) }
                    }
                } else if name.hasPrefix("."), name.hasSuffix(".tmp") {
                    try? NagamochiHistoryDisk.removeItem(at: file)
                }
            }
        }
    }

    private static func isValid(_ entry: Entry, livePosition: Int) -> Bool {
        guard entry.position > 0, entry.position <= Self.maxPosition, entry.position <= livePosition,
              entry.size > 0, entry.size <= Self.maxStateSize,
              entry.id > 0, entry.id <= entry.lastAccess, entry.lastAccess < UInt64.max / 2,
              entry.digest.count == Self.digestSize,
              entry.key.scope.map({ $0 < UInt64.max / 2 }) ?? true,
              !entry.key.reading.isEmpty, entry.key.reading.count <= Self.maxReadingLength,
              !entry.key.surface.isEmpty, entry.key.surface.count <= Self.maxReadingLength else { return false }
        return true
    }

    // [Hazkey Community Patch]
    /// 索引を読み込む
    ///
    /// - Returns: 索引 (ファイルが無い場合はnil)
    /// - Throws: 索引を読めない場合
    static func readIndex(at url: URL) throws -> Index? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= Self.maxIndexSize else {
            throw CocoaError(.fileReadTooLarge)
        }
        return try PropertyListDecoder().decode(Index.self, from: Data(contentsOf: url))
    }

    static func encode(_ index: Index) throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let encoded = try encoder.encode(index)
        guard encoded.count <= Self.maxIndexSize else { throw CocoaError(.fileWriteUnknown) }
        return encoded
    }

    // [Hazkey Community Patch]
    /// 公開済みの索引と積み直しの残りから、指定した語を含む訂正を除く
    ///
    /// - Parameters:
    ///   - terms: 除く語
    ///   - directoryURL: 索引の場所
    ///   - pendingURL: 積み直しの残りの一覧
    /// - Returns: 残す訂正の一覧 (古い順。残らない場合はnil) と、残す訂正に含まれない語。除く訂正が無い場合はnil
    /// - Throws: 索引か一覧を読めない場合
    static func removing(
        _ terms: Set<ZenzaiCheckpointTerm>, directoryURL: URL, pendingURL: URL
    ) throws -> (remaining: Data?, forgottenTerms: Set<ZenzaiCheckpointTerm>)? {
        let index = try self.readIndex(at: directoryURL.appendingPathComponent(self.indexFileName))
        let pending = try self.readIndex(at: pendingURL)
        var entries = (index?.entries ?? []).filter { self.isValid($0, livePosition: self.maxPosition) }
            .sorted { ($0.position, $0.id) < ($1.position, $1.id) }
        let keys = Set(entries.map(\.key))
        entries += (pending?.entries ?? []).filter { !keys.contains($0.key) }
        let kept = entries.filter { $0.terms.isDisjoint(with: terms) }
        guard kept.count < entries.count else { return nil }
        let removedTerms = Set(entries.filter { !$0.terms.isDisjoint(with: terms) }.flatMap(\.terms))
        let remaining = kept.isEmpty ? nil : try self.encode(.init(entries: kept, scopes: index?.scopes ?? pending?.scopes))
        return (remaining, removedTerms.subtracting(kept.flatMap(\.terms)).union(terms))
    }

    // [Hazkey Community Patch]
    /// 積み直す訂正の一覧へ、最新の訂正履歴に無い訂正を加え、索引にある訂正を除く
    ///
    /// - Returns: 積み直す訂正の一覧 (古い順。一覧も、加える訂正も無い場合はnil)
    func pendingCorrections(in listed: Index?) -> Index? {
        guard listed != nil || !self.unsavedEntries.isEmpty else { return nil }
        let keys = Set(self.unsavedEntries.map(\.key))
        let entries = self.unsavedEntries + (listed?.entries ?? []).filter { !keys.contains($0.key) }
        return Index(entries: entries.filter { !self.contains($0.key) }, scopes: self.savedScopes ?? listed?.scopes)
    }

    /// 指定した訂正が索引にあるかどうか
    func contains(_ key: Key) -> Bool {
        self.entries[key] != nil
    }

    private func createDirectory() throws {
        let manager = FileManager.default
        #if canImport(Darwin) || canImport(Glibc)
        var info = stat()
        if lstat(self.directoryURL.path, &info) == 0 {
            guard (info.st_mode & S_IFMT) == S_IFDIR else { throw CocoaError(.fileWriteFileExists) }
            try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: self.directoryURL.path)
            return
        }
        #endif
        try manager.createDirectory(
            at: self.directoryURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        #if canImport(Darwin) || canImport(Glibc)
        guard lstat(self.directoryURL.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
            throw CocoaError(.fileWriteFileExists)
        }
        #endif
        try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: self.directoryURL.path)
    }

    private func file(for id: UInt64) -> URL {
        self.directoryURL.appendingPathComponent("\(id).bin")
    }

    private static func digest(_ data: Data) -> Data {
        #if canImport(CryptoKit)
        return Data(SHA256.hash(data: data))
        #else
        return HazkeySHA256.hash(data)
        #endif
    }

    private static func encode(_ state: Data, compresses: Bool) -> Data {
        guard compresses else { return state }
        #if canImport(CZenzBackend)
        let size = azk_rwkv7_int4_size(state.count)
        guard size > 0, size <= Self.maxStateSize else { return state }
        var encoded = Data(count: size)
        let packed = state.withUnsafeBytes { source -> Bool in
            guard let input = source.bindMemory(to: UInt8.self).baseAddress else { return false }
            return encoded.withUnsafeMutableBytes { destination -> Bool in
                guard let output = destination.bindMemory(to: UInt8.self).baseAddress else { return false }
                return azk_rwkv7_pack_int4(input, state.count, output, size)
            }
        }
        return packed && encoded.count <= Self.maxStateSize ? encoded : state
        #else
        return state
        #endif
    }

    private static func decode(_ checkpoint: Data) -> Data? {
        #if canImport(CZenzBackend)
        return checkpoint.withUnsafeBytes { source in
            guard let input = source.bindMemory(to: UInt8.self).baseAddress else { return checkpoint }
            guard azk_rwkv7_is_int4(input, checkpoint.count) else { return checkpoint }
            let size = azk_rwkv7_native_size(input, checkpoint.count)
            guard size > 0, size <= Self.maxStateSize else { return nil }
            var state = Data(count: size)
            let restored = state.withUnsafeMutableBytes { destination -> Bool in
                guard let output = destination.bindMemory(to: UInt8.self).baseAddress else { return false }
                return azk_rwkv7_unpack_int4(input, checkpoint.count, output, size)
            }
            return restored ? state : nil
        }
        #else
        return checkpoint
        #endif
    }

    private func remember(_ data: Data, for id: UInt64) {
        self.states[id] = data
        self.memoryLRU.removeAll { $0 == id }
        self.memoryLRU.append(id)
        if self.memoryLRU.count > Self.memoryCapacity {
            self.states.removeValue(forKey: self.memoryLRU.removeFirst())
        }
    }

    func load(_ entry: Entry) -> Data? {
        if let data = self.states[entry.id] {
            self.remember(data, for: entry.id)
            return Self.decode(data)
        }
        let url = self.file(for: entry.id)
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size == entry.size,
              let data = try? Data(contentsOf: url), data.count == entry.size,
              Self.digest(data) == entry.digest else { return nil }
        self.remember(data, for: entry.id)
        return Self.decode(data)
    }

    private func insert(_ entry: Entry) {
        let key = entry.key
        self.entries[key] = entry
        for term in [key.term] + (entry.aliases ?? []).filter(Self.validAlias) {
            self.terms.insert(term)
            self.keysByTerm[term, default: []].insert(key)
        }
        self.readings[key.reading, default: []].insert(key)
        for prefix in Self.indexPrefixes(key.reading) {
            self.prefixes[prefix, default: []].insert(key)
        }
    }

    func remove(_ key: Key) {
        guard let entry = self.entries.removeValue(forKey: key) else { return }
        self.states.removeValue(forKey: entry.id)
        self.memoryLRU.removeAll { $0 == entry.id }
        self.retiredFiles[entry.id] = entry.size
        self.readings[key.reading]?.remove(key)
        if self.readings[key.reading]?.isEmpty == true { self.readings.removeValue(forKey: key.reading) }
        for term in [key.term] + (entry.aliases ?? []).filter(Self.validAlias) {
            self.keysByTerm[term]?.remove(key)
            if self.keysByTerm[term]?.isEmpty == true {
                self.keysByTerm.removeValue(forKey: term)
                self.terms.remove(term)
            }
        }
        for prefix in Self.indexPrefixes(key.reading) {
            self.prefixes[prefix]?.remove(key)
            if self.prefixes[prefix]?.isEmpty == true { self.prefixes.removeValue(forKey: prefix) }
        }
        self.indexChanged = true
        self.checkpointsChanged = true
    }

    func removeAll() {
        for key in Array(self.entries.keys) {
            self.remove(key)
        }
        self.savedScopes = nil
        self.indexChanged = true
        self.checkpointsChanged = true
    }

    func discardInMemory() {
        self.entries.removeAll()
        self.terms.removeAll()
        self.keysByTerm.removeAll()
        self.readings.removeAll()
        self.prefixes.removeAll()
        self.states.removeAll()
        self.memoryLRU.removeAll()
        self.retiredFiles.removeAll()
        self.savedScopes = nil
        self.indexChanged = false
        self.checkpointsChanged = false
    }

    private static func validAlias(_ term: ZenzaiCheckpointTerm) -> Bool {
        !term.reading.isEmpty && !term.surface.isEmpty
            && term.reading.count <= Self.maxReadingLength && term.surface.count <= Self.maxReadingLength
    }

    private func nextSerial() -> UInt64? {
        guard self.clock < UInt64.max / 2 - 1 else { return nil }
        self.clock += 1
        return self.clock
    }

    private func evictionOrder(_ lhs: Entry, _ rhs: Entry) -> Bool {
        if lhs.lastAccess != rhs.lastAccess { return lhs.lastAccess < rhs.lastAccess }
        return lhs.id < rhs.id
    }

    /// 複数の訂正をまとめて加え、途中で失敗した場合はメモリ上の索引を元へ戻す
    func addingAtomically(_ body: () throws -> Void) throws {
        let saved = (
            entries: self.entries, terms: self.terms, keysByTerm: self.keysByTerm, readings: self.readings,
            prefixes: self.prefixes, states: self.states, memoryLRU: self.memoryLRU, retiredFiles: self.retiredFiles,
            indexChanged: self.indexChanged, checkpointsChanged: self.checkpointsChanged
        )
        do {
            try body()
        } catch {
            let kept = Set(saved.entries.values.map(\.id)).union(saved.retiredFiles.keys)
            for id in Set(self.entries.values.map(\.id)).union(self.retiredFiles.keys).subtracting(kept) {
                try? NagamochiHistoryDisk.removeItem(at: self.file(for: id))
            }
            self.entries = saved.entries
            self.terms = saved.terms
            self.keysByTerm = saved.keysByTerm
            self.readings = saved.readings
            self.prefixes = saved.prefixes
            self.states = saved.states
            self.memoryLRU = saved.memoryLRU
            self.retiredFiles = saved.retiredFiles
            self.indexChanged = saved.indexChanged
            self.checkpointsChanged = saved.checkpointsChanged
            throw error
        }
    }

    /// 訂正の時点の状態を書き込み、索引へ加える (索引はflushで公開する)
    ///
    /// - Throws: 書き込めない場合や、記録の条件を満たさない場合 (索引は変えない)
    func store(reading: String, surface: String, state: Data, position: Int,
               context: KanaKanjiConverter.ZenzaiCheckpointContext, scope: UInt64?, aliases: [ZenzaiCheckpointTerm] = []) throws {
        let key = Key(
            documentID: context.documentID,
            scope: context.documentID == nil ? scope : nil,
            // 文脈を平文で保存しない
            unscopedContext: context.documentID == nil && scope == nil
                ? Self.digest(Data((context.left + "\u{0}" + context.right).utf8)).base64EncodedString() : nil,
            reading: Self.normalizedReading(reading), surface: surface
        )
        try self.store(key, state: state, position: position, bigrams: Self.bigrams(context), aliases: aliases)
    }

    // [Hazkey Community Patch]
    /// 検索キーと文脈を指定して、訂正の時点の状態を書き込む
    func store(_ key: Key, state: Data, position: Int, bigrams: Set<UInt64>, aliases: [ZenzaiCheckpointTerm]) throws {
        guard !key.reading.isEmpty, key.reading.count <= Self.maxReadingLength,
              !key.surface.isEmpty, key.surface.count <= Self.maxReadingLength,
              key.scope.map({ $0 < UInt64.max / 2 }) ?? true,
              position > 0, position <= Self.maxPosition,
              !state.isEmpty, state.count <= Self.maxStateSize else { throw CocoaError(.fileWriteUnknown) }
        let payload = Self.encode(state, compresses: self.compressesStates)
        guard !payload.isEmpty, payload.count <= Self.maxStateSize else { throw CocoaError(.fileWriteUnknown) }
        let existing = self.entries[key]
        var remaining = self.entries.values.filter { $0.key != key }
        remaining.sort(by: self.evictionOrder)
        var remainingCount = remaining.count
        var remainingBytes = remaining.reduce(0) { $0 + $1.size }
        var evicted: [Key] = []
        while remainingCount >= Self.capacity || remainingBytes + payload.count > Self.maxTotalBytes {
            guard !remaining.isEmpty else { break }
            let oldest = remaining.removeFirst()
            evicted.append(oldest.key)
            remainingCount -= 1
            remainingBytes -= oldest.size
        }
        guard remainingCount < Self.capacity, remainingBytes + payload.count <= Self.maxTotalBytes else {
            throw CocoaError(.fileWriteUnknown)
        }
        var retiredBytes = self.retiredFiles.values.reduce(0, +)
        var retiredCount = self.retiredFiles.count
        if let existing {
            retiredBytes += existing.size
            retiredCount += 1
        }
        for oldKey in evicted {
            if let entry = self.entries[oldKey] {
                retiredBytes += entry.size
                retiredCount += 1
            }
        }
        guard retiredBytes <= Self.maxTotalBytes, retiredCount <= Self.capacity,
              let id = self.nextSerial() else { throw CocoaError(.fileWriteOutOfSpace) }
        try self.createDirectory()
        try NagamochiHistoryDisk.writeAtomically(payload, to: self.file(for: id))
        if existing != nil {
            self.remove(key)
        }
        for oldKey in evicted {
            self.remove(oldKey)
        }
        let distinctAliases = Set(aliases.filter { $0 != key.term && Self.validAlias($0) })
            .sorted { ($0.reading, $0.surface) < ($1.reading, $1.surface) }
        self.insert(.init(key: key, id: id, position: position, size: payload.count,
                          digest: Self.digest(payload), bigrams: bigrams,
                          aliases: distinctAliases.isEmpty ? nil : distinctAliases, lastAccess: id))
        self.remember(payload, for: id)
        self.indexChanged = true
        self.checkpointsChanged = true
    }

    func flush(scopes: GooseDocumentScopes, includeNewScopes: Bool) throws {
        guard self.indexChanged || (includeNewScopes && scopes.isDirty && !self.entries.isEmpty) else { return }
        let saveScopes = self.checkpointsChanged || includeNewScopes
        let scopeData = self.entries.isEmpty ? nil : (saveScopes ? scopes.snapshot() : self.savedScopes)
        let encoded = try Self.encode(Index(entries: self.entries.values.sorted { $0.id < $1.id }, scopes: scopeData))
        try self.createDirectory()
        try NagamochiHistoryDisk.writeAtomically(encoded, to: self.indexURL)
        self.savedScopes = scopeData
        if saveScopes { scopes.didSave() }
        self.indexChanged = false
        self.checkpointsChanged = false
        var stillRetired = self.retiredFiles
        let referenced = Set(self.entries.values.map(\.id))
        if let files = try? FileManager.default.contentsOfDirectory(
            at: self.directoryURL, includingPropertiesForKeys: [.fileSizeKey]
        ) {
            for file in files where file.pathExtension == "bin" {
                guard let id = UInt64(file.deletingPathExtension().lastPathComponent),
                      !referenced.contains(id) else { continue }
                do {
                    try NagamochiHistoryDisk.removeItem(at: file)
                    stillRetired.removeValue(forKey: id)
                } catch {
                    if stillRetired[id] == nil,
                       let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0 {
                        stillRetired[id] = size
                    }
                }
            }
        }
        self.retiredFiles = stillRetired.filter { FileManager.default.fileExists(atPath: self.file(for: $0.key).path) }
    }

    static func normalizedReading(_ reading: String) -> String {
        reading.hazkeyNFKC.toKatakana().filter { !$0.isWhitespace }
    }

    private static func indexPrefixes(_ reading: String) -> [String] {
        let count = min(reading.count, Self.maxReadingLength + 1)
        return count > 3 ? (3..<count).map { String(reading.prefix($0)) } : []
    }

    private static func bigrams(_ context: KanaKanjiConverter.ZenzaiCheckpointContext) -> Set<UInt64> {
        var out: Set<UInt64> = []
        for side in [context.left, context.right] {
            let scalars = side.hazkeyNFKC.lowercased().unicodeScalars
            var previous: UInt32?
            for scalar in scalars where CharacterSet.alphanumerics.contains(scalar) {
                if let previous {
                    out.insert(UInt64(previous) << 32 | UInt64(scalar.value))
                }
                previous = scalar.value
            }
        }
        return out
    }

    func select(terms: Set<ZenzaiCheckpointTerm>, context: KanaKanjiConverter.ZenzaiCheckpointContext,
                scopes: GooseDocumentScopes, competingReadings: Set<String> = []) -> Entry? {
        var groups: [Set<Key>] = []
        var alternatives: [String: Set<Key>] = [:]
        for term in terms {
            guard let keys = self.keysByTerm[term] else { continue }
            if competingReadings.contains(term.reading) {
                alternatives[term.reading, default: []].formUnion(keys)
            } else {
                groups.append(keys)
            }
        }
        groups.append(contentsOf: alternatives.values)
        guard !groups.isEmpty else { return nil }
        if groups.count == 1, groups[0].count == 1, let key = groups[0].first {
            return self.touch(key)
        }
        let scope = context.inferDocumentScope && context.documentID == nil
            ? scopes.lookup(left: context.left, right: context.right) : nil
        let bigrams = Self.bigrams(context)
        func score(_ entry: Entry) -> (Int, Double, Int, Int, UInt64) {
            let sameDocument = context.documentID.map { $0 == entry.key.documentID } ?? (scope != nil && scope == entry.scope)
            let overlap = entry.bigrams.intersection(bigrams).count
            let similarity = Double(overlap) / Double(max(1, min(entry.bigrams.count, bigrams.count)))
            return (sameDocument ? 1 : 0, similarity, overlap, entry.position, entry.id)
        }
        let keys = Set(groups.compactMap { group in
            group.compactMap { self.entries[$0] }.max { score($0) < score($1) }?.key
        })
        // Multiple terms may refer to the same snapshot. Conflicting snapshots
        // leave the live state in place.
        guard keys.count == 1, let chosen = keys.first else { return nil }
        return self.touch(chosen)
    }

    func select(reading raw: String, context: KanaKanjiConverter.ZenzaiCheckpointContext,
                scopes: GooseDocumentScopes) -> Entry? {
        let reading = Self.normalizedReading(raw)
        let exactMatches = self.readings[reading] ?? []
        var candidates = exactMatches
        candidates.formUnion(self.prefixes[reading] ?? [])
        for prefix in Self.indexPrefixes(reading) {
            candidates.formUnion(self.readings[prefix] ?? [])
        }
        guard !candidates.isEmpty else { return nil }
        let bigrams = Self.bigrams(context)
        let scope = context.inferDocumentScope && context.documentID == nil
            ? scopes.lookup(left: context.left, right: context.right) : nil
        func belongsToCurrentDocument(_ key: Key, _ entry: Entry) -> Bool {
            if let documentID = context.documentID { return documentID == key.documentID }
            return scope != nil && scope == entry.scope
        }
        let scopedSpellings = Set(exactMatches.compactMap { key -> String? in
            guard let entry = self.entries[key], belongsToCurrentDocument(key, entry) else { return nil }
            return key.surface
        })
        var best: (key: Key, score: (Int, Int, Double, Int, Int, UInt64))?
        for key in candidates {
            guard let entry = self.entries[key] else { continue }
            let sameDocument = belongsToCurrentDocument(key, entry)
            let exact = key.reading == reading
            let overlap = entry.bigrams.intersection(bigrams).count
            let similarity = Double(overlap) / Double(max(1, min(entry.bigrams.count, bigrams.count)))
            let allowed = if exact {
                (sameDocument && (scopedSpellings.count < 2 || (overlap >= 2 && similarity >= 0.10)))
                    || (overlap >= 3 && similarity >= 0.22)
            } else {
                (sameDocument && overlap >= 2 && similarity >= 0.16) || (overlap >= 5 && similarity >= 0.35)
            }
            guard allowed else { continue }
            let score = (sameDocument ? 1 : 0, exact ? 1 : 0, similarity, overlap, entry.position, entry.id)
            if best.map({ score > $0.score }) ?? true {
                best = (key, score)
            }
        }
        return best.flatMap { self.touch($0.key) }
    }

    private func touch(_ key: Key) -> Entry? {
        guard var selected = self.entries[key] else { return nil }
        if selected.lastAccess != self.clock, let serial = self.nextSerial() {
            selected.lastAccess = serial
            self.entries[key] = selected
            self.indexChanged = true
        }
        return selected
    }
}
