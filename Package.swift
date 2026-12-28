// swift-tools-version: 6.1
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription
import Foundation

var swiftSettings: [SwiftSetting] = [
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("MemberImportVisibility"),
    .enableUpcomingFeature("InternalImportsByDefault"),
    .interoperabilityMode(.Cxx, .when(traits: ["Zenzai", "ZenzaiCPU"]))
]

var dependencies: [Package.Dependency] = [
    // Dependencies declare other packages that this package depends on.
    // .package(url: /* package url */, from: "1.0.0"),
    .package(url: "https://github.com/apple/swift-algorithms", from: "1.0.0"),
    .package(url: "https://github.com/apple/swift-collections", from: "1.0.0"),
    .package(url: "https://github.com/apple/swift-argument-parser", .upToNextMajor(from: "1.0.0")),
    .package(url: "https://github.com/ensan-hcl/swift-tokenizers", from: "0.0.1")
]

var efficientNGramDependencies: [Target.Dependency] = [
    .product(name: "Transformers", package: "swift-tokenizers")
]

#if (!os(Linux) || !canImport(Android)) && !os(Windows)
// Android環境・Windows環境ではSwiftyMarisaが利用できないため、EfficientNGramは除外する。
dependencies.append(.package(url: "https://github.com/ensan-hcl/SwiftyMarisa", from: "0.0.1"))
efficientNGramDependencies.append(.product(name: "SwiftyMarisa", package: "SwiftyMarisa", condition: .when(traits: ["Zenzai", "ZenzaiCPU"])))
#endif


var targets: [Target] = [
    // Targets are the basic building blocks of a package. A target can define a module or a test suite.
    // Targets can depend on other targets in this package, and on products in packages this package depends on.
    .target(
        name: "SwiftUtils",
        dependencies: [
            .product(name: "Algorithms", package: "swift-algorithms")
        ],
        resources: [],
        swiftSettings: swiftSettings
    ),
    .target(
        name: "EfficientNGram",
        dependencies: efficientNGramDependencies,
        resources: [.copy("tokenizer")],
        swiftSettings: swiftSettings
    ),
    .target(
        name: "KanaKanjiConverterModuleWithDefaultDictionary",
        dependencies: [
            "KanaKanjiConverterModule"
        ],
        exclude: [
            "azooKey_dictionary_storage/README.md",
            "azooKey_dictionary_storage/LICENSE",
            "azooKey_emoji_dictionary_storage/data",
            "azooKey_emoji_dictionary_storage/scripts",
            "azooKey_emoji_dictionary_storage/requirements.txt",
            "azooKey_emoji_dictionary_storage/README.md",
        ],
        resources: [
            .copy("azooKey_dictionary_storage/Dictionary"),
            .copy("azooKey_emoji_dictionary_storage/EmojiDictionary"),
        ],
        swiftSettings: swiftSettings
    ),
    .executableTarget(
        name: "CliTool",
        dependencies: [
            "KanaKanjiConverterModuleWithDefaultDictionary",
            .product(name: "ArgumentParser", package: "swift-argument-parser"),
        ],
        swiftSettings: swiftSettings
    ),
    .testTarget(
        name: "SwiftUtilsTests",
        dependencies: ["SwiftUtils"],
        resources: [],
        swiftSettings: swiftSettings
    ),
    .testTarget(
        name: "EfficientNGramTests",
        dependencies: ["EfficientNGram"],
        resources: [],
        swiftSettings: swiftSettings
    ),
    .testTarget(
        name: "KanaKanjiConverterModuleTests",
        dependencies: ["KanaKanjiConverterModule", "CZenzBackend"],
        resources: [
            .copy("DictionaryMock")
        ],
        swiftSettings: swiftSettings
    ),
    .testTarget(
        name: "KanaKanjiConverterModuleWithDefaultDictionaryTests",
        dependencies: [
            "KanaKanjiConverterModuleWithDefaultDictionary",
            .product(name: "Collections", package: "swift-collections")
        ],
        swiftSettings: swiftSettings
    )
]

#if os(Linux) && !canImport(Android)
func checkObjcAvailability() -> Bool {
    do {
        let linkCheck = Process()
        linkCheck.executableURL = URL(fileURLWithPath: "/bin/sh")
        linkCheck.arguments = ["-c", "echo 'int main() { return 0; }' | clang -x c - -lobjc -o /dev/null"]
        
        try linkCheck.run()
        linkCheck.waitUntilExit()
        
        if linkCheck.terminationStatus != 0 {
            print("Cannot link with -lobjc")
            return false
        }
        return true
    } catch {
        print("Error checking Objective-C availability: \(error)")
        return false
    }
}

