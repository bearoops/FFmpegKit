# FFmpeg 常识

> 面向 iOS 客户端 / 音视频方向的速查：先建立「容器 → 编码 → 帧 → 时间戳 → 管线」的概念框架，再看命令行、C API、iOS 集成与面试高频追问。
> 版本基线：FFmpeg 9.0（2026-11 发布 9.0.3，9.0 分支于 2026-06 从 master 切出）。命令与 API 以实际锁定版本为准。

## 1. FFmpeg 是什么

FFmpeg 是一套**开源、跨平台的音视频处理工具集**，既是命令行工具，也是可嵌入 App 的 C 库集合。

| 可执行文件 | 作用 |
|---|---|
| `ffmpeg` | 转码、裁剪、拼接、滤镜、推拉流等一切处理 |
| `ffprobe` | 查看容器 / 流 / 包 / 帧信息，排障与自动化检测 |
| `ffplay` | 基于 SDL 的简易播放器，调试播放链路用 |

核心库：

| 库 | 职责 |
|---|---|
| `libavformat` | 封装 / 解封装（mp4、mov、mkv、ts、flv、hls…），读写 `AVFormatContext` |
| `libavcodec` | 编解码（H.264/H.265/VP9/AV1/AAC/MP3/Opus/PCM…），`AVCodecContext` |
| `libavutil` | 基础工具：`AVFrame`、`AVPacket`、`AVDictionary`、数学与时间戳换算、像素格式 |
| `libavfilter` | 滤镜图（scale、crop、overlay、drawtext、fps、atempo、aresample…） |
| `libswscale` | 像素格式与分辨率转换（YUV ↔ RGB、NV12 ↔ YUV420P） |
| `libswresample` | 音频重采样、声道布局转换、采样格式转换 |
| `libavdevice` | 采集设备（摄像头、麦克风、屏幕录制） |
| `libavformat` 协议层 | `file`、`http`、`https`、`rtmp`、`rtsp`、`hls`、`tcp`、`udp` 等 |

**许可证**（集成前必须搞清楚）：

- 默认构建是 **LGPL 2.1+**；加 `--enable-gpl` 后整体变 **GPL 2+**（启用 x264 / x265 等 GPL 组件必须开）；加 `--enable-nonfree` 的产物不可再分发。
- LGPL 静态链接进闭源 App 有合规义务：需让用户能替换库（提供目标文件 / 重链接能力），动态框架更省事；GPL 则要求整个 App 开源。商业 App 通常用 LGPL 配置 + 系统硬件编码器（VideoToolbox），不启用 x264/x265。
- 编解码还有**专利**问题（H.264/HEVC/AAC 等），与开源许可证是两回事；AV1 / Opus 是免专利费的。

## 2. 核心概念：容器、编码、流

音视频文件是「**容器（Container）里装多条流（Stream），每条流用一种编码（Codec）压缩**」。

```text
out.mp4（容器 / 封装格式）
├── 视频流 #0：H.264 (AVC) 1920×1080 30fps yuv420p
├── 音频流 #1：AAC-LC 48000Hz 立体声
└── 元数据：时长、旋转、创建时间、封面…
```

- **容器 ≠ 编码**：`.mp4` 是容器，里面可以是 H.264 也可以是 H.265 / AV1；`.mkv` 更是万能容器。扩展名只代表封装，不代表编码。
- **封装（Muxing）**：把压缩后的音视频包按时间交错写进容器；**解封装（Demuxing）**：从容器里读出 `AVPacket`。
- **编码（Encoding）**：原始帧 `AVFrame` → 压缩包 `AVPacket`；**解码（Decoding）** 反之。
- **Stream Copy（`-c copy`）**：只做解封装 + 重新封装，不解码不编码，几乎无损且极快；要求目标容器支持原编码，不能改分辨率、滤镜或精确重编码。

常见对应关系：

| 场景 | 常用容器 | 常用编码 |
|---|---|---|
| iOS 相册 / 系统播放 | mp4 / mov | H.264 + AAC（兼容性最好）、HEVC + AAC |
| Web 点播 | mp4（faststart）、fMP4 + HLS/DASH | H.264 / HEVC / AV1，AAC |
| 直播 | flv（RTMP）、ts（HLS）、WebRTC | H.264 / HEVC，AAC / Opus |
| 剪辑中间格式 | mov / mxf | ProRes、DNxHD（帧内，剪辑友好） |
| 开源网页 | webm | VP9 / AV1 + Opus |

## 3. 时间与同步：PTS、DTS、time_base、GOP

这是 FFmpeg 最容易讲混、面试最爱追问的一组概念。

| 概念 | 含义 |
|---|---|
| `time_base` | 时间刻度。`AVStream.time_base` 是流的时间单位（如 `1/90000`），`AVCodecContext.time_base` 编解码器侧时间单位；换算用 `av_rescale_q(ts, src_tb, dst_tb)`，`AV_TIME_BASE_Q` 是 `1/1000000`（微秒） |
| `PTS`（Presentation Timestamp） | **显示时间**：这一帧该在什么时候出现在屏幕上 |
| `DTS`（Decoding Timestamp） | **解码时间**：这一包该在什么时候送入解码器 |
| `duration` | 包 / 帧持续时间，单位同样是 `time_base` |
| `GOP` | 两个关键帧之间的一组帧；解码从关键帧（IDR）开始才能独立恢复 |
| `I / P / B 帧` | I 帧帧内编码（独立、大）；P 帧前向参考（小）；B 帧双向参考（最小，但需重排、增加延迟） |
| `IDR` | 立即刷新帧，清空参考帧列表，可随机访问（seek 的落点） |
| `dts ≠ pts` 的原因 | B 帧需要后续帧先解码，所以解码顺序 ≠ 显示顺序；没有 B 帧时 DTS = PTS |

