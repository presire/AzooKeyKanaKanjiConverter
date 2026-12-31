#if Zenzai || ZenzaiCPU
// [Hazkey Community Patch]
// Zenzai/ZenzaiCPUが有効でない場合、llama-mock.swiftの実装が利用される
import llama
#endif
#if canImport(Darwin)
import Darwin
#endif

import Algorithms
import Foundation
import Synchronization
import SwiftUtils

// [Hazkey Community Patch]
// ZenzInferencePerfが数える推論の内訳
/// llama.cppのllama_hz_perfを積算するSwiftの値型 (Cの型を含まない)
///
/// - Note: [Hazkey Community Patch]
public struct ZenzLlamaPerf: Sendable, Equatable {
    /// llama_hz_phaseの段階の数
    public static let phaseCount = 11
    /// 計時した公開API呼び出しの数
    public var apiCalls = 0
    /// 計時した公開APIの入口から出口までの合計時間 (ナノ秒)
    public var apiNanoseconds: UInt64 = 0
    /// 公開APIの合計時間の内、計測済みホスト待機の合計 (ナノ秒)
    public var waitNanoseconds: UInt64 = 0
    /// 段階ごとの壁時計時間 (要素数は0または段階の数、llama_hz_phaseの順)
    ///
    /// 計測を積算する時に段階の数へ広げる
    public var phaseNanoseconds: [UInt64] = []
    /// 段階ごとの待機 (要素数は0または段階の数)
    ///
    /// 計測を積算する時に段階の数へ広げる
    public var phaseWaitNanoseconds: [UInt64] = []
    /// COMPUTE段階の内数: CPUバックエンドで演算した分割区間の時間 (ナノ秒)
    public var cpuSplitNanoseconds: UInt64 = 0
    /// 参考値: Vulkan計算キューのコマンドバッファ別区間の和 (層の和に入れない)
    public var gpuSpanNanoseconds: UInt64 = 0
    /// バッチの数
    public var ubatchCount = 0
    /// グラフを構築した回数
    public var graphBuildCount = 0
    /// グラフを再利用した回数
    public var graphReuseCount = 0
    /// 分割区間の数
    public var splitCount = 0
    /// CPUで演算した分割区間の数
    public var cpuSplitCount = 0
    /// GPU区間を計測した回数
    public var gpuSpansMeasured = 0
    /// GPU区間が欠測した回数
    public var gpuSpansMissing = 0

    public init() {}

    /// 別の値を積算する
    ///
    /// - Parameter other: 積算する値
    public mutating func add(_ other: ZenzLlamaPerf) {
        self.apiCalls += other.apiCalls
        self.apiNanoseconds &+= other.apiNanoseconds
        self.waitNanoseconds &+= other.waitNanoseconds
        if !other.phaseNanoseconds.isEmpty {
            let count = max(ZenzLlamaPerf.phaseCount, other.phaseNanoseconds.count)
            if self.phaseNanoseconds.count < count {
                self.phaseNanoseconds.append(contentsOf: repeatElement(0, count: count - self.phaseNanoseconds.count))
            }
            for index in other.phaseNanoseconds.indices where index < self.phaseNanoseconds.count {
                self.phaseNanoseconds[index] &+= other.phaseNanoseconds[index]
            }
        }
        if !other.phaseWaitNanoseconds.isEmpty {
            let count = max(ZenzLlamaPerf.phaseCount, other.phaseWaitNanoseconds.count)
            if self.phaseWaitNanoseconds.count < count {
                self.phaseWaitNanoseconds.append(contentsOf: repeatElement(0, count: count - self.phaseWaitNanoseconds.count))
            }
            for index in other.phaseWaitNanoseconds.indices where index < self.phaseWaitNanoseconds.count {
                self.phaseWaitNanoseconds[index] &+= other.phaseWaitNanoseconds[index]
            }
        }
        self.cpuSplitNanoseconds &+= other.cpuSplitNanoseconds
        self.gpuSpanNanoseconds &+= other.gpuSpanNanoseconds
        self.ubatchCount += other.ubatchCount
        self.graphBuildCount += other.graphBuildCount
        self.graphReuseCount += other.graphReuseCount
        self.splitCount += other.splitCount
        self.cpuSplitCount += other.cpuSplitCount
        self.gpuSpansMeasured += other.gpuSpansMeasured
        self.gpuSpansMissing += other.gpuSpansMissing
    }
}

/// 1要求分の値をZenzInferencePerf.consumeCounters()で取り出す
public struct ZenzInferencePerfCounters: Sendable, Equatable {
    /// llama_decodeの実行回数
    public var inferenceCount = 0
    /// モデルに読ませたトークン数 (KVキャッシュを再利用できなかった部分)
    public var fedTokenCount = 0
    /// KVキャッシュを再利用できたトークン数
    public var reusedTokenCount = 0
    /// 候補評価の回数 (評価結果キャッシュのヒットも含む、推論上限を減らす単位)
    public var evaluationCount = 0
    /// 評価結果が.continueで下書きからやり直した回数
    public var redraftCount = 0
    /// 評価結果が.retryで同じ下書きの別候補を評価し直した回数
    public var retryCount = 0
    /// 下書き (kana2lattice) を作成した回数 (下書きキャッシュのヒットは含まない)
    public var draftCount = 0
    /// 候補一覧用の評価の代替制約から下書きを作成した回数 (下書きの作成回数とは別に数える)
    public var alternativeDraftCount = 0
    /// 下書きの作成時間の合計 (代替制約の下書きを含む)
    public var draftNanoseconds: UInt64 = 0
    /// 語彙の走査 (最大値・上位候補の探索) にかかった時間の合計
    public var vocabScanNanoseconds: UInt64 = 0
    public var evaluationCacheHitCount = 0
    public var evaluationCacheMissCount = 0
    public var resolvedConversionCacheHitCount = 0
    public var resolvedConversionCacheMissCount = 0
    public var draftConversionCacheHitCount = 0
    public var draftConversionCacheMissCount = 0
    public var promptTokenCacheHitCount = 0
    public var promptTokenCacheMissCount = 0
    /// 候補一覧用の評価の推論回数
    public var richInferenceCount = 0
    /// 候補一覧用の評価でモデルに読ませたトークン数
    public var richFedTokenCount = 0
    /// 候補一覧用の評価で、前回の評価のロジットを再利用したため読ませずに済んだトークン数
    public var richReusedTokenCount = 0
    /// 候補一覧用の評価のうち、全ての位置で前回の評価のロジットを再利用し、モデルを実行しなかった回数
    public var richFullyReusedCount = 0
    /// 候補一覧用の評価の推論時間の合計
    public var richInferenceNanoseconds: UInt64 = 0
    /// 読みの状態を先読みした回数
    public var readingStatePreparedCount = 0
    /// 先読みした読みの状態を使用した推論の回数
    public var readingStateHitCount = 0
    /// llama_hz_perf_consumeがtrueを返した回の値の積算
    public var llamaPerf = ZenzLlamaPerf()
    /// 計測有効時にllama_hz_perf_set_enabledかllama_hz_perf_consumeがfalseを返した回数
    public var llamaPerfUnavailableCount = 0
    /// llama.cppの計時値を利用できるかどうか
    public var llamaPerfAvailable: Bool { self.llamaPerfUnavailableCount == 0 }
    /// llama_hz_perf_consumeがtrueでapi_calls > 0かつwait_measured == 0だった回数
    public var llamaWaitUnmeasuredCount = 0
    /// 待機の計時値が欠測していないかどうか
    public var llamaWaitMeasured: Bool { self.llamaWaitUnmeasuredCount == 0 }
    /// AKKCから呼ぶllama_memory_seq_*の前後の時間 (ナノ秒)
    public var llamaMemoryOpNanoseconds: UInt64 = 0
    /// requestCandidates内のupdateIfRequiredの時間 (深さ1のみ、ナノ秒)
    public var dicdataUpdateNanoseconds: UInt64 = 0
    /// convertToLatticeのZenzai以外の4分岐の時間 (深さ1のみ、ナノ秒)
    public var latticeNanoseconds: UInt64 = 0
    /// convertToLatticeの新規計算の分岐の回数 (深さ1のみ)
    public var latticeAllCount = 0
    /// convertToLatticeの変化なし分岐の回数 (深さ1のみ)
    public var latticeNoChangeCount = 0
    /// convertToLatticeの文節確定後の分岐の回数 (深さ1のみ)
    public var latticeAfterCompleteCount = 0
    /// convertToLatticeの末尾の差分を反映する分岐の回数 (深さ1のみ)
    public var latticeChangedCount = 0
    /// convertToLatticeのZenzai分岐に入った回数 (深さを限定しない)
    ///
    /// L3の4つの分岐の回数は深さ1のみを数えるため、深さの条件が異なる
    ///
    /// 5つの合計を最外の要求の数として扱わない
    public var zenzaiLatticeCount = 0
    /// processResultの時間からニューラル予測の時間を除いた値 (深さ1のみ、ナノ秒)
    public var processResultNanoseconds: UInt64 = 0
    /// getPredictionCandidate内のニューラル予測の時間 (中の別セッションの変換要求を含む、ナノ秒)
    public var neuralPredictionNanoseconds: UInt64 = 0
    /// getModelの時間 (呼び出し元に関わらず、ナノ秒)
    public var modelLoadNanoseconds: UInt64 = 0
    /// getModelのキャッシュヒットの回数
    public var modelCacheHitCount = 0
    /// getModelの読込の回数
    public var modelLoadCount = 0
    /// getModelの読込失敗の回数
    public var modelLoadFailureCount = 0
    /// llama_tokenizeのC呼び出しのみの時間 (ナノ秒)
    public var tokenizeNanoseconds: UInt64 = 0
    /// バッファ不足等でのllama_tokenizeの再呼び出しの回数
    public var tokenizeRetryCount = 0
    /// RichLogitsRowStore.beginInferenceとassembleの時間 (ナノ秒)
    public var richAssembleNanoseconds: UInt64 = 0
    /// 訂正履歴の選択・追記・再生・書き出しの時間 (ナノ秒)
    public var checkpointNanoseconds: UInt64 = 0
    /// 訂正履歴の選択・追記・再生・書き出しの回数
    public var checkpointCount = 0
    /// matchingNagamochiTermsの時間 (ナノ秒)
    public var nagamochiTermsNanoseconds: UInt64 = 0
    /// deadlineExpired()がtrueを返した回数 (計測有効時)
    public var deadlineExpiredCount = 0
    /// all_zenzaiに渡した読みの文字数の最大値
    public var readingLength = 0
    /// all_zenzai全体の時間 (ナノ秒)
    public var zenzaiSearchNanoseconds: UInt64 = 0
    /// 前回の結果から制約を作成する時間 (ナノ秒)
    public var constraintNanoseconds: UInt64 = 0
    /// 下書きの前にラティスを用意する時間 (ナノ秒)
    public var latticePrepareNanoseconds: UInt64 = 0
    /// 下書きの経路から候補を組み立てる時間 (ナノ秒)
    public var candidateBuildNanoseconds: UInt64 = 0
    /// candidateEvaluate全体の時間 (推論を含む、ナノ秒)
    public var evaluationNanoseconds: UInt64 = 0
    /// モデルの制約を満たす候補を作成できずに探索を打ち切った回数
    public var constraintGiveUpCount = 0

    public init() {}
}

/// Zenzai推論の計測値を集めるプロセス共通の入れ物
///
/// 推論時間と推論期限の監視のみを持ち、推論自体は行わない
///
/// - Note: [Hazkey Community Patch]
public final class ZenzInferencePerf: @unchecked Sendable {
    /// 共有インスタンス
    public static let shared = ZenzInferencePerf()

    /// 計測値の更新を直列化するロック
    private let lock = NSLock()
    /// 積算した推論時間 (ナノ秒)
    private var elapsedNanoseconds: UInt64 = 0
    /// 計測が有効かどうか (HAZKEY_PERF_EVIDENCE設定時にtrue)
    public let enabled: Bool

    /// 推論期限 (ナノ秒、HAZKEY_ZENZAI_DEADLINE_MS設定時のみ有効)
    ///
    /// 推論時間の積算と同じ単調時計を使用する
    ///
    /// - Note: 期限の監視はHAZKEY_PERF_EVIDENCE設定とは独立に動作する
    public let deadlineNanoseconds: UInt64?
    /// 現在の監視区間の開始時刻 (未開始時はnil)
    private var deadlineWindowStart: UInt64?

    /// 環境変数から計測有効化と推論期限を読み込んで初期化する
    private init() {
        let perfEvidence = ProcessInfo.processInfo.environment["HAZKEY_PERF_EVIDENCE"]
        self.enabled = perfEvidence?.isEmpty == false
        self.deadlineNanoseconds = Self.parseDeadlineMilliseconds(
            ProcessInfo.processInfo.environment["HAZKEY_ZENZAI_DEADLINE_MS"]
        )
    }

    /// 環境変数の文字列から推論期限をナノ秒に変換する
    ///
    /// 1から2000の整数のみを受け付け、それ以外は期限無効としてnilを返す
    ///
    /// - Parameter raw: 環境変数の文字列
    /// - Returns: 推論期限 (ナノ秒、無効時はnil)
    private static func parseDeadlineMilliseconds(_ raw: String?) -> UInt64? {
        // 未設定、0、範囲外、非数値は全て期限無効として扱い、トラップしない
        guard let raw, let value = Int(raw), value >= 1, value <= 2_000 else {
            return nil
        }
        return UInt64(value) * 1_000_000
    }

    /// 推論時間を積算する
    ///
    /// - Parameter nanoseconds: 加算する推論時間 (ナノ秒)
    func record(_ nanoseconds: UInt64) {
        guard enabled else { return }
        lock.lock()
        elapsedNanoseconds &+= nanoseconds
        lock.unlock()
    }

    /// 積算した推論時間を取り出して0に戻す
    ///
    /// - Returns: 取り出した推論時間 (ナノ秒、無効時は0)
    public func consumeElapsedNanoseconds() -> UInt64 {
        guard enabled else { return 0 }
        lock.lock()
        defer { lock.unlock() }
        let elapsed = elapsedNanoseconds
        elapsedNanoseconds = 0
        return elapsed
    }

    // [Hazkey Community Patch]
    // 推論の内訳を数える計測 (HAZKEY_PERF_EVIDENCE設定時のみ)
    // 推論時間の積算と同じく、呼び出し側が1要求ごとにconsumeCounters()で取り出す
    private var counters = ZenzInferencePerfCounters()

    /// 計測が有効な場合のみ単調時計の値を返す
    ///
    /// 無効時は0を返し、時計を読まない
    func now() -> UInt64 {
        enabled ? DispatchTime.now().uptimeNanoseconds : 0
    }

    /// now()で得た開始時刻からの経過時間 (無効時と開始時刻0では0)
    func elapsed(since start: UInt64) -> UInt64 {
        start == 0 ? 0 : DispatchTime.now().uptimeNanoseconds &- start
    }

    func count(_ update: (inout ZenzInferencePerfCounters) -> Void) {
        guard enabled else { return }
        lock.lock()
        update(&counters)
        lock.unlock()
    }

    public func consumeCounters() -> ZenzInferencePerfCounters {
        guard enabled else { return ZenzInferencePerfCounters() }
        lock.lock()
        defer { lock.unlock() }
        let result = counters
        counters = ZenzInferencePerfCounters()
        return result
    }

    // [Hazkey Community Patch]
    // 候補一覧用の評価でロジット行を再利用したトークン数の累計
    // HAZKEY_PERF_EVIDENCEの設定に関わらず、再利用が起きた場合のみ数える (テストで再利用の発生を確かめるため)
    private var richLogitsReusedTokenTotal = 0

    func addRichLogitsReusedTokens(_ count: Int) {
        lock.lock()
        richLogitsReusedTokenTotal += count
        lock.unlock()
    }

    /// プロセスの開始から、候補一覧用の評価でロジット行を再利用したトークン数の累計
    public func richLogitsReusedTokenCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return richLogitsReusedTokenTotal
    }

    /// 期限監視の区間を開始する
    ///
    /// HAZKEY_ZENZAI_DEADLINE_MS未設定時は何もしない
    ///
    /// Zenzai推論を行う独立した入口 (all_zenzai、ZenzPureGreedyDecoder.decode、ZenzInputTextGenerator.generate) の先頭で呼ぶ
    public func beginDeadlineWindow() {
        guard deadlineNanoseconds != nil else { return }
        lock.lock()
        deadlineWindowStart = DispatchTime.now().uptimeNanoseconds
        lock.unlock()
    }

    /// 現在の監視区間が期限切れかどうかを返す
    ///
    /// 期限未設定または区間未開始の場合は常にfalseを返し、既存の動作を変えない
    ///
    /// - Returns: 期限切れならtrue
    public func deadlineExpired() -> Bool {
        guard let deadlineNanoseconds else { return false }
        lock.lock()
        let start = deadlineWindowStart
        lock.unlock()
        guard let start else { return false }
        let expired = DispatchTime.now().uptimeNanoseconds &- start >= deadlineNanoseconds
        if expired, ZenzInferencePerf.shared.enabled {
            // [Hazkey Community Patch]
            // 期限切れで打ち切った回数を数える
            ZenzInferencePerf.shared.count { $0.deadlineExpiredCount += 1 }
        }
        return expired
    }
}

/// GGMLバックエンドデバイスの構成 (ConvertRequestOptions側の定義への別名)
///
/// - Note: 7ka-hiira/AzooKeyKanaKanjiConverterのcommit 8b4befcから移植
///
/// - Note: [Hazkey Community Patch]
public typealias ZenzaiDeviceConfig = ConvertRequestOptions.ZenzaiMode.DeviceConfig

/// GGMLバックエンドデバイスの情報
///
/// - Note: 7ka-hiira/AzooKeyKanaKanjiConverterのcommit 8b4befcから移植
public struct GGMLBackendDevice: Sendable {
    /// デバイス名
    public let name: String
    /// デバイスの説明
    public let description: String
    /// デバイスの種別
    public let type: DeviceType

    /// デバイスの種別
    ///
    /// - Note: igpuはホストメモリを使用する内蔵GPUというGGML独自の区分であり、専用メモリのgpuとは区別されるがモデル層のオフロード先として同等に扱える
    public enum DeviceType: Sendable {
        /// CPU
        case cpu
        /// 専用メモリを持つGPU
        case gpu
        /// ホストメモリを使用する内蔵GPU (38ef2faによる独自拡張)
        case igpu
        /// その他の加速器
        case accel
        /// 不明な種別
        case unknown
    }

    /// 値をそのまま保持する初期化子であり、Zenzaiのどのトレイトでも使用できる
    ///
    /// 実llama.cppに触れずに仮想デバイスでresolveDeviceConfigをテストするために用意する
    ///
    /// - Parameters:
    ///   - name: デバイス名
    ///   - description: デバイスの説明
    ///   - type: デバイスの種別
    public init(name: String, description: String, type: DeviceType) {
        self.name = name
        self.description = description
        self.type = type
    }

