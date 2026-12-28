//
//  ConvertRequestOptions.swift
//  Keyboard
//
//  Created by ensan on 2022/12/20.
//  Copyright © 2022 ensan. All rights reserved.
//

public import Foundation

package enum ZenzaiBackend: Sendable, Equatable {
    case zenz
    case nagamochi(library: URL)

    var cacheIdentity: String {
        switch self {
        case .zenz: "zenz"
        case .nagamochi(let library): library.absoluteURL.absoluteString
        }
    }

    var isRecurrent: Bool {
        if case .nagamochi = self { return true }
        return false
    }
}

public struct ConvertRequestOptions: Sendable {
    public enum PredictionMode: Sendable, Equatable {
        case autoMix
        case manualMix
        case disabled

        var isEnabled: Bool {
            self != .disabled
        }

        var shouldMix: Bool {
            self == .autoMix
        }
    }

    /// 通常の変換リクエストで classic typo correction をどう扱うかの設定。
    public enum TypoCorrectionMode: Sendable, Equatable, Hashable {
        /// プラットフォーム既定に従います。
        case automatic
        /// classic typo correction を常に有効にします。
        case enabled
        /// typo correction を無効にします。
        case disabled
    }
    /// 変換リクエストに必要な設定データ
    ///
    /// - parameters:
    ///   - N_best: 変換候補の数。上位`N`件までの言語モデル上の妥当性を保証します。大きくすると計算量が増加します。
    ///   - requireJapanesePrediction: 日本語の予測変換候補の扱い。`.autoMix`は候補に混ぜ、`.manualMix`は`ConversionResult`に分離、`.disabled`は生成しません。
    ///   - requireEnglishPrediction: 英語の予測変換候補の扱い。`.autoMix`は候補に混ぜ、`.manualMix`は`ConversionResult`に分離、`.disabled`は生成しません。ローマ字入力を用いた日本語入力では`.disabled`にした方が良いでしょう。
    ///   - keyboardLanguage: キーボードの言語を指定します。
    ///   - englishCandidateInRoman2KanaInput: `true`の場合、日本語ローマ字入力時に英語変換候補を出力します。`false`の場合、ローマ字入力時に英語変換候補を出力しません。
    ///   - fullWidthRomanCandidate: `true`の場合、全角英数字の変換候補が出力に含まれるようになります。
    ///   - halfWidthKanaCandidate: `true`の場合、半角カナの変換候補が出力に含まれるようになります。
    ///   - learningType: 学習モードを指定します。詳しくは`LearningType`を参照してください。
    ///   - maxMemoryCount: 学習が有効な場合に保持するデータの最大数を指定します。`0`の場合`learningType`を`nothing`に指定する方が適切です。
    ///   - shouldResetMemory: `true`の場合、変換を開始する前に学習データをリセットします。
    ///   - dictionaryResourceURL: 内蔵辞書データの読み出し先を指定します。
    ///   - memoryDirectoryURL: 学習データの保存先を指定します。書き込み可能なディレクトリを指定してください。
    ///   - sharedContainerURL: ユーザ辞書など、キーボード外で書き込んだ設定データの保存されているディレクトリを指定します。
    ///   - textReplacer: 予測変換のための置換機を指定します。
    ///   - specialCandidateProviders: 特殊変換を実施する変換関数を挿入します
    ///   - experimentalZenzaiPredictiveInput: Zenzai の予測入力フォールバックを有効にします（experimental）。
    ///   - typoCorrectionMode: 通常の変換リクエストで classic typo correction をどう扱うかを指定します。
    ///   - metadata: メタデータを指定します。詳しくは`ConvertRequestOptions.Metadata`を参照してください。
    public init(N_best: Int = 10, requireJapanesePrediction: PredictionMode, requireEnglishPrediction: PredictionMode, keyboardLanguage: KeyboardLanguage, englishCandidateInRoman2KanaInput: Bool = false, fullWidthRomanCandidate: Bool = false, halfWidthKanaCandidate: Bool = false, learningType: LearningType, maxMemoryCount: Int = 65536, shouldResetMemory: Bool = false, memoryDirectoryURL: URL, sharedContainerURL: URL, textReplacer: TextReplacer, specialCandidateProviders: [any SpecialCandidateProvider]?, zenzaiMode: ZenzaiMode = .off, preloadDictionary: Bool = false, experimentalZenzaiPredictiveInput: Bool = false, typoCorrectionMode: TypoCorrectionMode = .automatic, metadata: ConvertRequestOptions.Metadata?) {
        self.N_best = N_best
        self.requireJapanesePrediction = requireJapanesePrediction
        self.requireEnglishPrediction = requireEnglishPrediction
        self.keyboardLanguage = keyboardLanguage
        self.englishCandidateInRoman2KanaInput = englishCandidateInRoman2KanaInput
        self.fullWidthRomanCandidate = fullWidthRomanCandidate
        self.halfWidthKanaCandidate = halfWidthKanaCandidate
        self.learningType = learningType
        self.maxMemoryCount = maxMemoryCount
        self.shouldResetMemory = shouldResetMemory
        self.memoryDirectoryURL = memoryDirectoryURL
        self.sharedContainerURL = sharedContainerURL
        self.metadata = metadata
        self.textReplacer = textReplacer
        self.specialCandidateProviders = specialCandidateProviders ?? KanaKanjiConverter.defaultSpecialCandidateProviders
        self.zenzaiMode = zenzaiMode
        self.preloadDictionary = preloadDictionary
        self.experimentalZenzaiPredictiveInput = experimentalZenzaiPredictiveInput
        self.typoCorrectionMode = typoCorrectionMode

        if shouldResetMemory {
            print("Warning: Passing `shouldResetMemory: true` in `ConvertRequestOptions` is deprecated. Use `KanaKanjiConverter.resetMemory` instead.")
        }
    }

