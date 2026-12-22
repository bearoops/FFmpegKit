import Foundation
#if SWIFT_PACKAGE
import CFFmpeg
#else
import FFmpeg
#endif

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
            let pipeline = try FFmpegPipeline.makePipeline(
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
            let pipeline = try FFmpegPipeline.makePipeline(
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
                        try FFmpegPipeline.drainFilter(graph: graph, sink: sink, pipeline: pipeline,
                                        outFrame: outFrame, packet: packet, outFmt: outFmt, log: log)
                    } else {
                        try FFmpegPipeline.drainEncoder(enc, pipeline: pipeline, packet: packet, outFmt: outFmt, log: log)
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
                try FFmpegPipeline.drainFilter(graph: graph, sink: sink, pipeline: pipeline,
                                outFrame: outFrame, packet: packet, outFmt: outFmt, log: log)
            }
            avcodec_send_frame(enc, nil)
            try FFmpegPipeline.drainEncoder(enc, pipeline: pipeline, packet: packet, outFmt: outFmt, log: log)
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
}