    /// 実GGMLデバイスから情報を取り出す (本番用であり、enumerateGGMLBackendDevicesからのみ呼ばれる)
    ///
    /// - Parameter device: 実GGMLバックエンドデバイス
    #if Zenzai
    init(device: ggml_backend_dev_t) {
        if let namePtr = ggml_backend_dev_name(device) {
            self.name = String(cString: namePtr)
        } else {
            self.name = "Unknown"
        }

        if let descPtr = ggml_backend_dev_description(device) {
            self.description = String(cString: descPtr)
        } else {
            self.description = "Unknown"
        }

        switch ggml_backend_dev_type(device) {
        case GGML_BACKEND_DEVICE_TYPE_CPU:
            self.type = .cpu
        case GGML_BACKEND_DEVICE_TYPE_GPU:
            self.type = .gpu
        case GGML_BACKEND_DEVICE_TYPE_IGPU:
            self.type = .igpu
        case GGML_BACKEND_DEVICE_TYPE_ACCEL:
            self.type = .accel
        default:
            self.type = .unknown
        }
    }
    #endif
}

/// 利用可能なGGMLバックエンドデバイスを列挙する
///
/// 使用する前にloadGGMLBackendsを1回呼んでおく
///
/// - Returns: 見つかったデバイスの一覧 (トレイトなしのビルドでは空)
/// - Note: 7ka-hiira/AzooKeyKanaKanjiConverterのcommit 8b4befcから移植
public func enumerateGGMLBackendDevices() -> [GGMLBackendDevice] {
    #if Zenzai
    let deviceCount = ggml_backend_dev_count()
    var devices: [GGMLBackendDevice] = []
    for i in 0..<deviceCount {
        if let device = ggml_backend_dev_get(i) {
            devices.append(GGMLBackendDevice(device: device))
        }
    }
    return devices
    #else
    return []
    #endif
}

/// 利用可能なGGMLバックエンドを全て読み込む
///
/// - Parameter path: バックエンドを探すディレクトリ (nilの場合は既定の探索を使用する)
/// - Note: 7ka-hiira/AzooKeyKanaKanjiConverterのcommit 8b4befcから移植
public func loadGGMLBackends(from path: String? = nil) {
    #if Zenzai
    if let path {
        ggml_backend_load_all_from_path(path)
    } else {
        ggml_backend_load_all()
    }
    #endif
}

/// CPU推論の一括行列積 (tiled) を有効または無効にする
///
/// 既定は無効
///
/// CPUのグラフ計算が走っていない間のみ呼ぶ (計算中の切り替えは未定義)
///
/// - Parameter enabled: 有効にする場合はtrue
/// - Returns: 切り替えた場合はtrue (CPUバックエンドが無い、またはトレイトなしのビルドではfalse)
/// - Note: [Hazkey Community Patch]
@discardableResult
public func setGGMLCPUTiledMatmul(_ enabled: Bool) -> Bool {
    #if Zenzai
    return llama_cpu_set_tiled_matmul(enabled)
    #else
    return false
    #endif
}

/// GPU (Vulkan) のスリープを防ぐため一定間隔でアクセスする
///
/// 対象は1台のみで、別のデバイスを指定すると前の指定を解除する
///
/// 環境変数GGML_VK_KEEPALIVEが正の値の場合は、そちらを優先して何も変えない
///
/// - Parameters:
///   - device: 対象のデバイス名 (例: Vulkan1)、空文字列の場合は無効にする
///   - seconds: アクセスする間隔 (秒)、0の場合は無効にする
/// - Returns: 設定した場合はtrue (Vulkanバックエンドが無い、環境変数が優先された、負の秒数、トレイトなしのビルドではfalse)
/// - Note: [Hazkey Community Patch]
@discardableResult
public func setGGMLVulkanKeepalive(device: String, seconds: Int32) -> Bool {
    #if Zenzai
    return llama_vulkan_set_keepalive(device, seconds)
    #else
    return false
    #endif
}

/// 列挙済みのデバイス一覧からZenzaiDeviceConfigを決める純粋な選択処理
///
/// createDeviceConfigから切り出したテスト容易な関数であり、実llama.cppに触れない
///
/// テストは仮想のGGMLBackendDevice (igpuを含む) を直接渡して種別判定を検証する
///
/// - Parameters:
///   - deviceName: 使用するデバイス名 (nilの場合はCPUデバイスを選ぶ)
///   - gpuLayers: GPUへオフロードする層数
///   - devices: 列挙済みのデバイス一覧
/// - Returns: 決定したデバイス構成
///
/// - Note: [Hazkey Community Patch]
func resolveDeviceConfig(
    deviceName: String?,
    gpuLayers: Int32,
    devices: [GGMLBackendDevice]
) -> ZenzaiDeviceConfig {
    if let targetName = deviceName,
       let device = devices.first(where: { $0.name == targetName }) {
        switch device.type {
        case .gpu, .igpu:
            return ZenzaiDeviceConfig(deviceName: targetName, gpuLayers: gpuLayers)
        case .cpu, .accel, .unknown:
            return ZenzaiDeviceConfig(deviceName: targetName, gpuLayers: 0)
        }
    }

    if let cpuDevice = devices.first(where: { $0.type == .cpu }) {
        return ZenzaiDeviceConfig(deviceName: cpuDevice.name, gpuLayers: 0)
    }

    return ZenzaiDeviceConfig(deviceName: nil, gpuLayers: 0)
}

/// 利用可能なバックエンドデバイスを調べてデバイス構成を作成する
///
/// 内部ではenumerateGGMLBackendDevicesの結果をresolveDeviceConfigに渡す
///
/// - Parameters:
///   - deviceName: 使用するデバイス名 (nilの場合は自動選択)
///   - gpuLayers: GPUへオフロードする層数
/// - Returns: 決定したデバイス構成
/// - Note: 7ka-hiira/AzooKeyKanaKanjiConverterのcommit 8b4befcから移植
public func createDeviceConfig(
    deviceName: String? = nil,
    gpuLayers: Int32 = 99
) -> ZenzaiDeviceConfig {
    resolveDeviceConfig(deviceName: deviceName, gpuLayers: gpuLayers, devices: enumerateGGMLBackendDevices())
}

enum ZenzError: LocalizedError {
    case couldNotLoadBackend(path: String)
    case couldNotLoadModel(path: String)
    case couldNotLoadContext
    // [Hazkey Community Patch]
    case couldNotLoadVocab

    var errorDescription: String? {
        switch self {
        case .couldNotLoadBackend(let path): return "could not load Nagamochi backend at \(path)"
        case .couldNotLoadContext: return "failed to load context"
        case .couldNotLoadModel(path: let path): return "could not load model weight at \(path)"
        case .couldNotLoadVocab: return "failed to load vocab"
        }
    }
}

/// llama.cppのバックエンドはプロセス単位で一度のみ初期化する
///
/// llama_backend_free()は現在MPI用の後始末でのみ使用されるため、モデルや
/// コンテキストより先に解放される可能性があるプロセス終了時の明示解放は行わない
///
/// - Note: [Hazkey Community Patch]
private enum ZenzBackend {
    private static let initialized: Void = {
        // ベンダーの異なるVulkan ICDが共存するマルチGPUのLinux環境でのSIGILLクラッシュを抑える
        // 参照: https://github.com/7ka-Hiira/hazkey/issues/29
        // VulkanローダーがVkInstanceを作成すると全ICDを初期化し、ベンダー混在状態がSwiftランタイムの事前条件失敗
        // (ud2によるSIGILL) を起こすため、ggml_backend_load_all実行より前に単一ベンダーのICDへ制限する
        // この失敗はSwiftのdo/catchでは捕捉できない
        Self.pinVulkanICDIfNeeded()

        // [Hazkey Community Patch]
        // KVキャッシュを共有するコンテキスト (ctx_params) でも、注意機構の計算経路を共有しない場合と同じにする
        // 既定の経路では、一部のGPUで丸めの差により変換結果が変わる
        setenv("LLAMA_KV_ROWS_DISABLE", "1", 1)

        llama_backend_init()
    }()

    static func initializeIfNeeded() {
        _ = self.initialized
    }

    /// 標準の探索場所からVulkan ICDを検出し、複数ベンダー共存時は最初のベンダーのICD群へローダーを制限する
    ///
    /// 制限はVK_DRIVER_FILESとVK_ICD_FILENAMESの書き出しで行う
    ///
    /// 複数GPU環境 (NVIDIAのdGPUとAMDやIntelのiGPUの共存等) で両方のICDが入っているとZenzaiやVulkanの初期化中にSIGILLで落ちる問題
    /// (https://github.com/7ka-Hiira/hazkey/issues/29) への回避策
    ///
    /// 利用者が指定したVK_DRIVER_FILESやVK_ICD_FILENAMES (シェルやsystemdのユニットや設定ファイルによる指定) は常に尊重し上書きしない
    ///
    /// - Note: ICDが2件以上ある場合のみ介入し、1件の環境は問題の影響を受けないため触れない
    ///
    /// - Note: 選んだベンダーのICDは全て残す
    ///
    /// 同一ベンダーのICD同士は安全に共存でき、1ファイルへ絞ると搭載GPUに対応しないドライバーを選ぶ恐れがある
    /// (intel_hasvk_icd.x86_64.jsonがintel_icd.x86_64.jsonより先に整列され、HASVKはGen7とGen8のみに対応するためANV対応のiGPUが見えなくなる)
    ///
    /// - Important: あらゆるGGMLバックエンドやVulkan APIの呼び出しより前に呼ぶこと
    private static func pinVulkanICDIfNeeded() {
        let env = ProcessInfo.processInfo.environment
        if env["VK_DRIVER_FILES"] != nil { return }
        if env["VK_ICD_FILENAMES"] != nil { return }

        var icdSearchPaths = [
            "/usr/share/vulkan/icd.d",
            "/usr/local/share/vulkan/icd.d",
            "/etc/vulkan/icd.d",
        ]
        // XDG_DATA_DIRS設定時はその配下も探索する (ArchやFedoraやDebianでの典型的な配置に対応する)
        if let xdg = env["XDG_DATA_DIRS"] {
            for entry in xdg.split(separator: ":") {
                icdSearchPaths.append("\(entry)/vulkan/icd.d")
            }
        }

        let fm = FileManager.default
        var foundICDs: [String] = []
        for searchPath in icdSearchPaths {
            guard let candidates = try? fm.contentsOfDirectory(atPath: searchPath) else { continue }
            // ディレクトリの順序はファイルシステムにより安定しないため整列し、選ぶベンダー群を確定的にする
            for candidate in candidates.filter({ $0.hasSuffix(".json") }).sorted() {
                foundICDs.append("\(searchPath)/\(candidate)")
            }
        }

        // ICDが複数ある場合のみ介入し、1件の環境は問題の影響を受けないため何もしない
        guard foundICDs.count > 1 else { return }

        let firstVendor = VulkanICDVendor(filename: URL(fileURLWithPath: foundICDs[0]).lastPathComponent)
        let pinned = foundICDs
            .filter { VulkanICDVendor(filename: URL(fileURLWithPath: $0).lastPathComponent) == firstVendor }
            .joined(separator: ":")
        debug("[Vulkan ICD] Multi-ICD environment detected: \(foundICDs). Pinning to \(pinned) to avoid SIGILL (Issue #29).")
        setenv("VK_DRIVER_FILES", pinned, 1)
        setenv("VK_ICD_FILENAMES", pinned, 1)
    }

    /// ICDファイル名をベンダー別にまとめる区分
    ///
    /// 同一ベンダーのマニフェストのみを一緒に残すための判定に使用する
    ///
    /// 不明な名前は自分自身にのみ一致し、未知ドライバーでは従来の1ファイル指定の振る舞いを保つ
    private enum VulkanICDVendor: Equatable {
        /// Intel
        case intel
        /// NVIDIA
        case nvidia
        /// AMD
        case amd
        /// lavapipe (ソフトウェア実装)
        case lavapipe
        /// 未知の名前 (ファイル名ごと区別する)
        case other(String)

        /// ファイル名からベンダー区分を作成する
        ///
        /// - Parameter filename: ICDマニフェストのファイル名
        init(filename: String) {
            if filename.hasPrefix("intel") {
                self = .intel
            } else if filename.contains("nvidia") {
                self = .nvidia
            } else if filename.contains("radeon") || filename.contains("amd") {
                self = .amd
            } else if filename.contains("lvp") {
                self = .lavapipe
            } else {
                self = .other(filename)
            }
        }
    }
}

private final class ZenzTokenArrayBox {
    init(_ tokens: [llama_token]) {
        self.tokens = tokens
    }

    let tokens: [llama_token]
}

struct ZenzResolvedConversionCacheKey: Equatable, Hashable {
    var input: [ComposingText.InputElement]
    var convertTarget: String
    var convertTargetCursorPosition: Int?
    var keyboardLanguage: KeyboardLanguage
    var versionDependentConfig: ConvertRequestOptions.ZenzaiVersionDependentMode
    var prefixConstraint: Kana2Kanji.PrefixConstraint
    var inferenceLimit: Int
    /// 評価に使用した全文の読み
    ///
    /// カーソルより前の読みが同じでも右側の読みが違う入力では変換結果を共有しないため、キーに含める
    ///
    /// - Note: [Hazkey Community Patch]
    var evaluationConvertTarget: String
    // [Hazkey Community Patch]
    // 訂正履歴の土台が異なる結果を共有しない
    var checkpointID: ZenzEvaluationHistoryKey = .none
}

struct ZenzDraftConversionCacheKey: Equatable, Hashable {
    var input: [ComposingText.InputElement]
    var convertTarget: String
    var convertTargetCursorPosition: Int?
    var keyboardLanguage: KeyboardLanguage
    var versionDependentConfig: ConvertRequestOptions.ZenzaiVersionDependentMode
    var prefixConstraint: Kana2Kanji.PrefixConstraint
}

struct ZenzDraftConversion {
    var resultPrevs: [RegisteredNode]
    var resultLatticeHead: ZenzResolvedLatticeHead
}

struct ZenzResolvedConversion {
    var resultPrevs: [RegisteredNode]
    var resultLatticeHead: ZenzResolvedLatticeHead
    var prefixConstraint: Kana2Kanji.PrefixConstraint
    var satisfyingCandidate: Candidate
}

struct ZenzResolvedLatticeNode: Hashable {
    var data: DicdataElement
    var range: Lattice.LatticeRange
}

final class ZenzResolvedLatticeHead: @unchecked Sendable {
    init(nodes: [ZenzResolvedLatticeNode]) {
        self.nodes = nodes
        self.fingerprint = nodes.hashValue
    }

    let nodes: [ZenzResolvedLatticeNode]
    let fingerprint: Int
}

private final class ZenzResolvedConversionCache: @unchecked Sendable {
    private struct Entry {
        var value: ZenzResolvedConversion
        var accessIndex: UInt64
    }

    init(capacity: Int) {
        self.capacity = capacity
    }

    func value(for key: ZenzResolvedConversionCacheKey) -> ZenzResolvedConversion? {
        self.lock.withLock {
            guard var entry = self.entries[key] else {
                return nil
            }
            self.accessIndex &+= 1
            entry.accessIndex = self.accessIndex
            self.entries[key] = entry
            return entry.value
        }
    }

    func insert(_ value: ZenzResolvedConversion, for key: ZenzResolvedConversionCacheKey) {
        var value = value
        self.lock.withLock {
            // 逐次入力では最大辞書長を超えた後の先頭候補が同一になる。
            // 不変配列を既存entryと共有し、prefixごとの重複保持を避ける。
            if let sharedHead = self.entries.values.lazy.map({
                $0.value.resultLatticeHead
            }).first(where: {
                $0.fingerprint == value.resultLatticeHead.fingerprint
                    && $0.nodes == value.resultLatticeHead.nodes
            }) {
                value.resultLatticeHead = sharedHead
            }
            self.accessIndex &+= 1
            self.entries[key] = Entry(value: value, accessIndex: self.accessIndex)
            if self.entries.count > self.capacity,
               let oldestKey = self.entries.min(by: {
                   $0.value.accessIndex < $1.value.accessIndex
               })?.key {
                self.entries.removeValue(forKey: oldestKey)
            }
        }
    }

    private let capacity: Int
    private var entries: [ZenzResolvedConversionCacheKey: Entry] = [:]
    private var accessIndex: UInt64 = 0
    private let lock = NSLock()
}

/// 同じ辞書状態・入力・制約から得た不変のdraft経路を共有するLRU cache。
/// 可変な探索状態を含むlattice本体は保持しない。
final class ZenzDraftConversionCache: @unchecked Sendable {
    private struct Entry {
        var value: ZenzDraftConversion
        var accessIndex: UInt64
    }

    init(capacity: Int) {
        self.capacity = capacity
    }

    func value(for key: ZenzDraftConversionCacheKey) -> ZenzDraftConversion? {
        self.lock.withLock {
            guard var entry = self.entries[key] else { return nil }
            self.accessIndex &+= 1
            entry.accessIndex = self.accessIndex
            self.entries[key] = entry
            return entry.value
        }
    }

    func insert(_ value: ZenzDraftConversion, for key: ZenzDraftConversionCacheKey) {
        var value = value
        self.lock.withLock {
            if let sharedHead = self.entries.values.lazy.map({
                $0.value.resultLatticeHead
            }).first(where: {
                $0.fingerprint == value.resultLatticeHead.fingerprint
                    && $0.nodes == value.resultLatticeHead.nodes
            }) {
                value.resultLatticeHead = sharedHead
            }
            self.accessIndex &+= 1
            self.entries[key] = Entry(value: value, accessIndex: self.accessIndex)
            if self.entries.count > self.capacity,
               let oldestKey = self.entries.min(by: {
                   $0.value.accessIndex < $1.value.accessIndex
               })?.key {
                self.entries.removeValue(forKey: oldestKey)
            }
        }
    }

    private let capacity: Int
    private var entries: [ZenzDraftConversionCacheKey: Entry] = [:]
    private var accessIndex: UInt64 = 0
    private let lock = NSLock()
}

/// 1つの`KanaKanjiConverter`内で再利用するZenzaiのメモ化キャッシュ。
///
/// モデルやnative contextとは所有者を分け、別Converter間では共有しない。一方、
/// `stopComposition()`は入力中の状態だけを終了するAPIなので、このキャッシュは
/// compositionを跨いで保持する。
final class ZenzaiMemoizationCache: @unchecked Sendable {
    init(
        evaluationCapacity: Int = 256,
        resolvedConversionCapacity: Int = 64,
        draftConversionCapacity: Int = 128,
        promptTokenCapacity: Int = 128
    ) {
        self.evaluationCache = ZenzEvaluationCache(capacity: evaluationCapacity)
        self.resolvedConversionCache = ZenzResolvedConversionCache(
            capacity: resolvedConversionCapacity
        )
        self.draftConversionCache = ZenzDraftConversionCache(
            capacity: draftConversionCapacity
        )
        self.evaluationPromptTokenCache.countLimit = promptTokenCapacity
    }

