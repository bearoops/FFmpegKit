import Foundation
#if SWIFT_PACKAGE
import CFFmpeg
#else
import FFmpeg
#endif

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
