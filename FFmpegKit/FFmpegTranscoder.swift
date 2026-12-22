import Foundation
#if SWIFT_PACKAGE
import CFFmpeg
#else
import FFmpeg
#endif

public struct TranscodeOptions: Sendable {
    public var inputURL: URL
    public var outputURL: URL
    public var outputFormat: String?
    public var inputFormat: String?            // 如 concat demuxer 需显式指定
    public var startTime: Double = 0
    public var duration: Double?
    public var includeVideo: Bool = true
    public var includeAudio: Bool = true
    public var videoCodec: String?          // nil = 流拷贝（-c:v copy）
    public var audioCodec: String?          // nil = 流拷贝（-c:a copy）
    public var videoFilter: String?         // 如 "scale=640:-2,fps=24"
    public var audioFilter: String?         // 如 "atempo=2.0,volume=0.8"
    public var videoBitRate: Int64 = 1_500_000
    public var audioBitRate: Int64 = 128_000
    public var maxFrames: Int64?
    public var faststart: Bool = false
    public var formatOptions: [String: String] = [:]   // 如 HLS 的 hls_time / hls_segment_filename
    public var onLog: (@Sendable (String) -> Void)?
    public var onProgress: (@Sendable (Double) -> Void)?
    public var isCancelled: (@Sendable () -> Bool)?

    public init(inputURL: URL, outputURL: URL) {
        self.inputURL = inputURL
        self.outputURL = outputURL
    }
}

public struct TranscodeResult: Sendable {
    public let outputURL: URL
    public let duration: Double
    public let videoFrames: Int64
    public let audioFrames: Int64
    public let elapsed: TimeInterval
    public let logs: String
}

public final class FFmpegCancelToken {
    public var isCancelled = false
    public init() {}
}

private func interruptCallback(_ opaque: UnsafeMutableRawPointer?) -> Int32 {
    guard let opaque else { return 0 }
    let token = Unmanaged<FFmpegCancelToken>.fromOpaque(opaque).takeUnretainedValue()
    return token.isCancelled ? 1 : 0
}

private let avTimeBaseQ = AVRational(num: 1, den: 1_000_000)
private func avError(_ errno: Int32) -> Int32 { -errno }

/// 基于 FFmpeg C API 的转码引擎，覆盖解封装 → 解码 → 滤镜 → 编码 → 封装整条管线。
/// 每个示例只需配置 TranscodeOptions，即可复用同一套管线。
public enum FFmpegTranscoder {

    private static let logLock = NSLock()
    private static var _lastLogs: [String] = []
    public static var lastErrorLogs: [String] {
        logLock.lock()
        defer { logLock.unlock() }
        return _lastLogs
    }

    private final class Pipeline {
        let mediaType: AVMediaType
        let inputIndex: Int
        let inputStream: UnsafeMutablePointer<AVStream>
        let decoder: UnsafeMutablePointer<AVCodecContext>
        let encoder: UnsafeMutablePointer<AVCodecContext>?
        let graph: UnsafeMutablePointer<AVFilterGraph>?
        let src: UnsafeMutablePointer<AVFilterContext>?
        let sink: UnsafeMutablePointer<AVFilterContext>?
        let outputIndex: Int
        let outputStream: UnsafeMutablePointer<AVStream>?
        let startPts: Int64
        let maxFrames: Int64?
        var frameCount: Int64 = 0
        var finished = false

        init(
            mediaType: AVMediaType,
            inputIndex: Int,
            inputStream: UnsafeMutablePointer<AVStream>,
            decoder: UnsafeMutablePointer<AVCodecContext>,
            encoder: UnsafeMutablePointer<AVCodecContext>?,
            graph: UnsafeMutablePointer<AVFilterGraph>?,
            src: UnsafeMutablePointer<AVFilterContext>?,
            sink: UnsafeMutablePointer<AVFilterContext>?,
            outputIndex: Int,
            outputStream: UnsafeMutablePointer<AVStream>?,
            startPts: Int64,
            maxFrames: Int64?
        ) {
            self.mediaType = mediaType
            self.inputIndex = inputIndex
            self.inputStream = inputStream
            self.decoder = decoder
            self.encoder = encoder
            self.graph = graph
            self.src = src
            self.sink = sink
            self.outputIndex = outputIndex
            self.outputStream = outputStream
            self.startPts = startPts
            self.maxFrames = maxFrames
        }

