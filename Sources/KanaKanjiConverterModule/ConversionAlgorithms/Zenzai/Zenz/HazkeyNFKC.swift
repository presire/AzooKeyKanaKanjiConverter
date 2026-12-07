import Foundation

extension String {
    /// NFKC 正規化した文字列
    ///
    /// Linux の Foundation の `precomposedStringWithCompatibilityMapping` は、半角カナと濁点・半濁点 (ｶﾞ など) を合成せずに返す
    ///
    /// NFKD の後に正準合成すると、Unicode の NFKC と同じ結果になる
    ///
    /// - Note: [Hazkey Community Patch] Jinen の正規化と制約照合で共通に使う
    var hazkeyNFKC: String {
        self.decomposedStringWithCompatibilityMapping.precomposedStringWithCanonicalMapping
    }
}
