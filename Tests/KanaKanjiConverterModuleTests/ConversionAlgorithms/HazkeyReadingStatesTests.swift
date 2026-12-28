// [Hazkey Community Patch]
// Nagamochiの読みの状態の選択と、先読みの予約の破棄を検証する
@testable import KanaKanjiConverterModule
import XCTest

final class HazkeyReadingStatesTests: XCTestCase {
    private let key = ZenzReadingStates.Key(composition: 1, history: .none)

    private func makeStates(_ items: [(tokens: [Int32], key: ZenzReadingStates.Key)], sequenceCount: Int = 8) throws -> ZenzReadingStates {
        var states = ZenzReadingStates(seqIds: (0 ..< Int32(sequenceCount)).map { 6 + $0 })
        for item in items {
            let seqId = try XCTUnwrap(states.takeSequence())
            states.insert(.init(tokens: item.tokens, key: item.key, seqId: seqId))
        }
        return states
    }

    /// 鍵が同じで先頭が一致する最も長い状態を選び、ロジットの開始位置を越える状態は選ばない
    func testSelectsTheLongestPrefixWithTheSameKey() throws {
        let otherComposition = ZenzReadingStates.Key(composition: 2, history: .none)
        let otherHistory = ZenzReadingStates.Key(composition: 1, history: .live(3))
        var states = try self.makeStates([
            ([1, 2], self.key), ([1, 2, 3], self.key), ([1, 9, 3, 4], self.key),
            ([1, 2, 3, 4], otherComposition), ([1, 2, 3, 4], otherHistory),
        ])
        XCTAssertEqual(states.longestState(prefixing: [1, 2, 3, 4, 5], limit: 4, key: self.key)?.tokens, [1, 2, 3])
        XCTAssertEqual(states.longestState(prefixing: [1, 2, 3, 4, 5], limit: 2, key: self.key)?.tokens, [1, 2])
        XCTAssertNil(states.longestState(prefixing: [7, 8], limit: 2, key: self.key))
    }

    /// 枠が埋まった場合は、最も長く使用していない状態のシーケンスを使い回す
    func testReusesTheLeastRecentlyUsedSequence() throws {
        var states = try self.makeStates([([1], self.key), ([1, 2], self.key), ([1, 2, 3], self.key)], sequenceCount: 3)
        XCTAssertEqual(states.longestState(prefixing: [1, 7], limit: 2, key: self.key)?.seqId, 6)
        XCTAssertEqual(states.takeSequence(), 7)
        XCTAssertEqual(states.states.map(\.seqId), [6, 8])
    }

    /// 予約は最新の1件のみで、取り出すと残らず、組成の終了で消える
    func testReservationIsReplacedTakenOnceAndDroppedWithItsComposition() throws {
        var states = try self.makeStates([([1], self.key), ([1], .init(composition: 2, history: .none))])
        states.reserve([1, 2], key: self.key)
        states.reserve([1, 2, 3], key: self.key)
        XCTAssertEqual(states.takeReservation()?.tokens, [1, 2, 3])
        XCTAssertNil(states.takeReservation())

        states.reserve([1, 2], key: self.key)
        XCTAssertEqual(states.remove(composition: 2), [7])
        XCTAssertNotNil(states.reservation)
        XCTAssertEqual(states.remove(composition: 1), [6])
        XCTAssertNil(states.reservation)
        XCTAssertTrue(states.states.isEmpty)
    }

    /// 予約の取り消しは指定した組成の予約のみを除き、確定取消で再利用する状態は残す
    func testCancelingAReservationKeepsTheStates() throws {
        var states = try self.makeStates([([1], self.key)])
        states.reserve([1, 2], key: self.key)
        states.cancelReservation(composition: 2)
        XCTAssertNotNil(states.reservation)
        states.cancelReservation(composition: 1)
        XCTAssertNil(states.reservation)
        XCTAssertEqual(states.states.map(\.tokens), [[1]])
    }

    /// シーケンスを確保できなかった場合は予約しない
    func testDoesNotReserveWithoutSequences() {
        var states = ZenzReadingStates(seqIds: [])
        states.reserve([1, 2], key: self.key)
        XCTAssertNil(states.reservation)
        XCTAssertNil(states.takeSequence())
    }

    /// 先読みの範囲は読みの末尾までで、文脈に含まれる出力タグでは区切らない
    func testReadingPrefixEndsBeforeTheLastOutputTag() {
        XCTAssertEqual(
            ZenzPromptBuilder.recurrentReadingPrefix(of: "\u{EE02}左\u{EE01}\u{EE00}カンジ\u{EE01}"),
            "\u{EE02}左\u{EE01}\u{EE00}カンジ"
        )
        XCTAssertNil(ZenzPromptBuilder.recurrentReadingPrefix(of: "\u{EE00}カンジ"))
    }
}