if checkObjcAvailability() {
    print("Objective-C runtime is available")
    targets = targets.map { target in
        if target.name == "CliTool" || target.name == "KanaKanjiConverterModuleWithDefaultDictionaryTests" {
        let modifiedTarget = target
        modifiedTarget.linkerSettings = [.linkedLibrary("objc")]
        return modifiedTarget
        }
        return target
    }
}
#endif

let zenzTraits: Set<String> = ["Zenzai", "ZenzaiCPU"]
var neuralDependencies: [Target.Dependency] = ["CZenzBackend"]
#if os(macOS)
let frameworkPlatforms: [Platform] = [.macOS, .iOS, .tvOS, .visionOS]
if ProcessInfo.processInfo.environment["AZK_LOCAL_ZENZ_FRAMEWORK"] == "1" {
    targets.append(.binaryTarget(
        name: "ZenzBackend",
        path: "Native/ZenzBackend/Artifacts/ZenzBackend.xcframework"
    ))
} else {
    targets.append(.binaryTarget(
        name: "ZenzBackend",
        url: "https://github.com/azooKey/AzooKeyKanaKanjiConverter/releases/download/zenz-backend-v4/ZenzBackend.xcframework.zip",
        checksum: "cb0b60fa6dd2ea8f8284dee3ece874a518691fe4adcb18af94f488e891a1d26a"
    ))
}
swiftSettings.append(.define("AZKZenzFramework", .when(platforms: frameworkPlatforms)))
neuralDependencies.append(.target(name: "ZenzBackend", condition: .when(platforms: frameworkPlatforms, traits: zenzTraits)))
#endif
#if os(Linux) || os(Windows)
// [Hazkey Community Patch]
// Hazkey CommunityのZenzContextは、llama.cppを直接呼び出し、
// GGMLデバイス選択・Vulkanバックエンドの読み込み・CPUスレッドプール・モデルメタデータ (jinen判定)・候補一覧用の評価で得たロジットの再利用を使用する
//
// 上流のCZenzBackend (azk_neural_api_v1) はこれらを提供せず、
// backend.cも旧llama.cpp API (llama_kv_cache_seq_*、flash_attn、use_mmap) に依存するため、現在固定しているllama.cppのリビジョンではビルドできない
// Linux/Windowsでは、backend.cをビルドせず、従来どおりKanaKanjiConverterModuleからllama.cppへ直接依存する
//
// NeuralRuntime.swiftは、HazkeyDirectLlamaが定義されている時NeuralTokenの定義のみを残す
// [Hazkey Community Patch]
// LinuxでもINT4の圧縮形式のみを扱うCの補助をビルドする (backend.cは含めない)
targets.append(
    .target(
        name: "CZenzBackend",
        path: "Sources/CZenzBackend",
        exclude: ["backend.c"],
        publicHeadersPath: "include"
    )
)
targets.append(.systemLibrary(name: "llama.cpp"))
neuralDependencies = [.target(name: "CZenzBackend"), .target(name: "llama.cpp", condition: .when(traits: zenzTraits))]
swiftSettings.append(.define("HazkeyDirectLlama"))
#else
targets.append(.target(name: "CZenzBackend"))
#endif
targets.append(
    .target(
        name: "KanaKanjiConverterModule",
        dependencies: [
            "SwiftUtils",
            .target(name: "EfficientNGram"),
            .product(name: "Collections", package: "swift-collections"),
        ] + neuralDependencies,
        swiftSettings: swiftSettings
    )
)

let package = Package(
    name: "AzooKeyKanaKanjiConverter",
    platforms: [.iOS(.v17), .macOS(.v13)],
    products: [
        // Products define the executables and libraries a package produces, and make them visible to other packages.
        .library(
            name: "SwiftUtils",
            targets: ["SwiftUtils"]
        ),
        /// デフォルト辞書データを含むバージョンの辞書モジュール
        .library(
            name: "KanaKanjiConverterModuleWithDefaultDictionary",
            targets: ["KanaKanjiConverterModuleWithDefaultDictionary"]
        ),
        /// 辞書データを含まないバージョンの辞書モジュール
        .library(
            name: "KanaKanjiConverterModule",
            targets: ["KanaKanjiConverterModule"]
        ),
    ],
    traits: [
        .trait(name: "Zenzai"),
        .trait(name: "ZenzaiCPU"),
        .default(enabledTraits: [])
    ],
    dependencies: dependencies,
    targets: targets
)
