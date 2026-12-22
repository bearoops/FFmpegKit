# BearDemo 的 FFmpeg 示例

`FFmpegKit` 是纯桥接库：只暴露基于 FFmpeg C API 的通用能力（探测、转码、取消、进度），不含任何示例或界面代码。16 个常用示例与 SwiftUI 演示界面位于 `BearDemo` App target。

## 结构

**桥接库 `FFmpegKit/`**

| 路径 | 说明 |
|---|---|
| `FFmpegKit/FFmpegTranscoder.swift` | 转码引擎：解封装 → 解码 → 滤镜 → 编码 → 封装，支持流拷贝、裁剪、进度与取消 |
| `FFmpegKit/FFmpegProbe.swift` | 等价于 `ffprobe -show_format -show_streams`，含 `FFmpegError` 定义 |

**演示 App `BearDemo/`**

| 路径 | 说明 |
|---|---|
| `BearDemo/FFmpegExamples.swift` | 16 个示例的配置与等价 CLI 命令 |
| `BearDemo/FFmpegExamplesView.swift` | SwiftUI 列表：选素材 / 一键运行 / 日志 / 进度 / 分享输出 |
| `BearDemo/SampleMediaGenerator.swift` | 用 AVFoundation 生成 3 秒带音轨测试视频，开箱即用 |
| `BearDemo/ContentView.swift` | App 首页 Tab：FFmpeg 示例 / 系统库对比 |
| `BearDemo/AVFoundationExamples.swift` | 6 个 AVFoundation 系统库示例（探测、转码、裁剪、封面、提取音频、移除音轨） |
| `BearDemo/SystemCompareView.swift` | 同任务对比界面：一键跑 FFmpeg 与系统库，展示耗时与产物大小 |

**底层库与构建脚本**

| 路径 | 说明 |
|---|---|
| `Vendor/FFmpeg.xcframework` | 自编译的精简 FFmpeg 9.0.3（iOS 真机 / iOS 模拟器 / macOS，arm64） |
| `FFmpegBuild/build_ffmpeg_xcframework.sh` | 从 FFmpeg 源码重建 xcframework 的脚本 |

工程配置：`FFmpegKit` target 的 `HEADER_SEARCH_PATHS` / `SWIFT_INCLUDE_PATHS` / `OTHER_LDFLAGS` 指向当前平台的 xcframework 切片；`BearDemo` App 已链接 `FFmpegKit.framework`。示例文件通过 `import FFmpegKit` 调用桥接 API。

## 示例清单

- 信息探测：探测容器与流信息
- 转码与压缩：H.264 硬编 + AAC；仅换封装（stream copy）；低码率压缩（640×360）
- 裁剪与拼接：快速裁剪前 3 秒；精确裁剪 1s–3s；拼接两段同参数视频
- 滤镜与画面：缩放 + 24fps；中心裁剪；旋转 90°；抽取首帧封面；双遍调色板 GIF
- 音频与速度：提取 AAC 音轨；移除音轨；视频 2 倍速；音量减半
- 流媒体封装：生成点播 HLS（m3u8 + ts）

所有输出保存在 App 的 `Documents/FFmpegOutputs/`，界面可预览路径与日志，并通过系统分享导出。

## 系统库对比

App 的「系统库对比」Tab 提供 6 个 AVFoundation 示例，与 FFmpeg 侧同任务一一配对：

| 任务 | FFmpeg 示例 | 系统 API |
|---|---|---|
| 读取媒体信息 | probe | `AVAsset.load(.tracks)` + `formatDescriptions` |
| 转码压缩 | transcode | `AVAssetExportSession` MediumQuality |
| 精确裁剪 1s–3s | trim-exact | `AVAssetExportSession.timeRange` |
| 抽取首帧封面 | cover | `AVAssetImageGenerator` + ImageIO |
| 提取音频 | extract-audio | `AVMutableComposition` + Passthrough |
| 移除音轨 | mute | `AVMutableComposition` + Passthrough |

每个示例可「仅运行系统库」，或「一键对比」依次执行 FFmpeg 与系统库实现，显示两边耗时与产物大小。对比数据仅为当前机器单次端到端结果，受素材长度与编码预设影响。

## 重建 FFmpeg 库

```bash
./FFmpegBuild/build_ffmpeg_xcframework.sh            # 复用已有切片，仅组装
./FFmpegBuild/build_ffmpeg_xcframework.sh --force    # 从源码重新编译三个平台
```

脚本从 `ffmpeg.org` 下载 FFmpeg 9.0.3，用 Xcode 自带 clang 交叉编译，启用内置编解码器 + Apple VideoToolbox 硬编，产出约 57 MB 的 xcframework，并自动生成 Swift 所需的 `module.modulemap`。

## 平台与合规说明

- 仅提供 **arm64** 切片（Apple Silicon Mac / iOS 真机 / arm64 模拟器）；Intel 机器需自行补编 x86_64。
- iOS 模拟器 SDK 缺少 VideoToolbox 硬解 API，模拟器切片改用内置 `mpeg4` 编码器；真机与 macOS 使用 `h264_videotoolbox`。示例通过 `FFmpegCodecs.defaultVideoCodec` 自动选择。
- 构建为 **LGPL 2.1+**，未启用 x264/x265 等 GPL 组件；闭源商业 App 分发前仍需评估 LGPL 动态链接义务与 H.264/AAC 专利授权。
- 未启用 `loudnorm`（精简构建依赖不全）；音量示例使用 `volume` 滤镜。变速示例只处理视频，避免非标准音频帧影响编码器。