    func cachedEvaluation(for key: ZenzEvaluationCacheKey) -> CandidateEvaluationResult? {
        let value = self.evaluationCache.value(for: key)
        ZenzInferencePerf.shared.count {
            if value == nil { $0.evaluationCacheMissCount += 1 } else { $0.evaluationCacheHitCount += 1 }
        }
        return value
    }

    func cacheEvaluation(_ result: CandidateEvaluationResult, for key: ZenzEvaluationCacheKey) {
        self.evaluationCache.insert(result, for: key)
    }

    func cachedResolvedConversion(
        for key: ZenzResolvedConversionCacheKey
    ) -> ZenzResolvedConversion? {
        let value = self.resolvedConversionCache.value(for: key)
        ZenzInferencePerf.shared.count {
            if value == nil { $0.resolvedConversionCacheMissCount += 1 } else { $0.resolvedConversionCacheHitCount += 1 }
        }
        return value
    }

    func cacheResolvedConversion(
        _ value: ZenzResolvedConversion,
        for key: ZenzResolvedConversionCacheKey
    ) {
        self.resolvedConversionCache.insert(value, for: key)
    }

    func cachedDraftConversion(for key: ZenzDraftConversionCacheKey) -> ZenzDraftConversion? {
        let value = self.draftConversionCache.value(for: key)
        ZenzInferencePerf.shared.count {
            if value == nil { $0.draftConversionCacheMissCount += 1 } else { $0.draftConversionCacheHitCount += 1 }
        }
        return value
    }

    func cacheDraftConversion(
        _ value: ZenzDraftConversion,
        for key: ZenzDraftConversionCacheKey
    ) {
        self.draftConversionCache.insert(value, for: key)
    }

    func cachedEvaluationPromptTokens(for prompt: String) -> [llama_token]? {
        let tokens = self.evaluationPromptTokenCache.object(forKey: prompt as NSString)?.tokens
        ZenzInferencePerf.shared.count {
            if tokens == nil { $0.promptTokenCacheMissCount += 1 } else { $0.promptTokenCacheHitCount += 1 }
        }
        return tokens
    }

    func cacheEvaluationPromptTokens(_ tokens: [llama_token], for prompt: String) {
        self.evaluationPromptTokenCache.setObject(
            ZenzTokenArrayBox(tokens),
            forKey: prompt as NSString
        )
    }

    private let evaluationCache: ZenzEvaluationCache
    private let resolvedConversionCache: ZenzResolvedConversionCache
    private let draftConversionCache: ZenzDraftConversionCache
    private let evaluationPromptTokenCache = NSCache<NSString, ZenzTokenArrayBox>()
}

/// 読み取り専用のGGUFモデルを複数の推論コンテキスト間で共有する
///
/// KVキャッシュ等の可変状態はZenzContext側に残し、モデルの重みと語彙のみを
/// 共有して、同じモデルを利用する変換器ごとの再読み込みを避ける
///
/// アクセスレベルはテスト容易性のためfileprivateからinternalへ緩和している
///
/// (publicではないためモジュール外からは引き続き不可視)
///
/// - Note: [Hazkey Community Patch]
final class SharedZenzModel {
    /// GGUFモデルを読み込み、語彙とアーキテクチャを取り出す
    ///
    /// バックエンドの初期化はZenzBackendが1回のみ行う
    ///
    /// - Parameters:
    ///   - path: モデルファイルのパス
    ///   - deviceConfig: GGMLバックエンドデバイスの構成
    /// - Throws: モデルや語彙の読み込みに失敗した場合
    init(path: String, deviceConfig: ZenzaiDeviceConfig) throws {
        ZenzBackend.initializeIfNeeded()
        self.fileIdentity = NagamochiHistoryDisk.FileIdentity(URL(fileURLWithPath: path))
        var modelParams = llama_model_default_params()
        #if Zenzai
        modelParams.n_gpu_layers = deviceConfig.gpuLayers
        let loadedModel: OpaquePointer?
        if let deviceName = deviceConfig.deviceName,
           let device = ggml_backend_dev_by_name(deviceName) {
            var devices = [device, nil]
            loadedModel = devices.withUnsafeMutableBufferPointer { buffer in
                modelParams.devices = buffer.baseAddress
                return llama_model_load_from_file(path, modelParams)
            }
        } else {
            loadedModel = llama_model_load_from_file(path, modelParams)
        }
        #elseif ZenzaiCPU
        modelParams.n_gpu_layers = 0
        modelParams.split_mode = LLAMA_SPLIT_MODE_NONE
        guard let cpuDevice = ggml_backend_dev_by_type(GGML_BACKEND_DEVICE_TYPE_CPU) else {
            debug("Could not find CPU backend")
            throw ZenzError.couldNotLoadModel(path: path)
        }
        // NULL終端のCPU専用デバイス一覧を渡す
        // n_gpu_layersを0にするのみでは、llama.cppがMetalデバイスも列挙し、コンテキスト生成時に初期化する
        var devices = [cpuDevice, nil]
        let loadedModel = devices.withUnsafeMutableBufferPointer { buffer in
            modelParams.devices = buffer.baseAddress
            return llama_model_load_from_file(path, modelParams)
        }
        #else
        let loadedModel = llama_model_load_from_file(path, modelParams)
        #endif
        guard let model = loadedModel else {
            debug("Could not load model at \(path)")
            throw ZenzError.couldNotLoadModel(path: path)
        }
        guard let vocab = llama_model_get_vocab(model) else {
            llama_model_free(model)
            debug("Could not load vocab!")
            throw ZenzError.couldNotLoadVocab
        }
        self.model = model
        self.vocab = vocab
        self.architecture = Self.architecture(of: model)
        self.isRecurrent = llama_model_is_recurrent(model)
    }

    deinit {
        llama_model_free(self.model)
    }

    let model: OpaquePointer
    let vocab: OpaquePointer

    /// 読み込む直前のファイルの同一性 (同じパスで差し替えられたことの検出に使用する)
    ///
    /// - Note: [Hazkey Community Patch]
    ///   Nagamochiの訂正履歴 (Linux)
    let fileIdentity: NagamochiHistoryDisk.FileIdentity?

    /// GGUFのgeneral.architectureの値
    ///
    /// jinen (Qwen3) 系はNFKC正規化をかけ、BOSと条件トークンを付けずに推論する必要があるため、ZenzContextがこの値で方式を判定する
    ///
    /// 既存zenzはzenzを返すため挙動は変わらない
    ///
    /// - Note: [Hazkey Community Patch]
    let architecture: String

    /// 再帰型モデル (RWKV-7等のNagamochi) かどうか
    ///
    /// 再帰型モデルはKVキャッシュの部分削除と複写ができないため、ZenzContextがこの値で推論経路とコンテキストの設定を切り替える
    ///
    /// - Note: [Hazkey Community Patch]
    ///   上流はバックエンドの指定で判定するが、Linuxでは読み込んだモデルで判定する
    let isRecurrent: Bool

    /// モデルのメタデータからgeneral.architectureを読む
    ///
    /// 読めない場合は空文字を返し、jinen系とは判定しない
    ///
    /// - Parameter model: 読み込み済みのモデル
    /// - Returns: general.architectureの値 (読めない場合は空文字)
    private static func architecture(of model: OpaquePointer) -> String {
        var buffer = [CChar](repeating: 0, count: 64)
        let length = llama_model_meta_val_str(model, "general.architecture", &buffer, buffer.count)
        guard length > 0 else {
            return ""
        }
        return String(cString: buffer)
    }
}

// [Hazkey Community Patch]
// LinuxのNSCacheは新しい項目を先に破棄するため単一保持キャッシュを使用する
/// 最後に成功したキーと値を1組のみ保持するキャッシュ
///
/// 排他は呼び出し側のNSLockで行うため、この構造体自体はロックを持たない
///
/// - Note: [Hazkey Community Patch]
struct ZenzSingleEntryCache<Value: AnyObject> {
    /// 現在保持しているキー (未保持時はnil)
    private(set) var heldKey: String? = nil

    /// 現在保持している値 (未保持時はnil)
    private(set) var heldValue: Value? = nil

    /// 指定キーが保持中のキーとUTF-8バイト列で一致するか判定する
    ///
    /// - Parameter key: 照合するキー
    /// - Returns: UTF-8バイト列が一致すればtrue
    private func matchesKey(_ key: String) -> Bool {
        // Stringの==はUnicode正規等価で別パスのキーを同一視し得るためUTF-8バイト列で比較する
        guard let heldKey else {
            return false
        }
        return heldKey.utf8.elementsEqual(key.utf8)
    }

    /// キーに対応する値で処理を実行し、未保持なら構築と使用の両方が成功した場合のみ保持を更新する
    ///
    /// 同じキーをすでに保持している場合はその値を使用し、処理が失敗しても保持を変えない
    ///
    /// 新規構築や使用が失敗した場合は既存の保持を残し、新しい値は登録しない
    ///
    /// - Parameters:
    ///   - key: 取得または登録する項目のキー
    ///   - load: キーが未保持の場合に値を構築する処理
    ///   - use: 値を使用して結果を作成する処理
    /// - Returns: 値を使用する処理が返した結果
    /// - Throws: 値の構築または使用の処理が投げたエラー
    mutating func value<Result>(
        forKey key: String,
        load: () throws -> Value,
        use: (Value) throws -> Result
    ) rethrows -> Result {
        if matchesKey(key), let heldValue {
            return try use(heldValue)
        }
        let loaded = try load()
        let result = try use(loaded)
        self.heldKey = key
        self.heldValue = loaded
        return result
    }

    /// 指定キーに一致する保持中の値を返す
    ///
    /// - Parameter key: 検索するキー
    /// - Returns: 一致する値 (未保持またはキー不一致時はnil)
    func value(forKey key: String) -> Value? {
        guard matchesKey(key) else {
            return nil
        }
        return self.heldValue
    }

    /// 指定キーと値で保持内容を置き換える
    ///
    /// - Parameters:
    ///   - value: 保持する値
    ///   - key: 対応するキー
    mutating func set(_ value: Value, forKey key: String) {
        self.heldKey = key
        self.heldValue = value
    }

    /// 保持しているキーと値を解放する
    mutating func removeAll() {
        self.heldKey = nil
        self.heldValue = nil
    }
}

// [Hazkey Community Patch]
// LinuxのNSCacheは新しい項目を先に破棄するためZenzSingleEntryCacheを使用する
/// 同時に強参照するモデルを1個に制限する、プロセス共通のモデルキャッシュ
///
/// 新しいモデルで処理に成功した場合のみ保持中のモデルを置き換え、旧モデルへの参照を手放す
///
/// 固定の単一保持でありメモリ圧による自動破棄は行わないが、呼び出し側のZenzContextも使用中は強参照する
///
/// キャッシュキーはモデルのパスとデバイス構成の両方から構成する
///
/// パスのみをキーにすると、同じモデルファイルを異なるデバイス構成で読み込む際に、先に読み込んだ構成のモデルが誤って再利用される
///
/// アクセスレベルはテスト容易性のためfileprivateからinternalへ緩和している
///
/// (publicではないためモジュール外からは引き続き不可視)
final class SharedZenzModelCache: @unchecked Sendable {
    static let shared = SharedZenzModelCache()

    private init() {}

    /// テスト用の注入点
    ///
    /// 本番コードは常に既定値のSharedZenzModel.initを使用し、実際のllama.cppモデル読み込みを行う
    ///
    /// 上書きしてよいのは、実モデルやGPUなしでデバイス構成の伝播や重複防止を検証する@testable importしたテストのみで、使用後は必ず既定値へ戻す
    nonisolated(unsafe) static var modelConstructor: (String, ZenzaiDeviceConfig) throws -> SharedZenzModel = SharedZenzModel.init

    /// 要求されたパスとデバイス構成に対応する共有モデルを使用して処理を実行する
    ///
    /// キャッシュにあれば再利用し、なければモデルを構築して、渡された処理が成功した場合のみ保持を更新する
    ///
    /// モデルの構築と渡された処理はロック内で同期実行するため、どちらの共有キャッシュにも再入してはならない
    ///
    /// - Parameters:
    ///   - path: モデルファイルのパス
    ///   - deviceConfig: GGMLバックエンドデバイスの構成
    ///   - body: 取得した共有モデルを使用して実行する処理
    /// - Returns: 渡された処理が返した結果
    /// - Throws: モデルの読み込みまたは渡された処理に失敗した場合
    func withModel<Result>(
        path: String,
        deviceConfig: ZenzaiDeviceConfig,
        _ body: (SharedZenzModel) throws -> Result
    ) throws -> Result {
        try self.lock.withLock {
            let key = Self.cacheKey(path: path, deviceConfig: deviceConfig)
            return try self.cache.value(
                forKey: key,
                load: { try Self.modelConstructor(path, deviceConfig) },
                use: body
            )
        }
    }

    /// モデルのパスとデバイス構成からキャッシュキーを作成する
    ///
    /// 同じモデルでもデバイス構成が違えば別のモデルを保持するために両方をキーに含める
    ///
    /// - Parameters:
    ///   - path: モデルファイルのパス
    ///   - deviceConfig: GGMLバックエンドデバイスの構成
    /// - Returns: パスとデバイス名とGPU層数を連結したキー
    static func cacheKey(path: String, deviceConfig: ZenzaiDeviceConfig) -> String {
        "\(path)#\(deviceConfig.deviceName ?? "")#\(deviceConfig.gpuLayers)"
    }

    /// 保持中のモデルを手放す
    func removeAll() {
        self.lock.withLock { self.cache.removeAll() }
    }

    private var cache = ZenzSingleEntryCache<SharedZenzModel>()
    private let lock = NSLock()
}

final class ZenzContext {
    #if Zenzai || ZenzaiCPU
    /// CPU用ggmlスレッドプールの共有状態
    ///
    /// - Note: [Hazkey Community Patch]
    private struct CPUThreadPoolState: Sendable {
        /// 共有スレッドプールのアドレス (未作成時はnil)
        var threadPoolAddress: UInt?
        /// 共有スレッドプールのスレッド数
        var threadCount: Int32?
        /// 貸し出し中のコンテキスト数
        var leaseCount = 0
    }

    /// CPU用ggmlスレッドプールを1個のみ共有する保管庫
    ///
    /// スレッド数が一致する要求には同じプールを貸し出し、使用を終えた全コンテキストが返却した時点で破棄する
    private final class CPUThreadPoolStore: Sendable {
        private let state = Mutex(CPUThreadPoolState())

        /// 共有スレッドプールを貸し出す
        ///
        /// スレッド数が一致すれば既存プールの貸し出し数を増やし、未作成なら作成してから貸し出す
        ///
        /// - Parameter threadCount: 要求するスレッド数
        /// - Returns: 貸し出すスレッドプール (作成失敗時はnil)
        func acquire(threadCount: Int32) -> OpaquePointer? {
            state.withLock { state in
                if let threadPoolAddress = state.threadPoolAddress,
                   let threadPool = OpaquePointer(bitPattern: threadPoolAddress) {
                    guard state.threadCount == threadCount else {
                        return nil
                    }
                    state.leaseCount += 1
                    return threadPool
                }

                guard let threadPool = llama_cpu_threadpool_create(threadCount) else {
                    return nil
                }

                state.threadPoolAddress = UInt(bitPattern: threadPool)
                state.threadCount = threadCount
                state.leaseCount = 1
                NSLog("ZenzContext CPU ggml threadpool created (threads: \(threadCount))")
                return threadPool
            }
        }

        /// 借りたスレッドプールを返却する
        ///
        /// 貸し出し数が0になったらプールを破棄する
        ///
        /// - Parameter threadPool: 返却するスレッドプール
        func release(_ threadPool: OpaquePointer) {
            state.withLock { state in
                guard state.threadPoolAddress == UInt(bitPattern: threadPool), state.leaseCount > 0 else {
                    return
                }

                state.leaseCount -= 1
                guard state.leaseCount == 0 else {
                    return
                }

                state.threadPoolAddress = nil
                state.threadCount = nil
                llama_cpu_threadpool_free(threadPool)
                NSLog("ZenzContext CPU ggml threadpool released")
            }
        }
    }

    /// プロセス共通のCPUスレッドプール保管庫
    private static let cpuThreadPoolStore = CPUThreadPoolStore()
    #endif

    private let sharedModel: SharedZenzModel
    private var context: OpaquePointer
    private var batch: llama_batch
    private var prevInputBySeq: [llama_seq_id: [llama_token]] = [:]
    /// [Hazkey Community Patch]
    /// 直前の候補一覧用の評価のロジット行 (評価用シーケンスのみ)
    private let richLogitsRows: RichLogitsRowStore
    // [Hazkey Community Patch]
    // tokenToPiece(token:)の復号結果 (トークンIDで添字付け、未復号はnil)
    private var pieceCache: [[CChar]?] = []
    /// このコンテキストのデバイス構成 (再生成時に再利用する)
    ///
    /// - Note: [Hazkey Community Patch]
    private var currentDeviceConfig: ZenzaiDeviceConfig
    /// 借りている共有CPUスレッドプール (GPU構成時はnil)
    private let cpuThreadPool: OpaquePointer?
    /// 借りている共有CPUスレッドプールのスレッド数
    private let cpuThreadPoolThreadCount: Int32?

