import Foundation
import SwiftUtils

// [Hazkey Community Patch]
// 読みの異なる入力のどちらが文脈に合うかを比べるための採点

extension ZenzContext {
    /// 左文脈の後に続く読みとして、firstがsecondより自然な度合いを返す
    ///
    /// - Returns: 対数確率の差 (first - second)、推論に失敗した場合はnil
    func readingPreference(of first: String, over second: String, leftSideContext: String) -> Float? {
        let prompt = self.encode(
            ZenzPromptBuilder.readingScoringPrompt(leftSideContext: leftSideContext), addBOS: true)
        let (firstTokens, secondTokens) = (
            prompt + self.encode(first.toKatakana(), addBOS: false),
            prompt + self.encode(second.toKatakana(), addBOS: false)
        )
        return self.continuationScores(firstTokens, secondTokens).map { $0.0 - $0.1 }
    }
}

extension KanaKanjiConverter {
    /// 左文脈の後に続く読みとして、firstがsecondより自然な度合いを返す
    ///
    /// - Parameters:
    ///   - first: 比べる読み (直接入力の英字を含めてよい)
    ///   - second: 比べる読み
    ///   - zenzaiMode: ニューラル変換の設定 (モデルと左文脈を使用する)
    /// - Returns: 対数確率の差 (first - second)、ニューラル変換が無効の場合や採点できないモデルの場合はnil
    public func zenzaiReadingPreference(
        of first: String, over second: String, zenzaiMode: ConvertRequestOptions.ZenzaiMode
    ) -> Float? {
        guard zenzaiMode.enabled, case .v3(let mode) = zenzaiMode.versionDependentMode,
              let model = self.getModel(
                modelURL: zenzaiMode.weightURL, deviceConfig: zenzaiMode.deviceConfig, backend: zenzaiMode.backend) else {
            return nil
        }
        return model.readingPreference(
            of: first, over: second,
            leftSideContext: String((mode.leftSideContext ?? "").suffix(mode.maxLeftSideContextLength ?? 40)))
    }
}
