@testable import KanaKanjiConverterModule
import XCTest

// [Hazkey Community Patch]
/// デバイス構成がZenzaiモデルの構築まで伝わることの回帰テストをまとめる
///
/// KanaKanjiConverterのgetModelからZenzの共有保持を経てモデル構築の差し替え口までの経路を検証する
///
/// 実際のllama.cppのモデル構築器であるSharedZenzModelの初期化子を差し替えるため、llama.cppや実モデルや実GPUには触れない
///
/// 偽構築器はSharedZenzModelの生成前に必ず失敗させ、呼び出しのみを完全に観測する
///
/// - Note: デバイス構成のAPIは7ka-hiira/AzooKeyKanaKanjiConverterのcommit 8b4befcから移植した
final class ZenzDeviceConfigPropagationTests: XCTestCase {
    /// 構築の差し替え口へ到達したことを観測するための送出用エラー
    ///
    /// わざと失敗させてSharedZenzModelの生成を防ぐ
    private struct SentinelConstructionError: Error {}

    /// 偽構築器を製品の初期化子へ戻す
    ///
    /// 他のテストへ差し替えが漏れないため、製品の初期化子へ戻す
    override func tearDown() {
        SharedZenzModelCache.modelConstructor = SharedZenzModel.init
        super.tearDown()
    }

    /// GPUを指定した構成とCPU専用の構成が、構築の差し替え口まで変わらずに届くことを検証する
    ///
    /// ConvertRequestOptions.ZenzaiModeに設定したデバイス構成を、製品と同じ取り出し方で渡す
    func testGetModelPropagatesDeviceConfigToModelConstructionSeam() {
        let configs = [
            ZenzaiDeviceConfig(deviceName: "Vulkan0", gpuLayers: 99),
            ZenzaiDeviceConfig(deviceName: "CPU", gpuLayers: 0),
        ]
        for config in configs {
            var capturedCalls: [(path: String, deviceConfig: ZenzaiDeviceConfig)] = []
            SharedZenzModelCache.modelConstructor = { path, deviceConfig in
                capturedCalls.append((path, deviceConfig))
                throw SentinelConstructionError()
            }

            let modelURL = URL(fileURLWithPath: "/tmp/zenz-device-config-propagation-\(UUID().uuidString).gguf")
            let zenzaiMode = ConvertRequestOptions.ZenzaiMode.on(
                weight: modelURL,
                personalizationMode: nil,
                deviceConfig: config
            )

            let converter = KanaKanjiConverter.withoutDictionary()
            let model = converter.getModel(modelURL: zenzaiMode.weightURL, deviceConfig: zenzaiMode.deviceConfig)

            XCTAssertNil(model, "the fake constructor always throws, so getModel must fail rather than return a model")
            XCTAssertEqual(capturedCalls.count, 1, "the model construction seam must be reached exactly once")
            XCTAssertEqual(capturedCalls.first?.path, modelURL.path)
            XCTAssertEqual(
                capturedCalls.first?.deviceConfig, config,
                "the device config \(config) supplied through ConvertRequestOptions.ZenzaiMode must reach the model construction seam unchanged"
            )
        }
    }

    // MARK: - キャッシュの同一性と分離

    /// 同じ重みパスでもデバイス構成が違えばキャッシュを共有しないことを検証する
    ///
    /// デバイスを切り替えた時に別のデバイス向けのモデルを誤って再利用しない
    func testSharedZenzModelCacheKeySeparatesDeviceConfigsForSamePath() {
        let path = "/tmp/shared-zenz-model-cache-key-test.gguf"
        let cpuConfig = ZenzaiDeviceConfig(deviceName: nil, gpuLayers: 0)
        let gpuConfig = ZenzaiDeviceConfig(deviceName: "Vulkan0", gpuLayers: 99)

        let cpuKey = SharedZenzModelCache.cacheKey(path: path, deviceConfig: cpuConfig)
        let gpuKey = SharedZenzModelCache.cacheKey(path: path, deviceConfig: gpuConfig)

        XCTAssertNotEqual(cpuKey, gpuKey, "CPU and GPU device configs for the same weight path must not share a cache identity")
        XCTAssertEqual(cpuKey, SharedZenzModelCache.cacheKey(path: path, deviceConfig: cpuConfig), "identical device configs must map to the same cache identity")
    }

