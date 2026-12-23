# AVFoundation 系统库技术文档

本工程「系统库对比」Tab 的 6 个示例基于 AVFoundation 高层 API，与 FFmpeg 侧同任务一一配对，用于对比系统库与 FFmpeg 在代码量、耗时与产物上的差异。

- 源码：`BearDemo/AVFoundationExamples.swift`（示例定义与执行器）、`BearDemo/SystemCompareView.swift`（SwiftUI 界面）
- 依赖：AVFoundation / CoreMedia / ImageIO / UniformTypeIdentifiers（均为系统框架，无第三方依赖）
- 平台：iOS 16+ / macOS 13+

## 1. 模块结构

```
┌──────────────────────────────────────────────────────┐
│  BearDemo（App target）                              │
│  ├── SystemExamples.all      6 个示例配置            │
│  ├── AVFoundationRunner.run  异步执行器              │
│  └── SystemCompareView       UI：素材 / 运行 / 对比   │
└───────────────┬───────────────────────┬──────────────┘
                │                       │
    ┌───────────▼──────────┐   ┌────────▼─────────┐
    │ AVFoundation         │   │ FFmpegKit        │
    │ Asset / Export /     │   │ Probe /          │
    │ ImageGenerator       │   │ Transcoder       │
    └──────────────────────┘   └──────────────────┘
```

`AVFoundationExamples.swift` 顶部还 `import VideoToolbox` / `import AudioToolbox`，底层框架示例见 [TOOLBOX.md](TOOLBOX.md)。

## 2. 核心 API 体系

| API | 职责 | 本工程用途 |
|---|---|---|
| `AVURLAsset` | 表示本地/远程媒体资源，异步加载属性 | 所有示例的入口；替代已弃用的 `AVAsset(url:)` |
| `AVAsset.load(_:)` / `loadTracks(withMediaType:)` | 异步读取 `duration`、`tracks`、`naturalSize`、`nominalFrameRate`、`formatDescriptions` | 探测、composition 构建 |
| `AVAssetExportSession` | 按预设导出，支持 `timeRange`、重编码或流拷贝 | 转码压缩、裁剪、提取/移除音轨 |
| `AVAssetImageGenerator` | 按时间点生成缩略图，`appliesPreferredTrackTransform` 自动应用旋转 | 抽取封面 |
| `AVMutableComposition` | 组合/筛选音视频轨 | 只保留单轨（提取音频 / 移除音轨） |
| `CMTime` / `CMTimeRange` | 时间与时区表示，默认 timescale 600 | 裁剪区间、轨道 timeRange |
| `CGImageDestination` | 将 `CGImage` 写成 JPEG | 封面落盘 |

## 3. 示例清单

| id | 标题 | 系统 API | 等价 FFmpeg 命令 | 输出 |
|---|---|---|---|---|
| `probe` | 读取媒体信息 | `AVAsset.load(.tracks)` + `CMAudioFormatDescriptionGetStreamBasicDescription` | `ffprobe -show_format -show_streams` | 文本报告（无文件） |
| `transcode` | 转码压缩（H.264） | `AVAssetExportSession(AVAssetExportPresetMediumQuality)` | `-c:v h264_videotoolbox -b:v 1.5M -c:a aac` | `system_transcoded.mp4` |
| `trim` | 精确裁剪 1s–3s | `AVAssetExportSession.timeRange` | `-ss 1 -t 2 -c:v h264_videotoolbox -c:a aac` | `system_trim.mp4` |
| `cover` | 抽取首帧封面 | `AVAssetImageGenerator.image(at:)` + ImageIO | `-ss ... -frames:v 1 cover.jpg` | `system_cover.jpg` |
| `extractAudio` | 提取音频（M4A） | `AVMutableComposition` + `AVAssetExportPresetPassthrough` | `-vn -c:a copy audio.m4a` | `system_audio.m4a` |
| `mute` | 移除音轨 | `AVMutableComposition` + `AVAssetExportPresetPassthrough` | `-an -c:v copy silent.mp4` | `system_silent.mp4` |

每个 `SystemExample` 的 `pairedFFmpegID` 指向 FFmpeg 侧对应示例，供「一键对比」配对执行。

## 4. 公开 API

### 4.1 `SystemExample: Identifiable, Sendable`

