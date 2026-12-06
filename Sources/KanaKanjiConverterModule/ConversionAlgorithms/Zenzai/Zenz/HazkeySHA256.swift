import Foundation

/// SHA-256 (FIPS 180-4) のダイジェスト計算
///
/// Linux には [CryptoKit] が無いため、訂正履歴や状態ファイルの照合に使う SHA-256 を固定実装で提供する
///
/// 入力は 64 バイトのブロック単位で直接読み、ブロックごとのヒープ確保は行わない
///
/// - Note: [Hazkey Community Patch] Nagamochiの訂正履歴 (Linux)
enum HazkeySHA256 {
    /// 初期ハッシュ値 [H0] から [H7] (FIPS 180-4 の初期値)
    private static let initialState: [UInt32] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
        0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19
    ]

    /// ラウンド定数 [K] (FIPS 180-4 の 64 語)
    private static let roundConstants: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5,
        0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
        0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc,
        0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7,
        0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
        0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3,
        0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5,
        0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
        0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
    ]

    /// [Data] の SHA-256 ダイジェストを計算する
    ///
    /// - Parameter data: ハッシュ対象のデータ
    /// - Returns: 32 バイトのダイジェスト (ビッグエンディアンで連結した [H0] から [H7])
    static func hash(_ data: Data) -> Data {
        data.withUnsafeBytes { hash($0) }
    }

    /// 生バイト列の SHA-256 ダイジェストを計算する
    ///
    /// 先頭から 64 バイトのブロックを直接処理し、末尾だけを固定長の作業配列へ複写してパディングする
    ///
    /// 長さが 0 の場合や、パディングが追加ブロックを要する場合も処理できる
    ///
    /// - Parameter bytes: ハッシュ対象の生バイト列
    /// - Returns: 32 バイトのダイジェスト
    static func hash(_ bytes: UnsafeRawBufferPointer) -> Data {
        var state = initialState
        let count = bytes.count
        return withUnsafeTemporaryAllocation(of: UInt32.self, capacity: 64) { schedule in
            var processed = 0
            if let base = bytes.baseAddress {
                let pointer = base.assumingMemoryBound(to: UInt8.self)
                while processed + 64 <= count {
                    compress(pointer + processed, state: &state, schedule: schedule)
                    processed += 64
                }
            }
            // 末尾ブロックは 0x80 とビット長を足した固定長配列で作る
            let remainder = count - processed
            let paddedSize = remainder < 56 ? 64 : 128
            var tail = [UInt8](repeating: 0, count: paddedSize)
            tail.withUnsafeMutableBufferPointer { tailBuffer in
                if remainder > 0, let base = bytes.baseAddress {
                    tailBuffer.baseAddress!.update(
                        from: base.assumingMemoryBound(to: UInt8.self) + processed,
                        count: remainder
                    )
                }
                tailBuffer[remainder] = 0x80
                var bits = UInt64(count) &* 8
                var lengthIndex = paddedSize
                while lengthIndex > paddedSize - 8 {
                    lengthIndex -= 1
                    tailBuffer[lengthIndex] = UInt8(truncatingIfNeeded: bits)
                    bits >>= 8
                }
                var offset = 0
                while offset < paddedSize {
                    compress(tailBuffer.baseAddress! + offset, state: &state, schedule: schedule)
                    offset += 64
                }
            }
            return serialize(state)
        }
    }

    /// 64 バイトのブロックを圧縮関数へ通して [state] を更新する
    ///
    /// - Parameters:
    ///   - block: 64 バイトのブロック先頭
    ///   - state: 更新する 8 ワードのハッシュ状態
    ///   - schedule: 64 語のメッセージスケジュール (呼び出し元が確保する作業領域)
    private static func compress(
        _ block: UnsafePointer<UInt8>,
        state: inout [UInt32],
        schedule: UnsafeMutableBufferPointer<UInt32>
    ) {
        let message = schedule.baseAddress!
        for i in 0..<16 {
            let j = i * 4
            message[i] = (UInt32(block[j]) << 24)
                | (UInt32(block[j + 1]) << 16)
                | (UInt32(block[j + 2]) << 8)
                | UInt32(block[j + 3])
        }
        for i in 16..<64 {
            let w15 = message[i - 15]
            let w2 = message[i - 2]
            let s0 = rotateRight(w15, 7) ^ rotateRight(w15, 18) ^ (w15 >> 3)
            let s1 = rotateRight(w2, 17) ^ rotateRight(w2, 19) ^ (w2 >> 10)
            message[i] = message[i - 16] &+ s0 &+ message[i - 7] &+ s1
        }

        var a = state[0]
        var b = state[1]
        var c = state[2]
        var d = state[3]
        var e = state[4]
        var f = state[5]
        var g = state[6]
        var h = state[7]

        for i in 0..<64 {
            let s1 = rotateRight(e, 6) ^ rotateRight(e, 11) ^ rotateRight(e, 25)
            let choice = (e & f) ^ (~e & g)
            let temp1 = h &+ s1 &+ choice &+ roundConstants[i] &+ message[i]
            let s0 = rotateRight(a, 2) ^ rotateRight(a, 13) ^ rotateRight(a, 22)
            let majority = (a & b) ^ (a & c) ^ (b & c)
            let temp2 = s0 &+ majority
            h = g
            g = f
            f = e
            e = d &+ temp1
            d = c
            c = b
            b = a
            a = temp1 &+ temp2
        }

        state[0] = state[0] &+ a
        state[1] = state[1] &+ b
        state[2] = state[2] &+ c
        state[3] = state[3] &+ d
        state[4] = state[4] &+ e
        state[5] = state[5] &+ f
        state[6] = state[6] &+ g
        state[7] = state[7] &+ h
    }

    /// 8 ワードの状態をビッグエンディアンの 32 バイトへ直列化する
    ///
    /// - Parameter state: 直列化するハッシュ状態
    /// - Returns: 32 バイトのダイジェスト
    private static func serialize(_ state: [UInt32]) -> Data {
        var digest = Data(count: 32)
        digest.withUnsafeMutableBytes { raw in
            let pointer = raw.bindMemory(to: UInt8.self).baseAddress!
            for i in 0..<8 {
                let word = state[i]
                pointer[i * 4] = UInt8(truncatingIfNeeded: word >> 24)
                pointer[i * 4 + 1] = UInt8(truncatingIfNeeded: word >> 16)
                pointer[i * 4 + 2] = UInt8(truncatingIfNeeded: word >> 8)
                pointer[i * 4 + 3] = UInt8(truncatingIfNeeded: word)
            }
        }
        return digest
    }

    /// 32 ビットを右へ [amount] ビット回転する
    ///
    /// - Parameters:
    ///   - value: 回転する値
    ///   - amount: 回転量
    /// - Returns: 回転後の値
    @inline(__always)
    private static func rotateRight(_ value: UInt32, _ amount: UInt32) -> UInt32 {
        (value >> amount) | (value << (32 - amount))
    }
}
