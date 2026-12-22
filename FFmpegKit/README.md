# FFmpegKit 技术文档

FFmpegKit 是一个基于 FFmpeg 9.0.3 C API 的 Swift 桥接库，提供媒体探测与单输入转码两项能力。它只封装底层管线，不包含 UI、示例或业务逻辑。

- 源码（5 个文件）：
  - `FFmpegProbe.swift`：媒体探测（`FFmpegProbe`、`FFmpegMediaInfo`、`FFmpegStreamInfo`）
  - `FFmpegTranscoder.swift`：转码门面（`FFmpegTranscoder.run`、日志状态）
  - `FFmpegPipeline.swift`：内部管线（`Pipeline`、`makePipeline`、`processDecodedFrame`、`drainFilter`、`drainEncoder`、C 辅助）
  - `TranscodeTypes.swift`：公开数据类型（`TranscodeOptions`、`TranscodeResult`、`FFmpegCancelToken`）
  - `FFmpegError.swift`：错误类型（`FFmpegError`）
- 依赖：`Vendor/FFmpeg.xcframework`（自编译精简构建，arm64，iOS 真机 / iOS 模拟器 / macOS）
- 平台：iOS 16+ / macOS 13+

## 1. 模块结构

```
┌──────────────────────────────────────────────────────┐
│  FFmpegKit (Swift)                                   │
│  ├── FFmpegProbe        探测：容器/时长/流参数        │
│  ├── FFmpegTranscoder   转码：解封装→解码→滤镜→编码→封装 │
│  ├── TranscodeOptions / TranscodeResult              │
│  ├── FFmpegCancelToken / FFmpegError                 │
│  └── FFmpegMediaInfo / FFmpegStreamInfo              │
└───────────────────────┬──────────────────────────────┘
                        │ import FFmpeg（Xcode）/ import CFFmpeg（SwiftPM）
┌───────────────────────▼──────────────────────────────┐
│  FFmpeg.xcframework (C 静态库 libffmpeg.a + Headers) │
│  libavformat / libavcodec / libavfilter / libavutil  │
│  libswscale / libswresample                          │
└──────────────────────────────────────────────────────┘
```

## 2. 集成方式

### 2.1 Xcode 工程（framework target）

`BearDemo.xcodeproj` 中的 `FFmpegKit` target 直接编译目录下的 Swift 源文件，并通过 build settings 链接 `Vendor/FFmpeg.xcframework` 的当前平台切片：

- `HEADER_SEARCH_PATHS` / `SWIFT_INCLUDE_PATHS`：`$(SRCROOT)/Vendor/FFmpeg.xcframework/$(FFMPEG_SLICE)/Headers`
- `OTHER_LDFLAGS`：`libffmpeg.a` + `-lz -lbz2 -lc++ -liconv` + `AudioToolbox / AVFoundation / CoreFoundation / CoreMedia / CoreVideo / VideoToolbox`
- `FFMPEG_SLICE` 按 SDK 取值：`ios-arm64` / `ios-arm64-simulator` / `macos-arm64`

C 模块名为 `FFmpeg`，源码中通过 `#if SWIFT_PACKAGE` 条件导入。

### 2.2 SwiftPM

`FFmpegKit/` 目录自带 `Package.swift`，外部工程可直接依赖：

```swift
dependencies: [
    .package(path: "/path/to/BearDemo/FFmpegKit")
],
targets: [
    .target(name: "YourApp", dependencies: [
        .product(name: "FFmpegKit", package: "FFmpegKit")
    ])
]
```

SwiftPM 包内 `binaryTarget` 名为 `CFFmpeg`，指向包内 `Vendor/FFmpeg.xcframework`（module 名也为 `CFFmpeg`）。系统库链接已在 `linkerSettings` 中声明，使用方无需额外配置。

> 两个集成路径共用同一份 Swift 源码，但 xcframework 各自保存一份（`Vendor/` 与 `FFmpegKit/Vendor/`，内容相同，git 自动去重），以避免 Xcode 同时扫描到两个同名 C 模块。

## 3. 公开 API

### 3.1 FFmpegProbe

```swift
public enum FFmpegProbe {
    /// 等价于 ffprobe -show_format -show_streams
    public static func probe(_ url: URL) throws -> FFmpegMediaInfo
}
```

`FFmpegMediaInfo`：