```text
显示顺序(PTS):  I0  B1  B2  P3  B4  B5  P6
解码顺序(DTS):  I0  P3  B1  B2  P6  B4  B5   ← B 帧要等后面的参考帧先解
```

- **时间基换算**：容器里的时间戳是流 `time_base` 下的整数，转成秒是 `ts * av_q2d(time_base)`，转成 `CMTime` 是 `CMTimeMake(value, timescale)`（timescale 取 `time_base.den`）。
- **音画同步**：播放器通常以音频时钟为主时钟（音频设备连续输出、不能随便停），视频帧按 PTS 与主时钟比较：**视频超前就等，落后就丢帧或加速追赶**。解码线程与渲染线程分离，用 PTS 驱动渲染时机。
- **转码时间戳问题**：`-c copy` 剪切时只能切在关键帧；B 帧重排与 AAC 编码器 priming delay 会造成开头音画轻微错位；过滤器里改帧率要关注 `-fps_mode`（FFmpeg 5.1+，取代旧 `-vsync`：`cfr / vfr / passthrough`）。
- **旋转元数据**：手机拍的竖屏视频常是「横向像素 + displaymatrix 旋转 90°」。FFmpeg CLI 默认自动旋转（`-autorotate`）；用库 API 解码不会自动旋转，需要读 `AV_PKT_DATA_DISPLAYMATRIX` side data 自行做变换。

## 4. 视频与音频基础参数

### 4.1 视频

- **分辨率**：如 1920×1080。H.264 的 yuv420p 要求宽高为偶数（`scale=1280:-2` 的 `-2` 就是保持比例并对齐到 2 的倍数）。
- **像素格式**：
  - `yuv420p`（I420）：Y 平面 + U 平面 + V 平面，色度水平垂直各减半，8bit 下平均 12bit/像素（1.5 字节），兼容性最好（QuickTime / Safari / 老设备）。
  - `nv12`：Y 平面 + UV 交错平面，iOS / VideoToolbox / Metal / 相机原生格式，硬件链路首选。
  - `rgba / bgra`：RGB 系，体积大，仅用于合成 / 渲染前。
  - 10bit（`yuv420p10le` / `p010le`）：HDR（HDR10 用 PQ，HLG 用 HLG）与专业编码用；HDR 还涉及 BT.2020 色域和元数据（`color_primaries / color_trc / colorspace`）。
- **帧率（fps）**：24 / 25 / 30 / 60；也有可变帧率 VFR（手机录屏常见）。
- **码率与压缩**：
  - **CBR**：恒定码率，直播 / 传输用；**VBR / ABR**：可变 / 平均码率，点播常用。
  - **CRF**（Constant Rate Factor，x264/x265 的恒定质量模式）：值越小质量越高体积越大，常用 **18（近视觉无损）– 23（默认）– 28（明显变小）**；配合 `-preset`（ultrafast → veryslow，越慢压缩率越高）与 `-tune`。
  - **GOP 长度 / 关键帧间隔**：`-g` 或 `-keyint_min`；HLS 通常要求与分片时长对齐（如 2s 一个关键帧）。
- **编码器**：H.264/AVC（兼容性之王）、H.265/HEVC（同质量省约 30–50% 码率，专利复杂）、VP9（YouTube / WebM）、AV1（免专利费、压缩率最高、编解码成本高，新芯片逐步支持硬解）、ProRes（剪辑）。

### 4.2 音频

- **采样率**：44100 / 48000 Hz；视频通常统一 48000 或 44100，重采样用 `libswresample`（`swr_convert`）或 `aresample` 滤镜。
- **声道布局**：mono / stereo / 5.1；`AVChannelLayout`（FFmpeg 5.1+ 新 API，旧 `channel_layout` 位掩码已弃用）。
- **采样格式**：`S16`（16bit 有符号整数）、`S32`、`FLT`（float）、`DBL`；分 packed（交错）与 planar（分平面，FFmpeg 解码后多为 planar，如 `fltp`）。
- **帧大小**：一个 `AVFrame` 的音频样本数由编码器决定（AAC 1024 样本/帧，MP3 1152，Opus 可变）；`AVFrame.nb_samples` 是样本数，不是字节数。
- **编码**：AAC-LC（最通用）、Opus（低延迟 / 免专利）、MP3（老兼容）、FLAC（无损）、PCM（WAV，未压缩）。
- **编码延迟 / priming**：AAC 等有编码器前置延迟，mp4 里靠 edit list 裁剪；剪音频 / 拼接时若用 `-c copy` 可能听到轻微错位或咔哒声。

## 5. 处理管线与数据结构

```mermaid
flowchart LR
  A[输入 URL / 文件 / 内存] --> B[AVIOContext / 协议层]
  B --> C[libavformat 解封装]
  C -->|AVPacket 压缩包| D[libavcodec 解码]
  D -->|AVFrame 原始帧| E[libavfilter 滤镜图]
  E -->|AVFrame| F[libavcodec 编码]
  F -->|AVPacket| G[libavformat 封装]
  G --> H[输出文件 / 流]
```

