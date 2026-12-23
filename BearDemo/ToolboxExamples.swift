import AVFoundation
import AudioToolbox
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// VideoToolbox / AudioToolbox 底层框架示例定义。
public struct ToolboxExample: Identifiable, Sendable {
    public let id: String
    public let group: String
    public let title: String
    public let summary: String
    public let apis: String
    public let outputName: String
}

public enum ToolboxExamples {
    public static let all: [ToolboxExample] = [
        ToolboxExample(
            id: "vt-capability",
            group: "VideoToolbox",
            title: "查询硬编/硬解能力",
            summary: "用 VTIsHardwareDecodeSupported 与 VTCopySupportedPropertyDictionaryForEncoder 查询当前设备的 H.264/HEVC 硬件支持与编码参数范围。",
            apis: "VTIsHardwareDecodeSupported · VTCopySupportedPropertyDictionaryForEncoder",
            outputName: "vt_capability.txt"
        ),
        ToolboxExample(
            id: "vt-encode",
            group: "VideoToolbox",
            title: "H.264 硬件编码（VTCompressionSession）",
            summary: "AVAssetReader 读出 CVPixelBuffer，逐帧送入 VTCompressionSession 硬编为 H.264，回调里提取 SPS/PPS 并转换为 Annex-B 裸流写出。",
            apis: "VTCompressionSessionCreate · VTCompressionSessionEncodeFrame · CMVideoFormatDescriptionGetH264ParameterSetAtIndex",
            outputName: "vt_encoded.h264"
        ),
        ToolboxExample(
            id: "at-convert",
            group: "AudioToolbox",
            title: "PCM 格式与采样率转换（AudioConverter）",
            summary: "AVAssetReader 解码出 48kHz Float32 PCM，用 AudioConverter 转为 44.1kHz S16LE，再用 AudioFile 写成 WAV。",
            apis: "AudioConverterNew · AudioConverterFillComplexBuffer · AudioFileCreateWithURL",
            outputName: "at_converted.wav"
        ),
        ToolboxExample(
            id: "at-aac-encode",
            group: "AudioToolbox",
            title: "PCM 编码为 AAC（AudioConverter）",
            summary: "把素材音轨解码为 PCM 后，用 AudioConverter 编码为 128kbps AAC，并通过 AudioFile 写成 ADTS 裸流。",
            apis: "AudioConverterNew · AudioConverterFillComplexBuffer · kAudioFileAAC_ADTSType",
            outputName: "at_encoded.aac"
        )
    ]
}

public struct ToolboxRunResult: Sendable {
    public let outputURL: URL?
    public let elapsed: TimeInterval
    public let size: Int64
    public let detail: String
    public let reportText: String?
}

public enum ToolboxRunner {
    public static func run(
        _ example: ToolboxExample,
        input: URL,
        outputDir: URL
    ) async throws -> ToolboxRunResult {
        let started = Date()
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        let output = outputDir.appendingPathComponent(example.outputName)
        try? FileManager.default.removeItem(at: output)

        switch example.id {
        case "vt-capability":
            let report = try vtCapability()
            try report.write(to: output, atomically: true, encoding: .utf8)
            return result(output, started: started, detail: "VideoToolbox 能力查询完成", report: report)

        case "vt-encode":
            let detail = try await vtEncode(input: input, output: output)
            return result(output, started: started, detail: detail, report: nil)

        case "at-convert":
            var outASBD = pcmASBD(sampleRate: 44_100, channels: 2, float: false)
            let frames = try await convertAudio(input: input, output: output, outputASBD: &outASBD,
                                                fileType: kAudioFileWAVEType, packetDescs: false)
            return result(output, started: started,
                          detail: "AudioConverter 转换完成：\(frames) 帧 → 44.1kHz S16LE WAV", report: nil)

        case "at-aac-encode":
            var outASBD = aacASBD(sampleRate: 48_000, channels: 2, bitRate: 128_000)
            let frames = try await convertAudio(input: input, output: output, outputASBD: &outASBD,
                                                fileType: kAudioFileAAC_ADTSType, packetDescs: true)
            return result(output, started: started,
                          detail: "AudioConverter 编码完成：\(frames) 帧 → 128kbps AAC (ADTS)", report: nil)

        default:
            throw NSError(domain: "ToolboxRunner", code: 99,
                          userInfo: [NSLocalizedDescriptionKey: "未知示例 \(example.id)"])
        }
    }

    private static func result(
        _ url: URL, started: Date, detail: String, report: String?
    ) -> ToolboxRunResult {
        ToolboxRunResult(outputURL: url, elapsed: Date().timeIntervalSince(started),
                         size: url.fileSize ?? 0, detail: detail, reportText: report)
    }

    // MARK: - VideoToolbox 能力查询