| 字段 | 类型 | 说明 |
|---|---|---|
| `formatName` | `String` | 容器短名，如 `mov,mp4,m4a,3gp,3g2,mj2` |
| `duration` | `Double` | 时长（秒），未知为 0 |
| `size` | `Int64` | 文件字节数 |
| `bitRate` | `Int64` | 容器总码率（bps） |
| `streams` | `[FFmpegStreamInfo]` | 每路流信息 |
| `durationText` | `String` | 格式化为 `HH:MM:SS` |

`FFmpegStreamInfo`：

| 字段 | 类型 | 说明 |
|---|---|---|
| `id` / `index` | `Int` | 流索引 |
| `mediaType` | `String` | `video` / `audio` / `subtitle` 等（`av_get_media_type_string`） |
| `codecName` | `String` | 编码名，如 `h264`、`aac` |
| `width` / `height` | `Int?` | 视频宽高 |
| `frameRate` | `Double?` | 视频帧率（来自 `r_frame_rate`） |
| `sampleRate` / `channels` | `Int?` | 音频采样率、声道数（来自 `ch_layout.nb_channels`） |
| `bitRate` | `Int64` | 流码率（`codecpar.bit_rate`，未知为 0） |
| `summary` | `String` | 展示用摘要，如 `h264 · 640×360 · 20.00 fps` |

### 3.2 TranscodeOptions

`TranscodeOptions` 描述一次转码任务，字段与 CLI 参数对应：

| 字段 | 默认值 | 说明 |
|---|---|---|
| `inputURL` | — | 输入文件路径 |
| `outputURL` | — | 输出文件路径，容器按扩展名推断（可被 `outputFormat` 覆盖） |
| `outputFormat` | `nil` | 输出容器名，如 `mp4`、`hls`、`image2` |
| `inputFormat` | `nil` | 输入 demuxer 名，如 `concat` 需显式指定 |
| `startTime` | `0` | 起始偏移（秒），内部 `av_seek_frame` 到最近关键帧 |
| `duration` | `nil` | 截取时长（秒）；`nil` 表示到文件结尾 |
| `includeVideo` | `true` | 是否处理视频流；输入无视频流时抛 `unsupportedStream` |
| `includeAudio` | `true` | 是否处理音频流；输入无音频流时仅记录日志 |
| `videoCodec` | `nil` | 视频编码器名；`nil` 表示流拷贝（`-c:v copy`） |
| `audioCodec` | `nil` | 音频编码器名；`nil` 表示流拷贝（`-c:a copy`） |
| `videoFilter` | `nil` | 视频滤镜链，如 `scale=640:-2,fps=24`；默认 `null` |
| `audioFilter` | `nil` | 音频滤镜链，如 `volume=0.5`；默认 `anull` |
| `videoBitRate` | `1_500_000` | 视频目标码率（bps） |
| `audioBitRate` | `128_000` | 音频目标码率（bps） |
| `maxFrames` | `nil` | 输出包数上限（编码后统计） |
| `faststart` | `false` | 写入 `movflags=+faststart`（仅 mp4/mov 有效） |
| `formatOptions` | `[:]` | 透传给 `avformat_write_header` 的键值，如 `hls_time`、`hls_segment_filename` |
| `onLog` | `nil` | 日志回调，在调用 `run` 的线程同步触发 |
| `onProgress` | `nil` | 进度回调（0...1），在调用线程同步触发 |
| `isCancelled` | `nil` | **当前实现未读取该闭包**，取消请使用 `FFmpegCancelToken` |

### 3.3 TranscodeResult

| 字段 | 说明 |
|---|---|
| `outputURL` | 输出文件 URL |
| `duration` | 已处理的输入时长（秒，基于包时间戳估算） |
| `videoFrames` | 视频输出包数（流拷贝时为包数，重编码时为编码包数） |
| `audioFrames` | 音频输出包数 |
| `elapsed` | 端到端耗时（秒） |
| `logs` | 本次运行的完整日志 |

### 3.4 取消、日志与错误

```swift
public final class FFmpegCancelToken {
    public var isCancelled = false
}

public enum FFmpegTranscoder {
    public static func run(_ options: TranscodeOptions,
                           cancelToken: FFmpegCancelToken? = nil) throws -> TranscodeResult
    public static var lastErrorLogs: [String] { get }
}
```