核心结构体（C API）：

| 结构 | 说明 |
|---|---|
| `AVFormatContext` | 容器上下文：流列表、时长、元数据、IO 上下文、中断回调 |
| `AVStream` | 一条流：`codecpar`（编码参数）、`time_base`、`index`、`disposition` |
| `AVCodecParameters` | 编码参数（宽高、像素格式、extradata 等），`avcodec_parameters_to_context` 填进解码器 |
| `AVCodecContext` | 编解码器实例：打开后的上下文，含 `time_base`、`framerate`、`thread_count`、`hw_device_ctx` |
| `AVPacket` | 压缩数据包：`data / size / pts / dts / duration / stream_index / flags`，`AV_PKT_FLAG_KEY` 表示关键帧 |
| `AVFrame` | 原始帧：视频含 `data[] / linesize[] / width / height / format`；音频含 `extended_data / nb_samples / sample_rate / ch_layout`；带 `pts / duration`，引用计数管理 |
| `SwsContext` / `SwrContext` | 像素转换 / 音频重采样上下文 |
| `AVFilterGraph` | 滤镜图，节点是 `AVFilterContext`，数据从 `buffersrc` 进、`buffersink` 出 |
| `AVIOContext` | 自定义 IO：`read_packet` / `write_packet` / `seek` 回调，用于内存数据、加密文件、网络代理 |
| `AVIOInterruptCB` | 中断回调，返回 1 中止阻塞的 IO（取消播放 / 超时必备） |

**内存与引用计数规则**：`av_packet_alloc/free`、`av_frame_alloc/free` 配 `av_packet_unref` / `av_frame_unref`；需要保留帧时 `av_frame_ref`（增引用）或 `av_frame_move_ref`（零拷贝转移所有权）；跨线程传递引用计数是线程安全的。忘记 unref 是 iOS 集成最常见的内存泄漏来源。

## 6. C API 主流程

### 6.1 解码一个文件（send/receive 新 API）

旧接口 `avcodec_decode_video2` / `avcodec_encode_video2` 自 3.1 弃用、5.0 已移除，现在统一是 **send/receive** 模型：

```c
AVFormatContext *fmt = NULL;
avformat_open_input(&fmt, path, NULL, NULL);
avformat_find_stream_info(fmt, NULL);

const AVCodec *codec = NULL;
int vIdx = av_find_best_stream(fmt, AVMEDIA_TYPE_VIDEO, -1, -1, &codec, 0);
AVStream *st = fmt->streams[vIdx];

AVCodecContext *dec = avcodec_alloc_context3(codec);
avcodec_parameters_to_context(dec, st->codecpar);
avcodec_open2(dec, codec, NULL);

AVPacket *pkt = av_packet_alloc();
AVFrame *frame = av_frame_alloc();

while (av_read_frame(fmt, pkt) >= 0) {
    if (pkt->stream_index == vIdx) {
        avcodec_send_packet(dec, pkt);
        while (avcodec_receive_frame(dec, frame) == 0) {
            // frame 有效：格式 frame->format，PTS 用 av_rescale_q 按流 time_base 换算
            // 例：int64_t us = av_rescale_q(frame->best_effort_timestamp, st->time_base, AV_TIME_BASE_Q);
            av_frame_unref(frame);
        }
    }
    av_packet_unref(pkt);
}

// 冲刷解码器：喂 NULL 包，再取完剩余帧
avcodec_send_packet(dec, NULL);
while (avcodec_receive_frame(dec, frame) == 0) {
    av_frame_unref(frame);
}
```

要点：

- `send` 返回 `AVERROR(EAGAIN)` 表示输出没取完，要先 `receive` 到 `EAGAIN` 再继续喂；`receive` 返回 `AVERROR_EOF` 表示冲刷结束。
- 编码对称：`avcodec_send_frame` / `avcodec_receive_packet`，结尾同样喂 `NULL` 冲刷。
- **seek**：`av_seek_frame(fmt, streamIndex, timestamp, AVSEEK_FLAG_BACKWARD)`（时间戳按流 `time_base`；`streamIndex = -1` 时按 `AV_TIME_BASE`），seek 后必须 `avcodec_flush_buffers(dec)` 清掉解码器内部缓存，否则会花屏 / 出旧帧。
- 线程：`dec->thread_count = 0` 自动按核数；`thread_type = FF_THREAD_FRAME | FF_THREAD_SLICE`；单解码器实例不要多线程并发调用。

### 6.2 自定义 IO 与取消

```c
// 从内存 / 自定义数据源读：不依赖本地文件路径
static int read_cb(void *opaque, uint8_t *buf, int buf_size);   // 返回读到的字节数，<0 为错误，AVERROR_EOF 为结束
static int64_t seek_cb(void *opaque, int64_t offset, int whence); // whence 含 AVSEEK_SIZE

AVFormatContext *fmt = avformat_alloc_context();
unsigned char *buf = av_malloc(32 * 1024);
AVIOContext *avio = avio_alloc_context(buf, 32 * 1024, 0, opaque, read_cb, NULL, seek_cb);
fmt->pb = avio;
fmt->flags |= AVFMT_FLAG_CUSTOM_IO;
avformat_open_input(&fmt, NULL, NULL, NULL);
```