    private let n_len: Int32 = 512
    private let evalSeqId: llama_seq_id = 0
    private let inputPredictionSeqId: llama_seq_id = 1
    /// 読みの採点で、2つ目の読みを置くシーケンス (再帰型でないモデルのみ)
    ///
    /// - Note: [Hazkey Community Patch]
    private let readingScoreSeqId: llama_seq_id = 2
    /// 評価用プロンプトの固定接頭辞の状態を置くシーケンス (再帰型モデルのみ)
    ///
    /// - Note: [Hazkey Community Patch]
    ///   Nagamochiの固定接頭辞のチェックポイント
    private let stablePrefixSeqId: llama_seq_id = 2
    /// 訂正を順に積んだ最新の訂正履歴を置くシーケンス (再帰型モデルのみ)
    ///
    /// - Note: [Hazkey Community Patch]
    ///   Nagamochiの訂正履歴 (Linux)
    private var historySeqId: llama_seq_id = 3
    /// 最新の訂正履歴を更新する作業用のシーケンス (成功時にhistorySeqIdと交換する)
    ///
    /// - Note: [Hazkey Community Patch]
    ///   Nagamochiの訂正履歴 (Linux)
    private var historyStagingSeqId: llama_seq_id = 4
    /// チェックポイントの復元と語の再生に使用するシーケンス (再帰型モデルのみ)
    ///
    /// - Note: [Hazkey Community Patch]
    ///   Nagamochiの訂正履歴 (Linux)
    private let checkpointSeqId: llama_seq_id = 5
    /// 最新の訂正履歴の長さ (次に読ませる位置)
    ///
    /// - Note: [Hazkey Community Patch]
    ///   Nagamochiの訂正履歴 (Linux)
    private var historyLength = 0
    /// 最新の訂正履歴の鍵の番号 (追記・復元・消去のたびに更新する)
    ///
    /// - Note: [Hazkey Community Patch]
    ///   Nagamochiの訂正履歴 (Linux)
    private var liveHistorySerial = ZenzHistorySerial.next()
    /// 評価の土台
    ///
    /// - Note: [Hazkey Community Patch]
    ///   Nagamochiの訂正履歴 (Linux)
    private var evaluationBase = EvaluationBase.live
    /// trueの間は訂正履歴を使用せずに推論する
    ///
    /// - Note: [Hazkey Community Patch]
    ///   Nagamochiの訂正履歴 (Linux)
    private var historySuspended = false
    /// 評価用シーケンスの状態を作成した時の土台の鍵
    ///
    /// - Note: [Hazkey Community Patch]
    ///   Nagamochiの訂正履歴 (Linux)
    private var evaluationSequenceKey = ZenzEvaluationHistoryKey.none
    /// - Note: [Hazkey Community Patch]
    ///   Nagamochiの訂正履歴 (Linux)
    private var correctionCheckpoints: ZenzCorrectionCheckpoints?
    /// チェックポイントの索引を開くたびに更新する番号
    ///
    /// - Note: [Hazkey Community Patch]
    ///   Nagamochiの訂正履歴 (Linux)
    private var checkpointStoreSerial: UInt64 = 0
    /// - Note: [Hazkey Community Patch]
    ///   Nagamochiの訂正履歴 (Linux)
    private var documentScopes = GooseDocumentScopes()
    /// 状態を消せずに最新の訂正履歴を失ったか
    ///
    /// - Note: [Hazkey Community Patch]
    ///   Nagamochiの訂正履歴 (Linux)
    private(set) var lostCorrectionHistory = false
    /// 固定接頭辞のシーケンスへ読ませたトークン列と、その時の土台の鍵
    ///
    /// - Note: [Hazkey Community Patch]
    ///   Nagamochiの固定接頭辞のチェックポイント
    private var stablePrefix: (tokens: [llama_token], key: ZenzEvaluationHistoryKey)?
    /// 固定接頭辞のチェックポイントを使用する最小のトークン数
    ///
    /// 短い接頭辞は再作成の費用が削減分を上回るため使用しない
    ///
    /// - Note: [Hazkey Community Patch]
    ///   Nagamochiの固定接頭辞のチェックポイント
    static let minimumStablePrefixTokens = 16
    /// 先読みの枠を除いた、再帰型モデルのシーケンスの数
    ///
    /// - Note: [Hazkey Community Patch]
    ///   Nagamochiの読みの状態の先読み
    private static let recurrentBaseSequenceCount = 6
    /// 読みの末尾まで読ませた状態と先読みの予約 (再帰型モデルのみ)
    ///
    /// - Note: [Hazkey Community Patch]
    ///   Nagamochiの読みの状態の先読み
    private var readingStates: ZenzReadingStates
    /// 評価中の組成の通し番号 (nilの間は読みの状態の使用も予約もしない)
    ///
    /// - Note: [Hazkey Community Patch]
    ///   Nagamochiの読みの状態の先読み
    private var readingComposition: UInt64?

    /// 共有モデルと構築済みコンテキストからZenzContextを作成する
    ///
    /// - Parameters:
    ///   - sharedModel: 共有GGUFモデル
    ///   - context: llama.cppコンテキスト
    ///   - readingSequenceCount: 読みの状態の先読みに使用するシーケンスの数
    ///   - deviceConfig: このコンテキストのデバイス構成
    ///   - cpuThreadPool: 借りている共有CPUスレッドプール
    ///   - cpuThreadPoolThreadCount: 借りている共有CPUスレッドプールのスレッド数
    ///
    /// - Note: [Hazkey Community Patch]
    private init(
        sharedModel: SharedZenzModel,
        context: OpaquePointer,
        readingSequenceCount: Int,
        deviceConfig: ZenzaiDeviceConfig,
        cpuThreadPool: OpaquePointer?,
        cpuThreadPoolThreadCount: Int32?
    ) {
        self.sharedModel = sharedModel
        self.context = context
        // [Hazkey Community Patch]
        // 読みの採点では、共通の先頭のトークンを2本のシーケンスで共有する
        self.batch = llama_batch_init(512, 0, 2)
        self.richLogitsRows = RichLogitsRowStore(rowWidth: Int(llama_vocab_n_tokens(sharedModel.vocab)))
        self.currentDeviceConfig = deviceConfig
        self.readingStates = Self.makeReadingStates(sequenceCount: readingSequenceCount)
        self.cpuThreadPool = cpuThreadPool
        self.cpuThreadPoolThreadCount = cpuThreadPoolThreadCount
    }

    deinit {
        Self.detachCPUThreadPool(self.cpuThreadPool, from: self.context)
        llama_batch_free(self.batch)
        llama_free(context)
        Self.releaseCPUThreadPool(self.cpuThreadPool)
    }

    /// CPU構成の場合のみ共有CPUスレッドプールを借りる
    ///
    /// - Parameters:
    ///   - deviceConfig: このコンテキストのデバイス構成
    ///   - threadCount: 要求するスレッド数
    /// - Returns: 借りたスレッドプール (GPU構成時とトレイトなしのビルド時はnil)
    ///
    /// - Note: [Hazkey Community Patch]
    private static func acquireCPUThreadPool(
        deviceConfig: ZenzaiDeviceConfig,
        threadCount: Int32
    ) -> OpaquePointer? {
        #if Zenzai || ZenzaiCPU
        guard deviceConfig.gpuLayers == 0 else {
            return nil
        }
        return cpuThreadPoolStore.acquire(threadCount: threadCount)
        #else
        return nil
        #endif
    }

    /// 借りた共有CPUスレッドプールをコンテキストへ結び付ける
    ///
    /// プールとコンテキストのスレッド数が一致する場合のみ結び付ける
    ///
    /// - Parameters:
    ///   - threadPool: 借りたスレッドプール
    ///   - poolThreadCount: プールのスレッド数
    ///   - contextThreadCount: コンテキストのスレッド数
    ///   - context: 結び付け先のコンテキスト
    private static func attachCPUThreadPool(
        _ threadPool: OpaquePointer?,
        poolThreadCount: Int32?,
        contextThreadCount: Int32,
        to context: OpaquePointer
    ) {
        #if Zenzai || ZenzaiCPU
        guard let threadPool, let poolThreadCount, poolThreadCount == contextThreadCount else {
            return
        }
        llama_attach_threadpool(context, threadPool, threadPool)
        #endif
    }

    /// 共有CPUスレッドプールをコンテキストから切り離す
    ///
    /// - Parameters:
    ///   - threadPool: 借りているスレッドプール
    ///   - context: 切り離し元のコンテキスト
    private static func detachCPUThreadPool(_ threadPool: OpaquePointer?, from context: OpaquePointer) {
        #if Zenzai || ZenzaiCPU
        guard threadPool != nil else {
            return
        }
        llama_detach_threadpool(context)
        #endif
    }

    /// 借りた共有CPUスレッドプールを返却する
    ///
    /// - Parameter threadPool: 返却するスレッドプール
    private static func releaseCPUThreadPool(_ threadPool: OpaquePointer?) {
        #if Zenzai || ZenzaiCPU
        guard let threadPool else {
            return
        }
        cpuThreadPoolStore.release(threadPool)
        #endif
    }

    /// デバイス構成に合わせたllama.cppコンテキスト設定を作成する
    ///
    /// GPU層数が0より大きい場合のみKQVのオフロードを有効にする
    ///
    /// GPUで推論する場合は、CPUのスレッド数を1にする
    ///
    /// 再帰型モデルはフラッシュアテンションを使用せず、6本と先読みの分のシーケンスを確保する
    ///
    /// - Parameters:
    ///   - deviceConfig: このコンテキストのデバイス構成
    ///   - recurrent: 再帰型モデル (Nagamochi) のコンテキストかどうか
    ///   - readingSequenceCount: 読みの状態の先読みに使用するシーケンスの数 (再帰型モデルのみ)
    /// - Returns: コンテキスト設定
    ///
    /// - Note: [Hazkey Community Patch]
    private static func ctx_params(
        deviceConfig: ZenzaiDeviceConfig, recurrent: Bool = false, readingSequenceCount: Int = 0
    ) -> llama_context_params {
        var n_threads = self.inferenceThreadCount
        #if Zenzai
        // [Hazkey Community Patch]
        // 複数スレッドでは、待機中のスレッドが空回りしてCPUを浪費する
        if deviceConfig.gpuLayers > 0 {
            n_threads = 1
        }
        #endif
        debug("Using \(n_threads) threads")
        var ctx_params = llama_context_default_params()
        ctx_params.n_ctx = 512
        ctx_params.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_ENABLED
        ctx_params.n_threads       = Int32(n_threads)
        ctx_params.n_threads_batch = Int32(n_threads)
        ctx_params.n_batch = 512
        #if Zenzai || ZenzaiCPU
        ctx_params.n_ubatch = 64
        #endif
        #if Zenzai
        ctx_params.offload_kqv = deviceConfig.gpuLayers > 0
        #endif
        // [Hazkey Community Patch]
        // 再帰型モデルの設定 (評価・入力予測・固定接頭辞・訂正履歴2本・チェックポイントと、読みの状態の先読み。n_ubatchは64のまま)
        if recurrent {
            ctx_params.n_seq_max = UInt32(self.recurrentBaseSequenceCount + readingSequenceCount)
            ctx_params.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_DISABLED
        } else {
            // [Hazkey Community Patch]
            // 評価・入力予測・読みの採点の3本で、KVキャッシュを共有する (既定の1本では、評価以外の推論が失敗する)
            ctx_params.n_seq_max = 3
            #if Zenzai || ZenzaiCPU
            ctx_params.kv_unified = true
            #endif
        }
        // 推論時間は呼び出し側で計測する
        // llama.cpp内部の統計更新は不要
        ctx_params.no_perf = true
        return ctx_params
    }

    /// 対話的な推論に使うCPUスレッド数を実行環境のトポロジーから決定する。
    ///
    /// Apple Siliconでは性能の異なるクラスタを跨ぐと短いdecodeのbarrier待ちが
    /// 増えるため、最高性能クラスタの物理コア数を利用する。それ以外の環境では
    /// OSへ応答性の余地を残しつつ、llama.cppの小規模モデルで過剰並列にならない
    /// よう8スレッドを上限とする。
    // [Hazkey Community Patch]
    // HAZKEY_ZENZAI_CPU_THREADS設定時はそのスレッド数を使用し、未設定や不正な値の場合は従来の自動決定をそのまま使用する
    private static let cpuThreadCountOverride: Int? = {
        guard let raw = ProcessInfo.processInfo.environment["HAZKEY_ZENZAI_CPU_THREADS"],
              let value = Int(raw), value >= 1, value <= 8 else {
            return nil
        }
        return value
    }()

    private static var inferenceThreadCount: Int {
        let activeProcessorCount = max(1, ProcessInfo.processInfo.activeProcessorCount)
        #if canImport(Darwin)
        let performanceCoreCount = self.sysctlInt32("hw.perflevel0.physicalcpu")
        #else
        let performanceCoreCount: Int? = nil
        #endif
        let selected = self.selectInferenceThreadCount(
            activeProcessorCount: activeProcessorCount,
            performanceCoreCount: performanceCoreCount
        )
        if let override = self.cpuThreadCountOverride {
            debug("HAZKEY_ZENZAI_CPU_THREADS override: using \(override) threads (default would be \(selected))")
            return override
        }
        return selected
    }

    /// DarwinではmacOS/iOSともに最高性能クラスタを優先し、sysctl値を取得できない
    /// 端末やDarwin以外では論理CPU数から安全なフォールバックを選ぶ。
    static func selectInferenceThreadCount(
        activeProcessorCount: Int,
        performanceCoreCount: Int?
    ) -> Int {
        let activeProcessorCount = max(1, activeProcessorCount)
        if let performanceCoreCount,
           performanceCoreCount > 0,
           performanceCoreCount <= activeProcessorCount {
            return performanceCoreCount
        }
        let reservedProcessorCount = if activeProcessorCount >= 8 {
            2
        } else if activeProcessorCount >= 4 {
            1
        } else {
            0
        }
        return max(1, min(8, activeProcessorCount - reservedProcessorCount))
    }