- 取消通过 `FFmpegCancelToken.isCancelled = true` 触发：内部同时注册 `AVIOInterruptCB`（中断阻塞 IO）并在读包/解码循环中检查，命中后抛出 `FFmpegError.invalidInput("已取消")`。
- `lastErrorLogs` 保存最近一次 `run` 的日志行，供调用方在失败后读取。
- 错误类型：

| case | 说明 |
|---|---|
| `.avError(code, message)` | FFmpeg 负错误码及 `av_strerror` 文本，可用 `FFmpegError.from(code)` 构造 |
| `.invalidInput(String)` | 参数/状态无效，如无法创建输出流、已取消 |
| `.unsupportedStream(String)` | 缺少流、找不到解码器或当前精简构建不包含该编码器 |

## 4. 使用示例

### 4.1 探测

```swift
let info = try FFmpegProbe.probe(inputURL)
print(info.formatName, info.durationText, info.bitRate)
for stream in info.streams { print(stream.summary) }
```

### 4.2 转码压缩（H.264 + AAC + faststart）

```swift
var options = TranscodeOptions(
    inputURL: inputURL,
    outputURL: outputDir.appendingPathComponent("out.mp4")
)
options.videoCodec = "h264_videotoolbox"   // 模拟器请用 "mpeg4"
options.audioCodec = "aac"
options.videoFilter = "scale=640:-2,format=yuv420p"
options.videoBitRate = 600_000
options.faststart = true
options.onProgress = { print("进度 \($0)") }

let result = try FFmpegTranscoder.run(options)
print(result.outputURL, result.videoFrames, result.audioFrames, result.elapsed)
```

### 4.3 流拷贝（仅换封装）

```swift
var options = TranscodeOptions(inputURL: inputURL, outputURL: outURL)
options.videoCodec = nil   // 不重编码
options.audioCodec = nil
let result = try FFmpegTranscoder.run(options)
```

### 4.4 精确裁剪

```swift
var options = TranscodeOptions(inputURL: inputURL, outputURL: outURL)
options.startTime = 1
options.duration = 3
options.videoCodec = "h264_videotoolbox"
options.audioCodec = "aac"
try FFmpegTranscoder.run(options)
```

### 4.5 HLS 封装

```swift
var options = TranscodeOptions(inputURL: inputURL,
                               outputURL: outDir.appendingPathComponent("playlist.m3u8"))
options.outputFormat = "hls"
options.videoCodec = "h264_videotoolbox"
options.audioCodec = "aac"
options.formatOptions = [
    "hls_time": "2",
    "hls_playlist_type": "vod",
    "hls_segment_filename": outDir.appendingPathComponent("seg_%03d.ts").path
]
try FFmpegTranscoder.run(options)
```

### 4.6 取消

```swift
let token = FFmpegCancelToken()
DispatchQueue.global().async {
    do {
        let result = try FFmpegTranscoder.run(options, cancelToken: token)
        print(result.outputURL)
    } catch {
        print("失败或取消:", error.localizedDescription)
    }
}
// 需要时：
token.isCancelled = true
```

## 5. 内部管线

### 5.1 执行流程

```
run(options)
 ├─ 打开输入 avformat_open_input（始终设置 safe=0，支持 concat 绝对路径）
 ├─ avformat_find_stream_info，选择第一个视频流、第一个音频流
 ├─ 创建输出上下文 avformat_alloc_output_context2(outputFormat ?? 扩展名)
 ├─ makePipeline(视频) / makePipeline(音频)
 │    ├─ 解码器：avcodec_find_decoder(codec_id) → avcodec_open2
 │    ├─ 若 codec == nil：流拷贝，复制 codecpar，建立输出流
 │    └─ 否则：创建编码器 → 构建滤镜图 → 配置编码参数 → avcodec_open2
 ├─ 写文件头 avformat_write_header（faststart / formatOptions）
 ├─ 若 startTime > 0：av_seek_frame(BACKWARD)
 ├─ av_read_frame 循环
 │    ├─ 流拷贝：av_packet_rescale_ts → av_interleaved_write_frame
 │    └─ 重编码：avcodec_send_packet → while avcodec_receive_frame → processDecodedFrame
 │         └─ 时间戳相对化 → buffer source → drainFilter
 │              └─ buffersink → 帧校验 → avcodec_send_frame → drainEncoder
 └─ 冲刷解码器/滤镜/编码器 → av_write_trailer → 返回 TranscodeResult
```

### 5.2 每条流一条 Pipeline