取消 / 超时：

```c
static int interrupt_cb(void *opaque) {
    return atomic_load((_Atomic int *)opaque); // 返回 1 立刻中断阻塞中的 open/read/seek
}
fmt->interrupt_callback.callback = interrupt_cb;
fmt->interrupt_callback.opaque = &cancelled;
```

iOS 上用于：用户退出播放器、网络卡住超时、切后台主动取消。没有它，`avformat_open_input` 遇到死连接会一直阻塞。

### 6.3 滤镜图

```c
AVFilterGraph *graph = avfilter_graph_alloc();
AVFilterContext *src = NULL, *sink = NULL;

// 参数按输入帧填：video_size / pix_fmt / time_base / pixel_aspect
avfilter_graph_create_filter(&src, avfilter_get_by_name("buffer"), "in",
                             "video_size=1920x1080:pix_fmt=0:time_base=1/30:pixel_aspect=1/1",
                             NULL, graph);
avfilter_graph_create_filter(&sink, avfilter_get_by_name("buffersink"), "out",
                             NULL, NULL, graph);

AVFilterInOut *inputs = NULL, *outputs = NULL;
avfilter_graph_parse_ptr(graph, "scale=1280:720,format=yuv420p", &inputs, &outputs, NULL);
avfilter_graph_config(graph, NULL);

// 喂帧 → 取帧
av_buffersrc_add_frame_flags(src, inFrame, AV_BUFFERSRC_FLAG_KEEP_REF);
while (avfilter_buffersink_get_frame(sink, outFrame) == 0) {
    // 输出帧
    av_frame_unref(outFrame);
}
```

- 滤镜参数在 `avfilter_graph_config` 时确定，运行中改参数需要重建图或使用 `sendcmd`。
- 视频和音频要分别建图，或在同一个图里用 `buffer` / `abuffer` 双输入、`buffersink` / `abuffersink` 双输出。
- `sws_scale` 适合简单像素转换；复杂缩放（lanczos）、去隔行、叠加、调色用 `libavfilter`。

### 6.4 编码 / 转码

转码 = 解码 →（可选滤镜）→ 编码 → 封装。关键顺序：打开编码器 → `avcodec_parameters_from_context` 把参数写回 `AVStream.codecpar` → `avformat_write_header` → 循环写包 → `av_write_trailer`。时间戳必须从解码侧 `time_base` 用 `av_packet_rescale_ts(pkt, dec_tb, enc_tb)` 换算到编码流时间基，否则播放器看到的时间全是错的。

## 7. 命令行常用速查

### 7.1 查看信息

```bash
ffprobe -v error -show_format -show_streams -of json input.mp4   # 容器 + 流信息
ffprobe -v error -select_streams v:0 -show_entries stream=codec_name,width,height,r_frame_rate,duration -of default=nw=1 input.mp4
ffprobe -v error -show_packets -select_streams v:0 input.mp4 | head -40   # 包级 PTS/DTS
ffprobe -v error -show_frames -select_streams v:0 input.mp4 | head -40    # 帧级 pict_type / key_frame
```

### 7.2 转码与压缩

```bash
# H.264 + AAC，兼容性最好的 mp4（web 播放加 faststart 把 moov 挪到文件头）
ffmpeg -i in.mov -c:v libx264 -crf 23 -preset medium -pix_fmt yuv420p \
  -c:a aac -b:a 128k -movflags +faststart out.mp4

# 压到目标体积：总码率(kbps) ≈ 目标 MB × 8192 ÷ 时长(秒)，再减去音频码率
ffmpeg -i in.mp4 -c:v libx264 -b:v 1500k -maxrate 1800k -bufsize 3000k \
  -c:a aac -b:a 128k out.mp4

# 只换封装（不重编码，秒完成）
ffmpeg -i in.mkv -c copy out.mp4

# 硬件编码（macOS / iOS 模拟器本机）：h264_videotoolbox / hevc_videotoolbox
ffmpeg -i in.mp4 -c:v h264_videotoolbox -b:v 2M -c:a copy out.mp4
# 其它平台：h264_nvenc（NVIDIA）、h264_qsv（Intel）、h264_vaapi（Linux）
```

### 7.3 裁剪、拼接、抽帧

```bash
# 精确剪切（重编码）：-ss 放在 -i 前更快，放后面才逐帧精确
ffmpeg -ss 00:01:00 -i in.mp4 -t 30 -c:v libx264 -crf 23 -c:a aac out.mp4

# 快速剪切（流拷贝）：只能切在关键帧，起点可能不准
ffmpeg -ss 60 -i in.mp4 -t 30 -c copy out.mp4

# 缩放 / 裁剪 / 改帧率 / 旋转
ffmpeg -i in.mp4 -vf "scale=1280:-2" out.mp4
ffmpeg -i in.mp4 -vf "crop=640:360:100:50" out.mp4
ffmpeg -i in.mp4 -vf "fps=24" out.mp4
ffmpeg -i in.mp4 -vf "transpose=1" out.mp4

# 抽帧 / 截封面
ffmpeg -i in.mp4 -vf "fps=1/5" frame_%04d.jpg
ffmpeg -ss 00:00:10 -i in.mp4 -frames:v 1 cover.jpg

# 拼接（同编码同参数，流拷贝；list.txt 每行 file 'a.mp4'）
ffmpeg -f concat -safe 0 -i list.txt -c copy out.mp4

# 参数不同时用 concat 滤镜（需重编码）
ffmpeg -i a.mp4 -i b.mp4 -filter_complex "[0:v][0:a][1:v][1:a]concat=n=2:v=1:a=1[v][a]" \
  -map "[v]" -map "[a]" out.mp4
```

