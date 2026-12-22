import Foundation
import FFmpegKit

/// 按运行平台选择可用的 H.264 编码器：
/// 真机与 macOS 使用 VideoToolbox 硬编；iOS 模拟器 SDK 无 VideoToolbox，使用内置 mpeg4 软编。
public enum FFmpegCodecs {
    public static var defaultVideoCodec: String {
        #if targetEnvironment(simulator)
        return "mpeg4"
        #else
        return "h264_videotoolbox"
        #endif
    }
}

public struct FFmpegExample: Identifiable, Sendable {
    public let id: String
    public let group: String
    public let title: String
    public let summary: String
    public let command: String
    public let outputName: String
    public let isProbeOnly: Bool
    public let needsSecondInput: Bool
    public let makeOptions: @Sendable (URL, URL, URL?) throws -> TranscodeOptions

    public init(
        id: String,
        group: String,
        title: String,
        summary: String,
        command: String,
        outputName: String,
        isProbeOnly: Bool = false,
        needsSecondInput: Bool = false,
        makeOptions: @escaping @Sendable (URL, URL, URL?) throws -> TranscodeOptions
    ) {
        self.id = id
        self.group = group
        self.title = title
        self.summary = summary
        self.command = command
        self.outputName = outputName
        self.isProbeOnly = isProbeOnly
        self.needsSecondInput = needsSecondInput
        self.makeOptions = makeOptions
    }
}

