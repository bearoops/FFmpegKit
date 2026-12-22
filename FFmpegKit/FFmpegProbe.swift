import Foundation
#if SWIFT_PACKAGE
import CFFmpeg
#else
import FFmpeg
#endif

public struct FFmpegStreamInfo: Identifiable, Sendable {
    public let id: Int
    public let index: Int
    public let mediaType: String
    public let codecName: String
    public let width: Int?
    public let height: Int?
    public let frameRate: Double?
    public let sampleRate: Int?
    public let channels: Int?
    public let bitRate: Int64

    public var summary: String {
        switch mediaType {
        case "video":
            let size = width.map { w in height.map { h in "\(w)×\(h)" } ?? "?" } ?? "?"
            let fps = frameRate.map { String(format: "%.2f fps", $0) } ?? "?"
            return "\(codecName) · \(size) · \(fps)"
        case "audio":
            let sr = sampleRate.map { "\($0) Hz" } ?? "?"
            let ch = channels.map { "\($0)ch" } ?? "?"
            return "\(codecName) · \(sr) · \(ch)"
        default:
            return codecName
        }
    }
}

public struct FFmpegMediaInfo: Sendable {
    public let formatName: String
    public let duration: Double
    public let size: Int64
    public let bitRate: Int64
    public let streams: [FFmpegStreamInfo]

    public var durationText: String {
        let total = Int(max(0, duration))
        return String(format: "%02d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
    }
}

public enum FFmpegError: LocalizedError {
    case avError(code: Int32, message: String)
    case invalidInput(String)
    case unsupportedStream(String)

    public var errorDescription: String? {
        switch self {
        case .avError(let code, let message): return "FFmpeg 错误 \(code): \(message)"
        case .invalidInput(let message): return "输入无效: \(message)"
        case .unsupportedStream(let message): return "不支持的流: \(message)"
        }
    }

    public static func from(_ code: Int32) -> FFmpegError {
        var buffer = [CChar](repeating: 0, count: 256)
        av_strerror(code, &buffer, buffer.count)
        return .avError(code: code, message: String(cString: buffer))
    }
}

public enum FFmpegProbe {
    /// 等价于 `ffprobe -show_format -show_streams`
    public static func probe(_ url: URL) throws -> FFmpegMediaInfo {
        var formatContext: UnsafeMutablePointer<AVFormatContext>?
        let openResult = withUnsafeMutablePointer(to: &formatContext) { ptr in
            avformat_open_input(ptr, url.path, nil, nil)
        }
        guard openResult >= 0, let fmt = formatContext else {
            throw FFmpegError.from(openResult)
        }
        defer { avformat_close_input(&formatContext) }

        let infoResult = avformat_find_stream_info(fmt, nil)
        guard infoResult >= 0 else { throw FFmpegError.from(infoResult) }

        let streams = fmt.pointee.streams
        let count = Int(fmt.pointee.nb_streams)
        var result: [FFmpegStreamInfo] = []
        for index in 0..<count {
            guard let streamPtr = streams?[index] else { continue }
            let stream = streamPtr.pointee
            let codecPar = stream.codecpar.pointee
            let codecName = avcodec_get_name(codecPar.codec_id).map { String(cString: $0) } ?? "unknown"
            let type = String(cString: av_get_media_type_string(codecPar.codec_type))
            let bitRate = codecPar.bit_rate

            var width: Int?
            var height: Int?
            var frameRate: Double?
            var sampleRate: Int?
            var channels: Int?

            if codecPar.codec_type == AVMEDIA_TYPE_VIDEO {
                width = Int(codecPar.width)
                height = Int(codecPar.height)
                let fps = av_q2d(stream.r_frame_rate)
                frameRate = fps.isFinite && fps > 0 ? fps : nil
            } else if codecPar.codec_type == AVMEDIA_TYPE_AUDIO {
                sampleRate = Int(codecPar.sample_rate)
                channels = Int(codecPar.ch_layout.nb_channels)
            }

            result.append(FFmpegStreamInfo(
                id: index,
                index: index,
                mediaType: type,
                codecName: codecName,
                width: width,
                height: height,
                frameRate: frameRate,
                sampleRate: sampleRate,
                channels: channels,
                bitRate: bitRate
            ))
        }

        let formatName = fmt.pointee.iformat.map { String(cString: $0.pointee.name) } ?? "unknown"
        let duration = fmt.pointee.duration >= 0
            ? Double(fmt.pointee.duration) / Double(AV_TIME_BASE)
            : 0
        let size = url.fileSize ?? 0
        let bitRate = fmt.pointee.bit_rate

        return FFmpegMediaInfo(
            formatName: formatName,
            duration: duration,
            size: size,
            bitRate: bitRate,
            streams: result
        )
    }
}

private extension URL {
    var fileSize: Int64? {
        guard let values = try? resourceValues(forKeys: [.fileSizeKey]),
              let size = values.fileSize else { return nil }
        return Int64(size)
    }
}