    #if canImport(Darwin)
    private static func sysctlInt32(_ name: String) -> Int? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0, size == MemoryLayout<Int32>.size else {
            return nil
        }
        return Int(value)
    }
    #endif

    // [Hazkey Community Patch]
    // 診断用の計時 (HAZKEY_PERF_EVIDENCE設定時のみ計る)
    /// 計測有効時にコンテキストのllama.cpp計時を有効にする
    ///
    /// - Parameter context: 計時を有効にするコンテキスト
    private static func enableLlamaPerf(on context: OpaquePointer) {
        #if Zenzai || ZenzaiCPU
        guard ZenzInferencePerf.shared.enabled else { return }
        if !llama_hz_perf_set_enabled(context, true) {
            ZenzInferencePerf.shared.count { $0.llamaPerfUnavailableCount += 1 }
        }
        #endif
    }

    /// llama.cppの計測値を回収して計測値へ積算する
    ///
    /// - Parameter context: 回収するコンテキスト
    private static func consumeLlamaPerf(on context: OpaquePointer) {
        #if Zenzai || ZenzaiCPU
        guard ZenzInferencePerf.shared.enabled else { return }
        var raw = llama_hz_perf()
        raw.struct_size = UInt32(MemoryLayout<llama_hz_perf>.size)
        guard llama_hz_perf_consume(context, &raw) else {
            ZenzInferencePerf.shared.count { $0.llamaPerfUnavailableCount += 1 }
            return
        }
        var perf = ZenzLlamaPerf()
        perf.apiCalls = Int(raw.api_calls)
        perf.apiNanoseconds = raw.api_ns
        perf.waitNanoseconds = raw.wait_ns
        perf.phaseNanoseconds = [UInt64](repeating: 0, count: ZenzLlamaPerf.phaseCount)
        perf.phaseWaitNanoseconds = [UInt64](repeating: 0, count: ZenzLlamaPerf.phaseCount)
        withUnsafeBytes(of: raw.phase_ns) { bytes in
            let values = bytes.bindMemory(to: UInt64.self)
            for index in 0..<min(values.count, perf.phaseNanoseconds.count) {
                perf.phaseNanoseconds[index] = values[index]
            }
        }
        withUnsafeBytes(of: raw.phase_wait_ns) { bytes in
            let values = bytes.bindMemory(to: UInt64.self)
            for index in 0..<min(values.count, perf.phaseWaitNanoseconds.count) {
                perf.phaseWaitNanoseconds[index] = values[index]
            }
        }
        perf.cpuSplitNanoseconds = raw.cpu_split_ns
        perf.gpuSpanNanoseconds = raw.gpu_span_ns
        perf.ubatchCount = Int(raw.ubatch_count)
        perf.graphBuildCount = Int(raw.graph_build_count)
        perf.graphReuseCount = Int(raw.graph_reuse_count)
        perf.splitCount = Int(raw.split_count)
        perf.cpuSplitCount = Int(raw.cpu_split_count)
        perf.gpuSpansMeasured = Int(raw.gpu_spans_measured)
        perf.gpuSpansMissing = Int(raw.gpu_spans_missing)
        ZenzInferencePerf.shared.count {
            $0.llamaPerf.add(perf)
            if raw.api_calls > 0 && raw.wait_measured == 0 {
                $0.llamaWaitUnmeasuredCount += 1
            }
        }
        #endif
    }

    /// llama_memory_seq_*の呼び出しを計る
    ///
    /// 計測無効時は時計を読まずにそのまま実行する
    ///
    /// - Parameter body: 計る呼び出し
    /// - Returns: 呼び出しの結果
    private static func measureMemorySequenceOperation<T>(_ body: () -> T) -> T {
        guard ZenzInferencePerf.shared.enabled else {
            return body()
        }
        let start = DispatchTime.now().uptimeNanoseconds
        let result = body()
        let elapsed = DispatchTime.now().uptimeNanoseconds &- start
        ZenzInferencePerf.shared.count {
            $0.llamaMemoryOpNanoseconds &+= elapsed
        }
        return result
    }

    /// llama_tokenizeのC呼び出しのみを計る
    ///
    /// - Parameters:
    ///   - isRetry: バッファ不足等による再呼び出しかどうか
    ///   - body: llama_tokenizeの呼び出し
    /// - Returns: llama_tokenizeの戻り値
    private static func measureTokenize(isRetry: Bool, _ body: () -> Int32) -> Int32 {
        guard ZenzInferencePerf.shared.enabled else {
            return body()
        }
        let start = DispatchTime.now().uptimeNanoseconds
        let result = body()
        let elapsed = DispatchTime.now().uptimeNanoseconds &- start
        ZenzInferencePerf.shared.count {
            $0.tokenizeNanoseconds &+= elapsed
            if isRetry {
                $0.tokenizeRetryCount += 1
            }
        }
        return result
    }

    /// llama.cppのコンテキストを確保する
    ///
    /// 再帰型モデルで確保に失敗した場合は、先読みのシーケンスを除いて1回のみやり直す
    ///
    /// - Returns: コンテキストと使用した設定と、確保できた先読みのシーケンスの数 (失敗時はnil)
    ///
    /// - Note: [Hazkey Community Patch]
    ///   Nagamochiの読みの状態の先読み
    private static func makeLlamaContext(
        sharedModel: SharedZenzModel, deviceConfig: ZenzaiDeviceConfig
    ) -> (context: OpaquePointer, params: llama_context_params, readingSequenceCount: Int)? {
        let recurrent = sharedModel.isRecurrent
        for readingSequenceCount in recurrent ? [ZenzReadingStates.capacity, 0] : [0] {
            var params = self.ctx_params(
                deviceConfig: deviceConfig, recurrent: recurrent, readingSequenceCount: readingSequenceCount
            )
            #if ZenzaiCPU
            // CPU専用: KV/KQV等のGPUオフロードを完全に無効化
            params.offload_kqv = false
            #endif
            if let context = llama_init_from_model(sharedModel.model, params) {
                return (context, params, readingSequenceCount)
            }
            if readingSequenceCount > 0 {
                NSLog("Could not allocate the Nagamochi reading states; retrying without them")
            }
        }
        return nil
    }

    private static func makeReadingStates(sequenceCount: Int) -> ZenzReadingStates {
        .init(seqIds: (0 ..< sequenceCount).map { Int32(self.recurrentBaseSequenceCount + $0) })
    }

    /// 共有モデルから新しい推論コンテキストを作成する
    ///
    /// CPU構成の場合は共有CPUスレッドプールを借りて結び付ける
    ///
    /// - Parameters:
    ///   - path: モデルファイルのパス
    ///   - deviceConfig: GGMLバックエンドデバイスの構成 (省略時はCPU構成)
    /// - Returns: 新しい推論コンテキスト
    /// - Throws: モデルやコンテキストの読み込みに失敗した場合
    ///
    /// - Note: [Hazkey Community Patch]
    static func createContext(
        path: String,
        deviceConfig: ZenzaiDeviceConfig = ZenzaiDeviceConfig()
    ) throws -> ZenzContext {
        // [Hazkey Community Patch]
        // コンテキストの構築が成功してから共有モデルを保持する
        // 共有CPUスレッドプールは取得できた場合のみ結び付け、取得できなくても構築は成功とする
        try SharedZenzModelCache.shared.withModel(
            path: path,
            deviceConfig: deviceConfig
        ) { sharedModel in
            guard let (context, params, readingSequenceCount) = Self.makeLlamaContext(
                sharedModel: sharedModel, deviceConfig: deviceConfig
            ) else {
                debug("Could not load context!")
                throw ZenzError.couldNotLoadContext
            }
            // [Hazkey Community Patch]
            // 計測有効時にllama.cppの計時を有効にする
            Self.enableLlamaPerf(on: context)
            let cpuThreadPool = Self.acquireCPUThreadPool(
                deviceConfig: deviceConfig,
                threadCount: params.n_threads
            )
            let cpuThreadPoolThreadCount = cpuThreadPool == nil ? nil : params.n_threads
            Self.attachCPUThreadPool(
                cpuThreadPool,
                poolThreadCount: cpuThreadPoolThreadCount,
                contextThreadCount: params.n_threads,
                to: context
            )

            return ZenzContext(
                sharedModel: sharedModel,
                context: context,
                readingSequenceCount: readingSequenceCount,
                deviceConfig: deviceConfig,
                cpuThreadPool: cpuThreadPool,
                cpuThreadPoolThreadCount: cpuThreadPoolThreadCount
            )
        }
    }

    func resetContext() throws {
        Self.detachCPUThreadPool(self.cpuThreadPool, from: self.context)
        llama_free(self.context)
        guard let (context, params, readingSequenceCount) = Self.makeLlamaContext(
            sharedModel: self.sharedModel, deviceConfig: self.currentDeviceConfig
        ) else {
            debug("Could not load context!")
            throw ZenzError.couldNotLoadContext
        }
        // [Hazkey Community Patch]
        // 計測有効時にllama.cppの計時を有効にする
        Self.enableLlamaPerf(on: context)
        self.context = context
        Self.attachCPUThreadPool(
            self.cpuThreadPool,
            poolThreadCount: self.cpuThreadPoolThreadCount,
            contextThreadCount: params.n_threads,
            to: context
        )
        self.prevInputBySeq = [:]
        self.richLogitsRows.release()
        // [Hazkey Community Patch]
        // 再作成したコンテキストには訂正履歴と固定接頭辞と読みの状態が無い
        self.forgetSequenceStates()
        self.readingStates = Self.makeReadingStates(sequenceCount: readingSequenceCount)
    }

    /// 再帰型モデルの状態を続きから読ませられる接頭辞の長さを決める
    ///
    /// 再帰型モデル (RWKV-7) の状態は、KVキャッシュと違って途中の位置まで巻き戻せない
    ///
    /// そのため、直前の入力が今回の入力の真の接頭辞で、かつロジットの計算開始位置より前で終わる場合のみ続きから読ませる
    ///
    /// それ以外は0を返し、呼び出し側はシーケンスを全て消してから先頭から読ませる
    ///
    /// - Parameters:
    ///   - previous: このシーケンスへ直前に読ませたトークン列 (状態の内容と一致していること)
    ///   - current: 今回読ませるトークン列
    ///   - logitsStart: 今回ロジットを計算する開始位置
    /// - Returns: 続きから読ませる場合は直前の入力の長さ、先頭から読ませ直す場合は0
    ///
    /// - Note: [Hazkey Community Patch]
    ///   Nagamochi (RWKV-7) のLinux推論経路
    static func recurrentContinuation(previous: [llama_token], current: [llama_token], logitsStart: Int) -> Int {
        guard !previous.isEmpty,
              previous.count <= logitsStart,
              previous.count < current.count,
              current.starts(with: previous) else {
            return 0
        }
        return previous.count
    }

    /// 再帰型モデルでロジットを計算する
    ///
    /// 続きから読ませられない場合はシーケンスを全て消して先頭から読ませる
    ///
    /// 評価用シーケンスは、訂正履歴を選んでいればその状態を複写してから続きの位置で読ませる
    ///
    /// 評価用シーケンスで固定接頭辞の長さが渡された場合は、固定接頭辞のシーケンスの状態を複写して残りのみを読ませる
    ///
    /// 候補一覧用の評価のロジット行の再利用とシーケンス間の複写は行わない
    ///
    /// 読ませるのに失敗した場合はシーケンスを全て消し、直前の入力の記録も捨てる (途中まで進んだ状態を再利用しないため)
    ///
    /// - Parameters:
    ///   - tokens: 読ませるトークン列
    ///   - logitsStart: ロジットを計算する開始位置
    ///   - seqId: 使用するシーケンス
    ///   - isRichEvaluation: 候補一覧用の評価かどうか (推論回数の内訳に使用する)
    ///   - stablePrefixCount: 打鍵の間で変わらない接頭辞のトークン数 (使用しない場合はnil)
    /// - Returns: ロジットの開始位置の行を先頭とするロジット (失敗時はnil)
    ///
    /// - Note: [Hazkey Community Patch]
    ///   Nagamochi (RWKV-7) のLinux推論経路
    private func getRecurrentLogits(
        tokens: [llama_token],
        logitsStart: Int,
        seqId: llama_seq_id,
        isRichEvaluation: Bool,
        stablePrefixCount: Int? = nil
    ) -> UnsafeMutablePointer<Float>? {
        guard logitsStart >= 0, logitsStart < tokens.count else {
            debug("error: logits start \(logitsStart) is out of range for \(tokens.count) tokens")
            return nil
        }
        let memory = llama_get_memory(self.context)
        // [Hazkey Community Patch]
        // 評価用シーケンスは訂正履歴の土台の続きから読ませる
        let isEvaluation = seqId == self.evalSeqId
        let base = isEvaluation ? self.evaluationSource : (seqId: self.historySeqId, length: 0)
        let historyKey = self.evaluationHistoryKey
        let historyLength = base.length
        guard historyLength <= Int(Int32.max) - tokens.count else {
            debug("error: the correction history position overflows")
            return nil
        }
        // [Hazkey Community Patch]
        // 別の土台から作成した状態の続きは読ませない
        if isEvaluation, self.evaluationSequenceKey != historyKey {
            self.prevInputBySeq[seqId] = nil
        }
        var prefixCount = Self.recurrentContinuation(
            previous: self.prevInputBySeq[seqId] ?? [],
            current: tokens,
            logitsStart: logitsStart
        )
        // [Hazkey Community Patch]
        // 状態を作成せずに再利用できたトークン数 (固定接頭辞を再作成した場合は0)
        var reusedCount = prefixCount
        if prefixCount == 0 {
            self.prevInputBySeq[seqId] = nil
            guard self.clearSequenceOrReset(seqId) else {
                debug("error: could not clear the recurrent state of sequence \(seqId)")
                return nil
            }
            // [Hazkey Community Patch]
            // 先読みした読みの状態を複写し、その続きから読ませる
            if isEvaluation, let composition = self.readingComposition,
               let state = self.readingStates.longestState(
                   prefixing: tokens, limit: logitsStart, key: .init(composition: composition, history: historyKey)
               ) {
                if self.copyState(from: state.seqId, length: historyLength + state.tokens.count, to: seqId) {
                    prefixCount = state.tokens.count
                    reusedCount = prefixCount
                    ZenzInferencePerf.shared.count { $0.readingStateHitCount += 1 }
                } else {
                    debug("error: could not copy the reading state to sequence \(seqId)")
                    self.discardReadingStates()
                    guard self.clearSequenceOrReset(seqId) else { return nil }
                }
            }
            // [Hazkey Community Patch]
            // 固定接頭辞の状態を複写し、その続きから読ませる
            if prefixCount == 0, seqId == self.evalSeqId,
               let count = stablePrefixCount,
               count >= Self.minimumStablePrefixTokens,
               count <= logitsStart,
               count < tokens.count,
               let reused = self.prepareStablePrefix(Array(tokens[..<count]), isRichEvaluation: isRichEvaluation) {
                Self.measureMemorySequenceOperation { llama_memory_seq_cp(memory, self.stablePrefixSeqId, seqId, 0, -1) }
                if Self.measureMemorySequenceOperation({ llama_memory_seq_pos_max(memory, seqId) }) == llama_pos(historyLength + count - 1) {
                    prefixCount = count
                    reusedCount = reused ? count : 0
                } else {
                    debug("error: could not copy the stable prefix to sequence \(seqId)")
                    self.stablePrefix = nil
                    _ = self.clearSequence(self.stablePrefixSeqId)
                    guard self.clearSequenceOrReset(seqId) else { return nil }
                }
            }
            if prefixCount == 0, !self.copyState(from: base.seqId, length: historyLength, to: seqId) {
                debug("error: could not copy the correction history to sequence \(seqId)")
                _ = self.clearSequenceOrReset(seqId)
                return nil
            }
        }
        self.batch.n_tokens = 0
        for i in tokens.indices.dropFirst(prefixCount) {
            llama_batch_add(&self.batch, tokens[i], Int32(historyLength + i), [seqId], logits: logitsStart <= i)
        }
        guard llama_decode(self.context, self.batch) == 0 else {
            debug("llama_decode() failed for the recurrent model")
            _ = self.clearSequenceOrReset(seqId)
            self.prevInputBySeq[seqId] = nil
            return nil
        }
        ZenzInferencePerf.shared.count {
            $0.inferenceCount += 1
            $0.fedTokenCount += tokens.count - prefixCount
            $0.reusedTokenCount += reusedCount
            if isRichEvaluation {
                $0.richInferenceCount += 1
                $0.richFedTokenCount += tokens.count - prefixCount
            }
        }
        self.prevInputBySeq[seqId] = tokens
        if isEvaluation {
            self.evaluationSequenceKey = historyKey
        }
        return llama_get_logits(self.context)
    }

    /// 固定接頭辞のシーケンスに指定のトークン列の状態を用意する
    ///
    /// 同じトークン列と土台の鍵で作成した状態があればそのまま使用し、無ければ土台の続きから読ませて再作成する
    ///
    /// - Parameters:
    ///   - prefix: 固定接頭辞のトークン列
    ///   - isRichEvaluation: 候補一覧用の評価かどうか (推論回数の内訳に使用する)
    /// - Returns: 既存の状態を使用した場合はtrue、再作成した場合はfalse、失敗時はnil
    ///
    /// - Note: [Hazkey Community Patch]
    ///   Nagamochiの固定接頭辞のチェックポイント
    private func prepareStablePrefix(_ prefix: [llama_token], isRichEvaluation: Bool) -> Bool? {
        let key = self.evaluationHistoryKey
        if let stablePrefix, stablePrefix.key == key, stablePrefix.tokens == prefix {
            return true
        }
        self.stablePrefix = nil
        guard self.clearSequenceOrReset(self.stablePrefixSeqId) else { return nil }
        let base = self.evaluationSource
        guard self.copyState(from: base.seqId, length: base.length, to: self.stablePrefixSeqId) else {
            debug("error: could not copy the correction history to the stable prefix sequence")
            _ = self.clearSequenceOrReset(self.stablePrefixSeqId)
            return nil
        }
        guard self.decodeSequence(prefix, position: base.length, seqId: self.stablePrefixSeqId),
              self.sequencePosition(self.stablePrefixSeqId) == base.length + prefix.count - 1 else {
            debug("error: could not decode the stable prefix")
            _ = self.clearSequenceOrReset(self.stablePrefixSeqId)
            return nil
        }
        ZenzInferencePerf.shared.count {
            $0.inferenceCount += 1
            $0.fedTokenCount += prefix.count
            if isRichEvaluation {
                $0.richInferenceCount += 1
                $0.richFedTokenCount += prefix.count
            }
        }
        self.stablePrefix = (prefix, key)
        return false
    }

    // [Hazkey Community Patch]
    // Nagamochiの読みの状態の先読み

    /// 指定した組成の評価として処理を実行する
    ///
    /// - Parameter composition: 組成の通し番号 (nilの場合は読みの状態を使用しない)
    func withReadingStates<T>(composition: UInt64?, _ body: () -> T) -> T {
        self.readingComposition = self.isRecurrent ? composition : nil
        defer { self.readingComposition = nil }
        return body()
    }

    /// 読みの末尾までの状態の先読みを予約する
    ///
    /// 読みの末尾までのトークン列がプロンプトのトークン列の先頭と一致しない場合は予約しない
    func reserveReadingState(prompt: String, promptTokens: [llama_token], memoizationCache: ZenzaiMemoizationCache) {
        guard let composition = self.readingComposition,
              let reading = ZenzPromptBuilder.recurrentReadingPrefix(of: prompt) else { return }
        let tokens = self.encodeEvaluationPrompt(reading, memoizationCache: memoizationCache)
        guard tokens.count < promptTokens.count, promptTokens.starts(with: tokens) else { return }
        self.readingStates.reserve(tokens, key: .init(composition: composition, history: self.evaluationHistoryKey))
    }

    var hasReadingReservation: Bool {
        self.readingStates.reservation != nil
    }

    /// 予約した先読みを実行するか破棄する (呼び出した後に予約は残らない)
    ///
    /// - Parameter isCurrent: 予約した組成が続いているかどうかの判定
    func prepareReadingState(isCurrent: (UInt64) -> Bool) {
        guard let reservation = self.readingStates.takeReservation() else { return }
        let (tokens, key) = (reservation.tokens, reservation.key)
        guard key.history == self.evaluationHistoryKey, isCurrent(key.composition) else { return }
        let perfStart = ZenzInferencePerf.shared.now()
        defer {
            if perfStart != 0 {
                ZenzInferencePerf.shared.record(ZenzInferencePerf.shared.elapsed(since: perfStart))
                Self.consumeLlamaPerf(on: self.context)
            }
        }
        let base = self.evaluationSource
        var source = base.seqId
        var preparedCount = 0
        if let state = self.readingStates.longestState(prefixing: tokens, limit: tokens.count, key: key) {
            source = state.seqId
            preparedCount = state.tokens.count
        } else if let stablePrefix, stablePrefix.key == key.history, tokens.starts(with: stablePrefix.tokens) {
            source = self.stablePrefixSeqId
            preparedCount = stablePrefix.tokens.count
        }
        let remaining = Array(tokens[preparedCount...])
        guard !remaining.isEmpty, remaining.count <= ZenzReadingStates.maxPreparedTokens,
              let seqId = self.readingStates.takeSequence() else { return }
        let isPrepared = self.clearSequence(seqId)
            && self.copyState(from: source, length: base.length + preparedCount, to: seqId)
            && self.decodeSequence(remaining, position: base.length + preparedCount, seqId: seqId)
            && self.sequencePosition(seqId) == base.length + tokens.count - 1
        // 失敗した場合も含めて、GPUの完了待ちを次の要求へ持ち越さない
        llama_synchronize(self.context)
        guard isPrepared else {
            debug("error: could not prepare the reading state")
            self.discardReadingStates()
            return
        }
        self.readingStates.insert(.init(tokens: tokens, key: key, seqId: seqId))
        ZenzInferencePerf.shared.count {
            $0.readingStatePreparedCount += 1
            $0.inferenceCount += 1
            $0.fedTokenCount += remaining.count
            $0.reusedTokenCount += preparedCount
        }
    }

    /// 指定した組成の先読みの予約のみを取り消す
    func cancelReadingReservation(composition: UInt64) {
        self.readingStates.cancelReservation(composition: composition)
    }

    /// 終了した組成の読みの状態と予約を捨てる
    func releaseReadingStates(composition: UInt64) {
        for seqId in self.readingStates.remove(composition: composition) {
            _ = self.clearSequence(seqId)
        }
    }

    /// 読みの状態と予約のみを捨てる (先読みの失敗を変換の失敗にしないため、他のシーケンスは残す)
    private func discardReadingStates() {
        self.readingStates.removeAll()
        for seqId in self.readingStates.seqIds {
            _ = self.clearSequence(seqId)
        }
    }

    // [Hazkey Community Patch]
    // Nagamochiの訂正履歴 (上流のNeuralRuntime経路をllama.cppの直接呼び出しへ移植)

    /// 読み込んだモデルのファイルの同一性
    var modelFileIdentity: NagamochiHistoryDisk.FileIdentity? {
        self.sharedModel.fileIdentity
    }

    /// 評価の土台
    private enum EvaluationBase {
        case none
        case live
        case checkpoint(id: UInt64, length: Int)
        case userDictionary(serial: UInt64, length: Int, source: ZenzEvaluationHistoryKey, terms: [ZenzaiCheckpointTerm])
    }

    /// 現在の評価の土台の鍵
    var evaluationHistoryKey: ZenzEvaluationHistoryKey {
        guard self.isRecurrent, !self.historySuspended else { return .none }
        switch self.evaluationBase {
        case .none:
            return .none
        case .live:
            return .live(self.liveHistorySerial)
        case .checkpoint(let id, _):
            return .checkpoint(store: self.checkpointStoreSerial, id: id)
        case .userDictionary(let serial, _, _, _):
            return .userDictionary(serial)
        }
    }

    /// 評価の土台の状態があるシーケンスと長さ
    private var evaluationSource: (seqId: llama_seq_id, length: Int) {
        guard !self.historySuspended else { return (self.historySeqId, 0) }
        switch self.evaluationBase {
        case .none:
            return (self.historySeqId, 0)
        case .live:
            return (self.historySeqId, self.historyLength)
        case .checkpoint(_, let length), .userDictionary(_, let length, _, _):
            return (self.checkpointSeqId, length)
        }
    }

    /// 訂正を最新の訂正履歴へ追記する
    ///
    /// 計算かチェックポイントの書き込みに失敗した場合は、最新の訂正履歴と索引と文書の照合を変えない
    ///
    /// - Parameters:
    ///   - records: 追記する記録 (確定順)
    ///   - checkpointContext: 訂正の時点の状態を索引へ記録する場合の周辺の文脈
    /// - Returns: 追記できたかどうか
    /// - Throws: チェックポイントを書き込めなかった場合
    func appendHistory(
        _ records: [KanaKanjiConverter.ZenzaiHistoryRecord],
        checkpointContext: KanaKanjiConverter.ZenzaiCheckpointContext?
    ) throws -> Bool {
        guard let checkpointContext, let correctionCheckpoints = self.correctionCheckpoints else {
            return try self.appendHistory(records, store: nil)
        }
        return try self.appendHistory(records) { checkpoints in
            let documentScopes = self.documentScopes.copy()
            let scopes = checkpointContext.inferDocumentScope
                ? Self.indexConfirmedScopes(records, left: checkpointContext.left, into: documentScopes) : [:]
            try correctionCheckpoints.addingAtomically {
                for checkpoint in checkpoints {
                    try correctionCheckpoints.store(
                        reading: checkpoint.reading, surface: checkpoint.surface, state: checkpoint.state,
                        position: checkpoint.position, context: checkpointContext, scope: scopes[checkpoint.index],
                        aliases: checkpointContext.correctionTerms[checkpoint.index] ?? []
                    )
                }
            }
            self.documentScopes = documentScopes
        }
    }

    // [Hazkey Community Patch]
    /// 保存した一覧と索引から、積み直す訂正の一覧を返す
    ///
    /// 索引が空の場合は、文書の照合も一覧から復元する
    func pendingCorrections(in listed: ZenzCorrectionCheckpoints.Index?) -> ZenzCorrectionCheckpoints.Index? {
        guard let correctionCheckpoints = self.correctionCheckpoints,
              let index = correctionCheckpoints.pendingCorrections(in: listed) else { return nil }
        if correctionCheckpoints.terms.isEmpty, let scopes = index.scopes {
            _ = self.documentScopes.restore(scopes)
        }
        self.documentScopes.reserveScopeIDs(through: index.entries.compactMap(\.scope).filter { $0 < UInt64.max / 2 }.max() ?? 0)
        return index
    }

    // [Hazkey Community Patch]
    /// 語の削除で残した訂正を最新の訂正履歴へ積み直す
    ///
    /// - Parameter entry: 積み直す訂正 (検索キーと文脈を引き継ぐ)
    /// - Returns: 積み直せたか、同じ訂正が既に索引にある場合はtrue
    /// - Throws: チェックポイントを書き込めなかった場合
    func replayCorrection(_ entry: ZenzCorrectionCheckpoints.Entry) throws -> Bool {
        guard let correctionCheckpoints = self.correctionCheckpoints else { return false }
        if correctionCheckpoints.contains(entry.key) { return true }
        return try self.appendHistory([.correction(reading: entry.key.reading, surface: entry.key.surface)]) { checkpoints in
            guard let checkpoint = checkpoints.first else { throw CocoaError(.fileWriteUnknown) }
            try correctionCheckpoints.store(
                entry.key, state: checkpoint.state, position: checkpoint.position,
                bigrams: entry.bigrams, aliases: entry.aliases ?? []
            )
        }
    }

    /// 訂正の時点の状態
    private typealias CorrectionState = (index: Int, reading: String, surface: String, position: Int, state: Data)

    /// 訂正を最新の訂正履歴へ追記する
    ///
    /// - Parameters:
    ///   - records: 追記する記録 (確定順)
    ///   - store: 訂正の時点の状態を索引へ記録する処理 (nilの場合は記録しない)
    private func appendHistory(
        _ records: [KanaKanjiConverter.ZenzaiHistoryRecord], store: (([CorrectionState]) throws -> Void)?
    ) throws -> Bool {
        guard self.isRecurrent, !records.isEmpty else { return false }
        return try self.measureHistoryOperation {
            var tokens: [llama_token] = []
            var correctionEnds: [Int: (index: Int, reading: String, surface: String)] = [:]
            for (index, record) in records.enumerated() {
                let text: String
                switch record {
                case .confirmation(let surface):
                    // 通常の確定を積むと訂正の効果が薄れるため、文書のまとまりの照合にのみ使用する
                    guard Self.isValidHistoryText(surface) else { return false }
                    continue
                case .correction(let reading, let surface):
                    // 検索キーにできない訂正を状態のみへ積まない (検索キーは空白を除くため、元の読みも調べる)
                    guard Self.isValidHistoryText(reading), reading.count <= ZenzaiCheckpointTerm.maxTextLength,
                          !reading.contains(where: \.isNewline),
                          ZenzaiCheckpointTerm(reading: reading, surface: surface).canUseAsDictionaryHistory else { return false }
                    text = ZenzPromptBuilder.correctionHistoryRecord(reading: reading, surface: surface)
                }
                let recordTokens = self.encode(text, addBOS: false, addEOS: true)
                guard recordTokens.count > 1 else { return false }
                tokens.append(contentsOf: recordTokens)
                if store != nil, case .correction(let reading, let surface) = record {
                    correctionEnds[tokens.count] = (index, reading, surface)
                }
            }
            guard !tokens.isEmpty else { return false }
            let baseLength = self.historyLength
            let staging = self.historyStagingSeqId
            guard baseLength < Int(Int32.max) - Int(self.n_len) - tokens.count,
                  self.clearSequenceOrReset(staging) else { return false }
            // 成功時は交換前の最新の訂正履歴、失敗時は途中まで進んだ状態を消す
            defer { _ = self.clearSequenceOrReset(self.historyStagingSeqId) }
            guard self.copyState(from: self.historySeqId, length: baseLength, to: staging) else { return false }
            var checkpoints: [CorrectionState] = []
            var lowerBound = 0
            for boundary in Set(correctionEnds.keys).union([tokens.count]).sorted() {
                for start in stride(from: lowerBound, to: boundary, by: Int(self.n_len)) {
                    let end = min(start + Int(self.n_len), boundary)
                    guard self.decodeSequence(Array(tokens[start..<end]), position: baseLength + start, seqId: staging),
                          self.sequencePosition(staging) == baseLength + end - 1 else {
                        debug("error: could not decode the correction history")
                        return false
                    }
                }
                if let record = correctionEnds[boundary] {
                    if let state = self.snapshotSequence(staging) {
                        checkpoints.append((record.index, record.reading, record.surface, baseLength + boundary, state))
                    } else {
                        NSLog("Could not save the state of a Nagamochi correction")
                    }
                }
                lowerBound = boundary
            }
            try store?(checkpoints)
            // チェックポイントを書き込めた場合にのみ最新の訂正履歴を進める
            self.historyStagingSeqId = self.historySeqId
            self.historySeqId = staging
            self.historyLength = baseLength + tokens.count
            self.liveHistorySerial = ZenzHistorySerial.next()
            return true
        }
    }

    private static func indexConfirmedScopes(
        _ records: [KanaKanjiConverter.ZenzaiHistoryRecord], left: String, into documentScopes: GooseDocumentScopes
    ) -> [Int: UInt64] {
        var scopes: [Int: UInt64] = [:]
        var context = left
        var pending = ""
        for (index, record) in records.enumerated() {
            switch record {
            case .confirmation(let surface):
                pending += surface
            case .correction(_, let surface):
                if !pending.isEmpty {
                    _ = documentScopes.append(left: context, surface: pending)
                    context = String((context + pending).suffix(40))
                    pending = ""
                }
                scopes[index] = documentScopes.append(left: context, surface: surface)
                context = String((context + surface).suffix(40))
            }
        }
        if !pending.isEmpty {
            _ = documentScopes.append(left: context, surface: pending)
        }
        return scopes
    }

    private static func isValidHistoryText(_ text: String) -> Bool {
        !text.isEmpty && !text.unicodeScalars.contains(where: { (0xEE00...0xEE08).contains($0.value) })
    }

    /// 最新の訂正履歴の状態を書き出す (空の場合はnil)
    func snapshotCorrectionHistory() -> Data? {
        guard self.isRecurrent, self.historyLength > 0 else { return nil }
        return self.measureHistoryOperation { self.snapshotSequence(self.historySeqId) }
    }

    /// 書き出した最新の訂正履歴を、空の訂正履歴へ読み込む
    func restoreCorrectionHistory(_ data: Data) -> Bool {
        guard self.isRecurrent, self.historyLength == 0, !data.isEmpty else { return false }
        return self.measureHistoryOperation {
            let staging = self.historyStagingSeqId
            guard self.clearSequenceOrReset(staging) else { return false }
            defer { _ = self.clearSequenceOrReset(self.historyStagingSeqId) }
            guard self.restoreSequence(data, into: staging) else { return false }
            let last = self.sequencePosition(staging)
            guard last >= 0, last < Int(Int32.max) - Int(self.n_len) - 1 else { return false }
            self.historyStagingSeqId = self.historySeqId
            self.historySeqId = staging
            self.historyLength = last + 1
            self.liveHistorySerial = ZenzHistorySerial.next()
            self.evaluationBase = .live
            return true
        }
    }

    /// チェックポイントの索引を開く
    ///
    /// - Returns: 指定の場所の索引を使用する場合はtrue (再帰型でないモデルと、別の場所を開いている場合はfalse)
    func configureCorrectionCheckpoints(directoryURL: URL, compressesStates: Bool) throws -> Bool {
        guard self.isRecurrent else { return false }
        if let existing = self.correctionCheckpoints {
            return existing.directoryURL == directoryURL
        }
        self.correctionCheckpoints = try ZenzCorrectionCheckpoints(
            directoryURL: directoryURL, livePosition: self.historyLength, scopes: self.documentScopes,
            compressesStates: compressesStates
        )
        self.checkpointStoreSerial = ZenzHistorySerial.next()
        return true
    }

    func flushCorrectionCheckpoints(includeNewScopes: Bool) throws {
        try self.correctionCheckpoints?.flush(scopes: self.documentScopes, includeNewScopes: includeNewScopes)
    }

    var checkpointTerms: Set<ZenzaiCheckpointTerm> {
        self.correctionCheckpoints?.terms ?? []
    }

    /// 訂正履歴を使用しない評価へ切り替える
    func selectNoHistory() -> ZenzHistorySelection {
        if self.isRecurrent {
            self.evaluationBase = .none
        }
        return .init()
    }

    /// 文脈と語に対応する評価の土台を選ぶ
    ///
    /// 過去の訂正と一致しなければ履歴なしを土台にし、必要に応じて語を後ろへ再生する
    func selectHistoryCheckpoint(
        reading: String,
        context: KanaKanjiConverter.ZenzaiCheckpointContext?,
        learnedTerms: Set<ZenzaiCheckpointTerm>,
        userDictionaryTerms: [ZenzaiCheckpointTerm],
        learnedCorrectionTerms: [ZenzaiCheckpointTerm]
    ) -> ZenzHistorySelection {
        guard self.isRecurrent else { return .init() }
        return self.measureHistoryOperation {
            var match: ZenzCorrectionCheckpoints.Entry?
            if let context, let store = self.correctionCheckpoints {
                match = context.useLearnedCandidates
                    ? store.select(
                        terms: learnedTerms, context: context, scopes: self.documentScopes,
                        competingReadings: Set(userDictionaryTerms.map(\.reading))
                    )
                    : store.select(reading: reading, context: context, scopes: self.documentScopes)
            }
            let plan = ZenzHistoryPlan(
                matchedTerms: match.map { [$0.key.term] + ($0.aliases ?? []) },
                matchedPosition: match?.position,
                lastLength: self.historyLength,
                learnedTerms: learnedTerms,
                userDictionaryTerms: userDictionaryTerms,
                learnedCorrectionTerms: learnedCorrectionTerms,
                checkpointTerms: self.checkpointTerms
            )
            return self.applyHistoryPlan(plan, match: plan.matched ? match : nil)
        }
    }

    private func applyHistoryPlan(
        _ plan: ZenzHistoryPlan, match: ZenzCorrectionCheckpoints.Entry?
    ) -> ZenzHistorySelection {
        let checkpoint = plan.usesCheckpoint ? match : nil
        var selection = ZenzHistorySelection(
            matched: plan.matched, restored: checkpoint != nil, preferredLearnedTerms: plan.preferredLearnedTerms
        )
        // 同じ訂正でも、後から別の訂正を追記すると土台が最新の状態からチェックポイントへ変わるため、鍵の全体で比較する
        let source: ZenzEvaluationHistoryKey = if let checkpoint {
            .checkpoint(store: self.checkpointStoreSerial, id: checkpoint.id)
        } else {
            plan.matched ? .live(self.liveHistorySerial) : .none
        }
        let isAlreadySelected = if case .userDictionary(_, _, let current, let terms) = self.evaluationBase {
            current == source && terms == plan.hints
        } else {
            self.evaluationHistoryKey == source && plan.hints.isEmpty
        }
        if !isAlreadySelected {
            guard self.selectBase(checkpoint: checkpoint, usesLatest: plan.matched) else { return self.selectNoHistory() }
            if !plan.hints.isEmpty {
                let length = checkpoint?.position ?? (plan.matched ? self.historyLength : 0)
                if checkpoint != nil || length == 0
                    || self.copyState(from: self.historySeqId, length: length, to: self.checkpointSeqId),
                   let end = self.replayTerms(plan.hints, position: length) {
                    self.evaluationBase = .userDictionary(
                        serial: ZenzHistorySerial.next(), length: end, source: source, terms: plan.hints
                    )
                } else if !self.selectBase(checkpoint: checkpoint, usesLatest: plan.matched) {
                    // 途中まで進んだ再生の状態は使用しない
                    return self.selectNoHistory()
                }
            }
        }
        if case .userDictionary(_, _, _, let terms) = self.evaluationBase {
            selection.userDictionaryTerms = terms
        }
        selection.checkpointID = self.evaluationHistoryKey
        return selection
    }

    /// 語を再生する前の評価の土台を選ぶ
    ///
    /// - Parameters:
    ///   - checkpoint: 復元するチェックポイント
    ///   - usesLatest: チェックポイントを復元しない場合に、最新の訂正履歴を使用するかどうか (falseは履歴なし)
    private func selectBase(checkpoint: ZenzCorrectionCheckpoints.Entry?, usesLatest: Bool) -> Bool {
        guard self.clearSequenceOrReset(self.checkpointSeqId) else { return false }
        if let checkpoint { return self.useCheckpoint(checkpoint) }
        self.evaluationBase = usesLatest ? .live : .none
        return true
    }

    /// チェックポイントの状態を復元して評価の土台にする
    ///
    /// 復元できない記録は索引から除く
    private func useCheckpoint(_ entry: ZenzCorrectionCheckpoints.Entry) -> Bool {
        guard let store = self.correctionCheckpoints, let state = store.load(entry),
              self.restoreSequence(state, into: self.checkpointSeqId),
              self.sequencePosition(self.checkpointSeqId) == entry.position - 1 else {
            self.correctionCheckpoints?.remove(entry.key)
            _ = self.clearSequenceOrReset(self.checkpointSeqId)
            return false
        }
        self.evaluationBase = .checkpoint(id: entry.id, length: entry.position)
        return true
    }

    private func replayTerms(_ terms: [ZenzaiCheckpointTerm], position: Int) -> Int? {
        let tokens = terms.flatMap {
            self.encode(
                ZenzPromptBuilder.correctionHistoryRecord(reading: $0.reading, surface: $0.surface),
                addBOS: false, addEOS: true
            )
        }
        let end = position + tokens.count
        guard !tokens.isEmpty, tokens.count <= Int(self.n_len), end < Int(Int32.max) - Int(self.n_len),
              self.decodeSequence(tokens, position: position, seqId: self.checkpointSeqId),
              self.sequencePosition(self.checkpointSeqId) == end - 1 else {
            return nil
        }
        return end
    }

    /// メモリ上の訂正履歴と索引を捨てる (ファイルは変更しない)
    func discardCorrectionHistory() {
        guard self.isRecurrent else { return }
        self.clearAllSequences()
        self.correctionCheckpoints?.discardInMemory()
        self.correctionCheckpoints = nil
        self.documentScopes = GooseDocumentScopes()
        self.lostCorrectionHistory = false
    }

    func consumeLostCorrectionHistory() -> Bool {
        defer { self.lostCorrectionHistory = false }
        return self.lostCorrectionHistory
    }

    /// 選んだ土台を変えずに、訂正履歴を使用しないで推論する
    func withoutHistory<T>(_ body: () -> T) -> T {
        let previous = self.historySuspended
        self.historySuspended = true
        defer { self.historySuspended = previous }
        return body()
    }

    /// 計測有効時に訂正履歴の処理の時間とllama.cppの計測値を回収する
    private func measureHistoryOperation<T>(_ body: () throws -> T) rethrows -> T {
        let perfStart = ZenzInferencePerf.shared.now()
        defer {
            if perfStart != 0 {
                let elapsed = ZenzInferencePerf.shared.elapsed(since: perfStart)
                ZenzInferencePerf.shared.count {
                    $0.checkpointNanoseconds &+= elapsed
                    $0.checkpointCount += 1
                }
                Self.consumeLlamaPerf(on: self.context)
            }
        }
        return try body()
    }

    /// シーケンスの状態を全て消す
    ///
    /// - Parameter seqId: 消すシーケンス
    /// - Returns: 消せたかどうか
    ///
    /// - Note: [Hazkey Community Patch]
    ///   Nagamochiの訂正履歴 (Linux)
    private func clearSequence(_ seqId: llama_seq_id) -> Bool {
        let memory = llama_get_memory(self.context)
        return Self.measureMemorySequenceOperation {
            llama_memory_seq_rm(memory, seqId, 0, -1)
        }
    }

    /// シーケンスを消し、消せない場合は全シーケンスと訂正履歴を消す
    ///
    /// - Note: [Hazkey Community Patch]
    ///   Nagamochiの訂正履歴 (Linux)
    private func clearSequenceOrReset(_ seqId: llama_seq_id) -> Bool {
        if self.clearSequence(seqId) {
            return true
        }
        self.clearAllSequences()
        return false
    }

    /// 長さのある状態を空のシーケンスへ複写する
    ///
    /// - Note: [Hazkey Community Patch]
    ///   Nagamochiの訂正履歴 (Linux)
    private func copyState(from source: llama_seq_id, length: Int, to destination: llama_seq_id) -> Bool {
        guard length > 0 else { return true }
        let memory = llama_get_memory(self.context)
        Self.measureMemorySequenceOperation { llama_memory_seq_cp(memory, source, destination, 0, -1) }
        return self.sequencePosition(destination) == length - 1
    }

    /// 再帰型モデルの全シーケンスと関連する記録を消す
    ///
    /// シーケンスを消せなかった場合の後始末に使用する
    ///
    /// - Note: [Hazkey Community Patch]
    ///   Nagamochiの訂正履歴 (Linux)
    private func clearAllSequences() {
        let memory = llama_get_memory(self.context)
        for seqId in [
            self.evalSeqId, self.inputPredictionSeqId, self.stablePrefixSeqId,
            self.historySeqId, self.historyStagingSeqId, self.checkpointSeqId,
        ] + self.readingStates.seqIds {
            _ = Self.measureMemorySequenceOperation { llama_memory_seq_rm(memory, seqId, 0, -1) }
        }
        self.forgetSequenceStates()
    }

    /// シーケンスの状態が無くなった後の記録を初期化する
    ///
    /// 索引はファイルを残すためにそのままにし、呼び出し側が開き直す
    ///
    /// - Note: [Hazkey Community Patch]
    ///   Nagamochiの訂正履歴 (Linux)
    private func forgetSequenceStates() {
        self.prevInputBySeq = [:]
        self.stablePrefix = nil
        self.readingStates.removeAll()
        if self.historyLength > 0 {
            self.lostCorrectionHistory = true
        }
        self.historyLength = 0
        self.liveHistorySerial = ZenzHistorySerial.next()
        self.checkpointStoreSerial = ZenzHistorySerial.next()
        self.evaluationBase = .live
    }

    /// シーケンスの最後の位置を返す
    ///
    /// - Parameter seqId: 調べるシーケンス
    /// - Returns: 最後の位置 (空なら-1)
    ///
    /// - Note: [Hazkey Community Patch]
    ///   Nagamochiの訂正履歴 (Linux)
    private func sequencePosition(_ seqId: llama_seq_id) -> Int {
        let memory = llama_get_memory(self.context)
        return Int(Self.measureMemorySequenceOperation { llama_memory_seq_pos_max(memory, seqId) })
    }

    /// トークン列を指定した位置からシーケンスへ読ませる
    ///
    /// ロジットは使用しないため最後のトークンのみで計算する
    ///
    /// - Parameters:
    ///   - tokens: 読ませるトークン列 (バッチの大きさ以下)
    ///   - position: 先頭のトークンの位置
    ///   - seqId: 読ませるシーケンス
    /// - Returns: 読ませられたかどうか
    ///
    /// - Note: [Hazkey Community Patch]
    ///   Nagamochiの訂正履歴 (Linux)
    private func decodeSequence(_ tokens: [llama_token], position: Int, seqId: llama_seq_id) -> Bool {
        guard !tokens.isEmpty, tokens.count <= Int(self.n_len) else { return false }
        self.batch.n_tokens = 0
        for (offset, token) in tokens.enumerated() {
            llama_batch_add(&self.batch, token, llama_pos(position + offset), [seqId], logits: offset == tokens.count - 1)
        }
        return llama_decode(self.context, self.batch) == 0
    }

    /// シーケンスの状態を書き出す
    ///
    /// - Parameter seqId: 書き出すシーケンス
    /// - Returns: 状態のバイト列 (空・上限超え・書き出し失敗の場合はnil)
    ///
    /// - Note: [Hazkey Community Patch]
    ///   Nagamochiの訂正履歴 (Linux)
    private func snapshotSequence(_ seqId: llama_seq_id) -> Data? {
        let size = llama_state_seq_get_size(self.context, seqId)
        guard size > 0, size <= NagamochiHistoryDisk.maxStateSize else { return nil }
        var data = Data(count: size)
        let written = data.withUnsafeMutableBytes {
            llama_state_seq_get_data(self.context, $0.bindMemory(to: UInt8.self).baseAddress, size, seqId)
        }
        return written == size ? data : nil
    }

    /// 書き出した状態をシーケンスへ読み込む
    ///
    /// llama.cppの状態形式が変わって読めない場合は0が返るため、読み込んだバイト数で成否を判定する
    ///
    /// - Parameters:
    ///   - state: 書き出した状態
    ///   - seqId: 読み込むシーケンス
    /// - Returns: 全て読み込めたかどうか
    ///
    /// - Note: [Hazkey Community Patch]
    ///   Nagamochiの訂正履歴 (Linux)
    private func restoreSequence(_ state: Data, into seqId: llama_seq_id) -> Bool {
        guard !state.isEmpty else { return false }
        let read = state.withUnsafeBytes {
            llama_state_seq_set_data(self.context, $0.bindMemory(to: UInt8.self).baseAddress, state.count, seqId)
        }
        return read == state.count
    }

    /// 候補一覧用の評価で前回計算したロジット行を再利用する計画
    ///
    /// - Note: [Hazkey Community Patch]
    struct RichLogitsReusePlan: Equatable {
        /// この位置からモデルに読ませる (これより前はKVキャッシュに残す)
        var feedStart: Int
    }

    /// 候補一覧用の評価で、前回の評価のロジット行を再利用できる範囲を決める
    ///
    /// 位置pのロジット行は先頭から位置pまでのトークンのみで決まるため、トークン列が実際に一致した長さまでは前回の行をそのまま使用できる
    ///
    /// 前回の行は前回のロジットの開始位置以降にしかないため、今回の開始位置がそれより前なら再利用しない
    ///
    /// - Parameters:
    ///   - previousTokens: 前回の評価で読ませたトークン列 (KVキャッシュの内容と一致していること)
    ///   - previousLogitsStart: 前回の評価でロジットを計算した開始位置
    ///   - tokens: 今回読ませるトークン列
    ///   - logitsStart: 今回ロジットが必要な開始位置
    /// - Returns: 再利用できる行が1つもない場合はnil
    static func richLogitsReusePlan(
        previousTokens: [llama_token],
        previousLogitsStart: Int,
        tokens: [llama_token],
        logitsStart: Int
    ) -> RichLogitsReusePlan? {
        guard previousLogitsStart <= logitsStart, logitsStart >= 0 else {
            return nil
        }
        let matched = min(previousTokens.commonPrefix(with: tokens).count, tokens.count)
        guard matched > logitsStart else {
            return nil
        }
        return RichLogitsReusePlan(feedStart: matched)
    }

    /// 候補一覧用の評価のロジット行を再利用する機能が有効か
    ///
    /// HAZKEY_ZENZAI_RICH_LOGITS_REUSE=0で無効になる (再利用した場合としない場合で結果が同じことの確認用)
    ///
    /// テストがプロセス内で切り替えるため、評価のたびに読む
    private static var richLogitsReuseEnabled: Bool {
        guard let value = getenv("HAZKEY_ZENZAI_RICH_LOGITS_REUSE") else {
            return true
        }
        return String(cString: value) != "0"
    }

    private func getLogits(
        tokens: [llama_token],
        logits_start_index: Int = 0,
        seqId: llama_seq_id = 0,
        isRichEvaluation: Bool = false,
        stablePrefixCount: Int? = nil
    ) -> UnsafeMutablePointer<Float>? {
        let perfStart = ZenzInferencePerf.shared.enabled ? DispatchTime.now().uptimeNanoseconds : 0
        defer {
            if perfStart != 0 {
                let elapsed = DispatchTime.now().uptimeNanoseconds - perfStart
                ZenzInferencePerf.shared.record(elapsed)
                if isRichEvaluation {
                    ZenzInferencePerf.shared.count {
                        $0.richInferenceNanoseconds &+= elapsed
                    }
                }
                // [Hazkey Community Patch]
                // llama.cppの計測値を回収する
                Self.consumeLlamaPerf(on: self.context)
            }
        }
        // [Hazkey Community Patch]
        // バッチとKVキャッシュに収まらない入力は、領域外へ書き込む前に拒否する
        // (バッチは上限のトークン数分しか確保していない)
        guard tokens.count <= Int(n_len), tokens.count <= Int(llama_n_ctx(context)) else {
            debug("error: \(tokens.count) tokens exceed the batch or the KV cache size")
            return nil
        }
        // [Hazkey Community Patch]
        // 再帰型モデル (Nagamochi) はKVキャッシュの部分削除と複写ができないため別経路で推論する
        if self.isRecurrent {
            return self.getRecurrentLogits(
                tokens: tokens,
                logitsStart: logits_start_index,
                seqId: seqId,
                isRichEvaluation: isRichEvaluation,
                stablePrefixCount: stablePrefixCount
            )
        }
        // [Hazkey Community Patch]
        // 候補一覧用の評価のロジット行は、評価用シーケンスの直前の推論が候補一覧用の評価だった場合のみ再利用する
        // 評価用シーケンスの推論はKVキャッシュと直前の入力を書き換えるため、再利用の記録を先に捨てる
        // (入力予測用シーケンスの推論は評価用シーケンスを書き換えないため、記録を残す)
        // 候補一覧用の評価でない推論と、再利用を無効にした場合は、行を保持せず領域も解放する
        let currentPrevInput = self.prevInputBySeq[seqId] ?? []
        let richLogits = self.richLogitsRows.beginInference(
            isEvaluationSequence: seqId == evalSeqId,
            isRichEvaluation: isRichEvaluation,
            reuseEnabled: Self.richLogitsReuseEnabled,
            kvTokens: currentPrevInput,
            tokens: tokens,
            logitsStart: logits_start_index
        )
        let reusePlan = richLogits.reusePlan

        var effectivePrevInput = currentPrevInput

        // [Hazkey Community Patch]
        // もう一方のシーケンスの方が長い接頭辞一致を持つ場合はKVキャッシュを写して再利用する
        // (ロジット行を再利用する場合は、自分のシーケンスがロジットの開始位置より先まで一致しているため写さない)
        let otherSeqId: llama_seq_id? = if seqId == evalSeqId {
            inputPredictionSeqId
        } else if seqId == inputPredictionSeqId {
            evalSeqId
        } else {
            nil
        }
        let memory = llama_get_memory(self.context)
        if reusePlan == nil, let otherSeqId, let otherPrevInput = self.prevInputBySeq[otherSeqId] {
            let currentPrefix = currentPrevInput.commonPrefix(with: tokens).count
            let otherPrefix = otherPrevInput.commonPrefix(with: tokens).count
            if otherPrefix > currentPrefix {
                let copiedPrefixCount = min(otherPrefix, logits_start_index)
                if copiedPrefixCount > 0 {
                    _ = Self.measureMemorySequenceOperation { llama_memory_seq_rm(memory, seqId, 0, -1) }
                    Self.measureMemorySequenceOperation { llama_memory_seq_cp(memory, otherSeqId, seqId, 0, llama_pos(copiedPrefixCount)) }
                    effectivePrevInput = otherPrevInput
                }
            }
        }

        // Manage KV cache: remove entries that differ from previous input
        let prefixCacheCount: Int
        do {
            let pos_max = Self.measureMemorySequenceOperation { llama_memory_seq_pos_max(memory, seqId) }
            debug("pos max:", pos_max, "prevInput count:", effectivePrevInput.count, "tokens count:", tokens.count)
            let commonTokens = effectivePrevInput.commonPrefix(with: tokens)
            // Remove KV cache from position commonTokens.count onwards to recompute divergent part
            // removed range: [llama_pos(commonTokens.count), inf)
            prefixCacheCount = reusePlan?.feedStart ?? min(commonTokens.count, logits_start_index)
            _ = Self.measureMemorySequenceOperation { llama_memory_seq_rm(memory, seqId, llama_pos(prefixCacheCount), -1) }
            debug("new pos max:", Self.measureMemorySequenceOperation { llama_memory_seq_pos_max(memory, seqId) }, "commonTokens:", commonTokens.count)
        }
        self.batch.n_tokens = 0
        for i in tokens.indices.dropFirst(prefixCacheCount) {
            llama_batch_add(&self.batch, tokens[i], Int32(i), [seqId], logits: logits_start_index <= i)
        }
        // [Hazkey Community Patch]
        // 評価 (全ての位置で前回のロジット行を再利用する場合はモデルを実行しない)
        if self.batch.n_tokens > 0, llama_decode(context, self.batch) != 0 {
            debug("llama_decode() failed")
            // [Hazkey Community Patch]
            // 失敗時は処理済みの部分がKVキャッシュに残り得るため、読ませる前の状態に揃え、
            // 直前の入力もKVキャッシュの内容と一致させる (古い入力のままだと、次の推論が欠けた位置を再利用する)
            _ = Self.measureMemorySequenceOperation { llama_memory_seq_rm(memory, seqId, llama_pos(prefixCacheCount), -1) }
            self.prevInputBySeq[seqId] = Array(tokens.prefix(prefixCacheCount))
            return nil
        }
        let reusedTokenCount = reusePlan.map { $0.feedStart - logits_start_index } ?? 0
        if reusedTokenCount > 0 {
            ZenzInferencePerf.shared.addRichLogitsReusedTokens(reusedTokenCount)
        }
        ZenzInferencePerf.shared.count {
            if self.batch.n_tokens > 0 {
                $0.inferenceCount += 1
            }
            $0.fedTokenCount += tokens.count - prefixCacheCount
            $0.reusedTokenCount += prefixCacheCount
            if isRichEvaluation {
                $0.richInferenceCount += 1
                $0.richFedTokenCount += tokens.count - prefixCacheCount
                $0.richReusedTokenCount += reusedTokenCount
                if reusePlan != nil && prefixCacheCount == tokens.count {
                    $0.richFullyReusedCount += 1
                }
            }
        }
        // update cached input for next call (for KV cache management)
        self.prevInputBySeq[seqId] = tokens
        guard richLogits.keepsRows, logits_start_index < tokens.count else {
            return llama_get_logits(context)
        }
        // [Hazkey Community Patch]
        // 候補一覧用の評価のロジット行を自前の領域へ集め、次の候補一覧用の評価で再利用する
        // 行の並びはllama_get_logitsと同じ (ロジットの開始位置の行が先頭) で、呼び出し側の添字計算は変わらない
        let freshStart = max(prefixCacheCount, logits_start_index)
        let reusedRows: RichLogitsRowStore.ReusedRows? = richLogits.previousLogitsStart.map {
            .init(previousLogitsStart: $0, rowCount: freshStart - logits_start_index)
        }
        return self.richLogitsRows.assemble(
            tokens: tokens,
            logitsStart: logits_start_index,
            reusedRows: reusedRows,
            freshRows: freshStart < tokens.count ? llama_get_logits(context) : nil
        )
    }

    func normalizeForModel(_ text: String) -> String {
        if self.isJinenModel {
            // [Hazkey Community Patch]
            // jinen (Qwen3) 系はNFKC正規化済みテキストで学習されているためzenz用の空白置換や改行削除は適用しない
            return text.hazkeyNFKC
        }
        return self.preprocessText(text: text)
    }

    /// 読み込んだモデルが再帰型 (RWKV-7等のNagamochi) かどうか
    ///
    /// - Note: [Hazkey Community Patch]
    var isRecurrent: Bool {
        self.sharedModel.isRecurrent
    }

    /// モデルがjinen (Qwen3) 系かどうか
    ///
    /// GGUFのgeneral.architectureがqwen3の場合にtrueになる
    ///
    /// jinen-v2系はNFKC前提、BOSなし、条件トークンなしで学習されているため、zenzとは異なる前処理と符号化を使用する
    ///
    /// - Note: [Hazkey Community Patch]
    var isJinenModel: Bool {
        self.sharedModel.architecture == "qwen3"
    }

    func encodeEvaluationPrompt(
        _ prompt: String,
        memoizationCache: ZenzaiMemoizationCache
    ) -> [llama_token] {
        if let cached = memoizationCache.cachedEvaluationPromptTokens(for: prompt) {
            return cached
        }
        // [Hazkey Community Patch]
        // jinen (Qwen3) 系はBOSを付けずに学習されているため符号化時にBOSを付けず、zenzは従来どおりBOSを付ける
        let tokens = self.encode(prompt, addBOS: !self.isJinenModel, addEOS: false)
        memoizationCache.cacheEvaluationPromptTokens(tokens, for: prompt)
        return tokens
    }

    func encode(_ text: String, addBOS: Bool, addEOS: Bool = false) -> [llama_token] {
        // [Hazkey Community Patch]
        // zenzは従来の前処理のまま符号化し、jinenはNFKC正規化をかけて符号化する
        self.tokenize(text: self.normalizeForModel(text), add_bos: addBOS, add_eos: addEOS)
    }

    func encodeRaw(_ text: String, addBOS: Bool, addEOS: Bool = false) -> [llama_token] {
        self.tokenize(text: text, add_bos: addBOS, add_eos: addEOS)
    }

    /// 候補評価で一度に読ませられるトークン数の上限
    ///
    /// バッチとKVキャッシュの小さい方
    ///
    /// - Note: [Hazkey Community Patch]
    var maxEvaluationTokenCount: Int {
        min(Int(self.n_len), Int(llama_n_ctx(self.context)))
    }

    /// 候補評価用のシーケンスでロジットを計算する
    ///
    /// - Parameters:
    ///   - tokens: 読ませるトークン列
    ///   - startOffset: ロジットを計算する開始位置
    ///   - isRichEvaluation: 候補一覧用の評価かどうか
    ///   - stablePrefixCount: 打鍵の間で変わらない接頭辞のトークン数 (再帰型モデルのみ使用する)
    /// - Returns: ロジットの開始位置の行を先頭とするロジット (失敗時はnil)
    ///
    /// - Note: [Hazkey Community Patch]
    func evaluationLogits(
        tokens: [llama_token],
        startOffset: Int,
        isRichEvaluation: Bool = false,
        stablePrefixCount: Int? = nil
    ) -> UnsafeMutablePointer<Float>? {
        self.getLogits(
            tokens: tokens,
            logits_start_index: startOffset,
            seqId: evalSeqId,
            isRichEvaluation: isRichEvaluation,
            stablePrefixCount: stablePrefixCount
        )
    }

    /// 評価用プロンプトのうち打鍵の間で変わらない接頭辞のトークン数を返す
    ///
    /// 接頭辞のみを符号化したトークン列がプロンプト全体のトークン列の先頭と一致する場合のみ返す
    ///
    /// - Parameters:
    ///   - prompt: 評価用プロンプト
    ///   - promptTokens: プロンプト全体のトークン列
    ///   - memoizationCache: 符号化結果のキャッシュ
    /// - Returns: 接頭辞のトークン数 (再帰型モデル以外・短すぎる・一致しない場合はnil)
    ///
    /// - Note: [Hazkey Community Patch]
    ///   Nagamochiの固定接頭辞のチェックポイント
    func stablePrefixTokenCount(
        prompt: String,
        promptTokens: [llama_token],
        memoizationCache: ZenzaiMemoizationCache
    ) -> Int? {
        guard self.isRecurrent, let prefix = ZenzPromptBuilder.recurrentStablePrefix(of: prompt) else {
            return nil
        }
        let prefixTokens = self.encodeEvaluationPrompt(prefix, memoizationCache: memoizationCache)
        guard prefixTokens.count >= Self.minimumStablePrefixTokens,
              prefixTokens.count < promptTokens.count,
              promptTokens.starts(with: prefixTokens) else {
            return nil
        }
        return prefixTokens.count
    }

    func inputPredictionLogits(tokens: [llama_token], startOffset: Int) -> UnsafeMutablePointer<Float>? {
        self.getLogits(tokens: tokens, logits_start_index: startOffset, seqId: inputPredictionSeqId)
    }

    /// 前置きの後に続く2つのトークン列の対数確率を、1回の推論で求める
    ///
    /// 共通の先頭のトークンは差が出ないため、対数確率に含めない
    ///
    /// 評価用のシーケンスは変更せず、先頭が一致する範囲のみをKVキャッシュから写して使用する
    ///
    /// - Parameters:
    ///   - first: 前置きを含むトークン列
    ///   - second: 前置きを含むトークン列 (firstと少なくとも先頭の1トークンが一致する)
    /// - Returns: それぞれの、共通の先頭より後ろの対数確率の合計。推論に失敗した場合はnil
    ///
    /// - Note: [Hazkey Community Patch]
    func continuationScores(_ first: [llama_token], _ second: [llama_token]) -> (Float, Float)? {
        let commonCount = first.commonPrefix(with: second).count
        let sequences: [(id: llama_seq_id, tokens: [llama_token])] = [(self.inputPredictionSeqId, first), (self.readingScoreSeqId, second)]
        let fedCount = sequences.reduce(commonCount) { $0 + max(0, $1.tokens.count - 1 - commonCount) }
        guard commonCount > 0, fedCount <= Int(self.n_len) else { return nil }
        let perfStart = ZenzInferencePerf.shared.enabled ? DispatchTime.now().uptimeNanoseconds : 0
        defer {
            if perfStart != 0 {
                ZenzInferencePerf.shared.record(DispatchTime.now().uptimeNanoseconds - perfStart)
                Self.consumeLlamaPerf(on: self.context)
            }
        }

        let memory = llama_get_memory(self.context)
        let cachedCount = min((self.prevInputBySeq[self.evalSeqId] ?? []).commonPrefix(with: first).count, commonCount - 1)
        func clear() {
            for sequence in sequences {
                _ = Self.measureMemorySequenceOperation { llama_memory_seq_rm(memory, sequence.id, 0, -1) }
            }
            self.prevInputBySeq[self.inputPredictionSeqId] = nil
        }
        clear()
        defer { clear() }
        if cachedCount > 0 {
            for sequence in sequences {
                Self.measureMemorySequenceOperation {
                    llama_memory_seq_cp(memory, self.evalSeqId, sequence.id, 0, llama_pos(cachedCount))
                }
            }
        }

        // ロジットの行は、共通の先頭の最後のトークン、firstの続き、secondの続きの順に並ぶ
        self.batch.n_tokens = 0
        for index in cachedCount ..< commonCount {
            llama_batch_add(&self.batch, first[index], Int32(index), sequences.map(\.id), logits: index == commonCount - 1)
        }
        for sequence in sequences {
            for index in commonCount ..< max(commonCount, sequence.tokens.count - 1) {
                llama_batch_add(&self.batch, sequence.tokens[index], Int32(index), [sequence.id], logits: true)
            }
        }
        guard llama_decode(self.context, self.batch) == 0, let logits = llama_get_logits(self.context) else { return nil }
        ZenzInferencePerf.shared.count {
            $0.inferenceCount += 1
            $0.fedTokenCount += fedCount - cachedCount
            $0.reusedTokenCount += cachedCount
        }

        var firstRow = 1
        let scores = sequences.map { sequence in
            var score: Float = 0
            for index in commonCount ..< max(commonCount, sequence.tokens.count) {
                let row = index == commonCount ? 0 : firstRow + index - commonCount - 1
                score += Self.logSoftmax(logits + row * self.vocabSize, count: self.vocabSize, at: Int(sequence.tokens[index]))
            }
            firstRow += max(0, sequence.tokens.count - 1 - commonCount)
            return score
        }
        return (scores[0], scores[1])
    }

    private static func logSoftmax(_ logits: UnsafePointer<Float>, count: Int, at index: Int) -> Float {
        let row = UnsafeBufferPointer(start: logits, count: count)
        var maximum = -Float.infinity
        for value in row where value > maximum { maximum = value }
        var sum: Float = 0
        for value in row { sum += expf(value - maximum) }
        return row[index] - maximum - logf(sum)
    }

    /// - Note: [Hazkey Community Patch]
    var vocabSize: Int {
        Int(llama_vocab_n_tokens(self.sharedModel.vocab))
    }

    var eosToken: llama_token {
        llama_vocab_eos(self.sharedModel.vocab)
    }

    func decodeTokens(_ tokens: [llama_token]) -> String {
        let cchars: [CChar] = tokens.flatMap(self.tokenToPiece)
        let data = Data(cchars.map { UInt8(bitPattern: $0) })
        return String(data: data, encoding: .utf8) ?? ""
    }

    /// - Note: [Hazkey Community Patch]
    private func llama_batch_add(_ batch: inout llama_batch, _ id: llama_token, _ pos: llama_pos, _ seq_ids: [llama_seq_id], logits: Bool) {
        batch.token   [Int(batch.n_tokens)] = id
        batch.pos     [Int(batch.n_tokens)] = pos
        batch.n_seq_id[Int(batch.n_tokens)] = Int32(seq_ids.count)
        for i in 0..<seq_ids.count {
            batch.seq_id[Int(batch.n_tokens)]![Int(i)] = seq_ids[i]
        }
        batch.logits  [Int(batch.n_tokens)] = logits ? 1 : 0
        batch.n_tokens += 1
    }

    private func preprocessText(text: String) -> String {
        // replace space into ideographic space (\u3000) for zenz tokenizer
        // replace newline into null for zenz tokenizer
        text.replacingOccurrences(of: " ", with: "\u{3000}").replacingOccurrences(of: "\n", with: "")
    }
    // [Hazkey Community Patch]
    /// バッファ不足時に必要サイズで1回のみ再確保しながらトークン化を実行する
    ///
    /// JinenのSentencePieceトークナイザでは半角空白が3トークンへ展開される等、トークン数がUTF-8バイト数を超える場合がある
    ///
    /// 初回の呼び出しで負の必要トークン数が返った場合は上限の範囲内で再確保して再実行し、失敗時はnilを返す
    ///
    /// - Parameters:
    ///   - utf8Count: 入力文字列のUTF-8バイト数
    ///   - addBOS: 先頭にBOSトークンを付与するか
    ///   - tokenizeInto: 確保済みバッファと容量を受け取りllama_tokenizeの戻り値を返すクロージャ
    /// - Returns: トークン化に成功した場合はトークン列、失敗した場合はnil
    static func tokenizeWithRetry(
        utf8Count: Int,
        addBOS: Bool,
        tokenizeInto: (UnsafeMutablePointer<llama_token>, Int32) -> Int32
    ) -> [llama_token]? {
        Self.tokenizeWithRetry(utf8Count: utf8Count, addBOS: addBOS) { buffer, capacity, _ in
            tokenizeInto(buffer, capacity)
        }
    }

    /// バッファ不足時の再試行を呼び出し元へ伝えながらトークン化を実行する
    ///
    /// - Parameters:
    ///   - utf8Count: 入力文字列のUTF-8バイト数
    ///   - addBOS: 先頭にBOSトークンを付与するか
    ///   - tokenizeInto: 確保済みバッファ、容量、再試行かどうかを受け取りllama_tokenizeの戻り値を返すクロージャ
    /// - Returns: トークン化に成功した場合はトークン列、失敗した場合はnil
    static func tokenizeWithRetry(
        utf8Count: Int,
        addBOS: Bool,
        tokenizeInto: (UnsafeMutablePointer<llama_token>, Int32, Bool) -> Int32
    ) -> [llama_token]? {
        guard utf8Count >= 0 else {
            return nil
        }
        if utf8Count == 0 && !addBOS {
            return []
        }
        let bosSlack = addBOS ? 1 : 0
        guard utf8Count <= Int(Int32.max) - bosSlack else {
            return nil
        }
        let initialCapacity = max(1, utf8Count + bosSlack)
        let initialTokens = UnsafeMutablePointer<llama_token>.allocate(capacity: initialCapacity)
        defer {
            initialTokens.deallocate()
        }
        let tokenCount = tokenizeInto(initialTokens, Int32(initialCapacity), false)
        if tokenCount >= 0 {
            let count = min(Int(tokenCount), initialCapacity)
            return Array(UnsafeBufferPointer(start: initialTokens, count: count))
        }
        guard tokenCount != Int32.min else {
            return nil
        }
        let requiredCapacity = Int(-tokenCount)
        let maxAllowedCapacity = min(Int(Int32.max), max(1024, utf8Count * 4 + 16))
        guard requiredCapacity > initialCapacity,
              requiredCapacity <= maxAllowedCapacity else {
            return nil
        }
        let retryTokens = UnsafeMutablePointer<llama_token>.allocate(capacity: requiredCapacity)
        defer {
            retryTokens.deallocate()
        }
        let retryCount = tokenizeInto(retryTokens, Int32(requiredCapacity), true)
        guard retryCount >= 0, Int(retryCount) <= requiredCapacity else {
            return nil
        }
        return Array(UnsafeBufferPointer(start: retryTokens, count: Int(retryCount)))
    }

    private func tokenize(text: String, add_bos: Bool, add_eos: Bool = false) -> [llama_token] {
        let utf8Count = text.utf8.count
        var swiftTokens: [llama_token]
        // [Hazkey Community Patch]
        // バッファ不足時は必要サイズで再確保し、BOSを付けない指定では失敗時もBOSを混入させない
        if let tokenized = Self.tokenizeWithRetry(
            utf8Count: utf8Count,
            addBOS: add_bos,
            tokenizeInto: { buffer, capacity, isRetry in
                Self.measureTokenize(isRetry: isRetry) {
                    Int32(llama_tokenize(self.sharedModel.vocab, text, Int32(utf8Count), buffer, capacity, add_bos, false))
                }
            }
        ) {
            swiftTokens = tokenized
        } else {
            debug("tokenize failed for utf8Count=\(utf8Count), addBOS=\(add_bos)")
            swiftTokens = add_bos ? [llama_vocab_bos(self.sharedModel.vocab)] : []
        }
        if add_eos {
            swiftTokens.append(llama_vocab_eos(self.sharedModel.vocab))
        }
        return swiftTokens
    }

    /// - note: The result does not contain null-terminator
    func tokenToPiece(token: llama_token) -> [CChar] {
        // [Hazkey Community Patch]
        // 語彙は差し替わらない共有モデルに固定されるため、復号結果を
        // このインスタンスの寿命の間のみ保持する
        // 空のトークン文字列 (制御トークン) も保持する
        let index = Int(token)
        if self.pieceCache.isEmpty {
            self.pieceCache = Array(repeating: nil, count: self.vocabSize)
        }
        guard self.pieceCache.indices.contains(index) else {
            return self.uncachedTokenToPiece(token: token)
        }
        if let cached = self.pieceCache[index] {
            return cached
        }
        let piece = self.uncachedTokenToPiece(token: token)
        self.pieceCache[index] = piece
        return piece
    }

    private func uncachedTokenToPiece(token: llama_token) -> [CChar] {
        let result = UnsafeMutablePointer<Int8>.allocate(capacity: 8)
        result.initialize(repeating: Int8(0), count: 8)
        defer {
            result.deallocate()
        }
        let nTokens = llama_token_to_piece(self.sharedModel.vocab, token, result, 8, 0, false)

        if nTokens < 0 {
            let newResult = UnsafeMutablePointer<Int8>.allocate(capacity: Int(-nTokens))
            newResult.initialize(repeating: Int8(0), count: Int(-nTokens))
            defer {
                newResult.deallocate()
            }
            let nNewTokens = llama_token_to_piece(self.sharedModel.vocab, token, newResult, Int32(-nTokens), 0, false)
            let bufferPointer: UnsafeBufferPointer<Int8> = UnsafeBufferPointer(start: newResult, count: Int(nNewTokens))
            return Array(bufferPointer)
        } else {
            let bufferPointer: UnsafeBufferPointer<Int8> = UnsafeBufferPointer(start: result, count: Int(nTokens))
            return Array(bufferPointer)
        }
    }
}

