// swift-tools-version: 6.2
import PackageDescription
import Foundation

/// Monorepo layout:
/// - Sources/Voice            → menu-bar voice dictation app (VibeVoiceOSS)
/// - Sources/InputMethod      → IMK pinyin input method (VibeVoiceInputMethod)
/// - Sources/Shared           → cross-product bridge (voice ↔ IMK)
/// - Sources/Pinyin           → pinyin engine, lexicon, candidate ranking
/// - Sources/Rime             → librime C adapter
/// - Sources/ObjCExceptionCatcher
///
/// Resources:
/// - Resources/Voice          → app Info.plist, entitlements, icon
/// - Resources/InputMethod    → RimeData, Lexicon, CandidateRanker, Linghan assets

// The packaging script validates this prefix before invoking SwiftPM. Do not
// probe the filesystem here: SwiftPM caches manifest evaluation, which can
// preserve a pre-install "librime missing" result after librime is installed.
let homebrewRimePrefix = ProcessInfo.processInfo.environment["VIBE_VOICE_RIME_PREFIX"]
    ?? "/opt/homebrew/opt/librime"
let rimeCSettings: [CSetting] = [
    .unsafeFlags(["-I\(homebrewRimePrefix)/include"])
]
let rimeLinkerSettings: [LinkerSetting] = [
    .unsafeFlags(["-L\(homebrewRimePrefix)/lib", "-lrime"])
]

let sherpaPrefix = ProcessInfo.processInfo.environment["VIBE_VOICE_SHERPA_PREFIX"]
    ?? URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Vendor/sherpa-onnx")
        .path
let sherpaCSettings: [CSetting] = [
    .unsafeFlags(["-I\(sherpaPrefix)/include"])
]
let sherpaLinkerSettings: [LinkerSetting] = [
    .unsafeFlags([
        "-L\(sherpaPrefix)/lib",
        "-lsherpa-onnx-c-api",
        "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks",
        "-Xlinker", "-rpath", "-Xlinker", "\(sherpaPrefix)/lib",
    ])
]

let package = Package(
    name: "VibeVoiceOSS",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "VibeVoiceOSS", targets: ["VibeVoiceOSS"]),
        .executable(name: "VibeVoiceInputMethod", targets: ["VibeVoiceInputMethod"])
    ],
    dependencies: [
        // Vendored + patched: upstream pins mlx-swift `main`, which now requires Swift 6.3.
        // Local pin uses mlx-swift 0.31.4 (last release compatible with Swift 6.2.x).
        .package(path: "Vendor/mlx-swift-asr"),
        .package(url: "https://github.com/argmaxinc/argmax-oss-swift.git", from: "1.0.0"),
    ],
    targets: [
        // Cross-product: voice ↔ IMK request bridge (file + Darwin notification).
        .target(
            name: "VibeVoiceShared",
            path: "Sources/Shared"
        ),
        // Pinyin engine shared by the IMK server (and Voice settings that tune it).
        .target(
            name: "VibeVoicePinyin",
            dependencies: ["VibeVoiceShared"],
            path: "Sources/Pinyin"
        ),
        .target(
            name: "VibeVoiceRime",
            path: "Sources/Rime",
            publicHeadersPath: "include",
            cSettings: rimeCSettings,
            linkerSettings: rimeLinkerSettings
        ),
        .target(
            name: "VibeVoiceSherpaOnnx",
            path: "Sources/SherpaOnnx",
            publicHeadersPath: "include",
            cSettings: sherpaCSettings,
            linkerSettings: sherpaLinkerSettings
        ),
        .target(
            name: "ObjCExceptionCatcher",
            path: "Sources/ObjCExceptionCatcher",
            publicHeadersPath: "include"
        ),
        .executableTarget(
            name: "VibeVoiceOSS",
            dependencies: [
                "VibeVoiceShared",
                "VibeVoicePinyin",
                "VibeVoiceSherpaOnnx",
                "ObjCExceptionCatcher",
                .product(name: "ArgmaxOSS", package: "argmax-oss-swift"),
                .product(name: "MLXASR", package: "mlx-swift-asr"),
                .product(name: "WhisperKit", package: "argmax-oss-swift"),
            ],
            path: "Sources/Voice"
        ),
        .executableTarget(
            name: "VibeVoiceInputMethod",
            dependencies: ["VibeVoiceShared", "VibeVoicePinyin", "VibeVoiceRime"],
            path: "Sources/InputMethod",
            exclude: ["InputMethodInfo.plist", "en.lproj", "zh-Hans.lproj"]
        ),
        .testTarget(
            name: "VoiceTests",
            dependencies: ["VibeVoiceOSS"]
        ),
        .testTarget(
            name: "PinyinTests",
            dependencies: ["VibeVoicePinyin", "VibeVoiceRime"]
        ),
        .testTarget(
            name: "SharedTests",
            dependencies: ["VibeVoiceShared"]
        ),
    ]
)
