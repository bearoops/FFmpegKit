import AVFoundation
import CoreMedia
import Foundation
import ImageIO
import UniformTypeIdentifiers
import VideoToolbox
import AudioToolbox

/// 系统库示例定义：每个示例对应一个 FFmpeg 示例，用于同任务对比。
public struct SystemExample: Identifiable, Sendable {
    public let id: String
    public let title: String
    public let summary: String
    public let systemAPI: String
    public let ffmpegCommand: String
    public let pairedFFmpegID: String?
    public let outputName: String
}

public enum SystemExamples {
    public static let all: [SystemExample] = [
        SystemExample(
            id: "probe",
            title: "读取媒体信息",
            summary: "AVAsset 异步加载 duration / tracks，从 track 的 formatDescriptions 读编码参数。",
            systemAPI: "AVAsset.load(.tracks) · AVAssetTrack.formatDescriptions",
            ffmpegCommand: "ffprobe -show_format -show_streams input.mp4",
            pairedFFmpegID: "probe",
            outputName: ""
        ),
        SystemExample(
            id: "transcode",
            title: "转码压缩（H.264）",
            summary: "AVAssetExportSession 用系统预设压缩导出，硬件编码由系统自动选择。",
            systemAPI: "AVAssetExportSession(presetName: AVAssetExportPresetMediumQuality)",
            ffmpegCommand: "ffmpeg -i input.mp4 -c:v h264_videotoolbox -b:v 1.5M -c:a aac out.mp4",
            pairedFFmpegID: "transcode",
            outputName: "system_transcoded.mp4"
        ),
        SystemExample(
            id: "trim",
            title: "精确裁剪 1s–3s",
            summary: "AVAssetExportSession 指定 timeRange，系统负责关键帧对齐与重编码。",
            systemAPI: "AVAssetExportSession.timeRange = CMTimeRange(...)",
            ffmpegCommand: "ffmpeg -ss 1 -i input.mp4 -t 2 -c:v h264_videotoolbox -c:a aac trim.mp4",
            pairedFFmpegID: "trim-exact",
            outputName: "system_trim.mp4"
        ),
        SystemExample(
            id: "cover",
            title: "抽取首帧封面",
            summary: "AVAssetImageGenerator 取指定时间点图像，appliesPreferredTrackTransform 自动处理旋转。",
            systemAPI: "AVAssetImageGenerator.copyCGImage(at:actualTime:) + ImageIO",
            ffmpegCommand: "ffmpeg -ss 00:00:10 -i input.mp4 -frames:v 1 cover.jpg",
            pairedFFmpegID: "cover",
            outputName: "system_cover.jpg"
        ),
        SystemExample(
            id: "extractAudio",
            title: "提取音频（M4A）",
            summary: "AVMutableComposition 只保留音轨，Passthrough 导出；无重编码。",
            systemAPI: "AVMutableComposition + AVAssetExportPresetPassthrough",
            ffmpegCommand: "ffmpeg -i input.mp4 -vn -c:a copy audio.m4a",
            pairedFFmpegID: "extract-audio",
            outputName: "system_audio.m4a"
        ),
        SystemExample(
            id: "mute",
            title: "移除音轨",
            summary: "AVMutableComposition 只保留视频轨，Passthrough 导出，无画质损失。",
            systemAPI: "AVMutableComposition + AVAssetExportPresetPassthrough",
            ffmpegCommand: "ffmpeg -i input.mp4 -an -c:v copy silent.mp4",
            pairedFFmpegID: "mute",
            outputName: "system_silent.mp4"
        )
    ]
}

public struct SystemRunResult: Sendable {
    public let outputURL: URL?
    public let elapsed: TimeInterval
    public let size: Int64
    public let detail: String
    public let probeText: String?
}