    /// 外側のZenz層のキャッシュも同じ分離規則に従うことを検証する
    ///
    /// モデルのURLをキーにする層でも、デバイス構成ごとに別のものとして扱う
    func testSharedZenzCacheKeySeparatesDeviceConfigsForSameURL() {
        let url = URL(fileURLWithPath: "/tmp/shared-zenz-cache-key-test.gguf")
        let cpuConfig = ZenzaiDeviceConfig(deviceName: nil, gpuLayers: 0)
        let gpuConfig = ZenzaiDeviceConfig(deviceName: "Vulkan0", gpuLayers: 99)

        let cpuKey = SharedZenzCache.cacheKey(resourceURL: url, deviceConfig: cpuConfig)
        let gpuKey = SharedZenzCache.cacheKey(resourceURL: url, deviceConfig: gpuConfig)

        XCTAssertNotEqual(cpuKey, gpuKey, "CPU and GPU device configs for the same model URL must not share a cache identity")
        XCTAssertEqual(cpuKey, SharedZenzCache.cacheKey(resourceURL: url, deviceConfig: cpuConfig), "identical device configs must map to the same cache identity")
    }

    /// 読み込み済みのZenzをデバイス構成が違う要求に再利用しないことを検証する
    ///
    /// 同じモデルURLでもデバイス構成が違えば再作成し、一致する時のみ再利用する
    ///
    /// getModelの再利用判定から切り出した純粋関数を検証するため、実際のllama.cppのコンテキストは不要
    func testZenzCanReuseRejectsMismatchedDeviceConfigForSameURL() {
        let url = URL(fileURLWithPath: "/tmp/zenz-instance-cache-test.gguf")
        let cpuConfig = ZenzaiDeviceConfig(deviceName: nil, gpuLayers: 0)
        let gpuConfig = ZenzaiDeviceConfig(deviceName: "Vulkan0", gpuLayers: 99)

        XCTAssertFalse(
            Zenz.canReuse(cachedURL: url, cachedDeviceConfig: cpuConfig, requestedURL: url, requestedDeviceConfig: gpuConfig),
            "a CPU-loaded model must not be reused for a GPU device-config request"
        )
        XCTAssertTrue(
            Zenz.canReuse(cachedURL: url, cachedDeviceConfig: gpuConfig, requestedURL: url, requestedDeviceConfig: gpuConfig),
            "identical URL and device config must be reusable"
        )
    }
}

// [Hazkey Community Patch]
// 単一保持キャッシュの失敗時維持と成功時解放の回帰テスト
/// 単一保持キャッシュが失敗時に前の保持を残し、成功時に解放して入れ替えることを検証する
///
/// 実モデルやグローバルなモデル構築の差し替え口は使用せず、偽の参照型のみで検証する
final class ZenzSingleEntryCacheTests: XCTestCase {
    /// キャッシュ解放を弱参照で観測するための偽の参照型
    private final class FakeEntry {}

    /// 処理失敗を確認するための送出用エラー
    private struct FakeUseError: Error {}

    /// 使用に失敗した時は前の保持を残し、使用に成功した時のみ古い保持を解放して差し替えることを検証する
    func testValueKeepsPreviousEntryOnUseFailureAndReleasesItOnReplacement() {
        var cache = ZenzSingleEntryCache<FakeEntry>()
        weak var weakA: FakeEntry?
        weak var weakBFromFailure: FakeEntry?
        weak var weakB: FakeEntry?

        do {
            let entryA = FakeEntry()
            weakA = entryA
            let resultA = cache.value(
                forKey: "model-a",
                load: { entryA },
                use: { _ in "ok-a" }
            )
            XCTAssertEqual(resultA, "ok-a")
        }

        XCTAssertNotNil(weakA, "cache must retain entry A after initial registration")
        XCTAssertEqual(cache.heldKey, "model-a")
        XCTAssertTrue(cache.heldValue === weakA)

        // 使用に失敗した時は前の保持をそのまま維持し、新しい項目は登録しない
        XCTAssertThrowsError(
            try cache.value(
                forKey: "model-b",
                load: {
                    let entryB = FakeEntry()
                    weakBFromFailure = entryB
                    return entryB
                },
                use: { _ in throw FakeUseError() }
            )
        ) { error in
            XCTAssertTrue(error is FakeUseError)
        }

        XCTAssertNotNil(weakA, "cache must keep retaining entry A when using B fails")
        XCTAssertNil(weakBFromFailure, "failed entry B must not be retained by cache")
        XCTAssertEqual(cache.heldKey, "model-a")
        XCTAssertTrue(cache.heldValue === weakA)
        XCTAssertNil(cache.value(forKey: "model-b"))

        // 使用に成功した時は新しい保持へ差し替え、他に参照のない前の保持を解放する
        do {
            let entryB = FakeEntry()
            weakB = entryB
            let resultB = cache.value(
                forKey: "model-b",
                load: { entryB },
                use: { _ in "ok-b" }
            )
            XCTAssertEqual(resultB, "ok-b")
        }

        XCTAssertNil(weakA, "entry A must be released once entry B replaces it")
        XCTAssertNotNil(weakB, "cache must retain entry B after successful use")
        XCTAssertEqual(cache.heldKey, "model-b")
        XCTAssertTrue(cache.heldValue === weakB)
        XCTAssertNil(cache.value(forKey: "model-a"))
    }
}