    public var N_best: Int
    public var requireJapanesePrediction: PredictionMode
    public var requireEnglishPrediction: PredictionMode
    public var keyboardLanguage: KeyboardLanguage
    // KeyboardSettingのinjection用途
    public var englishCandidateInRoman2KanaInput: Bool
    public var fullWidthRomanCandidate: Bool
    public var halfWidthKanaCandidate: Bool
    public var learningType: LearningType
    public var maxMemoryCount: Int
    public var shouldResetMemory: Bool
    /// 変換用
    public var textReplacer: TextReplacer
    // ディレクトリなど
    public var memoryDirectoryURL: URL
    public var sharedContainerURL: URL
    /// providers to generate "special" candidates such as Unicode conversion.
    public var specialCandidateProviders: [any SpecialCandidateProvider]
    public var zenzaiMode: ZenzaiMode
    public var preloadDictionary: Bool
    /// Enable experimental predictive input for Zenzai fallback candidates.
    public var experimentalZenzaiPredictiveInput: Bool
    /// 通常の変換リクエストで classic typo correction をどう扱うかの設定。
    public var typoCorrectionMode: TypoCorrectionMode
    // メタデータ
    public var metadata: Metadata?

    // MARK: プライベートAPI
    package var requestQuery: RequestQuery = .default

    static var `default`: Self {
        Self(
            N_best: 10,
            requireJapanesePrediction: .autoMix,
            requireEnglishPrediction: .autoMix,
            keyboardLanguage: .ja_JP,
            englishCandidateInRoman2KanaInput: true,
            learningType: .inputAndOutput,
            maxMemoryCount: 65536,
            shouldResetMemory: false,
            // dummy data, won't work
            memoryDirectoryURL: (try? FileManager.default.url(for: .libraryDirectory, in: .userDomainMask, appropriateFor: nil, create: false)) ?? Bundle.main.bundleURL,
            // dummy data, won't work
            sharedContainerURL: Bundle.main.bundleURL,
            textReplacer: .empty,
            specialCandidateProviders: nil,
            preloadDictionary: false,
            metadata: nil
        )
    }

