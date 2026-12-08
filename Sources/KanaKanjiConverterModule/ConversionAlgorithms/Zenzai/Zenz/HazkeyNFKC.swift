import Foundation

extension String {
    /// NFKC 正規化した文字列
    ///
    /// Linux の Foundation の `precomposedStringWithCompatibilityMapping` は、半角カナと濁点・半濁点 (ｶﾞ など) を合成せずに返す
    ///
    /// NFKD の後に正準合成すると、Unicode の NFKC と同じ結果になる
    ///
    /// NFKC で変化しない文字だけの文字列は、Foundation の正規化を呼ばずにそのまま返す
    ///
    /// - Note: [Hazkey Community Patch] Jinen の正規化と制約照合で共通に使う
    var hazkeyNFKC: String {
        if self.unicodeScalars.allSatisfy(Self.isNFKCStableScalar) {
            return self
        }
        return self.decomposedStringWithCompatibilityMapping.precomposedStringWithCanonicalMapping
    }

    /// 単独でも、他の対象文字と並べても NFKC で変化しない文字かを返す
    ///
    /// 対象は NFKC_Quick_Check が Yes で結合クラスが0の文字に限る (Unicode 18.0 までの UCD で確認)
    ///
    /// 全角空白・゛・゜・ゟ・ヿ・半角カナ・全角英数・康熙部首・CJK 互換漢字などは NFKC で変化するため対象外にする
    ///
    /// - Parameter scalar: 判定する文字
    /// - Returns: 変化しない文字なら true
    static func isNFKCStableScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0000 ... 0x007F,
             0x3001 ... 0x3002,
             0x3005 ... 0x3007,
             0x300C ... 0x300F,
             0x3041 ... 0x3096,
             0x309D ... 0x309E,
             0x30A1 ... 0x30FE,
             0x3400 ... 0x4DBF,
             0x4E00 ... 0x9FFF:
            return true
        default:
            return false
        }
    }
}
