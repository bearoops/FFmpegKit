import Foundation
#if SWIFT_PACKAGE
import CFFmpeg
#else
import FFmpeg
#endif

/// AVIOInterruptCB 回调：将取消信号传递给 FFmpeg 阻塞 IO。
func interruptCallback(_ opaque: UnsafeMutableRawPointer?) -> Int32 {
    guard let opaque else { return 0 }
    let token = Unmanaged<FFmpegCancelToken>.fromOpaque(opaque).takeUnretainedValue()
    return token.isCancelled ? 1 : 0
}

let avTimeBaseQ = AVRational(num: 1, den: 1_000_000)
func avError(_ errno: Int32) -> Int32 { -errno }

/// 每条输入流对应的处理管线：解码器、可选编码器、可选滤镜图与输出流。
final class Pipeline {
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

/// 管线构建与帧/包流转。
enum FFmpegPipeline {

    // MARK: - 管线构建

    static func makePipeline(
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
                ? Int64(options.startTime / max(1e-9, av_q2d(inputStream.pointee.time_base)))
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

        // 视频参数取自滤镜输出 link；帧率按输入 r_frame_rate 换算为 time_base，gop=30、无 B 帧便于硬编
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
            // 音频参数取自滤镜输出 link，time_base = 1 / sample_rate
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
            ? Int64(options.startTime / max(1e-9, av_q2d(inTb)))
            : 0
        return Pipeline(
            mediaType: mediaType, inputIndex: inputIndex, inputStream: inputStream,
            decoder: dec, encoder: enc, graph: graph, src: src, sink: sink,
            outputIndex: Int(outStream.pointee.index), outputStream: outStream,
            startPts: startPts, maxFrames: options.maxFrames
        )
    }

    // MARK: - 帧/包流转

    /// 处理解码输出的一帧：时间戳过滤与重标定，送入滤镜或编码器并排空输出。
    static func processDecodedFrame(
        _ pipeline: Pipeline,
        frame: UnsafeMutablePointer<AVFrame>,
        outFrame: UnsafeMutablePointer<AVFrame>,
        packet: UnsafeMutablePointer<AVPacket>,
        outFmt: UnsafeMutablePointer<AVFormatContext>,
        durationUs: Int64?,
        token: FFmpegCancelToken,
        log: (String) -> Void
    ) throws {
        defer { av_frame_unref(frame) }
        let inTb = pipeline.inputStream.pointee.time_base
        var rawPts = frame.pointee.best_effort_timestamp
        // 音频 seek 落点只能到帧边界，可能晚于目标起点：
        // 整帧在起点前则丢弃；帧跨越起点则裁掉帧前部样本，保证音频从 startTime 精确开始。
        if pipeline.mediaType == AVMEDIA_TYPE_AUDIO, pipeline.startPts > 0 {
            let samples = Int64(frame.pointee.nb_samples)
            if rawPts + samples <= pipeline.startPts { return }
            if rawPts < pipeline.startPts {
                let drop = Int(pipeline.startPts - rawPts)
                dropLeadingAudioSamples(frame, drop: drop)
                rawPts += Int64(drop)
            }
        }
        let pts = rawPts - pipeline.startPts
        let ptsUs = av_rescale_q(pts, inTb, avTimeBaseQ)
        // seek 到关键帧后，先解码再丢弃起始时间之前的帧，避免参考链断裂
        if ptsUs < 0 { return }
        if let durationUs, ptsUs >= durationUs { return }
        guard let enc = pipeline.encoder else { return }

        if let src = pipeline.src {
            let srcLink = src.pointee.outputs[0]!.pointee
            frame.pointee.pts = av_rescale_q(pts, inTb, srcLink.time_base)
        } else {
            frame.pointee.pts = av_rescale_q(pts, inTb, enc.pointee.time_base)
        }
        frame.pointee.pkt_dts = frame.pointee.pts

        let sendToFilter = pipeline.src != nil
            ? av_buffersrc_add_frame_flags(pipeline.src, frame, Int32(AV_BUFFERSRC_FLAG_KEEP_REF))
            : avcodec_send_frame(enc, frame)
        if sendToFilter < 0 {
            log("送入滤镜/编码器失败: \(sendToFilter)")
        }
        if let graph = pipeline.graph, let sink = pipeline.sink {
            try drainFilter(graph: graph, sink: sink, pipeline: pipeline,
                            outFrame: outFrame, packet: packet, outFmt: outFmt, log: log)
        } else {
            try drainEncoder(enc, pipeline: pipeline, packet: packet, outFmt: outFmt, log: log)
        }
        if token.isCancelled { throw FFmpegError.invalidInput("已取消") }
    }

    /// 从音频帧头部丢弃 drop 个样本（planar / interleaved 均支持），并同步更新 pts 与 nb_samples。
    private static func dropLeadingAudioSamples(_ frame: UnsafeMutablePointer<AVFrame>, drop: Int) {
        let total = Int(frame.pointee.nb_samples)
        guard drop > 0, drop < total else { return }
        let fmt = AVSampleFormat(rawValue: frame.pointee.format)
        let bytesPerSample = Int(av_get_bytes_per_sample(fmt))
        let channels = Int(frame.pointee.ch_layout.nb_channels)
        let remain = total - drop
        withUnsafeMutablePointer(to: &frame.pointee.data) { dataPtr in
            let planes = UnsafeMutableRawPointer(dataPtr).assumingMemoryBound(to: UnsafeMutablePointer<UInt8>?.self)
            if av_sample_fmt_is_planar(fmt) != 0 {
                for ch in 0..<channels {
                    guard let plane = planes[ch] else { continue }
                    memmove(plane, plane.advanced(by: drop * bytesPerSample), remain * bytesPerSample)
                }
            } else if let plane = planes[0] {
                let stride = bytesPerSample * channels
                memmove(plane, plane.advanced(by: drop * stride), remain * stride)
            }
        }
        frame.pointee.nb_samples = Int32(remain)
        frame.pointee.pts += Int64(drop)
        if frame.pointee.pkt_dts != Int64.min { frame.pointee.pkt_dts += Int64(drop) }
    }

    static func drainFilter(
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
        // 遍历滤镜输出的「原始帧」：每次从 buffersink 取一帧，校验后送入编码器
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

    static func drainEncoder(
        _ enc: UnsafeMutablePointer<AVCodecContext>,
        pipeline: Pipeline,
        packet: UnsafeMutablePointer<AVPacket>,
        outFmt: UnsafeMutablePointer<AVFormatContext>,
        log: (String) -> Void
    ) throws {
        guard let outStream = pipeline.outputStream else { return }
        // 遍历编码器输出的「压缩包」：每次取一个 AVPacket，重标定时间戳后写入输出容器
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
