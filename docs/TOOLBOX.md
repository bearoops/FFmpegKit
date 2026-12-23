# VideoToolbox / AudioToolbox 技术文档

本工程「底层框架」Tab 的 4 个示例直接调用 Apple 底层 C API，展示 VideoToolbox 硬件编码与 AudioToolbox 音频格式转换/编码的最小可用实现，与 AVFoundation 高层 API（见 [AVFOUNDATION.md](AVFOUNDATION.md)）形成对照。

- 源码：`BearDemo/ToolboxExamples.swift`（示例定义与执行器）、`BearDemo/ToolboxExamplesView.swift`（SwiftUI 界面）
- 依赖：VideoToolbox / AudioToolbox / AVFoundation / CoreMedia / CoreVideo（系统框架）
- 平台：iOS 16+ / macOS 13+

## 1. 模块结构

```
┌────────────────────────────────────────────────────────┐
│  BearDemo（App target）                                │
│  ├── ToolboxExamples.all      4 个示例配置             │
│  ├── ToolboxRunner.run        异步执行器               │
│  └── ToolboxExamplesView      UI：素材 / 运行 / 报告    │
└────────────────────┬───────────────────┬───────────────┘
                     │                   │
        ┌────────────▼─────────┐  ┌──────▼──────────────┐
        │ VideoToolbox         │  │ AudioToolbox        │
        │ VTCompressionSession │  │ AudioConverter      │
        │ VTIsHardwareDecode…  │  │ AudioFile           │
        └──────────────────────┘  └─────────────────────┘
```

## 2. 示例清单

| group | id | 标题 | 核心 API | 输出 |
|---|---|---|---|---|
| VideoToolbox | `vt-capability` | 查询硬编/硬解能力 | `VTIsHardwareDecodeSupported`、`VTCopySupportedPropertyDictionaryForEncoder` | `vt_capability.txt` |
| VideoToolbox | `vt-encode` | H.264 硬件编码 | `VTCompressionSessionCreate` / `EncodeFrame` / `CompleteFrames` | `vt_encoded.h264` |
| AudioToolbox | `at-convert` | PCM 格式与采样率转换 | `AudioConverterNew`、`AudioConverterFillComplexBuffer`、`AudioFileCreateWithURL` | `at_converted.wav` |
| AudioToolbox | `at-aac-encode` | PCM 编码为 AAC | `AudioConverterNew`、`kAudioConverterEncodeBitRate`、`kAudioFileAAC_ADTSType` | `at_encoded.aac` |

## 3. 公开 API

### 3.1 `ToolboxExample: Identifiable, Sendable`

| 字段 | 说明 |
|---|---|
| `id` | 示例标识，对应 `ToolboxRunner.run` 的 switch 分支 |
| `group` | 分组名：`VideoToolbox` / `AudioToolbox` |
| `title` / `summary` | 界面标题与说明 |
| `apis` | 展示用的核心 API 列表 |
| `outputName` | 输出文件名 |

### 3.2 `ToolboxRunResult: Sendable`

| 字段 | 说明 |
|---|---|
| `outputURL` | 输出文件 URL |
| `elapsed` | 端到端耗时（秒） |
| `size` | 输出文件字节数 |
| `detail` | 结果描述（含帧数、格式等） |
| `reportText` | `vt-capability` 的文本报告，其余为 `nil` |

### 3.3 `ToolboxRunner`

```swift
public static func run(
    _ example: ToolboxExample, input: URL, outputDir: URL
) async throws -> ToolboxRunResult
```

## 4. VideoToolbox 实现要点

### 4.1 能力查询（`vt-capability`）

- `VTIsHardwareDecodeSupported` 分别查询 H.264 (`kCMVideoCodecType_H264`)、HEVC (`kCMVideoCodecType_HEVC`)、ProRes (`kCMVideoCodecType_AppleProRes422`) 的硬件解码支持。
- `VTCopySupportedPropertyDictionaryForEncoder` 查询 1920×1080 H.264 编码支持的属性字典（`CFDictionary` 转 `[String: Any]` 取键名），输出前 20 项。

### 4.2 H.264 硬件编码（`vt-encode`）

完整数据通路：

```
AVURLAsset → AVAssetReader(32BGRA CVPixelBuffer)
   → VTCompressionSessionEncodeFrame（逐帧送入）
   → VTCompressionOutputHandler（回调拿 CMSampleBuffer）
   → 提取 SPS/PPS + AVCC NALU 转 Annex-B
   → FileHandle 写入 .h264 裸流
```

关键实现细节：

1. **输入帧来源**：`AVAssetReaderTrackOutput` 指定 `kCVPixelBufferPixelFormatTypeKey = kCVPixelFormatType_32BGRA`，从视频轨读出解码后的 `CVPixelBuffer`；尺寸与帧率从 `track.naturalSize` / `nominalFrameRate` 读取。
2. **会话创建**：`VTCompressionSessionCreate(codecType: kCMVideoCodecType_H264, outputCallback: nil, ...)`，不使用 C 回调，改用每帧的 `outputHandler`（Swift 闭包）。
3. **会话属性**：`RealTime = false`、`AverageBitRate = 800000`、`ProfileLevel = kVTProfileLevel_H264_Main_AutoLevel`、`AllowFrameReordering = false`，随后 `VTCompressionSessionPrepareToEncodeFrames`。
4. **Annex-B 转换**：VideoToolbox 输出的 H.264 是 AVCC 格式（每个 NALU 前是 4 字节大端长度），需转为 Annex-B（起始码 `00 00 00 01`）：
   - 在含参数集的帧上用 `CMVideoFormatDescriptionGetH264ParameterSetAtIndex` 取出 SPS/PPS，各加起始码写出。
   - 遍历 `CMBlockBuffer` 数据，用 `loadUnaligned(as: UInt32.self)` 读取 4 字节大端长度（避免非对齐指针崩溃），将长度前缀替换为起始码，再写 NALU 数据。