每个输入流对应一个 `Pipeline`（持有解码器、可选编码器、滤镜图、源/汇上下文、输出流索引、起始 PTS）。`bindings` 把输入流索引映射到 Pipeline，`av_read_frame` 按 `packet.stream_index` 分发。视频与音频各自独立完成解码、滤镜、编码，最后由 `av_interleaved_write_frame` 负责交错写入。

`Pipeline.deinit` 释放解码器、编码器与滤镜图；`run` 内的 `defer` 释放 `AVPacket`、`AVFrame`、输出上下文与 IO。

### 5.3 时间戳处理

- 解码帧的时间戳以输入流 `time_base` 表示，减去 `pipeline.startPts` 后相对化。
- `startTime` 换算为流内 PTS：`Int64(startTime / av_q2d(time_base))`。
- 重编码路径：`startTime` 时 seek 到最近关键帧后**继续解码**，在 `processDecodedFrame` 中丢弃 `ptsUs < 0` 的帧（保证参考链完整）；`duration` 之后的帧同样丢弃。包级不跳过，避免关键帧丢失导致无法解码。
- 流拷贝路径：按包级 `pts < startPts` 跳过起始段。
- 送入滤镜前将 PTS 从输入 `time_base` 重标定到 buffer source 的 `time_base`；滤镜输出再重标定到编码器 `time_base`；编码包重标定到输出流 `time_base`。
- 进度按包 PTS 计算：`processedUs / totalUs`（`totalUs = duration ?? 输入容器时长`），完成时补发 1.0。

### 5.4 滤镜图与格式约束

- 视频：`buffer` → 用户滤镜（默认 `null`）→ `format=<编码像素格式>` → `buffersink`；音频：`abuffer` → 用户滤镜（默认 `anull`）→ `abuffersink`。
- 像素格式按编码器预设：默认 `yuv420p`，`png` → `rgb24`，`mjpeg` → `yuvj420p`，`gif` → `pal8`。
- 采样格式：默认 `fltp`，`pcm_s16le` → `s16`，`aac` → `fltp`。
- `buffersink` 通过 `av_opt_set_bin` 限定 `pix_fmts` / `sample_fmts`，确保滤镜输出与编码器要求一致。
- 滤镜图连接遵循 FFmpeg 约定：`outputs` 命名为 `in` 指向 buffer source，`inputs` 命名为 `out` 指向 buffersink；`avfilter_graph_parse_ptr` 会消费并改写这两个链表，只释放剩余节点。
- 编码参数：视频宽高取自 buffersink 输入 link，`gop_size = 30`、`max_b_frames = 0`、帧率按输入 `r_frame_rate` 换算；音频采样率与声道布局取自 link，`time_base = 1 / sample_rate`。
- AAC 帧校验：`drainFilter` 要求音频帧 `nb_samples == 1024` 才送入编码器，不满足的帧被跳过（变速等滤镜可能产生非标准帧）。

### 5.5 流拷贝

`videoCodec == nil`（或 `audioCodec == nil`）时不创建滤镜与编码器，只复制 `codecpar`（`codec_tag` 置 0）、建立输出流，将输入包时间戳重标定后直接写入输出容器。不重新编码，速度快且无画质损失，但要求输入输出容器/编码兼容。

### 5.6 取消与日志

- `FFmpegCancelToken` 以非持有指针传入 `AVIOInterruptCB.opaque`；回调返回 1 时中断阻塞中的 IO。
- 每读一个包、每解出一帧都会检查 `token.isCancelled`，命中立即抛出错误（已打开的文件由 `defer` 正常关闭）。
- `lastErrorLogs` 由 `NSLock` 保护，记录最近一次 `run` 的日志；`TranscodeResult.logs` 返回本次运行的完整日志。
- `onLog` / `onProgress` 在 `run` 所在线程同步调用，UI 侧需要自行切回主线程。

## 6. 能力边界与已知限制

