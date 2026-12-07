import SwiftUI
import UIKit

/// 开发者模式：在设置页长按「全程在本机识别」那一行 2 秒打开 / 关闭。
/// 用于在真机上测内存、CPU 和中文识别字错率（CI 的 Mac 上测不了苹果语音识别）。
enum DeveloperSettings {
    static let enabledKey = "developerModeEnabled"
    static let overlayKey = "developerResourceOverlay"
}

// MARK: - 字幕界面上的资源浮层

/// 字幕界面左上角的小浮层：内存、峰值、CPU、发热。只在开发者打开时采样。
struct ResourceOverlay: View {
    @State private var monitor = ResourceMonitor()

    var body: some View {
        Text(summary)
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.white.opacity(0.75))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.black.opacity(0.6), in: .capsule)
            .allowsHitTesting(false)
            .onAppear { monitor.start() }
            .onDisappear { monitor.stop() }
    }

    private var summary: String {
        String(format: "内存 %.0f MB · 峰值 %.0f · CPU %.0f%% · 均 %.1f%% · %@",
               monitor.memoryMB, monitor.peakMemoryMB, monitor.cpuPercent, monitor.averageCPUPercent,
               monitor.thermalState.label)
    }
}

// MARK: - 设置页里的开发者分区

struct DeveloperSection: View {
    @AppStorage(DeveloperSettings.enabledKey) private var enabled = false
    @AppStorage(DeveloperSettings.overlayKey) private var overlay = false

    var body: some View {
        if enabled {
            Section {
                Toggle("字幕界面显示内存与 CPU", isOn: $overlay)
                NavigationLink("朗读测试（字错率与资源）") { ReadingTestView() }
                Button("关闭开发者模式", role: .destructive) {
                    overlay = false
                    enabled = false
                }
            } header: {
                Text("开发者")
            } footer: {
                Text("长时间录音时打开浮层，可以确认内存是否平稳。朗读测试只在本机计算，不会保存到历史记录。")
            }
        }
    }
}

// MARK: - 朗读测试

/// 照着屏幕上的一段话朗读，结束后计算苹果语音识别的字错率，并记录这段时间的内存和 CPU。
/// 结果可以复制出来，用于和以后的版本对比。
struct ReadingTestView: View {
    /// 测试用的独立管线，不影响主界面，也不写历史记录
    @State private var transcriber = LiveTranscriber()
    @State private var monitor = ResourceMonitor()
    @State private var result: TestResult?
    @State private var copied = false
    @State private var passage = Passage.meeting

    struct TestResult {
        var cer: Double
        var errors: Int
        var referenceCount: Int
        var hypothesis: String
        var seconds: TimeInterval
        var peakMemoryMB: Double
        var averageCPUPercent: Double
        var speakers: Int
        var thermal: String
        var passage: String
        var engine: String
        var vocabularyCount: Int

        var report: String {
            let device = UIDevice.current
            let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
            return """
            朗读测试 · 构建 \(build) · \(device.model) iOS \(device.systemVersion)
            段落「\(passage)」 · 引擎 \(engine) · 词库 \(vocabularyCount) 个
            字错率 CER \(String(format: "%.2f%%", cer * 100))（\(errors)/\(referenceCount) 字）
            时长 \(String(format: "%.0f", seconds)) 秒 · 峰值内存 \(String(format: "%.0f", peakMemoryMB)) MB · 平均 CPU \(String(format: "%.1f", averageCPUPercent))% · 发热 \(thermal)
            说话人 \(speakers) 位
            识别结果：\(hypothesis)
            """
        }
    }

    enum Passage: String, CaseIterable, Identifiable {
        case meeting = "普通会议"
        case mixed = "中英混杂与专有名词"
        var id: String { rawValue }
        var text: String {
            switch self {
            case .meeting: ReadingTestView.reference
            case .mixed: ReadingTestView.mixedReference
            }
        }
    }

    /// 中英混说 + 专有名词：词库里加上 Claude、TestFlight、Core ML、张伟、李娜 后再测，可对比纠错效果
    static let mixedReference = """
    下周我们用 Claude 和 GPT 做一次 A/B 测试，结果发到 Slack 的 iOS 频道。张伟负责 TestFlight 打包，\
    李娜负责把 Core ML 模型的内存降到一百兆以内。如果 Neural Engine 跑不起来，就先用 CPU，等 WWDC 之后再看新的 API。
    """

    static let reference = """
    今天下午三点，我们在二号会议室讨论新版本的发布计划。产品经理先介绍了用户反馈，大家最关心的是录音时的耗电和发热问题。\
    工程师建议把声纹模型改成固定长度的窗口，这样内存不会随时间增长。测试同学提到，在嘈杂的咖啡馆里，识别准确率明显下降，\
    需要更多真实场景的数据。最后我们决定下周五之前完成第一轮评测，并把结果整理成报告发给所有人。
    """

