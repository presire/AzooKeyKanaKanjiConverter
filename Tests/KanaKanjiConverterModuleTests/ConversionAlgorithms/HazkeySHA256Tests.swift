import Foundation
import XCTest
@testable import KanaKanjiConverterModule

// [Hazkey Community Patch]
/// HazkeySHA256の標準ベクタと境界長の検証
///
/// NISTの既知ダイジェストと、Data経路・生バイト列経路の一致を確認する
final class HazkeySHA256Tests: XCTestCase {
    /// 既知の標準ベクタとダイジェストが一致することを確認する
    func testKnownVectors() {
        let vectors: [(message: Data, expected: String)] = [
            (Data(), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"),
            (Data("abc".utf8), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"),
            (Data("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8),
             "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"),
            (Data(repeating: 0x61, count: 1_000_000),
             "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0"),
        ]
        for vector in vectors {
            XCTAssertEqual(
                hexString(HazkeySHA256.hash(vector.message)),
                vector.expected,
                "message length \(vector.message.count)"
            )
        }
    }

    /// 長さ0から130でData経路と生バイト列経路が一致することを確認する
    func testDataAndBufferAgree() {
        let bytes = (0..<131).map { UInt8($0 & 0xFF) }
        for length in 0...130 {
            let prefix = Array(bytes.prefix(length))
            let fromData = HazkeySHA256.hash(Data(prefix))
            let fromBuffer = prefix.withUnsafeBytes { HazkeySHA256.hash($0) }
            XCTAssertEqual(fromData, fromBuffer, "length \(length)")
        }
    }

    /// ダイジェストを小文字の16進文字列へ変換する
    ///
    /// - Parameter data: 変換するダイジェスト
    /// - Returns: 小文字16進の文字列
    private func hexString(_ data: Data) -> String {
        let digits: [Character] = ["0", "1", "2", "3", "4", "5", "6", "7",
                                   "8", "9", "a", "b", "c", "d", "e", "f"]
        var result = ""
        result.reserveCapacity(data.count * 2)
        for byte in data {
            result.append(digits[Int(byte >> 4)])
            result.append(digits[Int(byte & 0x0F)])
        }
        return result
    }
}