- **单输入**：只支持一个输入文件；不支持 `filter_complex` 多输入合成（`overlay` 双输入、`amix` 多输入等）。
- **精简构建白名单**：仅包含下列组件，未列出的编码器/滤镜/协议会报 `unsupportedStream`。
  - 解封装：mov、mp4、m4a、matroska、webm、flv、mpegts、hls、image2、image2pipe、mp3、concat、wav、avi、ogg
  - 封装（muxer）：mp4、mov、matroska、webm、flv、mpegts、hls、image2、gif、mp3、wav、ipod、framecrc、null、md5
  - 解码器：h264、hevc、mpeg4、aac、mp3、png、mjpeg、gif、flac、alac、pcm_s16le
  - 编码器：h264_videotoolbox、hevc_videotoolbox、mpeg4、aac、png、mjpeg、gif、flac、pcm_s16le（模拟器无 VideoToolbox，仅 `mpeg4` 可用作视频编码）
  - 滤镜：null、anull、scale、crop、pad、fps、format、transpose、overlay、hflip、vflip、rotate、setpts、trim、concat、split、volume、atempo、aresample、asetnsamples、amix、pan、anullsrc、color、testsrc2、palettegen、paletteuse、drawbox、hue、thumbnail、loudnorm、alimiter、acrossfade、afade、fade、lut
  - 协议：file、http、https、hls、data、pipe、concat
  - 位流过滤器：h264_mp4toannexb、hevc_mp4toannexb、extract_extradata
- **模拟器无 VideoToolbox**：iOS 模拟器切片未启用 `videotoolbox`，请使用 `mpeg4`（示例通过 `FFmpegCodecs.defaultVideoCodec` 自动选择）；真机与 macOS 可用 `h264_videotoolbox` / `hevc_videotoolbox`。
- **仅 arm64**：xcframework 只包含 arm64 切片（真机、arm64 模拟器、Apple Silicon macOS），不支持 x86_64。
- **音频帧约束**：AAC 重编码要求每帧 1024 样本，非标准帧会被跳过；`atempo` 等改变帧大小的滤镜可能导致音频包减少，复杂变速场景建议在外部处理或改用系统库。
- **不处理旋转元数据**：未读取 display matrix / rotate 信息，带旋转标记的视频可能输出方向不正确，需要业务侧显式用滤镜旋转。
- **不保留字幕/数据流**：只处理第一路视频流与第一路音频流，字幕与附加数据流被忽略。
- **`TranscodeOptions.isCancelled` 未生效**：取消请使用 `FFmpegCancelToken`。
- **线程模型**：`FFmpegTranscoder.run` 为同步阻塞调用，请在后台线程执行；`FFmpegCancelToken.isCancelled` 是普通属性，跨线程读写时建议仅在单一控制线程写入，或自行加锁/原子封装。
- **`FFmpegProbe.probe` 与 `run` 非线程安全共享状态**：`lastErrorLogs` 为全局静态值，多个转码并发执行时后完成者覆盖前者；需要完整日志请使用 `TranscodeResult.logs` 或 `onLog`。

## 7. 构建与维护

- xcframework 由 `FFmpegBuild/build_ffmpeg_xcframework.sh` 生成（默认输出 `Vendor/FFmpeg.xcframework`，`--force` 从源码重编三个切片，`--only macos|ios|simulator` 可单编）。
- 脚本会在每个切片的 `Headers/` 下生成 `ffmpeg_umbrella.h` 与 `module.modulemap`（模块名 `FFmpeg`）。
- SwiftPM 包使用 `FFmpegKit/Vendor/FFmpeg.xcframework` 副本，其 `module.modulemap` 模块名为 `CFFmpeg`。**重建 xcframework 后需要手动同步副本并改名**：

```bash
cd FFmpegKit
rm -rf Vendor/FFmpeg.xcframework
cp -R ../Vendor/FFmpeg.xcframework Vendor/FFmpeg.xcframework
for d in ios-arm64 ios-arm64-simulator macos-arm64; do
  sed -i '' 's/module FFmpeg \[system\]/module CFFmpeg [system]/' \
    "Vendor/FFmpeg.xcframework/$d/Headers/module.modulemap"
done
```

- 本地验证 SwiftPM 包：`cd FFmpegKit && swift build --scratch-path /tmp/ffmpegkit-spm-build --disable-sandbox`（使用外部 scratch 路径，避免在包目录内生成 `.build` 被 Xcode 的同步组扫描）。

## 8. 许可证与合规

- FFmpeg 以 **LGPL 2.1+** 精简构建发布，未启用 x264/x265 等 GPL 组件。
- 闭源 App 分发前需评估 LGPL 动态链接义务（保留版权声明、允许替换库等）以及 H.264/AAC 相关专利授权。
- 库内仅包含 FFmpeg 本身与 Apple 系统框架依赖，不包含第三方非自由组件。