public enum AVFoundationRunner {
    public static func run(_ example: SystemExample, input: URL, outputDir: URL) async throws -> SystemRunResult {
        let started = Date()
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        let asset = AVURLAsset(url: input)

        switch example.id {
        case "probe":
            let text = try await probeText(asset)
            return SystemRunResult(outputURL: nil, elapsed: Date().timeIntervalSince(started),
                                   size: input.fileSize ?? 0, detail: "AVAsset 探测完成", probeText: text)

        case "transcode", "trim":
            let output = outputDir.appendingPathComponent(example.outputName)
            try? FileManager.default.removeItem(at: output)
            guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetMediumQuality) else {
                throw NSError(domain: "AVFoundationRunner", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法创建 AVAssetExportSession"])
            }
            if example.id == "trim" {
                session.timeRange = CMTimeRange(
                    start: CMTime(seconds: 1, preferredTimescale: 600),
                    duration: CMTime(seconds: 2, preferredTimescale: 600)
                )
            }
            return try await export(session, to: output, started: started, detail: "AVAssetExportSession 导出完成")

        case "extractAudio", "mute":
            let output = outputDir.appendingPathComponent(example.outputName)
            try? FileManager.default.removeItem(at: output)
            let composition = try await buildComposition(asset: asset, keepVideo: example.id == "mute")
            guard let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
                throw NSError(domain: "AVFoundationRunner", code: 2, userInfo: [NSLocalizedDescriptionKey: "无法创建 AVAssetExportSession"])
            }
            return try await export(session, to: output, started: started, detail: "AVMutableComposition + Passthrough 导出完成")

        case "cover":
            let output = outputDir.appendingPathComponent(example.outputName)
            try? FileManager.default.removeItem(at: output)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            let (image, _) = try await generator.image(at: CMTime(seconds: 1, preferredTimescale: 600))
            guard let destination = CGImageDestinationCreateWithURL(
                output as CFURL, UTType.jpeg.identifier as CFString, 1, nil
            ) else {
                throw NSError(domain: "AVFoundationRunner", code: 3, userInfo: [NSLocalizedDescriptionKey: "无法创建 JPEG 目标"])
            }
            CGImageDestinationAddImage(destination, image, nil)
            guard CGImageDestinationFinalize(destination) else {
                throw NSError(domain: "AVFoundationRunner", code: 4, userInfo: [NSLocalizedDescriptionKey: "JPEG 写入失败"])
            }
            return SystemRunResult(outputURL: output, elapsed: Date().timeIntervalSince(started),
                                   size: output.fileSize ?? 0, detail: "AVAssetImageGenerator 首帧导出完成", probeText: nil)

        default:
            throw NSError(domain: "AVFoundationRunner", code: 99, userInfo: [NSLocalizedDescriptionKey: "未知示例"])
        }
    }

    private static func export(
        _ session: AVAssetExportSession,
        to output: URL,
        started: Date,
        detail: String
    ) async throws -> SystemRunResult {
        session.outputURL = output
        session.outputFileType = output.pathExtension.lowercased() == "m4a" ? .m4a : .mp4
        try await session.export(to: output, as: session.outputFileType!)
        return SystemRunResult(outputURL: output, elapsed: Date().timeIntervalSince(started),
                               size: output.fileSize ?? 0, detail: detail, probeText: nil)
    }

    private static func buildComposition(asset: AVAsset, keepVideo: Bool) async throws -> AVMutableComposition {
        let composition = AVMutableComposition()
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)

        if keepVideo {
            for track in videoTracks {
                guard let dest = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
                try dest.insertTimeRange(CMTimeRange(start: .zero, duration: try await asset.load(.duration)),
                                         of: track, at: .zero)
            }
        } else {
            for track in audioTracks {
                guard let dest = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
                try dest.insertTimeRange(CMTimeRange(start: .zero, duration: try await asset.load(.duration)),
                                         of: track, at: .zero)
            }
        }
        return composition
    }

    private static func probeText(_ asset: AVAsset) async throws -> String {
        let duration = CMTimeGetSeconds(try await asset.load(.duration))
        let tracks = try await asset.load(.tracks)
        var lines = [
            "时长: \(String(format: "%.2f", duration)) s",
            "轨道数: \(tracks.count)"
        ]
        for (index, track) in tracks.enumerated() {
            let media = track.mediaType == .video ? "视频" : (track.mediaType == .audio ? "音频" : "其他")
            var info = "[\(index)] \(media)"
            if track.mediaType == .video {
                let size = try await track.load(.naturalSize)
                let fps = try await track.load(.nominalFrameRate)
                info += " · \(Int(size.width))×\(Int(size.height)) · \(String(format: "%.2f", fps)) fps"
            } else if track.mediaType == .audio {
                if let desc = try await track.load(.formatDescriptions).first,
                   let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee {
                    info += " · \(Int(asbd.mSampleRate)) Hz · \(asbd.mChannelsPerFrame)ch"
                }
            }
            lines.append(info)
        }
        return lines.joined(separator: "\n")
    }
}

private extension URL {
    var fileSize: Int64? {
        guard let value = try? resourceValues(forKeys: [.fileSizeKey]).fileSize else { return nil }
        return Int64(value)
    }
}
