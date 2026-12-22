import Foundation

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
