import SwiftUtils

// [Hazkey Community Patch]
/// 読みの大部分が等しい複数の変換で、辞書を引いた結果を共有する
///
/// 誤字訂正では、数文字のみ異なる読みを続けて変換するため、ほとんどの位置で同じ語を引く
///
/// 辞書と学習データが変わらない間に限り使用できる
final class SharedSurfaceLookups {
    /// 辞書を引いた結果を決める条件
    struct Key: Hashable {
        /// 語の開始位置から、語の長さの上限までの読み
        fileprivate var characters: [Int32]
        /// 語の終端の下限 (開始位置からの文字数)
        fileprivate var minimumLength: Int
        /// 開始位置の直前と、読みの範囲の直後が数字かどうか (隣が数字の場合は数の語を作らない)
        fileprivate var followsNumber: Bool
        fileprivate var precedesNumber: Bool
    }

    /// 見つかった語と、開始位置からの文字数
    typealias Entry = (data: DicdataElement, length: Int)

    private var characterIDs: [Character: Int32] = [:]
    private var text: (surface: String, characters: [Character], ids: [Int32]) = ("", [], [])
    private var entries: [Key: [Entry]] = [:]

    /// カタカナに直した読みを返す
    func characters(of surface: String) -> [Character] {
        if self.text.surface != surface {
            let characters = Array(surface.toKatakana())
            let ids = characters.map { character in
                if let id = self.characterIDs[character] {
                    return id
                }
                let id = Int32(self.characterIDs.count)
                self.characterIDs[character] = id
                return id
            }
            self.text = (surface, characters, ids)
        }
        return self.text.characters
    }

    /// 直前にcharacters(of:)へ渡した読みの、指定した範囲の条件を作成する
    func key(for range: TypoCorrectionGenerator.ProcessRange) -> Key {
        let (_, characters, ids) = self.text
        let end = range.rightIndexRange.upperBound
        return Key(
            characters: Array(ids[range.leftIndex ..< end]),
            minimumLength: range.rightIndexRange.lowerBound - range.leftIndex,
            followsNumber: range.leftIndex > 0 && characters[range.leftIndex - 1].isNumber,
            precedesNumber: end < characters.count && characters[end].isNumber
        )
    }

    subscript(key: Key) -> [Entry]? {
        get { self.entries[key] }
        set { self.entries[key] = newValue }
    }
}
