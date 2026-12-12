# Zenz の推論バックエンド

> `ZenzBackend.xcframework` は AZKKC 専用のプライベートフレームワークです。単体利用や外部からの直接リンクはサポート対象外です。
> リリース間の C API・ABI 互換性は保証しません。AZKKC が指定する対応バイナリを使用してください。

AZKKC の Swift コードは、バージョン付き C ABI の関数テーブルを通じてモデルと推論コンテキストを操作します。macOS・iOS・tvOS・visionOS で `Zenzai` または `ZenzaiCPU` を有効にすると、SwiftPM が `Package.swift` に固定された配布版を取得します。

`ZenzBackend.xcframework` には同じ C アダプターと llama.cpp b4846 を組み込みます。配布対象は macOS（arm64、x86_64）、iOS・tvOS・visionOS の実機（arm64）と Simulator（arm64、x86_64）です。スライス間で共通なのは C ABI です。各スライスのネイティブ実装は、プラットフォームごとに更新できます。iOS の `ZenzaiCPU` では CPU のみを推論に使います。

llama.cpp は iOS 実機での少数トークンの処理速度と macOS Metal の安定性を踏まえて b4846 に固定しています。バージョン更新時は、iOS 実機の入力遅延、CPU の重み再配置によるメモリ使用量、Metal の終了時処理を再確認します。

## ローカルでの確認

Xcode と CMake を用意し、AZKKC のルートで実行します。

```bash
Native/ZenzBackend/build-xcframework.sh Native/ZenzBackend/Artifacts
AZK_LOCAL_ZENZ_FRAMEWORK=1 swift build -c release --traits Zenzai
```

Xcode で利用側をビルドする場合も、ローカルの AZKKC を指定して `AZK_LOCAL_ZENZ_FRAMEWORK=1` を付けます。SwiftPM が対象プラットフォームのスライスを選び、Xcode がアプリに同梱して署名します。

配布版の更新方法は [ZenzBackend の配布](ZenzBackendRelease.md) を参照してください。

Linux・Windows では既存のシステムライブラリを C ABI 経由で使用します。

## hazkey ブランチでの扱い

<!-- [Hazkey Community Patch] -->
この節は fork（`presire/AzooKeyKanaKanjiConverter` の `hazkey` ブランチ）だけの記述です。上の説明と手順は上流の構成で、hazkey ブランチでは次のように異なります。

- **Linux:** C ABI（`CZenzBackend`）を使わず、`KanaKanjiConverterModule` から llama.cpp を直接呼び出します。hazkey が使う GGML デバイスの選択、Vulkan バックエンドの読み込み、CPU スレッドプール、モデルのメタデータによる jinen の判定、ロジットの再利用、CPU の tiled 行列積と Vulkan のスリープ防止の実行時の切替（`setGGMLCPUTiledMatmul(_:)`・`setGGMLVulkanKeepalive(device:seconds:)`）を、C ABI の関数テーブルが提供しないためです。`Package.swift` は Linux・Windows で `CZenzBackend` を宣言せず、`Zenzai` / `ZenzaiCPU` の trait のときだけ `llama.cpp` へ依存し、trait の有無に関わらず `HazkeyDirectLlama` を定義します。`NeuralRuntime.swift` は `HazkeyDirectLlama` が定義されているとき、トークン型の別名 `NeuralToken` だけをコンパイルします。llama.cpp のヘッダは hazkey-community が固定する版（`Sources/llama.cpp`）に合わせています。
- **Windows:** マニフェストの分岐は Linux と同じですが、ビルドと動作は確認していません。
- **macOS・iOS・tvOS・visionOS:** マニフェストは上流のままですが、hazkey ブランチの推論コードは llama.cpp を直接呼ぶため、`Zenzai` / `ZenzaiCPU` の trait は非対応です。上の手順は上流の構成での手順です。
