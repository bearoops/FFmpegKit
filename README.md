# BearDemo

iOS / macOS 音视频开发演示工程，包含 **FFmpeg 常用示例**、**系统库同任务对比** 与 **VideoToolbox / AudioToolbox 底层框架示例** 三部分。

## 功能

- **FFmpeg 示例**：16 个常用示例，覆盖信息探测、转码压缩、裁剪拼接、滤镜画面、音频处理与 HLS 封装。每个示例显示等价 CLI 命令，可一键运行、查看进度与日志、分享输出文件。
- **系统库对比**：6 个 AVFoundation 示例，与 FFmpeg 侧同任务配对。可「仅运行系统库」或「一键对比」，显示两边耗时与产物大小。
- **底层框架**：4 个 VideoToolbox / AudioToolbox 示例，直接调用系统底层 C API——能力查询、H.264 硬编（VTCompressionSession）、PCM 采样率/格式转换与 AAC 编码（AudioConverter）。
- 各 Tab 均自动用 AVFoundation 生成 3 秒带音轨的测试素材，打开即可运行。

技术文档：[FFmpegKit/README.md](FFmpegKit/README.md)、[docs/AVFOUNDATION.md](docs/AVFOUNDATION.md)、[docs/TOOLBOX.md](docs/TOOLBOX.md)、[docs/FFMPEG-PRIMER.md](docs/FFMPEG-PRIMER.md)。

## 快速开始

1. 用 Xcode 26.2 打开 `BearDemo.xcodeproj`。
2. 选择 `BearDemo` scheme，在 iOS 模拟器、iOS 真机或 macOS 上运行。
3. 进入任意 Tab，等待测试素材生成，点击示例的「运行」或「一键对比」。

输出保存在 App 的 `Documents/FFmpegOutputs/`，其中系统库输出在 `System/` 子目录、底层框架输出在 `Toolbox/` 子目录、FFmpeg 输出在 `FFmpeg/` 子目录。

## 工程结构

| 目录 | 职责 |
|---|---|
| `FFmpegKit/` | 纯桥接库：`FFmpegProbe`、`FFmpegTranscoder`，基于 FFmpeg C API 暴露探测与转码能力。目录自带 `Package.swift`，支持 SwiftPM；技术文档见 [FFmpegKit/README.md](FFmpegKit/README.md) |
| `BearDemo/` | 演示 App：示例定义、SwiftUI 界面、素材生成、系统库对比 |
| `Vendor/FFmpeg.xcframework` | Xcode 工程使用的 FFmpeg 9.0.3 精简库（arm64） |
| `FFmpegKit/Vendor/FFmpeg.xcframework` | SwiftPM 包使用的同一份库副本（内容相同，git 自动去重） |
| `FFmpegBuild/` | FFmpeg 编译脚本与详细说明，见 [FFmpegBuild/README.md](FFmpegBuild/README.md) |

`FFmpegKit` target 链接 `Vendor/FFmpeg.xcframework`，`BearDemo` App 链接 `FFmpegKit.framework`；示例代码通过 `import FFmpegKit` 调用桥接 API，不直接依赖 C 接口。

### SwiftPM 集成

`FFmpegKit/` 目录同时是一个 SwiftPM 包，外部工程可直接依赖：

```swift
dependencies: [
    .package(path: "/path/to/BearDemo/FFmpegKit")
],
targets: [
    .executableTarget(name: "YourApp", dependencies: [
        .product(name: "FFmpegKit", package: "FFmpegKit")
    ])
]
```

包内 `binaryTarget` 使用 `CFFmpeg` 模块名（Xcode 工程侧用 `FFmpeg`），源码通过 `#if SWIFT_PACKAGE` 条件导入，两个集成路径互不干扰。系统库（VideoToolbox、AVFoundation、zlib 等）已在 `linkerSettings` 中声明。macOS 下验证可直接在包目录执行 `swift build --disable-sandbox`。

## 构建要求与限制

- Xcode 26.2；部署目标 iOS 16+ / macOS 13+；当前仅提供 **arm64** 切片（Apple Silicon Mac、iOS 真机与 arm64 模拟器）。
- iOS 模拟器 SDK 缺少 VideoToolbox 硬解 API，模拟器改用内置 `mpeg4` 编码；真机与 macOS 使用 `h264_videotoolbox`，示例通过 `FFmpegCodecs.defaultVideoCodec` 自动选择。
- FFmpeg 库为 LGPL 2.1+ 构建，未启用 x264/x265 等 GPL 组件。闭源分发前仍需评估 LGPL 动态链接义务与 H.264/AAC 专利授权。
- 需要重建 FFmpeg 库时执行 `FFmpegBuild/build_ffmpeg_xcframework.sh`，详见该目录 README。