### 7.4 音频、倍速、水印、GIF

```bash
# 提取音频 / 去掉音轨
ffmpeg -i in.mp4 -vn -c:a copy out.m4a
ffmpeg -i in.mp4 -vn -c:a libmp3lame -q:a 2 out.mp3
ffmpeg -i in.mp4 -an -c:v copy out.mp4

# 倍速：视频改 setpts，音频改 atempo（atempo 单次 0.5–2.0，超出就串联）
ffmpeg -i in.mp4 -filter_complex "[0:v]setpts=0.5*PTS[v];[0:a]atempo=2.0[a]" \
  -map "[v]" -map "[a]" out_2x.mp4

# 加水印（右上角留 10px 边距）
ffmpeg -i in.mp4 -i logo.png -filter_complex "[0:v][1:v]overlay=W-w-10:10" \
  -c:a copy out.mp4

# 视频转高质量 GIF（先生成调色板再映射）
ffmpeg -i in.mp4 -vf "fps=12,scale=480:-1:flags=lanczos,split[s0][s1];[s0]palettegen[p];[s1][p]paletteuse" out.gif

# 换音轨 / 补时长
ffmpeg -i video.mp4 -i audio.m4a -map 0:v:0 -map 1:a:0 -c:v copy -c:a aac -shortest out.mp4

# 输出进度（机器可读 key=value，适合被 iOS App 解析）
ffmpeg -progress pipe:1 -nostats -i in.mp4 -c:v libx264 out.mp4
```

### 7.5 推流与 HLS

```bash
# 本机按原始帧率读取并推 RTMP
ffmpeg -re -i in.mp4 -c:v libx264 -preset veryfast -tune zerolatency \
  -c:a aac -f flv rtmp://host/live/stream_key

# 拉流播放 / 录制
ffplay rtmp://host/live/stream_key
ffmpeg -i rtmp://host/live/stream_key -c copy out.flv

# 生成点播 HLS（m3u8 + ts 分片，关键帧与分片对齐）
ffmpeg -i in.mp4 -c:v libx264 -c:a aac -f hls -hls_time 6 \
  -hls_playlist_type vod -hls_segment_filename "seg_%03d.ts" out.m3u8
```

## 8. 滤镜与滤镜图

- 单输入简单滤镜用 `-vf`（视频）/ `-af`（音频）；多输入、多输出或音视频混合用 `-filter_complex`。
- 滤镜链用逗号连接，分支用 `split` / `asplit`，合并用 `overlay` / `concat` / `amix`；`-map` 指定输出哪一路。
- 常见视频滤镜：`scale`、`crop`、`pad`、`fps`、`format`、`transpose`、`overlay`、`drawtext`、`subtitles`、`hflip/vflip`、`setpts`、`zscale` + `tonemap`（HDR→SDR）、`deinterlace`/`yadif`。
- 常见音频滤镜：`aresample`（重采样，`async=1` 做时钟对齐）、`atempo`、`volume`、`pan`、`amix`、`loudnorm`（响度归一化）、`silenceremove`。
- 滤镜图在解码后、编码前执行；`-c copy` 时**不会**执行任何滤镜。

## 9. 硬件加速

| 方式 | 平台 | 说明 |
|---|---|---|
| VideoToolbox | Apple（iOS / macOS） | H.264 / HEVC 硬解硬编；`h264_videotoolbox` / `hevc_videotoolbox`，或给软解解码器挂 `hw_device_ctx` |
| NVENC / NVDEC | NVIDIA | `h264_nvenc` / `hevc_nvenc` / `av1_nvenc` |
| QSV | Intel | `h264_qsv` 等 |
| VAAPI / VDPAU | Linux | `h264_vaapi` 等 |
| MediaCodec | Android | `h264_mediacodec` 等 |

**硬解 vs 软解**：

| 维度 | 硬解 | 软解 |
|---|---|---|
| 功耗 / 发热 | 低，专用电路 | 高，占 CPU |
| 速度 | 快（4K 轻松） | 1080p 多核可扛，4K 吃力 |
| 格式覆盖 | 有限：只支持主流编码与常见 profile / 位深 | 全格式（冷门编码、10bit、特殊封装） |
| 控制力 | 管线固定，难插帧级处理、错误恢复弱 | 完全可控，易做滤镜 / 逐帧处理 |
| 典型策略 | 优先硬解，失败或格式不支持时回退软解 | 兜底与离线转码 |

iOS 上 FFmpeg 硬件解码链路：

```c
AVBufferRef *hwDevice = NULL;
av_hwdevice_ctx_create(&hwDevice, AV_HWDEVICE_TYPE_VIDEOTOOLBOX, NULL, NULL, 0);
dec->hw_device_ctx = av_buffer_ref(hwDevice);   // 打开解码器前设置

// 方式 A：用软解 decoder 名 + hw_device_ctx，FFmpeg 自动走 VideoToolbox hwaccel
// 方式 B：直接 avcodec_find_decoder_by_name("h264_videotoolbox")
```

