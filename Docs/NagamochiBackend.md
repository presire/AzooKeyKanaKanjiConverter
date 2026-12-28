# Nagamochi の推論バックエンド

Apple Silicon の macOS で、呼び出し側のアプリが Nagamochi を明示してかな漢字変換を実行できます。既存の Zenz 用とは別に、RWKV-7 対応の llama.cpp からビルドしたバックエンドを使います。

> **このフォーク (hazkey ブランチ) での対象**: 推論は llama.cpp を直接呼び出す Linux の経路 (`.on(weight:...)`) のみを確認しています。`.nagamochi(...)` に渡したライブラリは推論に接続されていないため、Apple 向けには上流のリポジトリを使用してください。

## ビルド

Xcode と CMake が使える環境で、リポジトリのルートから実行します。

```bash
Native/NagamochiBackend/build.sh /tmp/nagamochi-backend
```

生成された `libazk-nagamochi.dylib` をアプリの `Contents/Frameworks` に同梱し、アプリの署名手順に含めます。同じディレクトリに出力される `LLAMA-LICENSE` も配布物に含めてください。モデルの GGUF はアプリ側で用意します。

## AZKKC での選択

AZKKC の `Zenzai` または `ZenzaiCPU` trait を有効にし、解決済みのローカル URL を `ConvertRequestOptions.ZenzaiMode.nagamochi` に渡します。

```swift
let mode = ConvertRequestOptions.ZenzaiMode.nagamochi(
    weight: modelURL,
    backendLibrary: libraryURL,
    context: .init(leftSideContext: "次の会議では")
)
```

既存の `.on(weight:...)` は Zenz を選びます。Nagamochi では連続したトークンの再帰状態を再利用し、入力が分岐した場合は該当する系列を先頭から評価します。推論コンテキストはコンバーターが所有します。アプリ終了までコンバーターを保持する場合は、終了処理で `releaseZenzaiResources()` を呼んでください。

このライブラリは AZKKC 専用の内部実装です。呼び出し側は自身が同梱・署名した対応ライブラリを指定してください。リリース間の C API・ABI 互換性は保証しません。

## 訂正履歴

`correctionHistoryDirectory` に保存先を指定すると、訂正の履歴を記録し、過去の訂正と一致した変換で使用します。このフォークで動作するのは、Linux の llama.cpp で再帰型モデルを読み込む `.on(weight:...)` です (上流の `.nagamochi(...)` も同じ指定を受け取ります)。再帰型でないモデル、ニューラル変換の OFF、`learningType` が学習データを使用しない指定の場合は、履歴を使用せず、ファイルも作りません。

ホストは訂正確定と、その前後の通常確定を実際の確定順で渡します。通常確定は状態へ積まず、訂正と同じ文書かどうかの照合にのみ使用します。訂正が無い場合は何も記録しません。部分確定に対応する場合は、読みと表記を訂正された範囲に合わせます。

```swift
try converter.recordNagamochiHistory([
    .confirmation(surface: "案内を確認しました。"),
    .correction(reading: "カタガク", surface: "型学"),
], options: options)
```

明示的な候補訂正を1件だけ記録する場合は `recordNagamochiCorrection(_:replacing:options:)` を使用します。長い訂正の一部を検索に使うときは、`recordNagamochiHistory(_:options:correctionTerms:)` の `correctionTerms` に、訂正のインデックスごとの読みと表記を指定します。

変換時は辞書で読みと表記を照合し、文書のまとまり、左右の文脈、訂正位置でチェックポイントを選びます。一致した訂正が最新の場合は、直近の状態 (Last) をそのまま使用します。過去の訂正と一致しない変換では、履歴を使用しません。チェックポイントが退避済みなら、訂正辞書に残した表記を履歴なしの状態へ再生します。ユーザ辞書の該当語も一時的に再生し、学習済みの訂正を優先します。

- `searchCorrectionCheckpoints: false` で訂正履歴の記録と使用を止めます (ユーザ辞書の一時再生は続けます)。
- `useUserDictionaryHistory: false` でユーザ辞書の一時再生のみを止めます。

### 保存

保存先の `nagamochi-history-v2/<モデルの指紋>/<バックエンドの指紋>/` に、Last (`state.bin`)、チェックポイント (`checkpoints/`、索引に載せるのは最大256件かつ合計160MiB)、訂正辞書 (`learned-corrections/`) を保存します。モデルやライブラリを差し替えると別の履歴になります。

- 訂正を記録した時、`commitUpdateLearningData()`、`flushNagamochiHistory()`、`releaseZenzaiResources()`、モデルや保存先を切り替える時に保存します。
- チェックポイントの状態は INT4 に圧縮します (圧縮できない場合はそのまま保存します)。
- 読みか表記が256文字を超える訂正と、改行を含む訂正は記録しません。
- 置き換えた古いチェックポイントは新しい索引の公開後に消すため、入れ替えの間は上限を一時的に超えます。
- チェックポイントを書き込めない場合はエラーを返し、その訂正を記録しません。それまでの履歴は使用できます。
- `state.bin` か索引を保存できない場合もエラーを返しますが、その訂正はメモリに残して変換に使用し、次の保存でやり直します。
- 同じパスのモデルを差し替えた時は `releaseZenzaiResources()` を呼んで読み直してください。読み直すまで履歴を使用しません。
- 旧形式の `nagamochi-corrections-v1` は読み込まず、削除します。
- 書き込みは1つのコンバーターに集約してください。

### 消去

- `forgetNagamochiHistory(directory:)`: 保存先の全モデルの履歴と旧形式を消去します。失敗した場合は、次にその保存先を使用する前に消去をやり直します。
- `discardNagamochiHistory()`: 保存せずにメモリ上の状態のみを破棄します。
- `KanaKanjiConverter.cleanUpNagamochiLeftovers(directory:)`: 起動時に呼び、残った消去の残骸と旧形式を削除します。