    public struct Metadata: Sendable {
        /// - parameters:
        ///   - appVersionString: アプリのバージョンを指定します。このデータは`KanaKanjiCovnerter.toVersionCandidate(_:)`などで用いられます。
        @available(*, deprecated, renamed: "init(versionString:)", message: "it be removed in AzooKeyKanaKanjiConverter v1.0")
        public init(appVersionString: String) {
            self.versionString = "azooKey Version " + appVersionString
        }

        /// - parameters:
        ///   - versionString: アプリのバージョンを示す文字列全体を`"MyIME Version 0.7.1"`のように指定します。このデータは`KanaKanjiCovnerter.toVersionCandidate(_:)`などで用いられます。
        public init(versionString: String = "Powererd by AzooKeyKanaKanjiConverter") {
            self.versionString = versionString
        }
        var versionString: String
    }

    package enum RequestQuery: Sendable {
        case `default`
        case 完全一致
    }

    public struct ZenzaiV2DependentMode: Sendable, Equatable, Hashable {
        public init(profile: String? = nil, leftSideContext: String? = nil, maxLeftSideContextLength: Int? = nil) {
            self.profile = profile
            self.leftSideContext = leftSideContext
            self.maxLeftSideContextLength = maxLeftSideContextLength
        }

        /// プロフィールコンテクストを設定した場合、プロフィールを反映したプロンプトが自動的に付与されます。プロフィールは10〜20文字程度の長さにとどめることを推奨します。
        public var profile: String?
        /// 左側の文字列を文脈として与えます。
        public var leftSideContext: String?
        /// 文脈の最大長を制約します
        public var maxLeftSideContextLength: Int?
    }

    public struct ZenzaiV3DependentMode: Sendable, Equatable, Hashable {
        public init(
            profile: String? = nil,
            topic: String? = nil,
            style: String? = nil,
            preference: String? = nil,
            leftSideContext: String? = nil,
            rightSideContext: String? = nil,
            maxLeftSideContextLength: Int? = nil,
            maxRightSideContextLength: Int? = nil,
            enableAlignmentSeparator: Bool = false
        ) {
            self.profile = profile
            self.topic = topic
            self.style = style
            self.preference = preference
            self.leftSideContext = leftSideContext
            self.rightSideContext = rightSideContext
            self.maxLeftSideContextLength = maxLeftSideContextLength
            self.maxRightSideContextLength = maxRightSideContextLength
            self.enableAlignmentSeparator = enableAlignmentSeparator
        }

        /// プロフィールコンテクストを設定した場合、プロフィールを反映したプロンプトが自動的に付与されます。プロフィールは10〜20文字程度の長さにとどめることを推奨します。
        public var profile: String?
        /// topicを設定した場合、話題にあった変換が自動的に優先されます。話題は10〜20文字程度の長さにとどめることを推奨します。
        public var topic: String?
        /// styleを設定した場合、文章のスタイルにあった変換が自動的に優先されます。スタイルは10〜20文字程度の長さにとどめることを推奨します。
        public var style: String?
        /// preferenceコンテクストを設定した場合、ユーザの書き方の好みに合わせた変換が自動的に優先されます。preferenceは10〜20文字程度の長さにとどめることを推奨します。
        public var preference: String?
        /// 左側の文字列を文脈として与えます。
        public var leftSideContext: String?
        /// 右側の文字列を文脈として与えます。
        public var rightSideContext: String?
        /// 左文脈の最大長を制約します
        public var maxLeftSideContextLength: Int?
        /// 右文脈の最大長を制約します
        public var maxRightSideContextLength: Int?
        /// カーソル位置に応じたalignment separatorをプロンプトと候補に挿入します。
        public var enableAlignmentSeparator: Bool
    }