解出的 `AVFrame.format == AV_PIX_FMT_VIDEOTOOLBOX`，`frame->data[3]` 就是 `CVPixelBufferRef`，可零拷贝交给 Metal / `AVSampleBufferDisplayLayer` 渲染；需要 CPU 像素数据时再 `av_hwframe_transfer_data` 拷回（有性能代价）。注意 `AV_PIX_FMT_VIDEOTOOLBOX` 的帧通常持有池化 buffer，用完及时 `av_frame_unref` 归还，否则解码器卡住不出新帧。

## 10. iOS 集成实践

### 10.1 怎么集成

| 方案 | 说明 |
|---|---|
| 自编译精简 xcframework | 交叉编译脚本产出 arm64（真机）+ arm64/x86_64（模拟器）静态库或动态框架，再 `xcodebuild -create-xcframework` 合并；可按需裁剪解码器 / 封装器控制体积 |
| FFmpegKit（已退役） | `arthenica/ffmpeg-kit` 于 2025 年初停止维护并归档（官方说明涉及专利 / 合规与维护成本），社区有 fork 接手；老项目可评估迁移，新项目不建议依赖 |
| 系统框架替代 | 标准格式播放 / 编辑优先 `AVFoundation` + `VideoToolbox`，只在格式覆盖、滤镜、跨端一致性不足时才上 FFmpeg |

交叉编译要点（不是完整脚本）：

```bash
./configure --prefix=$OUT \
  --enable-cross-compile --arch=arm64 --target-os=darwin \
  --cc="xcrun -sdk iphoneos clang" \
  --sysroot=$(xcrun --sdk iphoneos --show-sdk-path) \
  --extra-cflags="-arch arm64 -miphoneos-version-min=13.0" \
  --enable-videotoolbox --enable-audiotoolbox \
  --disable-programs --disable-doc --disable-debug \
  --disable-avdevice --disable-postproc \
  --disable-everything \
  --enable-decoder=h264,hevc,aac,mp3 \
  --enable-encoder=h264_videotoolbox,aac \
  --enable-demuxer=mov,mp4,m4a,matroska,flv,mpegts,hls \
  --enable-muxer=mp4,mov,matroska,mpegts,hls \
  --enable-parser=h264,hevc,aac \
  --enable-protocol=file,http,https,hls \
  --enable-filter=scale,crop,overlay,aresample,format \
  --enable-swscale --enable-swresample --enable-avfilter
```

- **包体积**：全量 FFmpeg 编进 App 很容易几十 MB；用 `--disable-everything` 白名单裁剪 + `-Os` + `--enable-small`，再按业务只留需要的编解码器。App Store 下载体积限制与 App Thinning 不会帮静态库瘦身。
- **bitcode**：Apple 已废弃 bitcode，不需要再开 `--enable-bitcode`。
- **合规**：闭源商业 App 用 LGPL 配置（别 `--enable-gpl`，别带 x264/x265）；静态链接要评估 LGPL 重链接义务，动态框架更省心；HEVC / H.264 / AAC 的专利授权是另一个问题，上线前让法务确认。
- **审核**：FFmpeg 本身可过审，别调用私有 API、别下载可执行代码；用 VideoToolbox 硬件编解码减少发热和功耗。

### 10.2 性能与工程细节

- **线程模型**：解封装 / 解码 / 渲染各用独立串行队列或线程；不要把解码放主线程。FFmpeg 解码器实例本身不要并发调用，一个播放器一条解码管线。
- **零拷贝**：`AVFrame` 引用计数传递；VideoToolbox 帧直接拿 `CVPixelBufferRef` 给 Metal / `AVSampleBufferDisplayLayer`；音频用 `AVAudioPCMBuffer` 或 `AudioBufferList` 包装解码数据，避免每帧 memcpy。
- **内存水位**：读包、解码帧、渲染帧之间用有界队列（如 3–8 帧），满了就等或丢帧，避免内存暴涨与 OOM；后台 / 来电中断时停止读包并释放解码器。
- **取消与超时**：`AVIOInterruptCB` 中断阻塞 IO；网络流设置打开 / 读取超时；退出页面务必取消并 `avformat_close_input` + 释放所有上下文。
- **播放器渲染**：视频用 `AVSampleBufferDisplayLayer`（喂 `CMSampleBuffer`）或 Metal 纹理；音频用 `AVAudioEngine` / `AudioUnit`；同步以音频时钟为主，视频按 PTS 追帧，落后丢帧、超前等待。
- **进度与错误**：CLI 模式（`-progress pipe:1`）只适合离线转码；播放 / 实时处理走 C API，错误统一映射成 `AVERROR` 码表并转业务错误分类。
- **后台任务**：`beginBackgroundTask` 延长一点收尾时间；长时间转码放后台会话 / 前台服务，iOS 后台不能无限跑。

### 10.3 FFmpeg vs AVFoundation