/// 候補一覧用の評価のロジット行を、次の候補一覧用の評価で再利用するために保持する
///
/// 行は記録したロジットの開始位置の行を先頭に、1行あたりの値の数ずつ並ぶ (llama_get_logitsと同じ並び)
///
/// llama.cppに依存しないため、単体で検証できる
///
/// - Note: [Hazkey Community Patch]
final class RichLogitsRowStore {
    /// 前回の行から再利用する範囲
    struct ReusedRows: Equatable {
        /// 前回の行の先頭の位置
        var previousLogitsStart: Int
        /// 再利用する行の数 (今回の開始位置から数える)
        var rowCount: Int
    }

    /// 1行あたりの値の数 (語彙数)
    let rowWidth: Int
    /// 保持している行の出所 (読ませたトークン列と、先頭の行の位置)
    private(set) var record: (tokens: [llama_token], logitsStart: Int)?
    /// 確保済みの領域の大きさ (Floatの個数)
    private(set) var capacity = 0
    /// 領域の先頭から有効な値の数 (記録を取り出した後も、次の集約までは前回の行として残る)
    private var validFloatCount = 0
    private var buffer: UnsafeMutablePointer<Float>?

    init(rowWidth: Int) {
        self.rowWidth = rowWidth
    }

    deinit {
        self.buffer?.deallocate()
    }