| 字段 | 类型 | 说明 |
|---|---|---|
| `id` | `String` | 示例标识，与 `AVFoundationRunner.run` 的 switch 分支对应 |
| `title` / `summary` | `String` | 界面展示标题与说明 |
| `systemAPI` | `String` | 展示用的系统 API 签名 |
| `ffmpegCommand` | `String` | 展示用的等价 CLI 命令 |
| `pairedFFmpegID` | `String?` | 配对的 FFmpeg 示例 id |
| `outputName` | `String` | 输出文件名，空字符串表示无输出文件 |

### 4.2 `SystemRunResult: Sendable`

| 字段 | 说明 |
|---|---|
| `outputURL` | 输出文件 URL；`probe` 为 `nil` |
| `elapsed` | 端到端耗时（秒） |
| `size` | 输出文件大小；`probe` 为输入文件大小 |
| `detail` | 执行结果描述 |
| `probeText` | `probe` 示例的多行文本报告，其余为 `nil` |

### 4.3 `AVFoundationRunner`

```swift
public static func run(_ example: SystemExample, input: URL, outputDir: URL) async throws -> SystemRunResult
```

## 5. 执行流程

```
AVFoundationRunner.run(example, input, outputDir)
 ├─ 创建 outputDir，构造 AVURLAsset(url: input)
 └─ switch example.id
     ├─ probe
     │   └─ probeText：await asset.load(.duration/.tracks)
     │       → 视频读 naturalSize / nominalFrameRate
     │       → 音频读 formatDescriptions → ASBD(mSampleRate, mChannelsPerFrame)
     ├─ transcode / trim
     │   ├─ AVAssetExportSession(asset, preset: MediumQuality)
     │   ├─ trim 额外设 timeRange = (1s, 2s)  [timescale 600]
     │   └─ export(to:as:) → .mp4
     ├─ extractAudio / mute
     │   ├─ buildComposition：只添加音频轨或视频轨（insertTimeRange 全覆盖）
     │   ├─ AVAssetExportSession(composition, preset: Passthrough)
     │   └─ export(to:as:) → .m4a 或 .mp4
     └─ cover
         ├─ AVAssetImageGenerator，appliesPreferredTrackTransform = true
         ├─ image(at: 1s) → CGImage
         └─ CGImageDestination → JPEG
```

公共辅助 `export(_:to:started:detail:)` 设置 `outputURL`、`outputFileType`（扩展名 `m4a` → `.m4a`，其余 → `.mp4`），再调用 Swift 并发版 `export(to:as:)`。

## 6. 与 FFmpeg 对比的定位

| 维度 | AVFoundation | FFmpegKit |
|---|---|---|
| 抽象层级 | 高层系统 API，预设驱动 | 底层 C API，逐帧/逐包控制 |
| 编码控制 | 由预设决定，参数不可细调 | 可指定编码器、码率、滤镜链、时间戳 |
| 代码量 | 少（转码/裁剪几行） | 多（需配置 `TranscodeOptions`） |
| 流拷贝 | `Passthrough` + Composition | `videoCodec/audioCodec = nil` |
| 滤镜能力 | 有限（Composition 指令） | 完整 libavfilter 链 |
| 精确裁剪 | `timeRange` 由系统保证 | 需处理关键帧 seek、音频样本裁切 |

原则：标准转码、裁剪、抽帧、音轨处理优先用 AVFoundation；需要细粒度编码参数、复杂滤镜、自定义封装（HLS）时用 FFmpegKit。

## 7. 平台与已知限制

- 使用 `AVURLAsset(url:)` 而非 `AVAsset(url:)`（后者在 macOS 15.0 起弃用）。
- `AVAssetExportSession` 的 `MediumQuality` 预设由系统选码率与编码，无法像 FFmpeg 那样指定目标码率。
- `Passthrough` 导出要求输入输出容器/编码兼容；`extractAudio` / `mute` 依赖这一点实现无重编码。
- `cover` 示例固定抽取 1.0s 处的图像（非首帧 0s），`appliesPreferredTrackTransform = true` 会自动应用视频旋转元数据。
- `export(to:as:)` 是 iOS 16+ / macOS 13+ 的 async API；并发调用通过 `try await` 挂起，不阻塞线程。
- `probe` 的帧率取 `nominalFrameRate`（标称帧率），与 FFmpeg 侧 `r_frame_rate` 的展示口径可能略有差异。

## 8. 构建与验证

示例属于 `BearDemo` App target（文件系统同步组），无需单独配置工程。已验证：

- macOS 与 iOS 模拟器下全部 Demo 文件类型检查通过。
- 6 个示例端到端真实运行成功产出（探测报告、mp4/m4a、封面 jpg）。
- 与 FFmpeg 侧同任务对比逻辑可一键执行，展示两边耗时与产物大小。