    public enum ZenzaiVersionDependentMode: Sendable, Equatable, Hashable {
        case v2(ZenzaiV2DependentMode)
        case v3(ZenzaiV3DependentMode)
    }

    public struct ZenzaiMode: Sendable, Equatable {
        public struct PersonalizationMode: Sendable, Equatable {
            public init(baseNgramLanguageModel: String, personalNgramLanguageModel: String, n: Int = 5, d: Double = 0.75, alpha: Float = 0.5) {
                self.baseNgramLanguageModel = baseNgramLanguageModel
                self.personalNgramLanguageModel = personalNgramLanguageModel
                self.n = n
                self.d = d
                self.alpha = alpha
            }

            var n: Int = 5
            var d: Double = 0.75
            var alpha: Float = 0.5
            var baseNgramLanguageModel: String
            var personalNgramLanguageModel: String
        }

        /// Zenzaiバックエンドのデバイス構成
        ///
        /// 使用するGGMLデバイスとGPUへオフロードする層数を指定する
        ///
        /// - Note: [Hazkey Community Patch]
        ///   7ka-hiira/AzooKeyKanaKanjiConverterのcommit 8b4befcから移植
        public struct DeviceConfig: Sendable, Equatable {
            /// デバイス構成を作成する
            ///
            /// - Parameters:
            ///   - deviceName: 使用するデバイス名 (nilの場合は自動選択)
            ///   - gpuLayers: GPUへオフロードする層数 (0はCPUのみ)
            public init(deviceName: String? = nil, gpuLayers: Int32 = 0) {
                self.deviceName = deviceName
                self.gpuLayers = gpuLayers
            }

            /// 使用するデバイス名 (nilの場合は自動選択)
            public var deviceName: String?
            /// GPUへオフロードする層数 (0はCPUのみ)
            public var gpuLayers: Int32
        }

        public static let off = ZenzaiMode(
            enabled: false,
            weightURL: URL(fileURLWithPath: ""),
            inferenceLimit: 10,
            requestRichCandidates: false,
            versionDependentMode: .v3(.init()),
            deviceConfig: DeviceConfig()
        )

