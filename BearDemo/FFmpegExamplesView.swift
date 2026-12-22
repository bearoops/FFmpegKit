import SwiftUI
import UniformTypeIdentifiers
import FFmpegKit

public struct FFmpegExamplesView: View {
    @State private var inputURL: URL?
    @State private var secondURL: URL?
    @State private var mediaInfo: FFmpegMediaInfo?
    @State private var probeResult: FFmpegMediaInfo?
    @State private var runningExample: FFmpegExample?
    @State private var progress: Double = 0
    @State private var logs: [String] = []
    @State private var result: TranscodeResult?
    @State private var errorMessage: String?
    @State private var cancelToken: FFmpegCancelToken?
    @State private var showingImporter = false
    @State private var showingSecondImporter = false
    @State private var importingSecond = false
    @State private var preparing = false

    public init() {}

    private var outputDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return docs.appendingPathComponent("FFmpegOutputs", isDirectory: true)
    }

    public var body: some View {
        NavigationStack {
            List {
                sourceSection
                if runningExample != nil {
                    progressSection
                }
                if let result {
                    resultSection(result)
                }
                if let probe = probeResult {
                    Section {
                        Text("容器：\(probe.formatName) · 时长：\(probe.durationText)")
                        Text("总码率：\(probe.bitRate) bps · 文件大小：\(probe.size) bytes")
                        ForEach(probe.streams) { stream in
                            HStack {
                                Text("#\(stream.index) \(stream.mediaType)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Text(stream.summary)
                                    .font(.caption)
                            }
                        }
                    } header: {
                        Text("探测结果")
                    }
                }
                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                    } header: {
                        Text("错误")
                    }
                }
                ForEach(FFmpegExamples.groups, id: \.self) { group in
                    Section {
                        ForEach(FFmpegExamples.all.filter { $0.group == group }) { example in
                            exampleRow(example)
                        }
                    } header: {
                        Text(group)
                    }
                }
            }
            .navigationTitle("FFmpeg 常用示例")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        Task { await generateSample() }
                    } label: {
                        Label("生成示例素材", systemImage: "wand.and.stars")
                    }
                    .disabled(preparing || runningExample != nil)
                }
                ToolbarItem {
                    Button {
                        importingSecond = false
                        showingImporter = true
                    } label: {
                        Label("导入视频", systemImage: "folder")
                    }
                    .disabled(runningExample != nil)
                }
            }
            .fileImporter(
                isPresented: $showingImporter,
                allowedContentTypes: [.movie, .audiovisualContent],
                allowsMultipleSelection: false
            ) { handleImport($0, isSecond: importingSecond) }
            .fileImporter(
                isPresented: $showingSecondImporter,
                allowedContentTypes: [.movie, .audiovisualContent],
                allowsMultipleSelection: false
            ) { handleImport($0, isSecond: true) }
            .task {
                if inputURL == nil {
                    await generateSample()
                }
            }
        }
    }

    // MARK: - Sections

    private var sourceSection: some View {
        Section {
            if preparing {
                HStack {
                    ProgressView()
                    Text("正在生成测试视频（3 秒 · 640×360 · 含音轨）…")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } else if let inputURL {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(inputURL.lastPathComponent)
                            .font(.subheadline.weight(.medium))
                        Text("\(formatSize(inputURL))\(mediaInfo.map { " · \($0.durationText) · \($0.streams.count) 条流" } ?? "")")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: "film")
                        .foregroundStyle(.blue)
                }
                if let info = mediaInfo {
                    ForEach(info.streams) { stream in
                        HStack {
                            Text(stream.mediaType == "video" ? "视频" : "音频")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .frame(width: 32, alignment: .leading)
                            Text(stream.summary)
                                .font(.caption)
                        }
                    }
                }
            } else {
                Text("尚无素材，点击右上角「生成示例素材」或导入本地视频")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button("生成示例素材") { Task { await generateSample() } }
                    .disabled(preparing || runningExample != nil)
                Button("导入其他视频") {
                    importingSecond = false
                    showingImporter = true
                }
                .disabled(runningExample != nil)
            }
            .font(.caption)
        } header: {
            Text("输入素材")
        } footer: {
            Text("所有输出保存在 App 的 Documents/FFmpegOutputs，可通过「分享」导出。")
        }
    }

    private var progressSection: some View {
        Section {
            HStack {
                ProgressView(value: progress)
                if let token = cancelToken {
                    Button("取消") { token.isCancelled = true }
                        .font(.caption)
                        .buttonStyle(.bordered)
                }
            }
            if !logs.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(logs.suffix(40), id: \.self) { line in
                            Text(line)
                                .font(.system(.caption2, design: .monospaced))
                                .textSelection(.enabled)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 110)
            }
        } header: {
            Text("正在执行：\(runningExample?.title ?? "")")
        }
    }

    private func resultSection(_ result: TranscodeResult) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Label(result.outputURL.lastPathComponent, systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .font(.subheadline.weight(.medium))
                Text("视频 \(result.videoFrames) 帧/包 · 音频 \(result.audioFrames) 帧/包 · 耗时 \(String(format: "%.2f", result.elapsed))s")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(result.outputURL.path)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                if result.outputURL.pathExtension.lowercased() == "m3u8" {
                    Text("HLS 分片已生成在同目录 seg_*.ts")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                ShareLink(item: result.outputURL) {
                    Label("分享输出文件", systemImage: "square.and.arrow.up")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
            }
        } header: {
            Text("执行结果")
        }
    }

    private func exampleRow(_ example: FFmpegExample) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(example.title)
                        .font(.subheadline.weight(.medium))
                    Text(example.summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("运行") { Task { await run(example) } }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(inputURL == nil || runningExample != nil)
            }
            Text(example.command)
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            if example.needsSecondInput {
                HStack {
                    Text("第二段：\(secondURL?.lastPathComponent ?? "未选择（默认重复拼接输入自身）")")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("选择") { showingSecondImporter = true }
                        .font(.caption2)
                        .disabled(runningExample != nil)
                }
            }
        }
        .padding(.vertical, 4)
    }

    // MARK: - Actions

    private func generateSample() async {
        preparing = true
        errorMessage = nil
        defer { preparing = false }
        let url = outputDirectory.appendingPathComponent("sample.mp4")
        do {
            let generated = try await SampleMediaGenerator.generateSampleVideo(to: url)
            await setInput(generated)
        } catch {
            errorMessage = "生成素材失败：\(error.localizedDescription)"
        }
    }

    private func handleImport(_ selection: Result<[URL], Error>, isSecond: Bool) {
        do {
            guard let url = try selection.get().first else { return }
            let secured = url.startAccessingSecurityScopedResource()
            defer { if secured { url.stopAccessingSecurityScopedResource() } }
            let copied = outputDirectory.appendingPathComponent(isSecond ? "second_input.mp4" : "imported_input.mp4")
            try? FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: copied)
            try FileManager.default.copyItem(at: url, to: copied)
            if isSecond {
                secondURL = copied
            } else {
                Task { await setInput(copied) }
            }
            errorMessage = nil
        } catch {
            errorMessage = "导入失败：\(error.localizedDescription)"
        }
    }

    private func setInput(_ url: URL) async {
        inputURL = url
        result = nil
        probeResult = nil
        do {
            mediaInfo = try await Task.detached(priority: .userInitiated) {
                try FFmpegProbe.probe(url)
            }.value
        } catch {
            mediaInfo = nil
            errorMessage = "探测失败：\(error.localizedDescription)"
        }
    }

    private func run(_ example: FFmpegExample) async {
        guard let inputURL else { return }
        errorMessage = nil
        result = nil
        probeResult = nil
        logs = []
        progress = 0
        runningExample = example

        // 探测示例走 FFmpegProbe，不进入转码管线
        if example.isProbeOnly {
            do {
                let info = try await Task.detached(priority: .userInitiated) {
                    try FFmpegProbe.probe(inputURL)
                }.value
                mediaInfo = info
                probeResult = info
                logs = [
                    "容器: \(info.formatName)",
                    "时长: \(info.durationText) · 码率: \(info.bitRate) bps · 大小: \(info.size) bytes"
                ] + info.streams.map { "[\($0.index)] \($0.mediaType): \($0.summary)" }
                progress = 1
            } catch {
                errorMessage = "探测失败：\(error.localizedDescription)"
            }
            runningExample = nil
            return
        }

        let token = FFmpegCancelToken()
        cancelToken = token
        do {
            let options = try example.makeOptions(inputURL, outputDirectory, secondURL)
            let finished = try await Task.detached(priority: .userInitiated) {
                try FFmpegTranscoder.run(options, cancelToken: token)
            }.value
            result = finished
            logs = finished.logs.split(separator: "\n").map(String.init)
        } catch {
            errorMessage = "\(example.title) 失败：\(error.localizedDescription)"
            logs = FFmpegTranscoder.lastErrorLogs
        }
        runningExample = nil
        cancelToken = nil
    }

    private func formatSize(_ url: URL) -> String {
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return "" }
        return size > 1_000_000
            ? String(format: "%.2f MB", Double(size) / 1_000_000)
            : String(format: "%.0f KB", Double(size) / 1_000)
    }
}
