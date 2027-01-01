// [Hazkey Community Patch]
// 誤字訂正の表記の採点 (ZenzSurfaceScorer) を実モデルで検証する
// AZK_TEST_SURFACE_SCORE_MODELにモデルのパス、AZK_TEST_SURFACE_SCORE_DEVICEにデバイス名 (省略時はCPU) を指定する
@testable import KanaKanjiConverterModule
@testable import KanaKanjiConverterModuleWithDefaultDictionary
import XCTest

#if Zenzai || ZenzaiCPU
final class HazkeySurfaceScoreTests: XCTestCase {
    private func mode() throws -> ConvertRequestOptions.ZenzaiMode {
        let environment = ProcessInfo.processInfo.environment
        guard let model = environment["AZK_TEST_SURFACE_SCORE_MODEL"] else {
            throw XCTSkip("Set AZK_TEST_SURFACE_SCORE_MODEL to run this test")
        }
        loadGGMLBackends(from: environment["GGML_BACKEND_DIR"])
        let device = environment["AZK_TEST_SURFACE_SCORE_DEVICE"] ?? "CPU"
        return .on(
            weight: URL(fileURLWithPath: model),
            personalizationMode: nil,
            deviceConfig: .init(deviceName: device, gpuLayers: device == "CPU" ? 0 : 99)
        )
    }

    /// 前回の採点を再利用しても、表記どうしの差は最初から採点した場合と同じになる
    func testReusedScoresMatchFreshScores() throws {
        let mode = try self.mode()
        let surfaces = ["憑依する", "表示する", "用意する", "表記する"]
        let converter = KanaKanjiConverter.withDefaultDictionary()
        func scores(_ surfaces: [String], left: String) throws -> [SurfaceScore] {
            try XCTUnwrap(converter.surfaceScores(surfaces, leftContext: left, rightContext: "", zenzaiMode: mode))
        }

        let fresh = try scores(surfaces, left: "画面にエラーを")
        XCTAssertGreaterThan(fresh[1].value, fresh[0].value)
        // 一部のみ共通する文と、共通しない文を挟む
        _ = try scores(["憑依", "表示", "表示し"], left: "画面にエラーを")
        let partlyReused = try scores(surfaces, left: "画面にエラーを")
        _ = try scores(surfaces, left: "悪霊が人間に")
        let recomputed = try scores(surfaces, left: "画面にエラーを")

        for scores in [partlyReused, recomputed] {
            for index in surfaces.indices {
                XCTAssertEqual(scores[index].value - scores[0].value, fresh[index].value - fresh[0].value, accuracy: 1, surfaces[index])
                XCTAssertEqual(try XCTUnwrap(scores[index].ending), try XCTUnwrap(fresh[index].ending), accuracy: 1, surfaces[index])
            }
        }
    }

    /// 文の長さの合計がコンテキストの長さを超えても、共通する枝を除いて収まる場合は採点する
    func testLongTextsSharingBranchesAreScored() throws {
        let mode = try self.mode()
        let body = String(repeating: "昨日の会議で決まった内容を資料にまとめて関係者へ送付しました。", count: 3)
        let surfaces = ["咋" + body] + ["を", "に", "で", "が", "は", "も", "と", "へ", "の"].map { body + $0 }
        let converter = KanaKanjiConverter.withDefaultDictionary()
        XCTAssertEqual(converter.surfaceScores(surfaces, leftContext: "", rightContext: "", zenzaiMode: mode)?.count, surfaces.count)
    }
}
#endif
