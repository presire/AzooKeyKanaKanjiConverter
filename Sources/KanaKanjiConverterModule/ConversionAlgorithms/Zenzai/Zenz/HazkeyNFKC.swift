// [Hazkey Community Patch]
import Foundation

extension String {
    /// NFKC正規化した文字列
    ///
    /// LinuxのFoundationのprecomposedStringWithCompatibilityMappingは、半角カナと濁点・半濁点 (ｶﾞ等) を合成せずに返す
    ///
    /// NFKDの後に正準合成すると、UnicodeのNFKCと同じ結果になる
    ///
    /// NFKCで変化しない文字のみからなる文字列は、Foundationの正規化を呼ばずにそのまま返す
    ///
    /// - Note: [Hazkey Community Patch]
    ///   Jinenの正規化と制約照合で共通に使用する
    var hazkeyNFKC: String {
        if self.unicodeScalars.allSatisfy(Self.isNFKCStableScalar) {
            return self
        }
        return self.decomposedStringWithCompatibilityMapping.precomposedStringWithCanonicalMapping
    }

    /// 単独でも、他の対象文字と並べてもNFKCで変化しない文字かを返す
    ///
    /// 対象はNFKC_Quick_CheckがYesで結合クラスが0の文字に限る (Unicode 18.0までのUCDで確認)
    ///
    /// 全角空白・゛・゜・ゟ・ヿ・半角カナ・全角英数・康熙部首・CJK互換漢字等はNFKCで変化するため対象外にする
    ///
    /// - Parameter scalar: 判定する文字
    /// - Returns: 変化しない文字ならtrue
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