| 维度 | AVFoundation / VideoToolbox | FFmpeg |
|---|---|---|
| 格式覆盖 | 系统支持的标准格式（mp4/mov/m4a、HLS） | 几乎所有容器与编码（mkv/flv/rmvb/webm/冷门编码） |
| 协议 | 文件、HLS、渐进下载 | 文件、HTTP(S)、RTMP、RTSP、UDP、自定义 IO |
| 能力 | 播放、导出、编辑、硬编硬解、相机采集 | 任意滤镜、转码、拼接、封装转换、逐帧处理 |
| 体积 | 系统框架，零体积成本 | 静态库显著增大包体积 |
| 合规 | 无额外开源许可负担 | LGPL / GPL、专利需评估 |
| 性能 | 硬件链路原生优化，省电 | 软解吃 CPU，硬解需自己接 VideoToolbox |
| 适用 | 90% 常规播放 / 拍摄 / 剪辑需求 | 格式兼容兜底、复杂转码、跨端统一处理引擎 |

**选型口径**：能在系统能力范围内解决的（播放、拍照、简单导出）优先 AVFoundation；需要「什么格式都能播 / 什么格式都能转」或复杂滤镜流水线时才引入 FFmpeg，并把它收口在独立模块里，避免污染业务层。

## 11. 常见踩坑清单

- **黑屏 / 有声无画**：像素格式不是 `yuv420p`（如 `yuv444p`）导致 QuickTime / 浏览器不认 → `-pix_fmt yuv420p`。
- **libx264 报宽高不能被 2 整除**：奇数尺寸 → `scale=1280:-2`。
- **网页要等整个文件下完才播**：mp4 的 moov 在文件尾 → `-movflags +faststart`。
- **`-c copy` 剪切不准**：只能从关键帧开始 → 要帧精确就重编码，或先 `-ss` 放 `-i` 前再 `-c copy` 并接受关键帧对齐。
- **`-c copy` 加滤镜无效**：流拷贝跳过解码 / 滤镜 / 编码；要滤镜必须重编码。
- **音画不同步**：时间基没换算、B 帧重排、AAC priming、VFR 素材强制 CFR；`-fps_mode` 选 `passthrough` / `vfr` 保留原始时间戳，`aresample=async=1` 对齐音频。
- **颜色发灰 / 偏色**：HDR→SDR 没做 tone mapping，或 BT.601/BT.709 标记错；显式设置 `-color_primaries bt709 -color_trc bt709 -colorspace bt709`，HDR 转 SDR 用 `zscale` + `tonemap`。
- **竖屏视频变横**：旋转在 displaymatrix 元数据里，库 API 不自动应用 → 读 side data 自行旋转；CLI 默认自动转。
- **内存一直涨**：`av_frame_unref` / `av_packet_unref` 漏调，或 `av_hwframe_transfer_data` 频繁拷贝；VideoToolbox 帧池耗尽会卡解码。
- **取消后崩溃**：后台线程还在 `av_read_frame`，对象已释放 → `AVIOInterruptCB` + 生命周期收口到单一队列。
- **命令行能跑、集成后不行**：CLI 默认开启了一堆组件，裁剪后的库缺 parser / bsf（如 `h264_mp4toannexb`）或协议；用 `ffprobe` 同参数复现，按报错补 `--enable-parser/bsf/protocol`。
- **直播延迟大**：编码缓冲 + 关键帧间隔大 + 没有 `-tune zerolatency` + 播放端缓冲；调小 GOP、关闭 B 帧、开低延迟模式。
- **许可证踩雷**：为用 x264 开了 `--enable-gpl` 却闭源分发；或静态链接 LGPL 库未提供重链接能力。

## 12. 面试高频问答

**Q1：FFmpeg 是什么？和播放器是什么关系？**
FFmpeg 是音视频处理基础设施：解封装、解码、滤镜、编码、封装。播放器是在它之上加「渲染 + 同步 + 控制」：FFmpeg 负责把压缩流变成带 PTS 的原始帧，播放器负责按主时钟调度渲染、做音画同步、处理 seek / 暂停 / 倍速。iOS 上常见组合是 FFmpeg 解封装解码 + VideoToolbox / Metal / AVAudioEngine 渲染，或直接用 AVPlayer。

**Q2：为什么视频转码很慢？瓶颈在哪？**
转码是「解码 +（滤镜）+ 编码」全链路，计算量最大的是编码（尤其是软件 x264/x265 的搜索与率失真优化）。瓶颈通常是 CPU 编码（可用硬件编码器加速，但压缩率略低、控制项少），其次是软解与 swscale 像素转换、滤镜；磁盘 IO 通常不是瓶颈。优化：硬件编解码、`-preset` 调快、降分辨率 / 帧率、减少滤镜、`-threads` 合理设置。

**Q3：硬解和软解怎么选？**
优先硬解（省电、低发热、4K 流畅），但硬解格式 / profile / 位深支持有限、错误恢复弱、管线不可控；软解全格式可控但吃 CPU。工程上做「硬解优先 + 失败回退软解」，按设备能力与内容格式决策；iOS 硬解走 VideoToolbox。

**Q4：PTS 和 DTS 有什么区别？为什么需要两个时间戳？**
PTS 是显示时间，DTS 是解码时间。B 帧需要参考后面的帧，解码顺序和显示顺序不一致，所以需要 DTS 告诉解码器何时解码、PTS 告诉渲染器何时显示。没有 B 帧时二者相等；转码 / 封装时要做 `time_base` 换算并保持单调。