    private static func vtCapability() throws -> String {
        var lines = ["VideoToolbox 能力查询", ""]
        let codecs: [(String, CMVideoCodecType)] = [
            ("H.264", kCMVideoCodecType_H264),
            ("HEVC", kCMVideoCodecType_HEVC),
            ("ProRes", kCMVideoCodecType_AppleProRes422)
        ]
        for (name, codec) in codecs {
            let supported = VTIsHardwareDecodeSupported(codec)
            lines.append("\(name) 硬件解码: \(supported ? "支持" : "不支持")")
        }
        lines.append("")
        var dict: CFDictionary?
        let status = VTCopySupportedPropertyDictionaryForEncoder(
            width: 1920, height: 1080, codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil, encoderIDOut: nil,
            supportedPropertiesOut: &dict
        )
        lines.append("H.264 1080p 编码属性查询: \(status == noErr ? "成功" : "失败(\(status))")")
        if let dict, let properties = dict as? [String: Any] {
            let keys = properties.keys.sorted()
            lines.append("支持属性数: \(keys.count)")
            for key in keys.prefix(20) {
                lines.append("  - \(key)")
            }
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - VideoToolbox H.264 硬件编码

    private static func vtEncode(input: URL, output: URL) async throws -> String {
        let asset = AVURLAsset(url: input)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw NSError(domain: "ToolboxRunner", code: 10, userInfo: [NSLocalizedDescriptionKey: "输入无视频轨"])
        }
        let size = try await track.load(.naturalSize)
        let width = Int32(size.width), height = Int32(size.height)
        let fps = max(1, Int(round(try await track.load(.nominalFrameRate))))

        let reader = try AVAssetReader(asset: asset)
        let readerOutput = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        reader.add(readerOutput)
        guard reader.startReading() else {
            throw reader.error ?? NSError(domain: "ToolboxRunner", code: 11)
        }

        FileManager.default.createFile(atPath: output.path, contents: Data())
        guard let handle = FileHandle(forWritingAtPath: output.path) else {
            throw NSError(domain: "ToolboxRunner", code: 12, userInfo: [NSLocalizedDescriptionKey: "无法打开输出文件"])
        }
        defer { try? handle.close() }

        final class EncodeContext: @unchecked Sendable {
            let handle: FileHandle
            let lock = NSLock()
            var frameCount = 0
            init(handle: FileHandle) { self.handle = handle }
        }
        let ctx = EncodeContext(handle: handle)
        let outputHandler: VTCompressionOutputHandler = { status, _, sampleBuffer in
            guard status == noErr, let sampleBuffer else { return }
            let startCode: [UInt8] = [0, 0, 0, 1]
            if let desc = CMSampleBufferGetFormatDescription(sampleBuffer) {
                var setCount = 0
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    desc, parameterSetIndex: 0, parameterSetPointerOut: nil,
                    parameterSetSizeOut: nil, parameterSetCountOut: &setCount,
                    nalUnitHeaderLengthOut: nil
                )
                for i in 0..<min(setCount, 2) {
                    var ptr: UnsafePointer<UInt8>?
                    var len = 0
                    CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                        desc, parameterSetIndex: i, parameterSetPointerOut: &ptr,
                        parameterSetSizeOut: &len, parameterSetCountOut: nil,
                        nalUnitHeaderLengthOut: nil
                    )
                    if let ptr, len > 0 {
                        ctx.handle.write(Data(startCode))
                        ctx.handle.write(Data(bytes: ptr, count: len))
                    }
                }
            }
            guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
            var totalLength = 0
            var dataPtr: UnsafeMutablePointer<CChar>?
            CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil,
                                        totalLengthOut: &totalLength, dataPointerOut: &dataPtr)
            guard let ptr = dataPtr else { return }
            var offset = 0
            while offset + 4 <= totalLength {
                let nalSize = Int(UInt32(bigEndian: UnsafeRawPointer(ptr).advanced(by: offset).loadUnaligned(as: UInt32.self)))
                let nalStart = offset + 4
                if nalStart + nalSize > totalLength { break }
                ctx.handle.write(Data(startCode))
                ctx.handle.write(Data(bytes: ptr.advanced(by: nalStart), count: nalSize))
                offset = nalStart + nalSize
            }
            ctx.lock.lock()
            ctx.frameCount += 1
            ctx.lock.unlock()
        }

        var session: VTCompressionSession?
        let createStatus = VTCompressionSessionCreate(
            allocator: nil, width: width, height: height,
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil, imageBufferAttributes: nil,
            compressedDataAllocator: nil, outputCallback: nil,
            refcon: nil, compressionSessionOut: &session
        )
        guard createStatus == noErr, let session else {
            throw NSError(domain: "ToolboxRunner", code: 13,
                          userInfo: [NSLocalizedDescriptionKey: "VTCompressionSessionCreate 失败(\(createStatus))"])
        }
        defer { VTCompressionSessionInvalidate(session) }

        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: 800_000 as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel,
                             value: kVTProfileLevel_H264_Main_AutoLevel)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTCompressionSessionPrepareToEncodeFrames(session)

        var frameIndex = 0
        let frameDuration = CMTime(value: 1, timescale: CMTimeScale(fps))
        while let sb = readerOutput.copyNextSampleBuffer() {
            guard let imageBuffer = CMSampleBufferGetImageBuffer(sb) else { continue }
            let pts = CMTime(value: CMTimeValue(frameIndex), timescale: CMTimeScale(fps))
            var flags: VTEncodeInfoFlags = []
            let err = VTCompressionSessionEncodeFrame(
                session, imageBuffer: imageBuffer, presentationTimeStamp: pts,
                duration: frameDuration, frameProperties: nil,
                infoFlagsOut: &flags, outputHandler: outputHandler
            )
            if err != noErr {
                throw NSError(domain: "ToolboxRunner", code: 14,
                              userInfo: [NSLocalizedDescriptionKey: "编码第 \(frameIndex) 帧失败(\(err))"])
            }
            frameIndex += 1
        }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .positiveInfinity)
        try handle.synchronize()
        return "VTCompressionSession 硬编完成：送入 \(frameIndex) 帧，输出 \(ctx.frameCount) 帧 · \(Int(size.width))×\(Int(size.height)) @ \(fps)fps"
    }

    // MARK: - AudioToolbox AudioConverter

    private static func pcmASBD(sampleRate: Float64, channels: UInt32, float: Bool) -> AudioStreamBasicDescription {
        let bytesPerSample = float ? 4 : 2
        return AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: float ? (kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked)
                                : (kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked),
            mBytesPerPacket: UInt32(bytesPerSample) * channels,
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(bytesPerSample) * channels,
            mChannelsPerFrame: channels,
            mBitsPerChannel: UInt32(bytesPerSample * 8),
            mReserved: 0
        )
    }

    private static func aacASBD(sampleRate: Float64, channels: UInt32, bitRate: UInt32) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: 1024,
            mBytesPerFrame: 0,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 0,
            mReserved: 0
        )
    }

    /// 从素材读取 48kHz Float32 交错 PCM，经 AudioConverter 转换/编码后写入音频文件。
    private static func convertAudio(
        input: URL, output: URL,
        outputASBD: UnsafePointer<AudioStreamBasicDescription>,
        fileType: AudioFileTypeID,
        packetDescs: Bool
    ) async throws -> UInt64 {
        let asset = AVURLAsset(url: input)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw NSError(domain: "ToolboxRunner", code: 20, userInfo: [NSLocalizedDescriptionKey: "输入无音频轨"])
        }
        let reader = try AVAssetReader(asset: asset)
        let readerOutput = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2
        ])
        reader.add(readerOutput)
        guard reader.startReading() else { throw reader.error ?? NSError(domain: "ToolboxRunner", code: 21) }

        var pcm = Data()
        while let sb = readerOutput.copyNextSampleBuffer(),
              let block = CMSampleBufferGetDataBuffer(sb) {
            var len = 0
            var ptr: UnsafeMutablePointer<CChar>?
            CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil,
                                        totalLengthOut: &len, dataPointerOut: &ptr)
            if let ptr, len > 0 { pcm.append(UnsafeRawPointer(ptr).assumingMemoryBound(to: UInt8.self), count: len) }
        }
        guard !pcm.isEmpty else {
            throw NSError(domain: "ToolboxRunner", code: 22, userInfo: [NSLocalizedDescriptionKey: "未能解码出 PCM"])
        }

        var sourceASBD = pcmASBD(sampleRate: 48_000, channels: 2, float: true)
        var converter: AudioConverterRef?
        let newStatus = AudioConverterNew(&sourceASBD, outputASBD, &converter)
        guard newStatus == noErr, let converter else {
            throw NSError(domain: "ToolboxRunner", code: 23,
                          userInfo: [NSLocalizedDescriptionKey: "AudioConverterNew 失败(\(newStatus))"])
        }
        defer { AudioConverterDispose(converter) }

        if packetDescs {
            var bitRate: UInt32 = 128_000
            AudioConverterSetProperty(converter, kAudioConverterEncodeBitRate,
                                      UInt32(MemoryLayout<UInt32>.size), &bitRate)
        }

        var file: AudioFileID?
        let createStatus = AudioFileCreateWithURL(
            output as CFURL, fileType, outputASBD, .eraseFile, &file
        )
        guard createStatus == noErr, let file else {
            throw NSError(domain: "ToolboxRunner", code: 24,
                          userInfo: [NSLocalizedDescriptionKey: "AudioFileCreateWithURL 失败(\(createStatus))"])
        }
        defer { AudioFileClose(file) }

        // 用 NSMutableData 持有稳定的 PCM 缓冲区，供输入回调读取
        let pcmBuffer = NSMutableData(data: pcm)
        final class PCMInput {
            let buffer: NSMutableData
            let base: UnsafePointer<UInt8>
            let bytesPerFrame: Int
            var offset = 0
            init(buffer: NSMutableData, bytesPerFrame: Int) {
                self.buffer = buffer
                self.base = buffer.bytes.assumingMemoryBound(to: UInt8.self)
                self.bytesPerFrame = bytesPerFrame
            }
        }
        let inputState = PCMInput(buffer: pcmBuffer, bytesPerFrame: Int(sourceASBD.mBytesPerFrame))
        let userData = Unmanaged.passUnretained(inputState).toOpaque()

        let inputProc: AudioConverterComplexInputDataProc = { converter, ioNumberDataPackets, ioData, _, inUserData in
            guard let inUserData else { return -1 }
            let state = Unmanaged<PCMInput>.fromOpaque(inUserData).takeUnretainedValue()
            let remainingBytes = state.buffer.length - state.offset
            let maxFrames = Int(ioNumberDataPackets.pointee)
            let frames = min(maxFrames, remainingBytes / state.bytesPerFrame)
            ioNumberDataPackets.pointee = UInt32(frames)
            if frames == 0 { return noErr }
            let byteCount = frames * state.bytesPerFrame
            ioData.pointee.mNumberBuffers = 1
            ioData.pointee.mBuffers.mNumberChannels = sourceASBDGlobal.mChannelsPerFrame
            ioData.pointee.mBuffers.mDataByteSize = UInt32(byteCount)
            ioData.pointee.mBuffers.mData = UnsafeMutableRawPointer(mutating: state.base.advanced(by: state.offset))
            state.offset += byteCount
            return noErr
        }

        let outBufferSize = 65536
        let outRaw = UnsafeMutableRawPointer.allocate(byteCount: outBufferSize, alignment: 16)
        defer { outRaw.deallocate() }
        let descCapacity = 512
        let descs = UnsafeMutablePointer<AudioStreamPacketDescription>.allocate(capacity: descCapacity)
        defer { descs.deallocate() }

        var packetPosition: Int64 = 0
        var framesProduced: UInt64 = 0
        while true {
            var ioPackets: UInt32 = 1024
            let listPtr = UnsafeMutablePointer<AudioBufferList>.allocate(capacity: 1)
            defer { listPtr.deallocate() }
            listPtr.pointee.mNumberBuffers = 1
            listPtr.pointee.mBuffers.mNumberChannels = outputASBD.pointee.mChannelsPerFrame
            listPtr.pointee.mBuffers.mDataByteSize = UInt32(outBufferSize)
            listPtr.pointee.mBuffers.mData = outRaw

            let status = AudioConverterFillComplexBuffer(
                converter, inputProc, userData, &ioPackets, listPtr,
                packetDescs ? descs : nil
            )
            guard status == noErr || status == 1 else {
                throw NSError(domain: "ToolboxRunner", code: 25,
                              userInfo: [NSLocalizedDescriptionKey: "AudioConverterFillComplexBuffer 失败(\(status))"])
            }
            let bytes = Int(listPtr.pointee.mBuffers.mDataByteSize)
            if ioPackets == 0 || bytes == 0 { break }
            let writeStatus = AudioFileWritePackets(
                file, false, UInt32(bytes), packetDescs ? descs : nil,
                packetPosition, &ioPackets, outRaw
            )
            guard writeStatus == noErr else {
                throw NSError(domain: "ToolboxRunner", code: 26,
                              userInfo: [NSLocalizedDescriptionKey: "AudioFileWritePackets 失败(\(writeStatus))"])
            }
            packetPosition += Int64(ioPackets)
            framesProduced += packetDescs
                ? UInt64(ioPackets) * UInt64(outputASBD.pointee.mFramesPerPacket)
                : UInt64(ioPackets)
        }
        return framesProduced
    }
}

/// 输入回调中需要用到源 ASBD 的声道数，使用全局常量（输入固定 48kHz 双声道 Float32）。
private let sourceASBDGlobal = AudioStreamBasicDescription(
    mSampleRate: 48_000,
    mFormatID: kAudioFormatLinearPCM,
    mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
    mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8,
    mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0
)

private extension URL {
    var fileSize: Int64? {
        guard let value = try? resourceValues(forKeys: [.fileSizeKey]).fileSize else { return nil }
        return Int64(value)
    }
}