5. **冲刷与收尾**：读完所有帧后 `VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .positiveInfinity)` 取完延迟输出的帧，`defer { VTCompressionSessionInvalidate(session) }` 释放会话。
6. **并发安全**：`EncodeContext` 标记 `@unchecked Sendable`，用 `NSLock` 保护 `frameCount`；`FileHandle.write` 的线程安全由序列化写入保证。

## 5. AudioToolbox 实现要点

两个音频示例共用 `convertAudio(input:output:outputASBD:fileType:packetDescs:)`，数据通路相同：

```
AVURLAsset → AVAssetReader(48kHz Float32 交错 PCM)
   → 拼接为 NSMutableData（稳定内存指针）
   → AudioConverterComplexInputDataProc 供给输入
   → AudioConverterFillComplexBuffer 转换/编码
   → AudioFileWritePackets 写入 WAV 或 ADTS
```

关键实现细节：

1. **PCM 读取**：`AVAssetReaderTrackOutput` 的 `outputSettings` 指定 `kAudioFormatLinearPCM`、32 位 Float、非大端、非交错、48kHz、双声道；把各 `CMSampleBuffer` 的 `CMBlockBuffer` 数据拼成 `Data`。
2. **源 ASBD**：`pcmASBD(sampleRate: 48000, channels: 2, float: true)`，8 bytes/frame（2 声道 × Float32）。目标 ASBD 由各示例提供：
   - `at-convert`：`pcmASBD(44100, 2, float: false)` → 44.1kHz S16LE，16 bytes 对齐，`kAudioFileWAVEType`，`packetDescs = false`。
   - `at-aac-encode`：`aacASBD(48000, 2, bitRate: 128000)` → `kAudioFormatMPEG4AAC`、1024 frames/packet，`kAudioFileAAC_ADTSType`，`packetDescs = true`；通过 `AudioConverterSetProperty(kAudioConverterEncodeBitRate, 128000)` 设置目标码率。
3. **稳定缓冲**：PCM 存入 `NSMutableData`，`PCMInput` 持有其 `.bytes` 基址，避免 Swift `Data` 临时拷贝导致输入回调指针失效；按 `bytesPerFrame` 计算每次可供帧数，耗尽时返回 0 帧表示 EOF。
4. **转换循环**：每轮分配 `AudioBufferList`（64KB 输出缓冲），`AudioConverterFillComplexBuffer` 返回 `noErr` 或 `1`（输入耗尽）时结束；`AudioFileWritePackets` 按 `packetPosition` 顺序写入，AAC 场景传入 `AudioStreamPacketDescription` 数组。
5. **帧数统计**：PCM 目标按输出包数累加；AAC 目标按 `ioPackets × mFramesPerPacket(1024)` 累加。

## 6. 实测输出验证

| 示例 | 实测结果 |
|---|---|
| `vt-capability` | H.264 / HEVC / ProRes 硬解均支持，编码属性 133 项 |
| `vt-encode` | 60 帧全编码，27853 bytes，Annex-B 起始码正确，182 个 NALU |
| `at-convert` | `afinfo`：2ch / 44100Hz / Int16 / 3.000s，132300 帧 |
| `at-aac-encode` | `afinfo`：2ch / 48000Hz / AAC ADTS / 143 包 / 3.02s |

## 7. 与 AVFoundation 的定位差异

| 维度 | VideoToolbox / AudioToolbox | AVFoundation |
|---|---|---|
| 抽象层级 | 底层 C API，逐帧/逐包 | 高层 ObjC/Swift API，预设驱动 |
| 控制力 | 可设码率、profile、像素格式、Annex-B/AVCC | 预设固定，参数不可细调 |
| 复杂度 | 高（需处理回调、内存指针、NALU 格式） | 低（几行完成导出） |
| 适用场景 | 自定义编码器、实时通话、推流、裸流 | 常规转码、裁剪、抽帧 |

## 8. 平台与已知限制

- **模拟器 VideoToolbox**：iOS 模拟器 SDK 缺少部分 VideoToolbox 解码函数；本工程仅使用编码与能力查询 API，macOS 与 iOS 模拟器均通过类型检查，真实硬件编码能力以运行设备为准。
- **Annex-B vs AVCC**：`vt_encoded.h264` 是 Annex-B 裸流（带起始码），可给播放器或 FFmpeg 解码，与 MP4 容器内的 AVCC 格式不同。
- **AAC 帧长**：AAC 固定 1024 样本/帧，末尾不足一帧由编码器补齐（实测 3.02s vs 素材 3.00s）。
- **输入格式固定**：`convertAudio` 目前假定输入为 48kHz 双声道 Float32 PCM，由 AVAssetReader 统一输出该格式后再转换。
- **无取消机制**：这 4 个示例为同步流程封装，未接入 `FFmpegCancelToken` 之类的取消令牌。

## 9. 构建与验证

示例属于 `BearDemo` App target，无需单独配置工程。已验证：

- macOS 与 iOS 模拟器下全部 Demo 文件类型检查通过。
- 4 个示例端到端真实运行成功，产出文件经 `afinfo` / Annex-B 起始码检查确认有效。