    /// 推論の開始時に決める、行の扱い
    struct InferenceStart: Equatable {
        /// 今回の行を保持するか (保持しない場合はllama_get_logitsをそのまま使用する)
        var keepsRows: Bool
        /// 前回の行を再利用する範囲 (nilなら再利用しない)
        var reusePlan: ZenzContext.RichLogitsReusePlan?
        /// 再利用する前回の行の先頭の位置 (再利用する場合のみ値を持つ)
        var previousLogitsStart: Int?
    }

    /// 推論の開始時に、今回の行を保持するかと、前回の行を再利用できる範囲を決める
    ///
    /// 評価用シーケンスの推論はKVキャッシュを書き換えるため、記録を必ず捨てる (行は次の集約まで領域に残る)
    ///
    /// 入力予測用シーケンスの推論は評価用シーケンスを書き換えないため、記録を残す
    ///
    /// 評価用シーケンスで行を保持しない推論 (候補一覧用の評価でない、または再利用が無効) では、領域も解放する
    ///
    /// - Parameters:
    ///   - isEvaluationSequence: 評価用シーケンスの推論か
    ///   - isRichEvaluation: 候補一覧用の評価か
    ///   - reuseEnabled: 再利用が有効か
    ///   - kvTokens: このシーケンスのKVキャッシュに入っているトークン列 (前回読ませたトークン列)
    ///   - tokens: 今回読ませるトークン列
    ///   - logitsStart: 今回ロジットが必要な開始位置
    func beginInference(
        isEvaluationSequence: Bool,
        isRichEvaluation: Bool,
        reuseEnabled: Bool,
        kvTokens: [llama_token],
        tokens: [llama_token],
        logitsStart: Int
    ) -> InferenceStart {
        // [Hazkey Community Patch]
        // 計測有効時に推論開始の準備の時間を数える
        let perfStart = ZenzInferencePerf.shared.now()
        defer {
            if perfStart != 0 {
                let elapsed = ZenzInferencePerf.shared.elapsed(since: perfStart)
                ZenzInferencePerf.shared.count {
                    $0.richAssembleNanoseconds &+= elapsed
                }
            }
        }
        guard isEvaluationSequence else {
            return InferenceStart(keepsRows: false, reusePlan: nil, previousLogitsStart: nil)
        }
        let previous = self.record
        self.record = nil
        guard isRichEvaluation, reuseEnabled else {
            self.release()
            return InferenceStart(keepsRows: false, reusePlan: nil, previousLogitsStart: nil)
        }
        // 記録がKVキャッシュの内容と食い違う (別のシーケンスから写した、失敗で巻き戻した等) 場合は再利用しない
        guard let previous, previous.tokens == kvTokens,
              let plan = ZenzContext.richLogitsReusePlan(
                  previousTokens: previous.tokens,
                  previousLogitsStart: previous.logitsStart,
                  tokens: tokens,
                  logitsStart: logitsStart
              ) else {
            return InferenceStart(keepsRows: true, reusePlan: nil, previousLogitsStart: nil)
        }
        return InferenceStart(keepsRows: true, reusePlan: plan, previousLogitsStart: previous.logitsStart)
    }