**Q5：I 帧、P 帧、B 帧和 GOP 是什么？**
I 帧帧内编码，独立可解码，体积最大，是随机访问点；P 帧参考前面的帧，体积小；B 帧双向参考前后帧，压缩率最高但引入重排与延迟；GOP 是两个关键帧之间的帧组。直播为了低延迟和快速起播会缩短 GOP、减少或关闭 B 帧；点播为了压缩率可以加长 GOP。

**Q6：怎么把视频压到指定大小？**
先算总码率：`目标 MB × 8192 ÷ 时长(秒)` 得到总 kbps，减去音频码率得到视频码率，用 `-b:v`（可配 `-maxrate` / `-bufsize`）或两遍编码；质量优先则用 CRF 配合 `-preset`，再按结果微调。分辨率、帧率、编码器、GOP 都会影响实际体积。

**Q7：怎么实现倍速播放？倍速后音画怎么同步？**
播放层最简单：音频重采样改速率、视频按 `pts / speed` 调度（AVPlayer 直接设 `rate`）。FFmpeg 管线里视频用 `setpts=0.5*PTS`（2 倍速），音频用 `atempo=2.0`（单次上限 2.0，更高倍速串联），并保持音频为主时钟、视频追帧。变速不变调靠 `atempo` 这类时间伸缩算法（相位声码器），不是简单改采样率。

**Q8：`-c copy` 和重编码怎么选？**
只换容器、裁剪关键帧对齐、拼接同参数片段用 `-c copy`：不损画质、速度极快、CPU 几乎为零；需要改分辨率 / 码率 / 编码 / 加滤镜 / 帧精确剪切时必须重编码。

**Q9：iOS 上为什么选 FFmpeg 而不是 AVFoundation，或者反过来？**
标准 mp4/mov/HLS 的播放、拍摄、导出用 AVFoundation 足够且零包体积、省电；遇到冷门格式、复杂滤镜、跨端统一处理、RTMP/RTSP 等协议才用 FFmpeg，并注意包体积、LGPL 合规与硬解接入。多数 App 是「AVFoundation 为主，FFmpeg 做兼容兜底」。

**Q10：怎么从零实现一个简单播放器？**
① 解封装：`avformat_open_input` 拿流信息；② 解码：读包 → `avcodec_send_packet` / `receive_frame` 得原始帧；③ 重采样 / 像素转换；④ 渲染：视频送 Metal / 显示层，音频送 AudioUnit；⑤ 同步：音频时钟为主，视频按 PTS 等待或丢帧；⑥ 控制：seek 后 flush 解码器、暂停 / 倍速 / 取消用中断回调；⑦ 缓冲与线程：读包、解码、渲染三段有界队列。

**Q11：FFmpeg 怎么接硬件解码？帧怎么零拷贝给渲染层？**
iOS 上用 `av_hwdevice_ctx_create(AV_HWDEVICE_TYPE_VIDEOTOOLBOX)` 创建设备上下文挂到 `AVCodecContext.hw_device_ctx`，或直接指定 `h264_videotoolbox` / `hevc_videotoolbox` 解码器；输出 `AV_PIX_FMT_VIDEOTOOLBOX` 帧的 `data[3]` 是 `CVPixelBufferRef`，直接包成 Metal 纹理或 `CMSampleBuffer` 送 `AVSampleBufferDisplayLayer`，避免 `av_hwframe_transfer_data` 拷回 CPU。

**Q12：FFmpeg 集成到 iOS 有哪些坑？**
体积大（裁剪组件）、LGPL/GPL 与专利合规、FFmpegKit 已退役需自编译或迁移、软解性能与发热、硬解帧池与内存管理、旋转元数据、取消阻塞 IO、后台限制、时间基与音画同步、Xcode 升级导致的编译 / 链接问题。

**Q13：HLS 和 RTMP 有什么区别？**
RTMP 是基于 TCP 的推流协议（低延迟、长连接，浏览器已不支持直接播放）；HLS 是苹果的基于 HTTP 的分片点播 / 直播协议（m3u8 + ts/fMP4，兼容性最好、天然穿 CDN，但延迟较高，低延迟 HLS 可做到几秒）。直播常见「RTMP 推流 → 服务端转 HLS / fMP4 分发」。

**Q14：视频为什么会花屏？**
常见原因：丢包 / 丢帧后 P、B 帧参考链断裂（直到下一个关键帧才恢复）；seek 后没 `avcodec_flush_buffers`；硬解帧池耗尽或 buffer 被提前释放；宽高 / 像素格式不匹配；时间戳乱序导致参考帧被丢弃。排查先看 `ffprobe` 与解码日志（`av_log_set_level(AV_LOG_DEBUG)`）。

## 13. 面试怎么讲（收尾）

- 先用一句话定位：**「FFmpeg 是音视频处理基础设施，播放器 = FFmpeg 的解封装 / 解码 + 自己的渲染与同步」**。
- 再讲清一条主线：**容器 → 流 → 包（AVPacket）→ 帧（AVFrame）→ 滤镜 → 编码 → 封装**，以及 PTS/DTS/GOP 为什么存在。
- 落到 iOS：**硬解优先软解兜底、VideoToolbox 帧零拷贝给渲染层、音频主时钟做音画同步、中断回调保证可取消**。
- 最后补工程取舍：**AVFoundation 能覆盖就不引入 FFmpeg；引入就裁剪体积、收口模块、评估 LGPL / 专利**。