    var body: some View {
        Form {
            Section {
                Picker("段落", selection: $passage) {
                    ForEach(Passage.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .disabled(transcriber.isListening)
                Picker("识别引擎", selection: Binding(get: { transcriber.engine }, set: { transcriber.engine = $0 })) {
                    ForEach(LiveTranscriber.Engine.allCases) { Text($0.title).tag($0) }
                }
                .disabled(transcriber.isListening)
                Text(passage.text)
                    .font(.title3)
                    .lineSpacing(6)
                    .textSelection(.enabled)
            } header: {
                Text("请用正常语速朗读")
            } footer: {
                Text("在安静的环境下读一遍，再换个嘈杂的地方读一遍，可以对比环境的影响。")
            }

            Section {
                Button {
                    Task { await toggle() }
                } label: {
                    Label(transcriber.isListening ? "结束并计算" : "开始朗读",
                          systemImage: transcriber.isListening ? "stop.circle.fill" : "mic.circle.fill")
                }
                .disabled(transcriber.phase.isBusy)

                if transcriber.isListening || transcriber.phase.isBusy {
                    LabeledContent("内存", value: String(format: "%.0f MB（峰值 %.0f）", monitor.memoryMB, monitor.peakMemoryMB))
                    LabeledContent("CPU", value: String(format: "%.0f%%", monitor.cpuPercent))
                    Text(liveText)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                if case .failed(let message) = transcriber.phase {
                    Text(message).foregroundStyle(.red)
                }
            }

            if let result {
                Section("结果") {
                    LabeledContent("字错率", value: String(format: "%.2f%%", result.cer * 100))
                    LabeledContent("错字", value: "\(result.errors) / \(result.referenceCount)")
                    LabeledContent("峰值内存", value: String(format: "%.0f MB", result.peakMemoryMB))
                    LabeledContent("平均 CPU", value: String(format: "%.1f%%", result.averageCPUPercent))
                    LabeledContent("发热", value: result.thermal)
                    LabeledContent("引擎", value: result.engine)
                    Text(result.hypothesis)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Button(copied ? "已复制" : "复制结果") {
                        UIPasteboard.general.string = result.report
                        copied = true
                    }
                }
            }
        }
        .navigationTitle("朗读测试")
        .navigationBarTitleDisplayMode(.inline)
        .task { await transcriber.loadLocales() }
        .onDisappear {
            monitor.stop()
            Task { await transcriber.stop() }
        }
    }

    private var liveText: String {
        (transcriber.segments.map(\.text) + [transcriber.volatileText]).joined()
    }

    private func toggle() async {
        if transcriber.isListening {
            await transcriber.stop()
            monitor.stop()
            let hypothesis = transcriber.segments.map(\.text).joined()
            let ref = Self.normalize(passage.text)
            let hyp = Self.normalize(hypothesis)
            let errors = Self.editDistance(ref, hyp)
            result = TestResult(
                cer: Double(errors) / Double(max(ref.count, 1)),
                errors: errors,
                referenceCount: ref.count,
                hypothesis: hypothesis,
                seconds: monitor.elapsed,
                peakMemoryMB: monitor.peakMemoryMB,
                averageCPUPercent: monitor.averageCPUPercent,
                speakers: Set(transcriber.segments.compactMap(\.speaker)).count,
                thermal: monitor.thermalState.label,
                passage: passage.rawValue,
                engine: transcriber.engine.title,
                vocabularyCount: transcriber.vocabulary.count
            )
        } else {
            result = nil
            copied = false
            transcriber.clear()
            transcriber.vocabulary = VocabularyStore.shared.terms
            monitor.start(interval: .seconds(1))
            await transcriber.start()
            if !transcriber.isListening { monitor.stop() }
        }
    }

    /// 只比较汉字、字母、数字；阿拉伯数字统一成汉字，避免“3点 / 三点”算错
    static func normalize(_ text: String) -> [Character] {
        let digits: [Character: Character] = ["0": "零", "1": "一", "2": "二", "3": "三", "4": "四",
                                              "5": "五", "6": "六", "7": "七", "8": "八", "9": "九"]
        return text.uppercased().compactMap { ch in
            guard ch.isLetter || ch.isNumber else { return nil }
            return digits[ch] ?? ch
        }
    }

    static func editDistance(_ a: [Character], _ b: [Character]) -> Int {
        guard !a.isEmpty else { return b.count }
        guard !b.isEmpty else { return a.count }
        var previous = Array(0...b.count)
        var current = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            current[0] = i
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + cost)
            }
            swap(&previous, &current)
        }
        return previous[b.count]
    }
}