    /// 記録と領域を捨てる
    func release() {
        self.buffer?.deallocate()
        self.buffer = nil
        self.capacity = 0
        self.validFloatCount = 0
        self.record = nil
    }

    /// 今回の行を、前回の行と今回計算した行から集める
    ///
    /// - Parameters:
    ///   - tokens: 今回読ませたトークン列
    ///   - logitsStart: 今回ロジットが必要な開始位置
    ///   - reusedRows: 前回の行から再利用する範囲 (nilなら再利用しない)
    ///   - freshRows: モデルが今回計算した行 (再利用した行の次の位置から並ぶ、全ての行を再利用する場合はnilでよい)
    /// - Returns: ロジットの開始位置の行が先頭の領域
    ///
    ///   必要な行が無い場合はnil (記録も捨てる)
    func assemble(
        tokens: [llama_token],
        logitsStart: Int,
        reusedRows: ReusedRows?,
        freshRows: UnsafePointer<Float>?
    ) -> UnsafeMutablePointer<Float>? {
        // [Hazkey Community Patch]
        // 計測有効時にロジット行の集約の時間を数える
        let perfStart = ZenzInferencePerf.shared.now()
        defer {
            if perfStart != 0 {
                let elapsed = ZenzInferencePerf.shared.elapsed(since: perfStart)
                ZenzInferencePerf.shared.count {
                    $0.richAssembleNanoseconds &+= elapsed
                }
            }
        }
        self.record = nil
        let rowCount = tokens.count - logitsStart
        let reusedRowCount = reusedRows?.rowCount ?? 0
        let shift = reusedRows.map { (logitsStart - $0.previousLogitsStart) * self.rowWidth } ?? 0
        let preservedFloatCount = reusedRowCount > 0 ? shift + reusedRowCount * self.rowWidth : 0
        // 前回の行が足りない、または今回計算した行が足りない場合は集められない
        guard logitsStart >= 0, rowCount > 0, shift >= 0, (0...rowCount).contains(reusedRowCount),
              preservedFloatCount <= self.validFloatCount,
              reusedRowCount == rowCount || freshRows != nil else {
            self.validFloatCount = 0
            return nil
        }
        let buffer = self.reserve(floatCount: rowCount * self.rowWidth, preservedFloatCount: preservedFloatCount)
        if shift > 0, reusedRowCount > 0 {
            // 前回の行を今回の開始位置に合わせて先頭へ詰める (移動元と移動先が重なり得るためmemmove)
            memmove(buffer, buffer + shift, reusedRowCount * self.rowWidth * MemoryLayout<Float>.stride)
        }
        if let freshRows, reusedRowCount < rowCount {
            (buffer + reusedRowCount * self.rowWidth).update(from: freshRows, count: (rowCount - reusedRowCount) * self.rowWidth)
        }
        self.validFloatCount = rowCount * self.rowWidth
        self.record = (tokens: tokens, logitsStart: logitsStart)
        return buffer
    }

    /// 必要な大きさの領域を用意する
    ///
    /// 確保し直す場合は、残す個数として指定された分の値を先頭から写す
    private func reserve(floatCount: Int, preservedFloatCount: Int) -> UnsafeMutablePointer<Float> {
        if let buffer = self.buffer, self.capacity >= floatCount {
            return buffer
        }
        let newBuffer = UnsafeMutablePointer<Float>.allocate(capacity: floatCount)
        if let buffer = self.buffer {
            if preservedFloatCount > 0 {
                newBuffer.update(from: buffer, count: preservedFloatCount)
            }
            buffer.deallocate()
        }
        self.buffer = newBuffer
        self.capacity = floatCount
        return newBuffer
    }
}
