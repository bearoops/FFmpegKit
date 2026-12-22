import SwiftUI
import FFmpegKit

/// 系统库（AVFoundation）与 FFmpeg 的同任务对比界面。
public struct SystemCompareView: View {
    @State private var inputURL: URL?
    @State private var runningID: String?
    @State private var systemResult: SystemRunResult?
    @State private var ffmpegResult: TranscodeResult?
    @State private var ffmpegProbeInfo: FFmpegMediaInfo?
    @State private var systemProbeText: String?
    @State private var errorMessage: String?
    @State private var preparing = false

    public init() {}

    private var outputRoot: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return docs.appendingPathComponent("FFmpegOutputs", isDirectory: true)
    }

    private var systemDir: URL { outputRoot.appendingPathComponent("System", isDirectory: true) }
    private var ffmpegDir: URL { outputRoot.appendingPathComponent("FFmpeg", isDirectory: true) }

    public var body: some View {
        NavigationStack {
            List {
                Section {
                    if preparing {
                        ProgressView("正在生成测试素材…")
                    } else if let inputURL {
                        Label(inputURL.lastPathComponent, systemImage: "film")
                        Text("输出目录：\(outputRoot.path)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    } else {
                        Text("尚无素材")
                            .foregroundStyle(.secondary)
                    }
                    Button("生成示例素材") { Task { await generateSample() } }
                        .disabled(preparing || runningID != nil)
                        .font(.caption)
                } header: {
                    Text("输入素材")
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage).font(.footnote).foregroundStyle(.red)
                    } header: { Text("错误") }
                }

                if let systemResult {
                    Section {
                        Text(systemResult.detail).font(.caption)
                        if let output = systemResult.outputURL {
                            Text(output.path)
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                            ShareLink(item: output) { Label("分享系统库输出", systemImage: "square.and.arrow.up") }
                                .font(.caption)
                                .buttonStyle(.bordered)
                        }
                        if let text = systemProbeText {
                            Text(text).font(.system(.caption2, design: .monospaced)).textSelection(.enabled)
                        }
                    } header: { Text("系统库执行结果") }
                }

                if let ffmpegResult {
                    Section {
                        Text("FFmpeg 输出：\(ffmpegResult.outputURL.path)")
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        if let info = ffmpegProbeInfo {
                            Text("探测：\(info.formatName) · \(info.durationText) · \(info.streams.count) 条流")
                                .font(.caption)
                        }
                    } header: { Text("FFmpeg 侧结果") }
                }

                if systemResult != nil && (ffmpegResult != nil || ffmpegProbeInfo != nil) {
                    comparisonSection
                }

                ForEach(SystemExamples.all) { example in
                    Section {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(example.title).font(.subheadline.weight(.medium))
                            Text(example.summary).font(.caption).foregroundStyle(.secondary)
                            Text(example.systemAPI)
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.blue)
                                .textSelection(.enabled)
                            Text(example.ffmpegCommand)
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                            HStack {
                                Button("仅运行系统库") { Task { await runSystem(example) } }
                                Button("一键对比") { Task { await compare(example) } }
                                    .buttonStyle(.borderedProminent)
                            }
                            .font(.caption)
                            .controlSize(.small)
                            .disabled(inputURL == nil || runningID != nil)
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
            .navigationTitle("系统库对比")
            .task { if inputURL == nil { await generateSample() } }
        }
    }

    private var comparisonSection: some View {
        Section {
            HStack {
                Text("维度").font(.caption.weight(.semibold)).frame(width: 70, alignment: .leading)
                Text("FFmpeg").font(.caption.weight(.semibold)).frame(maxWidth: .infinity, alignment: .leading)
                Text("系统库").font(.caption.weight(.semibold)).frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Text("耗时").font(.caption).frame(width: 70, alignment: .leading)
                Text(formatTime(ffmpegResult?.elapsed)).font(.caption.monospacedDigit()).frame(maxWidth: .infinity, alignment: .leading)
                Text(formatTime(systemResult?.elapsed)).font(.caption.monospacedDigit()).frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Text("产物大小").font(.caption).frame(width: 70, alignment: .leading)
                Text(formatSize(ffmpegResult?.outputURL)).font(.caption.monospacedDigit()).frame(maxWidth: .infinity, alignment: .leading)
                Text(formatSize(systemResult?.outputURL)).font(.caption.monospacedDigit()).frame(maxWidth: .infinity, alignment: .leading)
            }
        } header: {
            Text("同任务对比")
        } footer: {
            Text("耗时为该机器本次端到端执行时间，受素材长度与编码预设影响，仅供参考。")
        }
    }

    private func generateSample() async {
        preparing = true
        errorMessage = nil
        defer { preparing = false }
        do {
            inputURL = try await SampleMediaGenerator.generateSampleVideo(
                to: outputRoot.appendingPathComponent("sample.mp4")
            )
            clearResults()
        } catch {
            errorMessage = "素材生成失败：\(error.localizedDescription)"
        }
    }

    private func clearResults() {
        systemResult = nil
        ffmpegResult = nil
        ffmpegProbeInfo = nil
        systemProbeText = nil
    }

    private func runSystem(_ example: SystemExample) async {
        guard let inputURL else { return }
        runningID = example.id
        errorMessage = nil
        systemResult = nil
        systemProbeText = nil
        do {
            let result = try await AVFoundationRunner.run(example, input: inputURL, outputDir: systemDir)
            systemResult = result
            systemProbeText = result.probeText
        } catch {
            errorMessage = "\(example.title) 失败：\(error.localizedDescription)"
        }
        runningID = nil
    }

    private func compare(_ example: SystemExample) async {
        guard let inputURL, let pairID = example.pairedFFmpegID,
              let ffmpegExample = FFmpegExamples.all.first(where: { $0.id == pairID }) else { return }
        runningID = example.id
        errorMessage = nil
        clearResults()

        do {
            if pairID == "probe" {
                let info = try await Task.detached(priority: .userInitiated) {
                    try FFmpegProbe.probe(inputURL)
                }.value
                ffmpegProbeInfo = info
            } else {
                let options = try ffmpegExample.makeOptions(inputURL, ffmpegDir, nil)
                ffmpegResult = try await Task.detached(priority: .userInitiated) {
                    try FFmpegTranscoder.run(options)
                }.value
            }
        } catch {
            errorMessage = "FFmpeg 侧失败：\(error.localizedDescription)"
        }

        do {
            let result = try await AVFoundationRunner.run(example, input: inputURL, outputDir: systemDir)
            systemResult = result
            systemProbeText = result.probeText
        } catch {
            errorMessage = "系统库侧失败：\(error.localizedDescription)"
        }
        runningID = nil
    }

    private func formatTime(_ value: TimeInterval?) -> String {
        guard let value else { return "—" }
        return String(format: "%.3f s", value)
    }

    private func formatSize(_ url: URL?) -> String {
        guard let url, let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return "—" }
        return size > 1_000_000
            ? String(format: "%.2f MB", Double(size) / 1_000_000)
            : String(format: "%.1f KB", Double(size) / 1_000)
    }
}