public enum FFmpegExamples {
    public static let all: [FFmpegExample] = [
        // MARK: 探测
        FFmpegExample(
            id: "probe",
            group: "信息探测",
            title: "探测容器与流信息",
            summary: "读取容器格式、时长、码率，以及每路流的编码、分辨率、帧率、采样率与声道数。",
            command: "ffprobe -v error -show_format -show_streams input.mp4",
            outputName: "",
            isProbeOnly: true
        ) { input, _, _ in
            // 探测示例由界面直接调用 FFmpegProbe，不会走转码管线；此处仅满足接口约定
            TranscodeOptions(inputURL: input, outputURL: input)
        },

        // MARK: 转码与封装
        FFmpegExample(
            id: "transcode",
            group: "转码与压缩",
            title: "H.264 硬编 + AAC 转码",
            summary: "用 VideoToolbox 硬件编码压缩视频，加 faststart 把 moov 移到文件头，兼容 Web 点播。",
            command: "ffmpeg -i input.mp4 -c:v h264_videotoolbox -b:v 1.5M -c:a aac -b:a 128k -movflags +faststart output.mp4",
            outputName: "transcoded.mp4"
        ) { input, outputDir, _ in
            var o = TranscodeOptions(inputURL: input, outputURL: outputDir.appendingPathComponent("transcoded.mp4"))
            o.videoCodec = FFmpegCodecs.defaultVideoCodec
            o.audioCodec = "aac"
            o.videoBitRate = 1_500_000
            o.audioBitRate = 128_000
            o.faststart = true
            return o
        },
        FFmpegExample(
            id: "remux",
            group: "转码与压缩",
            title: "仅换封装（Stream Copy）",
            summary: "不解码、不编码，只解封装再重新封装，秒级完成且画质无损。",
            command: "ffmpeg -i input.mp4 -c copy output.mov",
            outputName: "remuxed.mov"
        ) { input, outputDir, _ in
            var o = TranscodeOptions(inputURL: input, outputURL: outputDir.appendingPathComponent("remuxed.mov"))
            o.videoCodec = nil
            o.audioCodec = nil
            return o
        },
        FFmpegExample(
            id: "compress",
            group: "转码与压缩",
            title: "低码率压缩（640×360）",
            summary: "缩放并降低码率，适合社交分享与弱网传输。",
            command: "ffmpeg -i input.mp4 -vf scale=640:-2 -c:v h264_videotoolbox -b:v 600k -c:a aac -b:a 96k output.mp4",
            outputName: "compressed.mp4"
        ) { input, outputDir, _ in
            var o = TranscodeOptions(inputURL: input, outputURL: outputDir.appendingPathComponent("compressed.mp4"))
            o.videoCodec = FFmpegCodecs.defaultVideoCodec
            o.audioCodec = "aac"
            o.videoFilter = "scale=640:-2,format=yuv420p"
            o.videoBitRate = 600_000
            o.audioBitRate = 96_000
            o.faststart = true
            return o
        },

        // MARK: 裁剪与拼接
        FFmpegExample(
            id: "trim-fast",
            group: "裁剪与拼接",
            title: "快速裁剪前 3 秒（流拷贝）",
            summary: "只拷贝关键帧对齐的包，速度快，但起点可能不精确。",
            command: "ffmpeg -i input.mp4 -t 3 -c copy trim_fast.mp4",
            outputName: "trim_fast.mp4"
        ) { input, outputDir, _ in
            var o = TranscodeOptions(inputURL: input, outputURL: outputDir.appendingPathComponent("trim_fast.mp4"))
            o.videoCodec = nil
            o.audioCodec = nil
            o.duration = 3
            return o
        },
        FFmpegExample(
            id: "trim-exact",
            group: "裁剪与拼接",
            title: "精确裁剪 1s–4s（重编码）",
            summary: "从 1 秒处解码并重编码 3 秒，落点精确到帧。",
            command: "ffmpeg -ss 1 -i input.mp4 -t 3 -c:v h264_videotoolbox -c:a aac trim_exact.mp4",
            outputName: "trim_exact.mp4"
        ) { input, outputDir, _ in
            var o = TranscodeOptions(inputURL: input, outputURL: outputDir.appendingPathComponent("trim_exact.mp4"))
            o.startTime = 1
            o.duration = 3
            o.videoCodec = FFmpegCodecs.defaultVideoCodec
            o.audioCodec = "aac"
            return o
        },
        FFmpegExample(
            id: "concat",
            group: "裁剪与拼接",
            title: "拼接两段同参数视频",
            summary: "用 concat demuxer 顺序读取两段同编码视频，流拷贝直接合并；未选第二段时重复拼接自身。",
            command: "ffmpeg -f concat -safe 0 -i list.txt -c copy concat.mp4",
            outputName: "concat.mp4",
            needsSecondInput: true
        ) { input, outputDir, second in
            let other = second ?? input
            let listURL = outputDir.appendingPathComponent("concat_list.txt")
            let content = "file '\(input.path)'\nfile '\(other.path)'\n"
            try content.write(to: listURL, atomically: true, encoding: .utf8)
            var o = TranscodeOptions(inputURL: listURL, outputURL: outputDir.appendingPathComponent("concat.mp4"))
            o.inputFormat = "concat"
            o.videoCodec = nil
            o.audioCodec = nil
            return o
        },

        // MARK: 滤镜与画面
        FFmpegExample(
            id: "scale-fps",
            group: "滤镜与画面",
            title: "缩放 + 统一 24fps",
            summary: "scale 的 -2 表示按比例缩放并对齐到 2 的倍数，避免 yuv420p 宽高奇数报错。",
            command: "ffmpeg -i input.mp4 -vf scale=640:-2,fps=24 -c:v h264_videotoolbox -c:a copy scaled.mp4",
            outputName: "scaled.mp4"
        ) { input, outputDir, _ in
            var o = TranscodeOptions(inputURL: input, outputURL: outputDir.appendingPathComponent("scaled.mp4"))
            o.videoCodec = FFmpegCodecs.defaultVideoCodec
            o.audioCodec = nil
            o.videoFilter = "scale=640:-2,fps=24"
            return o
        },
        FFmpegExample(
            id: "crop",
            group: "滤镜与画面",
            title: "裁剪画面中心区域",
            summary: "crop=iw/2:ih/2 取中心一半画面；也可指定 crop=640:360:x:y。",
            command: "ffmpeg -i input.mp4 -vf crop=iw/2:ih/2 -c:v h264_videotoolbox -c:a copy cropped.mp4",
            outputName: "cropped.mp4"
        ) { input, outputDir, _ in
            var o = TranscodeOptions(inputURL: input, outputURL: outputDir.appendingPathComponent("cropped.mp4"))
            o.videoCodec = FFmpegCodecs.defaultVideoCodec
            o.audioCodec = nil
            o.videoFilter = "crop=iw/2:ih/2"
            return o
        },
        FFmpegExample(
            id: "rotate",
            group: "滤镜与画面",
            title: "顺时针旋转 90°",
            summary: "transpose=1 顺时针旋转 90°；2 为逆时针，hflip / vflip 为镜像。",
            command: "ffmpeg -i input.mp4 -vf transpose=1 -c:v h264_videotoolbox -c:a copy rotated.mp4",
            outputName: "rotated.mp4"
        ) { input, outputDir, _ in
            var o = TranscodeOptions(inputURL: input, outputURL: outputDir.appendingPathComponent("rotated.mp4"))
            o.videoCodec = FFmpegCodecs.defaultVideoCodec
            o.audioCodec = nil
            o.videoFilter = "transpose=1"
            return o
        },
        FFmpegExample(
            id: "cover",
            group: "滤镜与画面",
            title: "抽取首帧封面（JPEG）",
            summary: "只取视频流首帧并以 MJPEG 编码输出，常用于生成缩略图。",
            command: "ffmpeg -i input.mp4 -frames:v 1 -q:v 2 cover.jpg",
            outputName: "cover.jpg"
        ) { input, outputDir, _ in
            var o = TranscodeOptions(inputURL: input, outputURL: outputDir.appendingPathComponent("cover.jpg"))
            o.outputFormat = "image2"
            o.includeAudio = false
            o.videoCodec = "mjpeg"
            o.videoFilter = "fps=1"
            o.maxFrames = 1
            return o
        },
        FFmpegExample(
            id: "gif",
            group: "滤镜与画面",
            title: "高清 GIF（双遍调色板）",
            summary: "先 palettegen 生成调色板，再 paletteuse 映射，比直接转 GIF 色彩更准。",
            command: "ffmpeg -i input.mp4 -vf \"fps=10,scale=360:-1:flags=lanczos,split[s0][s1];[s0]palettegen[p];[s1][p]paletteuse\" out.gif",
            outputName: "preview.gif"
        ) { input, outputDir, _ in
            var o = TranscodeOptions(inputURL: input, outputURL: outputDir.appendingPathComponent("preview.gif"))
            o.includeAudio = false
            o.videoCodec = "gif"
            o.videoFilter = "fps=10,scale=360:-1:flags=lanczos,split[s0][s1];[s0]palettegen[p];[s1][p]paletteuse"
            o.duration = 3
            return o
        },

        // MARK: 音频与速度
        FFmpegExample(
            id: "extract-audio",
            group: "音频与速度",
            title: "提取音频（M4A / AAC）",
            summary: "只保留音频流，video 关闭，常用于从视频生成播客音轨。",
            command: "ffmpeg -i input.mp4 -vn -c:a aac -b:a 128k audio.m4a",
            outputName: "audio.m4a"
        ) { input, outputDir, _ in
            var o = TranscodeOptions(inputURL: input, outputURL: outputDir.appendingPathComponent("audio.m4a"))
            o.outputFormat = "mp4"
            o.includeVideo = false
            o.audioCodec = "aac"
            o.audioBitRate = 128_000
            return o
        },
        FFmpegExample(
            id: "mute",
            group: "音频与速度",
            title: "移除音轨（静音视频）",
            summary: "只保留视频流并直接 stream copy，不损失画质。",
            command: "ffmpeg -i input.mp4 -an -c:v copy silent.mp4",
            outputName: "silent.mp4"
        ) { input, outputDir, _ in
            var o = TranscodeOptions(inputURL: input, outputURL: outputDir.appendingPathComponent("silent.mp4"))
            o.includeAudio = false
            o.videoCodec = nil
            return o
        },
        FFmpegExample(
            id: "speed2x",
            group: "音频与速度",
            title: "视频 2 倍速（setpts）",
            summary: "setpts=0.5*PTS 缩短视频时间戳实现 2 倍速；完整音画倍速需配合 atempo，这里先只处理视频。",
            command: "ffmpeg -i input.mp4 -vf setpts=0.5*PTS -an 2x.mp4",
            outputName: "speed2x.mp4"
        ) { input, outputDir, _ in
            var o = TranscodeOptions(inputURL: input, outputURL: outputDir.appendingPathComponent("speed2x.mp4"))
            o.videoCodec = FFmpegCodecs.defaultVideoCodec
            o.audioCodec = "aac"
            o.videoFilter = "setpts=0.5*PTS"
            o.includeAudio = false
            return o
        },
        FFmpegExample(
            id: "volume",
            group: "音频与速度",
            title: "音量减半（volume 滤镜）",
            summary: "volume=0.5 降低音量，视频流直接拷贝，仅重编码音轨。",
            command: "ffmpeg -i input.mp4 -af volume=0.5 -c:v copy -c:a aac quiet.mp4",
            outputName: "normalized.mp4"
        ) { input, outputDir, _ in
            var o = TranscodeOptions(inputURL: input, outputURL: outputDir.appendingPathComponent("normalized.mp4"))
            o.videoCodec = nil
            o.audioCodec = "aac"
            o.audioFilter = "volume=0.5"
            return o
        },

        // MARK: 流媒体
        FFmpegExample(
            id: "hls",
            group: "流媒体封装",
            title: "生成点播 HLS（m3u8 + ts）",
            summary: "每 2 秒一个分片并生成 VOD 播放列表，关键帧间隔与分片对齐。",
            command: "ffmpeg -i input.mp4 -c:v h264_videotoolbox -c:a aac -f hls -hls_time 2 -hls_playlist_type vod -hls_segment_filename seg_%03d.ts playlist.m3u8",
            outputName: "playlist.m3u8"
        ) { input, outputDir, _ in
            var o = TranscodeOptions(inputURL: input, outputURL: outputDir.appendingPathComponent("playlist.m3u8"))
            o.outputFormat = "hls"
            o.videoCodec = FFmpegCodecs.defaultVideoCodec
            o.audioCodec = "aac"
            o.formatOptions = [
                "hls_time": "2",
                "hls_playlist_type": "vod",
                "hls_segment_filename": outputDir.appendingPathComponent("seg_%03d.ts").path
            ]
            return o
        }
    ]

    public static let groups: [String] = Array(Set(all.map(\.group))).sorted {
        let order = ["信息探测", "转码与压缩", "裁剪与拼接", "滤镜与画面", "音频与速度", "流媒体封装"]
        let a = order.firstIndex(of: $0) ?? 99
        let b = order.firstIndex(of: $1) ?? 99
        return a < b
    }
}