        /// activate *Zenzai* - Neural Kana-Kanji Conversiion Engine
        /// - Parameters:
        ///    - weight: path for model weight (gguf)
        ///    - inferenceLimit: applying inference count limitation. Smaller limit makes conversion faster but quality will be worse. (Default: 10)
        ///    - requestRichCandidates: when this flag is true, the converter spends more time but generate richer N-Best candidates for candidate list view. Usually this option is not recommended for live conversion.
        ///    - personalizationMode: values for personalization.
        ///    - versionDependentMode: specify zenz model version and its configuration.
        ///    - deviceConfig: GGMLバックエンドデバイスの構成 (GPUへオフロードする層数とデバイス選択)
        ///    - correctionHistoryDirectory: 訂正履歴の保存先となる学習の保存先 (再帰型モデルの場合のみ使用し、nilなら訂正履歴を使用しない)
        ///    - searchCorrectionCheckpoints: 訂正履歴を記録し、過去の訂正と一致した変換で使用する
        ///    - useUserDictionaryHistory: 入力に含まれるユーザ辞書の語を履歴に加えて評価する
        ///
        /// - Note: [Hazkey Community Patch]
        ///   Linuxは再帰型モデルもこの経路で読み込むため、訂正履歴の保存先と設定を受け取る
        public static func on(weight: URL, inferenceLimit: Int = 10, requestRichCandidates: Bool = false, personalizationMode: PersonalizationMode?, versionDependentMode: ZenzaiVersionDependentMode = .v3(.init()), deviceConfig: DeviceConfig = DeviceConfig(), correctionHistoryDirectory: URL? = nil, searchCorrectionCheckpoints: Bool = true, useUserDictionaryHistory: Bool = true) -> Self {
            let (left, right): (String?, String?) = switch versionDependentMode {
            case let .v2(mode): (mode.leftSideContext, nil)
            case let .v3(mode): (mode.leftSideContext, mode.rightSideContext)
            }
            return ZenzaiMode(
                enabled: true,
                weightURL: weight,
                inferenceLimit: inferenceLimit,
                requestRichCandidates: requestRichCandidates,
                personalizationMode: personalizationMode,
                versionDependentMode: versionDependentMode,
                deviceConfig: deviceConfig,
                checkpointContext: correctionHistoryDirectory != nil && searchCorrectionCheckpoints
                    ? .init(left: left ?? "", right: right ?? "", inferDocumentScope: true, useLearnedCandidates: true)
                    : nil,
                useUserDictionaryHistory: correctionHistoryDirectory != nil && useUserDictionaryHistory,
                correctionHistoryDirectory: correctionHistoryDirectory
            )
        }
        /// Opt in to Nagamochi on Apple silicon macOS. The app supplies a trusted,
        /// bundled libazk-nagamochi.dylib and an RWKV-7 GGUF weight file.
        ///
        /// Pass a directory in the app's data container to opt in to persistent
        /// correction checkpoints. Pass nil to convert without correction history.
        public static func nagamochi(
            weight: URL,
            backendLibrary: URL,
            inferenceLimit: Int = 10,
            requestRichCandidates: Bool = false,
            context: ZenzaiV3DependentMode = .init(),
            correctionHistoryDirectory: URL? = nil,
            searchCorrectionCheckpoints: Bool = true,
            useUserDictionaryHistory: Bool = true
        ) -> Self {
            ZenzaiMode(
                enabled: true,
                weightURL: weight,
                inferenceLimit: inferenceLimit,
                requestRichCandidates: requestRichCandidates,
                versionDependentMode: .v3(context),
                // [Hazkey Community Patch]
                // このフォークのZenzaiModeはデバイス構成に既定値を持たないため、既定の構成 (自動選択) を明示する
                deviceConfig: DeviceConfig(),
                backend: .nagamochi(library: backendLibrary),
                checkpointContext: correctionHistoryDirectory != nil && searchCorrectionCheckpoints
                    ? .init(left: context.leftSideContext ?? "", right: context.rightSideContext ?? "",
                            inferDocumentScope: true, useLearnedCandidates: true)
                    : nil,
                useUserDictionaryHistory: correctionHistoryDirectory != nil && useUserDictionaryHistory,
                correctionHistoryDirectory: correctionHistoryDirectory
            )
        }

        var enabled: Bool
        var weightURL: URL
        var inferenceLimit: Int
        var requestRichCandidates: Bool
        var personalizationMode: PersonalizationMode?
        var versionDependentMode: ZenzaiVersionDependentMode
        /// GGMLバックエンドデバイスの構成
        ///
        /// - Note: [Hazkey Community Patch]
        var deviceConfig: DeviceConfig
        var backend: ZenzaiBackend = .zenz
        var checkpointContext: KanaKanjiConverter.ZenzaiCheckpointContext?
        var useUserDictionaryHistory = false
        var correctionHistoryDirectory: URL?

        // [Hazkey Community Patch]
        /// Zenzaiの評価で、ユーザ辞書の語と同じく保護する学習語 (読みはカタカナ、表記はラティスの語と同じもの)
        ///
        /// 読みと表記が一致する学習語のみを、この要求の間は評価で常に受け入れる
        ///
        /// 該当する語は学習語の制約を外す再試行へ送らず、次の打鍵の制約へ引き継がない
        ///
        /// 呼び出し側は、語を選び直した文脈と同じ文脈の要求にのみ渡す (全ての要求に渡すと、別の文脈でも語が固定される)
        public var protectedLearnedWords: Set<ProtectedLearnedWord> = []

        // [Hazkey Community Patch]
        public struct ProtectedLearnedWord: Sendable, Hashable {
            public init(ruby: String, word: String) {
                self.ruby = ruby
                self.word = word
            }

            public var ruby: String
            public var word: String
        }
    }
}
