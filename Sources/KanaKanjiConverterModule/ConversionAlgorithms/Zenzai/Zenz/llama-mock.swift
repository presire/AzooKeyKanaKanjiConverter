// [Hazkey Community Patch]
#if !Zenzai && !ZenzaiCPU
// Zenzaiが有効でない場合、このモック実装を有効化する
private func unimplemented<T>() -> T {
    fatalError("unimplemented")
}

package typealias llama_token = Int32
package typealias llama_pos = Int32
package typealias llama_seq_id = Int32

package struct llama_context_params {
    package var seed: Int
    package var n_ctx: Int
    package var n_threads: Int32
    package var n_threads_batch: Int32
    package var n_batch: Int
    /// フラッシュアテンションの種別 (実llama.cppの同名設定に対応するモック)
    package var flash_attn_type: llama_flash_attn_type
    package var no_perf: Bool
    /// 同時に保持するシーケンスの最大数 (実llama.cppの同名設定に対応するモック)
    package var n_seq_max: UInt32
    /// 全シーケンスで1つのKVキャッシュを共有するかどうか (実llama.cppの同名設定に対応するモック)
    package var kv_unified: Bool
}
/// フラッシュアテンション種別の型 (実llama.cppの同名型に対応するモック)
package typealias llama_flash_attn_type = Int32
/// フラッシュアテンション有効値 (実llama.cppの同名定数に対応するモック)
package let LLAMA_FLASH_ATTN_TYPE_ENABLED: llama_flash_attn_type = 1
/// フラッシュアテンション無効値 (実llama.cppの同名定数に対応するモック)
package let LLAMA_FLASH_ATTN_TYPE_DISABLED: llama_flash_attn_type = 0
package func llama_context_default_params() -> llama_context_params { unimplemented() }

package typealias llama_context = OpaquePointer
package func llama_init_from_model(_: llama_model, _: llama_context_params) -> llama_context? { unimplemented() }
package func llama_free(_: llama_context) {}

package typealias llama_model = OpaquePointer
package typealias llama_vocab = OpaquePointer

package func llama_model_free(_: llama_model) {}

package func llama_backend_init() {}
package func llama_backend_free() {}

package struct llama_model_params {
    package var use_mmap: Bool
}
package func llama_model_default_params() -> llama_model_params { unimplemented() }

package func llama_model_get_vocab(_: llama_model) -> llama_vocab? { unimplemented() }
/// モデルのメタデータ文字列を読む (実llama.cppの同名関数に対応するモック)
///
/// トレイトなしのビルドでもGGUFのgeneral.architecture判定を含むコードをコンパイルするために用意する
package func llama_model_meta_val_str(_: llama_model, _: UnsafePointer<CChar>, _: UnsafeMutablePointer<CChar>, _: Int) -> Int32 { unimplemented() }

package func llama_model_load_from_file(_: String, _: llama_model_params) -> llama_model? { unimplemented() }
/// モデルが再帰型 (RWKV-7等) かどうかを返す (実llama.cppの同名関数に対応するモック)
package func llama_model_is_recurrent(_: llama_model) -> Bool { unimplemented() }

/// llama.cppのKVキャッシュメモリを指す型 (実llama.cppの同名型に対応するモック)
package typealias llama_memory_t = OpaquePointer
/// コンテキストのKVキャッシュメモリを得る (実llama.cppの同名関数に対応するモック)
package func llama_get_memory(_: llama_context) -> llama_memory_t? { unimplemented() }
/// 指定範囲のKVキャッシュを消去する (実llama.cppの同名関数に対応するモック)
@discardableResult
package func llama_memory_seq_rm(_: llama_memory_t?, _: llama_seq_id, _: llama_pos, _: llama_pos) -> Bool { true }
/// シーケンス間でKVキャッシュを複写する (実llama.cppの同名関数に対応するモック)
package func llama_memory_seq_cp(_: llama_memory_t?, _: llama_seq_id, _: llama_seq_id, _: llama_pos, _: llama_pos) {}
/// シーケンスのKVキャッシュ最大位置を返す (実llama.cppの同名関数に対応するモック)
///
/// 実llama.cppと同じくllama_posを返し、空のシーケンスを表す-1を既定値にする
///
/// - Note: [Hazkey Community Patch]
///   Nagamochiの訂正履歴 (Linux)
package func llama_memory_seq_pos_max(_: llama_memory_t?, _: llama_seq_id) -> llama_pos { -1 }
/// シーケンスの状態の保存に必要なバイト数を返す (実llama.cppの同名関数に対応するモック)
///
/// - Note: [Hazkey Community Patch]
///   Nagamochiの訂正履歴 (Linux)
package func llama_state_seq_get_size(_: llama_context, _: llama_seq_id) -> Int { 0 }
/// シーケンスの状態をバッファへ書き出す (実llama.cppの同名関数に対応するモック)
///
/// - Note: [Hazkey Community Patch]
///   Nagamochiの訂正履歴 (Linux)
package func llama_state_seq_get_data(_: llama_context, _: UnsafeMutablePointer<UInt8>?, _: Int, _: llama_seq_id) -> Int { 0 }
/// バッファからシーケンスの状態を読み込む (実llama.cppの同名関数に対応するモック)
///
/// - Note: [Hazkey Community Patch]
///   Nagamochiの訂正履歴 (Linux)
package func llama_state_seq_set_data(_: llama_context, _: UnsafePointer<UInt8>?, _: Int, _: llama_seq_id) -> Int { 0 }

package struct llama_batch {
    package var token: [llama_token]
    package var pos: [llama_pos]
    package var n_seq_id: [llama_seq_id]
    package var seq_id: [[llama_seq_id]?]
    package var logits: UnsafeMutablePointer<Float>
    package var n_tokens: Int
}
package func llama_batch_init(_: Int, _: Int, _: Int) -> llama_batch { unimplemented() }
package func llama_batch_free(_: llama_batch) {}

package func llama_n_ctx(_: llama_context) -> Int { unimplemented() }
package func llama_vocab_n_tokens(_: llama_vocab) -> Int32 { unimplemented() }

package func llama_tokenize(_: llama_model, _: String, _: Int32, _: UnsafeMutablePointer<llama_token>, _: Int32, _: Bool, _: Bool) -> Int { unimplemented() }
package func llama_vocab_eos(_: llama_vocab) -> llama_token { unimplemented() }
package func llama_vocab_bos(_: llama_vocab) -> llama_token { unimplemented() }
package func llama_token_to_piece(_: llama_vocab, _: llama_token, _: UnsafeMutablePointer<Int8>, _: Int32, _: Int32, _: Bool) -> Int32 { unimplemented() }

package func llama_decode(_: llama_context, _: llama_batch) -> Int { unimplemented() }
package func llama_get_logits(_: llama_context) -> UnsafeMutablePointer<Float>? { unimplemented() }
/// 指定した行のロジットを返す (実llama.cppの同名関数に対応するモック)
///
/// - Note: [Hazkey Community Patch]
///   誤字訂正の表記の採点
package func llama_get_logits_ith(_: llama_context, _: Int32) -> UnsafeMutablePointer<Float>? { unimplemented() }
/// 実行中の計算の完了を待つ (実llama.cppの同名関数に対応するモック)
///
/// - Note: [Hazkey Community Patch]
///   Nagamochiの読みの状態の先読み
package func llama_synchronize(_: llama_context) {}
#endif
