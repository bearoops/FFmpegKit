import SwiftUI

/// VideoToolbox / AudioToolbox 底层框架示例界面。
public struct ToolboxExamplesView: View {
    @State private var inputURL: URL?
    @State private var runningID: String?
    @State private var runResult: ToolboxRunResult?
    @State private var errorMessage: String?
    @State private var preparing = false

    public init() {}

    private var outputRoot: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return docs.appendingPathComponent("FFmpegOutputs", isDirectory: true)
    }

    private var outputDir: URL { outputRoot.appendingPathComponent("Toolbox", isDirectory: true) }

    public var body: some View {
        NavigationStack {
            List {
                Section {
                    if preparing {
                        ProgressView("正在生成测试素材…")
                    } else if let inputURL {
                        Label(inputURL.lastPathComponent, systemImage: "film")
                        Text("输出目录：\(outputDir.path)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    } else {
                        Text("尚无素材").foregroundStyle(.secondary)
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
                            .textSelection(.enabled)
                    } header: { Text("错误") }
                }

                if let runResult {
                    Section {
                        Text(runResult.detail).font(.caption)
                        Text("耗时 \(String(format: "%.3f", runResult.elapsed))s · \(runResult.size) bytes")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        if let output = runResult.outputURL {
                            Text(output.path)
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                            ShareLink(item: output) {
                                Label("分享输出文件", systemImage: "square.and.arrow.up")
                                    .font(.caption)
                            }
                            .buttonStyle(.bordered)
                        }
                        if let report = runResult.reportText {
                            ScrollView {
                                VStack(alignment: .leading, spacing: 2) {
                                    ForEach(report.split(separator: "\n").map(String.init), id: \.self) { line in
                                        Text(line)
                                            .font(.system(.caption2, design: .monospaced))
                                            .textSelection(.enabled)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .frame(height: 140)
                        }
                    } header: { Text("执行结果") }
                }

                ForEach(["VideoToolbox", "AudioToolbox"], id: \.self) { group in
                    Section {
                        ForEach(ToolboxExamples.all.filter { $0.group == group }) { example in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text(example.title).font(.subheadline.weight(.medium))
                                    Spacer()
                                    if runningID == example.id {
                                        ProgressView().controlSize(.small)
                                    }
                                }
                                Text(example.summary).font(.caption).foregroundStyle(.secondary)
                                Text(example.apis)
                                    .font(.system(.caption2, design: .monospaced))
                                    .foregroundStyle(.blue)
                                    .textSelection(.enabled)
                                Button("运行") { Task { await run(example) } }
                                    .font(.caption)
                                    .controlSize(.small)
                                    .buttonStyle(.bordered)
                                    .disabled(inputURL == nil || runningID != nil)
                            }
                            .padding(.vertical, 4)
                        }
                    } header: { Text(group) }
                }
            }
            .navigationTitle("VideoToolbox / AudioToolbox")
            .task { if inputURL == nil { await generateSample() } }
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
            runResult = nil
        } catch {
            errorMessage = "素材生成失败：\(error.localizedDescription)"
        }
    }

    private func run(_ example: ToolboxExample) async {
        guard let inputURL else { return }
        runningID = example.id
        errorMessage = nil
        runResult = nil
        do {
            runResult = try await ToolboxRunner.run(example, input: inputURL, outputDir: outputDir)
        } catch {
            errorMessage = "\(example.title) 失败：\(error.localizedDescription)"
        }
        runningID = nil
    }
}
