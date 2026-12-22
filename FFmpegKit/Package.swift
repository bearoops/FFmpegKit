// swift-tools-version: 5.9
import PackageDescription

/// 让 FFmpegKit 目录同时可作为 SwiftPM 包被外部工程引用。
/// BearDemo 工程仍使用原有的 FFmpegKit.framework target，二者共享同一份源码。
let package = Package(
    name: "FFmpegKit",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [
        .library(name: "FFmpegKit", targets: ["FFmpegKit"])
    ],
    targets: [
        .binaryTarget(
            name: "CFFmpeg",
            path: "Vendor/FFmpeg.xcframework"
        ),
        .target(
            name: "FFmpegKit",
            dependencies: ["CFFmpeg"],
            path: ".",
            exclude: ["Package.swift", "README.md", "Vendor"],
            sources: ["FFmpegProbe.swift", "FFmpegTranscoder.swift"],
            linkerSettings: [
                .linkedLibrary("z"),
                .linkedLibrary("bz2"),
                .linkedLibrary("c++"),
                .linkedLibrary("iconv"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("VideoToolbox")
            ]
        )
    ]
)
