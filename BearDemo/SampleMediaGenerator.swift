import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation

/// 生成一段 3 秒、640×360、20fps、带 440Hz 正弦音轨的测试 MP4，
/// 便于直接体验所有 FFmpeg 示例，无需手动准备素材。
public enum SampleMediaGenerator {

    /// 仅用于跨队列传递非 Sendable 的 AVFoundation 对象，由调用方保证访问串行。
    private final class SendableBox<T>: @unchecked Sendable {
        let value: T
        init(_ value: T) { self.value = value }
    }

    public static func generateSampleVideo(to url: URL, duration: Double = 3.0) async throws -> URL {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: url)

        let width = 640
        let height = 360
        let fps: Int32 = 20
        let sampleRate: Int32 = 48000
        let totalFrames = Int(duration * Double(fps))
        let samplesPerFrame = Int(sampleRate / fps)

        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mp4) else {
            throw NSError(domain: "SampleMediaGenerator", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法创建 AVAssetWriter"])
        }

        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 800_000]
        ])
        videoInput.expectsMediaDataInRealTime = false

        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height
            ]
        )

        let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 128_000
        ])
        audioInput.expectsMediaDataInRealTime = false

        guard writer.canAdd(videoInput), writer.canAdd(audioInput) else {
            throw NSError(domain: "SampleMediaGenerator", code: 2, userInfo: [NSLocalizedDescriptionKey: "无法添加音视频输入"])
        }
        writer.add(videoInput)
        writer.add(audioInput)
        guard writer.startWriting() else {
            throw writer.error ?? NSError(domain: "SampleMediaGenerator", code: 3)
        }
        writer.startSession(atSourceTime: .zero)

        var audioDesc: CMAudioFormatDescription?
        var asbd = AudioStreamBasicDescription(
            mSampleRate: Float64(sampleRate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        CMAudioFormatDescriptionCreate(
            allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil,
            magicCookieSize: 0, magicCookie: nil, extensions: nil,
            formatDescriptionOut: &audioDesc
        )

        // 由 AVAssetWriter 通过 requestMediaDataWhenReady 驱动写入，避免忙等丢帧或未就绪抛异常
        let videoQueue = DispatchQueue(label: "SampleMediaGenerator.video")
        let audioQueue = DispatchQueue(label: "SampleMediaGenerator.audio")
        let group = DispatchGroup()
        let audioFormat = audioDesc

        final class WriteState: @unchecked Sendable {
            var videoIndex = 0
            var audioIndex = 0
            var videoFinished = false
            var audioFinished = false
            let lock = NSLock()
        }
        let state = WriteState()
        // AVFoundation 对象非 Sendable，但这里各自只在单个串行队列回调中访问，用盒子显式声明
        let videoBox = SendableBox(videoInput)
        let audioBox = SendableBox(audioInput)
        let adaptorBox = SendableBox(adaptor)

        group.enter()
        videoInput.requestMediaDataWhenReady(on: videoQueue) {
            while videoBox.value.isReadyForMoreMediaData {
                state.lock.lock()
                let index = state.videoIndex
                state.lock.unlock()
                guard index < totalFrames else { break }
                let time = CMTime(value: CMTimeValue(index), timescale: fps)
                if let pixelBuffer = makePixelBuffer(width: width, height: height, index: index, pool: adaptorBox.value.pixelBufferPool) {
                    adaptorBox.value.append(pixelBuffer, withPresentationTime: time)
                }
                state.lock.lock()
                state.videoIndex = index + 1
                state.lock.unlock()
            }
            state.lock.lock()
            let done = state.videoIndex >= totalFrames && !state.videoFinished
            if done { state.videoFinished = true }
            state.lock.unlock()
            if done {
                videoBox.value.markAsFinished()
                group.leave()
            }
        }

        group.enter()
        audioInput.requestMediaDataWhenReady(on: audioQueue) {
            while audioBox.value.isReadyForMoreMediaData {
                state.lock.lock()
                let index = state.audioIndex
                state.lock.unlock()
                guard index < totalFrames else { break }
                let time = CMTime(value: CMTimeValue(index), timescale: fps)
                if let desc = audioFormat, let sb = makeAudioSampleBuffer(
                    formatDescription: desc,
                    sampleRate: sampleRate,
                    frames: samplesPerFrame,
                    startTime: time,
                    duration: CMTime(value: 1, timescale: fps)
                ) {
                    audioBox.value.append(sb)
                }
                state.lock.lock()
                state.audioIndex = index + 1
                state.lock.unlock()
            }
            state.lock.lock()
            let done = state.audioIndex >= totalFrames && !state.audioFinished
            if done { state.audioFinished = true }
            state.lock.unlock()
            if done {
                audioBox.value.markAsFinished()
                group.leave()
            }
        }

        await withCheckedContinuation { continuation in
            group.notify(queue: .global()) { continuation.resume() }
        }
        await withCheckedContinuation { continuation in
            writer.finishWriting { continuation.resume() }
        }
        guard writer.status == .completed else {
            throw writer.error ?? NSError(domain: "SampleMediaGenerator", code: 4, userInfo: [NSLocalizedDescriptionKey: "素材生成失败"])
        }
        return url
    }

    private static func makePixelBuffer(
        width: Int, height: Int, index: Int, pool: CVPixelBufferPool?
    ) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        if let pool {
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        } else {
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &buffer)
        }
        guard let pixelBuffer = buffer else { return nil }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)

        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let context = CGContext(
            data: base, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: bitmapInfo
        ) else { return nil }

        // 背景
        context.setFillColor(CGColor(red: 0.08, green: 0.10, blue: 0.18, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))

        // 随帧移动的彩色方块，便于观察旋转/裁剪/缩放/倍速效果
        // 进度条按 0...1 走满：首帧 0，第 60 帧到达 1.0
        let progress = Double(min(index % 60, 59)) / 59.0
        let squareSize: CGFloat = 120
        let x = CGFloat(progress) * CGFloat(width - Int(squareSize))
        context.setFillColor(CGColor(red: 0.95, green: 0.35, blue: 0.25, alpha: 1))
        context.fill(CGRect(x: x, y: 120, width: squareSize, height: squareSize))

        context.setFillColor(CGColor(red: 0.20, green: 0.75, blue: 0.85, alpha: 1))
        context.fill(CGRect(x: CGFloat(width) - x - 80, y: 40, width: 80, height: 80))

        // 底部进度条
        context.setFillColor(CGColor(red: 0.25, green: 0.28, blue: 0.36, alpha: 1))
        context.fill(CGRect(x: 40, y: 30, width: CGFloat(width - 80), height: 12))
        context.setFillColor(CGColor(red: 0.98, green: 0.80, blue: 0.25, alpha: 1))
        context.fill(CGRect(x: 40, y: 30, width: CGFloat(width - 80) * CGFloat(progress), height: 12))
        return pixelBuffer
    }

    private static func makeAudioSampleBuffer(
        formatDescription: CMAudioFormatDescription,
        sampleRate: Int32,
        frames: Int,
        startTime: CMTime,
        duration: CMTime
    ) -> CMSampleBuffer? {
        let channels = 2
        let bytesPerFrame = MemoryLayout<Float>.size * channels
        let dataSize = frames * bytesPerFrame
        var blockBuffer: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: dataSize,
            blockAllocator: nil, customBlockSource: nil,
            offsetToData: 0, dataLength: dataSize, flags: 0,
            blockBufferOut: &blockBuffer
        ) == noErr, let block = blockBuffer else { return nil }

        var samples = [Float](repeating: 0, count: frames * channels)
        for i in 0..<frames {
            let t = Double(i) / Double(sampleRate)
            let value = 0.25 * Float(sin(2 * .pi * 440.0 * t))
            samples[i * channels] = value
            samples[i * channels + 1] = value
        }
        guard CMBlockBufferReplaceDataBytes(
            with: &samples, blockBuffer: block, offsetIntoDestination: 0, dataLength: dataSize
        ) == noErr else { return nil }

        var timing = CMSampleTimingInfo(
            duration: duration,
            presentationTimeStamp: startTime,
            decodeTimeStamp: .invalid
        )
        var sampleSize = bytesPerFrame
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreate(
            allocator: nil, dataBuffer: block,
            dataReady: true, makeDataReadyCallback: nil, refcon: nil,
            formatDescription: formatDescription,
            sampleCount: frames, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        ) == noErr else { return nil }
        return sampleBuffer
    }
}