        deinit {
            var dec: UnsafeMutablePointer<AVCodecContext>? = decoder
            avcodec_free_context(&dec)
            if let encoder {
                var enc: UnsafeMutablePointer<AVCodecContext>? = encoder
                avcodec_free_context(&enc)
            }
            if let graph {
                var g: UnsafeMutablePointer<AVFilterGraph>? = graph
                avfilter_graph_free(&g)
            }
        }
    }

    public static func run(
        _ options: TranscodeOptions,
        cancelToken: FFmpegCancelToken? = nil
    ) throws -> TranscodeResult {
        let startedAt = Date()
        var logBuffer = ""
        logLock.lock()
        _lastLogs = []
        logLock.unlock()
        let log: (String) -> Void = { line in
            logBuffer += line + "\n"
            logLock.lock()
            _lastLogs.append(line)
            logLock.unlock()
            options.onLog?(line)
        }

        try FileManager.default.createDirectory(
            at: options.outputURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? FileManager.default.removeItem(at: options.outputURL)

        var inputFmt: UnsafeMutablePointer<AVFormatContext>?
        var inputOptions: OpaquePointer?
        // 允许 concat demuxer 读取绝对路径
        av_dict_set(&inputOptions, "safe", "0", 0)
        defer { av_dict_free(&inputOptions) }
        let inputFmtPtr = options.inputFormat.flatMap { av_find_input_format($0) }
        let openResult = withUnsafeMutablePointer(to: &inputFmt) { ptr in
            avformat_open_input(ptr, options.inputURL.path, inputFmtPtr, &inputOptions)
        }
        guard openResult >= 0, let inFmt = inputFmt else { throw FFmpegError.from(openResult) }
        defer { avformat_close_input(&inputFmt) }

        let findInfoResult = avformat_find_stream_info(inFmt, nil)
        guard findInfoResult >= 0 else { throw FFmpegError.from(findInfoResult) }

        // 取消回调：中断阻塞中的 IO
        let token = cancelToken ?? FFmpegCancelToken()
        let opaque = Unmanaged.passUnretained(token).toOpaque()
        inFmt.pointee.interrupt_callback = AVIOInterruptCB(callback: interruptCallback, opaque: opaque)

        let inStreamsCount = Int(inFmt.pointee.nb_streams)
        let inStreams = inFmt.pointee.streams

        var videoInIndex = -1
        var audioInIndex = -1
        for i in 0..<inStreamsCount {
            guard let st = inStreams?[i] else { continue }
            let type = st.pointee.codecpar.pointee.codec_type
            if type == AVMEDIA_TYPE_VIDEO && videoInIndex < 0 { videoInIndex = i }
            if type == AVMEDIA_TYPE_AUDIO && audioInIndex < 0 { audioInIndex = i }
        }
        if options.includeVideo && videoInIndex < 0 {
            throw FFmpegError.unsupportedStream("输入中没有视频流")
        }
        if options.includeAudio && audioInIndex < 0 {
            log("输入中没有音频流，仅处理视频")
        }

        // 输出容器
        var outputFmt: UnsafeMutablePointer<AVFormatContext>?
        let allocResult = withUnsafeMutablePointer(to: &outputFmt) { ptr in
            avformat_alloc_output_context2(ptr, nil, options.outputFormat, options.outputURL.path)
        }
        guard allocResult >= 0, let outFmt = outputFmt else { throw FFmpegError.from(allocResult) }
        defer { avformat_free_context(outFmt) }

        var pipelines: [Pipeline] = []
        var bindings: [(pipeline: Pipeline, inputIndex: Int)] = []

        if options.includeVideo, let inStream = inStreams?[videoInIndex] {
            let pipeline = try makePipeline(
                mediaType: AVMEDIA_TYPE_VIDEO,
                inputIndex: videoInIndex,
                inputStream: inStream,
                inFmt: inFmt,
                outFmt: outFmt,
                options: options,
                log: log
            )
            pipelines.append(pipeline)
            bindings.append((pipeline, videoInIndex))
        }
        if options.includeAudio, audioInIndex >= 0, let inStream = inStreams?[audioInIndex] {
            let pipeline = try makePipeline(
                mediaType: AVMEDIA_TYPE_AUDIO,
                inputIndex: audioInIndex,
                inputStream: inStream,
                inFmt: inFmt,
                outFmt: outFmt,
                options: options,
                log: log
            )
            pipelines.append(pipeline)
            bindings.append((pipeline, audioInIndex))
        }

        // 写文件头
        var headerOptions: OpaquePointer?
        if options.faststart {
            av_dict_set(&headerOptions, "movflags", "+faststart", 0)
        }
        for (key, value) in options.formatOptions {
            av_dict_set(&headerOptions, key, value, 0)
        }
        defer { av_dict_free(&headerOptions) }
        if !(outFmt.pointee.oformat.pointee.flags & AVFMT_NOFILE != 0) {
            let ioResult = avio_open(&outFmt.pointee.pb, options.outputURL.path, AVIO_FLAG_WRITE)
            guard ioResult >= 0 else { throw FFmpegError.from(ioResult) }
        }
        var headerResult = avformat_write_header(outFmt, &headerOptions)
        guard headerResult >= 0 else { throw FFmpegError.from(headerResult) }

        // 定位起始点
        if options.startTime > 0 {
            let target = Int64(options.startTime * Double(AV_TIME_BASE))
            let seekResult = av_seek_frame(inFmt, -1, target, AVSEEK_FLAG_BACKWARD)
            if seekResult < 0 {
                log("seek 失败: \(FFmpegError.from(seekResult).localizedDescription)")
            }
        }

        let packet = av_packet_alloc()!
        let frame = av_frame_alloc()!
        let outFrame = av_frame_alloc()!
        defer {
            var pkt: UnsafeMutablePointer<AVPacket>? = packet
            var frm: UnsafeMutablePointer<AVFrame>? = frame
            var oFrm: UnsafeMutablePointer<AVFrame>? = outFrame
            av_packet_free(&pkt)
            av_frame_free(&frm)
            av_frame_free(&oFrm)
            if outFmt.pointee.pb != nil { avio_closep(&outFmt.pointee.pb) }
        }

        let durationUs = options.duration.map { Int64($0 * Double(AV_TIME_BASE)) }
        var processedUs: Int64 = 0
        let totalUs = durationUs ?? (inFmt.pointee.duration > 0 ? inFmt.pointee.duration : 0)

        func pumpDecoder(_ pipeline: Pipeline) throws {
            let dec = pipeline.decoder
            let enc = pipeline.encoder
            let graph = pipeline.graph
            let src = pipeline.src
            let sink = pipeline.sink

            while avcodec_receive_frame(dec, frame) == 0 {
                let inTb = pipeline.inputStream.pointee.time_base
                let rawPts = frame.pointee.best_effort_timestamp
                let pts = rawPts - pipeline.startPts
                let ptsUs = av_rescale_q(pts, inTb, avTimeBaseQ)
                // seek 到关键帧后，先解码再丢弃起始时间之前的帧，避免参考链断裂
                if ptsUs < 0 {
                    av_frame_unref(frame)
                    continue
                }
                if durationUs != nil && ptsUs >= durationUs! {
                    av_frame_unref(frame)
                    continue
                }
                if let enc {
                    let encTb = enc.pointee.time_base
                    if let src {
                        let srcLink = src.pointee.outputs[0]!.pointee
                        frame.pointee.pts = av_rescale_q(pts, inTb, srcLink.time_base)
                    } else {
                        frame.pointee.pts = av_rescale_q(pts, inTb, encTb)
                    }
                    frame.pointee.pkt_dts = frame.pointee.pts
                    let sendToFilter = src != nil
                        ? av_buffersrc_add_frame_flags(src, frame, Int32(AV_BUFFERSRC_FLAG_KEEP_REF))
                        : avcodec_send_frame(enc, frame)
                    if sendToFilter < 0 {
                        log("送入滤镜/编码器失败: \(sendToFilter)")
                    }
                    if let graph, let sink {
                        try drainFilter(graph: graph, sink: sink, pipeline: pipeline,
                                        outFrame: outFrame, packet: packet, outFmt: outFmt, log: log)
                    } else {
                        try drainEncoder(enc, pipeline: pipeline, packet: packet, outFmt: outFmt, log: log)
                    }
                } else if let outStream = pipeline.outputStream {
                    // 流拷贝：直接把 AVPacket 时间戳重标定后写入目标容器
                    // 此处不由 pumpDecoder 处理，见下方 av_read_frame 分支
                    _ = outStream
                }
                av_frame_unref(frame)
                if token.isCancelled { throw FFmpegError.invalidInput("已取消") }
            }
        }

        while av_read_frame(inFmt, packet) >= 0 {
            if token.isCancelled {
                av_packet_unref(packet)
                throw FFmpegError.invalidInput("已取消")
            }
            guard let binding = bindings.first(where: { $0.inputIndex == packet.pointee.stream_index }) else {
                av_packet_unref(packet)
                continue
            }
            let pipeline = binding.pipeline
            let inTb = pipeline.inputStream.pointee.time_base
            let pktPts = packet.pointee.pts >= 0 ? packet.pointee.pts : packet.pointee.dts
            // 重编码必须从 seek 落点的关键帧开始解码；流拷贝才按包跳过起始段
            if pipeline.encoder == nil && options.startTime > 0 && pktPts < pipeline.startPts {
                av_packet_unref(packet)
                continue
            }
            if let durationUs, pktPts >= 0 {
                let ptsUs = av_rescale_q(pktPts - pipeline.startPts, inTb, avTimeBaseQ)
                if ptsUs >= durationUs {
                    av_packet_unref(packet)
                    continue
                }
                processedUs = max(processedUs, ptsUs)
                options.onProgress?(min(1.0, Double(processedUs) / Double(max(1, totalUs))))
            }

            if pipeline.encoder != nil {
                let sendResult = avcodec_send_packet(pipeline.decoder, packet)
                if sendResult < 0 && sendResult != avError(EAGAIN) {
                    log("发送包到解码器失败: \(sendResult)")
                }
                try pumpDecoder(pipeline)
            } else if let outStream = pipeline.outputStream {
                av_packet_rescale_ts(packet, inTb, outStream.pointee.time_base)
                packet.pointee.stream_index = Int32(pipeline.outputIndex)
                let writeResult = av_interleaved_write_frame(outFmt, packet)
                if writeResult < 0 { log("写入包失败: \(writeResult)") }
                pipeline.frameCount += 1
            }
            av_packet_unref(packet)
        }

        // 冲刷解码器 / 滤镜 / 编码器
        for pipeline in pipelines {
            guard let enc = pipeline.encoder else { continue }
            avcodec_send_packet(pipeline.decoder, nil)
            try pumpDecoder(pipeline)
            if let src = pipeline.src, let graph = pipeline.graph, let sink = pipeline.sink {
                _ = av_buffersrc_add_frame_flags(src, nil, 0)
                try drainFilter(graph: graph, sink: sink, pipeline: pipeline,
                                outFrame: outFrame, packet: packet, outFmt: outFmt, log: log)
            }
            avcodec_send_frame(enc, nil)
            try drainEncoder(enc, pipeline: pipeline, packet: packet, outFmt: outFmt, log: log)
            pipeline.finished = true
        }

        headerResult = av_write_trailer(outFmt)
        guard headerResult >= 0 else { throw FFmpegError.from(headerResult) }

        options.onProgress?(1.0)
        log("完成：\(pipelines.map { "\($0.mediaType == AVMEDIA_TYPE_VIDEO ? "视频" : "音频") \($0.frameCount) 帧/包" }.joined(separator: "，"))")

        let videoFrames = pipelines.first { $0.mediaType == AVMEDIA_TYPE_VIDEO }?.frameCount ?? 0
        let audioFrames = pipelines.first { $0.mediaType == AVMEDIA_TYPE_AUDIO }?.frameCount ?? 0
        return TranscodeResult(
            outputURL: options.outputURL,
            duration: Double(processedUs) / Double(AV_TIME_BASE),
            videoFrames: videoFrames,
            audioFrames: audioFrames,
            elapsed: Date().timeIntervalSince(startedAt),
            logs: logBuffer
        )
    }

    // MARK: - 管线构建

    private static func makePipeline(
        mediaType: AVMediaType,
        inputIndex: Int,
        inputStream: UnsafeMutablePointer<AVStream>,
        inFmt: UnsafeMutablePointer<AVFormatContext>,
        outFmt: UnsafeMutablePointer<AVFormatContext>,
        options: TranscodeOptions,
        log: (String) -> Void
    ) throws -> Pipeline {
        let isVideo = mediaType == AVMEDIA_TYPE_VIDEO
        let codecName = isVideo ? options.videoCodec : options.audioCodec
        let filterDesc = isVideo ? options.videoFilter : options.audioFilter
        let codecPar = inputStream.pointee.codecpar.pointee

        // 解码器：按输入流 codec_id 自动查找
        guard let decCodec = avcodec_find_decoder(codecPar.codec_id) else {
            throw FFmpegError.unsupportedStream("找不到解码器：\(codecPar.codec_id.rawValue)")
        }
        let dec = avcodec_alloc_context3(decCodec)!
        var decErr = avcodec_parameters_to_context(dec, inputStream.pointee.codecpar)
        guard decErr >= 0 else { throw FFmpegError.from(decErr) }
        decErr = avcodec_open2(dec, decCodec, nil)
        guard decErr >= 0 else { throw FFmpegError.from(decErr) }
        log("解码器：\(String(cString: avcodec_get_name(codecPar.codec_id)))")

        // 流拷贝模式：不建滤镜、不建编码器
        if codecName == nil {
            guard let outStream = avformat_new_stream(outFmt, nil) else {
                throw FFmpegError.invalidInput("无法创建输出流")
            }
            let copyErr = avcodec_parameters_copy(outStream.pointee.codecpar, inputStream.pointee.codecpar)
            guard copyErr >= 0 else { throw FFmpegError.from(copyErr) }
            outStream.pointee.codecpar.pointee.codec_tag = 0
            outStream.pointee.time_base = inputStream.pointee.time_base
            let startPts = options.startTime > 0
                ? Int64(options.startTime / max(0.0001, av_q2d(inputStream.pointee.time_base)))
                : 0
            log("\(isVideo ? "视频" : "音频")：stream copy（不重编码）")
            return Pipeline(
                mediaType: mediaType, inputIndex: inputIndex, inputStream: inputStream,
                decoder: dec, encoder: nil, graph: nil, src: nil, sink: nil,
                outputIndex: Int(outStream.pointee.index), outputStream: outStream,
                startPts: startPts, maxFrames: options.maxFrames
            )
        }

        // 编码器
        guard let encCodec = avcodec_find_encoder_by_name(codecName!) else {
            throw FFmpegError.unsupportedStream("当前精简构建不包含编码器：\(codecName!)")
        }
        let enc = avcodec_alloc_context3(encCodec)!
        var pixFmtName = "yuv420p"
        var sampleFmtName = "fltp"
        switch codecName! {
        case "png": pixFmtName = "rgb24"
        case "mjpeg": pixFmtName = "yuvj420p"
        case "gif": pixFmtName = "pal8"
        case "pcm_s16le": sampleFmtName = "s16"
        default: break
        }
        // FFmpeg 9 移除了 AVCodec.sample_fmts，按编码器选择采样格式
        if !isVideo {
            switch codecName! {
            case "aac": sampleFmtName = "fltp"
            case "pcm_s16le": sampleFmtName = "s16"
            default: break
            }
        }

        let graph = avfilter_graph_alloc()!
        var src: UnsafeMutablePointer<AVFilterContext>?
        var sink: UnsafeMutablePointer<AVFilterContext>?
        let srcName = isVideo ? "buffer" : "abuffer"
        let sinkName = isVideo ? "buffersink" : "abuffersink"

        let srcFilter = avfilter_get_by_name(srcName)!
        let sinkFilter = avfilter_get_by_name(sinkName)!
        let inTb = inputStream.pointee.time_base

        var srcArgs = ""
        if isVideo {
            let yuv420p = av_get_pix_fmt("yuv420p")
            let rawFormat = codecPar.format >= 0 ? codecPar.format : yuv420p.rawValue
            let pixFormat = AVPixelFormat(rawValue: rawFormat)
            let pixName = av_get_pix_fmt_name(pixFormat).map { String(cString: $0) } ?? "yuv420p"
            srcArgs = "video_size=\(codecPar.width)x\(codecPar.height):pix_fmt=\(pixName):time_base=\(inTb.num)/\(inTb.den):pixel_aspect=\(codecPar.sample_aspect_ratio.num)/\(codecPar.sample_aspect_ratio.den)"
        } else {
            let fltp = av_get_sample_fmt("fltp")
            let rawFormat = codecPar.format >= 0 ? codecPar.format : fltp.rawValue
            let fmt = AVSampleFormat(rawValue: rawFormat)
            let fmtName = av_get_sample_fmt_name(fmt).map { String(cString: $0) } ?? "fltp"
            let channelCount = Int(codecPar.ch_layout.nb_channels)
            let layout = channelCount == 2 ? "stereo" : (channelCount == 1 ? "mono" : "\(channelCount)c")
            srcArgs = "sample_rate=\(codecPar.sample_rate):sample_fmt=\(fmtName):channel_layout=\(layout):time_base=\(inTb.num)/\(inTb.den)"
        }

        var createErr = avfilter_graph_create_filter(&src, srcFilter, "in", srcArgs, nil, graph)
        guard createErr >= 0 else { throw FFmpegError.from(createErr) }
        createErr = avfilter_graph_create_filter(&sink, sinkFilter, "out", nil, nil, graph)
        guard createErr >= 0 else { throw FFmpegError.from(createErr) }

        // 限定 buffersink 输出格式，保证与编码器匹配
        if isVideo {
            var fmt = av_get_pix_fmt(pixFmtName).rawValue
            _ = withUnsafeBytes(of: &fmt) { raw in
                av_opt_set_bin(sink, "pix_fmts", raw.bindMemory(to: UInt8.self).baseAddress, Int32(raw.count), 0)
            }
        } else {
            var fmt = av_get_sample_fmt(sampleFmtName).rawValue
            _ = withUnsafeBytes(of: &fmt) { raw in
                av_opt_set_bin(sink, "sample_fmts", raw.bindMemory(to: UInt8.self).baseAddress, Int32(raw.count), 0)
            }
        }

        // 注意 FFmpeg 官方约定：outputs 命名 "in" 指向 buffer source，inputs 命名 "out" 指向 buffersink
        let outputs = avfilter_inout_alloc()!
        outputs.pointee.name = av_strdup("in")
        outputs.pointee.filter_ctx = src
        outputs.pointee.pad_idx = 0
        outputs.pointee.next = nil
        let inputs = avfilter_inout_alloc()!
        inputs.pointee.name = av_strdup("out")
        inputs.pointee.filter_ctx = sink
        inputs.pointee.pad_idx = 0
        inputs.pointee.next = nil
        var inputsPtr: UnsafeMutablePointer<AVFilterInOut>? = inputs
        var outputsPtr: UnsafeMutablePointer<AVFilterInOut>? = outputs
        defer {
            // parse_ptr 会消费并改写这两个链表指针，按 FFmpeg 官方约定释放剩余节点
            avfilter_inout_free(&inputsPtr)
            avfilter_inout_free(&outputsPtr)
        }

        let baseDesc = filterDesc ?? (isVideo ? "null" : "anull")
        // 显式统一像素格式，保证 buffersink 输出与编码器要求一致（如 MJPEG 需 yuvj420p）
        // AAC 要求固定 1024 样本/帧，变速等滤镜会改变帧大小，用 asetnsamples 规范
        let desc: String
        if isVideo {
            desc = "\(baseDesc),format=\(pixFmtName)"
        } else {
            desc = baseDesc
        }
        let parseErr = avfilter_graph_parse_ptr(graph, desc, &inputsPtr, &outputsPtr, nil)
        guard parseErr >= 0 else { throw FFmpegError.from(parseErr) }
        let configErr = avfilter_graph_config(graph, nil)
        guard configErr >= 0 else { throw FFmpegError.from(configErr) }

        // 从 sink 输入 link 取得滤镜输出参数
        let link = sink!.pointee.inputs[0]!.pointee

        guard let outStream = avformat_new_stream(outFmt, nil) else {
            throw FFmpegError.invalidInput("无法创建输出流")
        }

        if isVideo {
            enc.pointee.width = link.w
            enc.pointee.height = link.h
            enc.pointee.pix_fmt = av_get_pix_fmt(pixFmtName)
            let inputFps = av_q2d(inputStream.pointee.r_frame_rate)
            let fpsValue = inputFps > 0 ? inputFps : 30
            let den = Int32(clamping: max(1, Int(round(1_000_000.0 / max(1.0, min(1_000_000.0, fpsValue))))))
            enc.pointee.time_base = AVRational(num: 1, den: den)
            enc.pointee.framerate = AVRational(num: den, den: 1)
            enc.pointee.gop_size = 30
            enc.pointee.max_b_frames = 0
            enc.pointee.bit_rate = options.videoBitRate
        } else {
            enc.pointee.sample_rate = link.sample_rate > 0 ? link.sample_rate : codecPar.sample_rate
            enc.pointee.ch_layout = link.ch_layout
            enc.pointee.sample_fmt = av_get_sample_fmt(sampleFmtName)
            enc.pointee.bit_rate = options.audioBitRate
            enc.pointee.time_base = AVRational(num: 1, den: enc.pointee.sample_rate)
        }

        var encErr = avcodec_open2(enc, encCodec, nil)
        guard encErr >= 0 else { throw FFmpegError.from(encErr) }
        encErr = avcodec_parameters_from_context(outStream.pointee.codecpar, enc)
        guard encErr >= 0 else { throw FFmpegError.from(encErr) }
        outStream.pointee.time_base = enc.pointee.time_base
        log("\(isVideo ? "视频" : "音频")：\(codecName!) · 滤镜 [\(desc)]")

        let startPts = options.startTime > 0
            ? Int64(options.startTime / max(0.0001, av_q2d(inTb)))
            : 0
        return Pipeline(
            mediaType: mediaType, inputIndex: inputIndex, inputStream: inputStream,
            decoder: dec, encoder: enc, graph: graph, src: src, sink: sink,
            outputIndex: Int(outStream.pointee.index), outputStream: outStream,
            startPts: startPts, maxFrames: options.maxFrames
        )
    }

    // MARK: - 帧/包流转

    private static func drainFilter(
        graph: UnsafeMutablePointer<AVFilterGraph>,
        sink: UnsafeMutablePointer<AVFilterContext>,
        pipeline: Pipeline,
        outFrame: UnsafeMutablePointer<AVFrame>,
        packet: UnsafeMutablePointer<AVPacket>,
        outFmt: UnsafeMutablePointer<AVFormatContext>,
        log: (String) -> Void
    ) throws {
        guard let enc = pipeline.encoder else { return }
        let srcTb = sink.pointee.inputs[0]!.pointee.time_base
        let encTb = enc.pointee.time_base
        while av_buffersink_get_frame(sink, outFrame) == 0 {
            let frameIsAudio = pipeline.mediaType == AVMEDIA_TYPE_AUDIO
            let hasData = outFrame.pointee.data.0 != nil
            let requiredSamples = enc.pointee.codec_id == AV_CODEC_ID_AAC ? 1024 : 0
            let samplesOK = !frameIsAudio || requiredSamples == 0
                || outFrame.pointee.nb_samples == requiredSamples
            let valid = frameIsAudio ? (outFrame.pointee.nb_samples > 0 && hasData && samplesOK)
                                     : (outFrame.pointee.width > 0 && outFrame.pointee.height > 0 && hasData)
            if valid {
                outFrame.pointee.pts = av_rescale_q(outFrame.pointee.pts, srcTb, encTb)
                outFrame.pointee.pkt_dts = outFrame.pointee.pts
                let r = avcodec_send_frame(enc, outFrame)
                if r < 0 && r != avError(EAGAIN) { log("送入编码器失败: \(r)") }
                try drainEncoder(enc, pipeline: pipeline, packet: packet, outFmt: outFmt, log: log)
            }
            av_frame_unref(outFrame)
        }
    }

    private static func drainEncoder(
        _ enc: UnsafeMutablePointer<AVCodecContext>,
        pipeline: Pipeline,
        packet: UnsafeMutablePointer<AVPacket>,
        outFmt: UnsafeMutablePointer<AVFormatContext>,
        log: (String) -> Void
    ) throws {
        guard let outStream = pipeline.outputStream else { return }
        while avcodec_receive_packet(enc, packet) == 0 {
            if let maxFrames = pipeline.maxFrames, pipeline.frameCount >= maxFrames {
                av_packet_unref(packet)
                continue
            }
            av_packet_rescale_ts(packet, enc.pointee.time_base, outStream.pointee.time_base)
            packet.pointee.stream_index = Int32(pipeline.outputIndex)
            let r = av_interleaved_write_frame(outFmt, packet)
            if r < 0 { log("写入编码包失败: \(r)") }
            pipeline.frameCount += 1
            av_packet_unref(packet)
        }
    }
}
