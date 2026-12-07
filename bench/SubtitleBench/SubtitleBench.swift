// subtitle-bench：在 Mac 上用 App 同一份代码跑转写和说话人区分，输出可打分的结果。
//
// 不进 App，只在 CI（.github/workflows/bench.yml）里用 swiftc 和 App 的源码一起编译。
// 打分由 bench/run_bench.py 完成。
//
//   subtitle-bench models
//       下载 CAM++ 模型（已下载则跳过）
//   subtitle-bench diarize <16k 单声道 wav> <segments.tsv> <out 前缀> <session>
//       segments.tsv 每行「开始秒\t结束秒[\t文字]」，按句子确定的先后顺序排列（模拟 SpeechTranscriber 逐句输出）。
//       输出 <前缀>.rttm、<前缀>.tsv（开始\t结束\t说话人\t文字）和 <前缀>.json（耗时、峰值内存）
//   subtitle-bench transcribe <wav> <locale> <out.tsv>
//       用 SpeechTranscriber 转写整段音频，输出「开始\t结束\t文字」，并在 stderr 打印 JSON 统计

import AVFoundation
import CoreML
import Darwin
import Foundation
import Speech

@main
struct SubtitleBench {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        do {
            switch args.first {
            case "models":
                _ = try await loadModels()
                print(CampPlusDownloader.directory.path)
                // 这台机器上 Core ML 能用的计算设备（GitHub 的 Mac 虚拟机可能没有神经引擎）
                let devices = MLComputeDevice.allComputeDevices.map { device -> String in
                    switch device {
                    case .cpu: return "CPU"
                    case .gpu: return "GPU"
                    case .neuralEngine(let ane): return "神经引擎(\(ane.totalCoreCount) 核)"
                    @unknown default: return "未知"
                    }
                }
                print("计算设备：" + devices.joined(separator: ", "))
            case "diarize" where args.count == 5:
                try await diarize(wav: args[1], segments: args[2], prefix: args[3], session: args[4])
            case "transcribe" where args.count == 4:
                try await transcribe(wav: args[1], locale: args[2], out: args[3])
            default:
                fputs("用法见 bench/SubtitleBench/SubtitleBench.swift 开头的注释\n", stderr)
                exit(2)
            }
        } catch {
            fputs("错误：\(error)\n", stderr)
            exit(1)
        }
    }

    // MARK: 模型

    static func loadModels() async throws -> CampPlusModels {
        if !CampPlusDownloader.isInstalled {
            fputs("下载 CAM++ 模型…\n", stderr)
            try await CampPlusDownloader.download { _ in }
        }
        return try CampPlusModels.load(from: CampPlusDownloader.directory, computeUnits: computeUnits)
    }

    /// 环境变量 BENCH_COMPUTE_UNITS=ane 时声纹模型用 CPU + 神经引擎，默认与 App 相同只用 CPU
    static var computeUnits: MLComputeUnits {
        ProcessInfo.processInfo.environment["BENCH_COMPUTE_UNITS"] == "ane" ? .cpuAndNeuralEngine : .cpuOnly
    }

    // MARK: 说话人区分

    struct Segment {
        var start: Double
        var end: Double
        var text: String
        var speaker: Int?
        var embedding: [Float]?
    }

    static func diarize(wav: String, segments path: String, prefix: String, session: String) async throws {
        let audio = try readMono16k(wav)
        var segments: [Segment] = try String(contentsOfFile: path, encoding: .utf8)
            .split(separator: "\n")
            .compactMap { line in
                let f = line.split(separator: "\t", omittingEmptySubsequences: false)
                guard f.count >= 2, let s = Double(f[0]), let e = Double(f[1]), e > s else { return nil }
                return Segment(start: s, end: e, text: f.count > 2 ? String(f[2]) : "")
            }

        let models = try await loadModels()
        let embedder = try CampPlusEmbedder(models: models)
        let diarizer = SpeakerDiarizer()
        await diarizer.reset(library: [])

        let rate = Double(CampPlusEmbedder.sampleRate)
        let ids = segments.map { _ in UUID() }
        var windows = 0
        var embedSeconds = 0.0
        var slowest = 0.0
        let clock = ContinuousClock()
        for i in segments.indices {
            // 和 App 一样：前后各多取 0.15 秒
            let lo = max(Int((segments[i].start - 0.15) * rate), 0)
            let hi = min(Int((segments[i].end + 0.15) * rate), audio.count)
            guard hi > lo else { continue }
            let samples = Array(audio[lo..<hi])
            if samples.count >= CampPlusEmbedder.minSamples {
                windows += CampPlusEmbedder.windowStarts(count: samples.count).count
            }
            let began = clock.now
            let assignment = await diarizer.assign(samples: samples, embedder: embedder)
            let elapsed = clock.now - began
            let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
            embedSeconds += seconds
            slowest = max(slowest, seconds)
            guard let assignment else { continue }
            if !assignment.merged.isEmpty {
                for j in 0..<i {
                    if let old = segments[j].speaker, let new = assignment.merged[old] { segments[j].speaker = new }
                }
            }
            segments[i].speaker = assignment.speaker
            segments[i].embedding = assignment.embedding
        }

        // 停止后的整体重聚类（与 App 的 LiveTranscriber.reclusterSpeakers 相同）
        let items = segments.enumerated().map { index, s in
            SpeakerReclusterer.Item(id: ids[index], seconds: s.end - s.start, embedding: s.embedding, speaker: s.speaker)
        }
        let reclusterStart = clock.now
        let reclustered = SpeakerReclusterer.run(items, previous: [], library: [])
        let reclusterElapsed = clock.now - reclusterStart
        var finalRTTM = ""
        for (index, s) in segments.enumerated() {
            let label = reclustered?.labels[ids[index]] ?? s.speaker
            finalRTTM += String(format: "SPEAKER %@ 1 %.3f %.3f <NA> <NA> %@ <NA> <NA>\n", session, s.start, s.end - s.start, label.map { "spk\($0)" } ?? "unknown")
        }
        try finalRTTM.write(toFile: prefix + ".final.rttm", atomically: true, encoding: .utf8)

        var rttm = ""
        var tsv = ""
        for s in segments {
            let speaker = s.speaker.map { "spk\($0)" } ?? "unknown"
            rttm += String(format: "SPEAKER %@ 1 %.3f %.3f <NA> <NA> %@ <NA> <NA>\n", session, s.start, s.end - s.start, speaker)
            tsv += String(format: "%.3f\t%.3f\t%@\t%@\n", s.start, s.end, speaker, s.text)
        }
        try rttm.write(toFile: prefix + ".rttm", atomically: true, encoding: .utf8)
        try tsv.write(toFile: prefix + ".tsv", atomically: true, encoding: .utf8)
        // 每句的声纹，供 bench/sweep.py 离线试验聚类算法：开始\t结束\t192 个数（逗号分隔）
        var emb = ""
        // 太短没有声纹的句子第三列为空（App 里它们跟随上一位说话人）
        for s in segments {
            let vector = s.embedding.map { $0.map { String(format: "%.5f", $0) }.joined(separator: ",") } ?? ""
            emb += String(format: "%.3f\t%.3f\t", s.start, s.end) + vector + "\n"
        }
        try emb.write(toFile: prefix + ".emb.tsv", atomically: true, encoding: .utf8)

        let stats: [String: Any] = [
            "segments": segments.count,
            "speakers": Set(segments.compactMap(\.speaker)).count,
            "windows": windows,
            "audio_seconds": Double(audio.count) / rate,
            "embed_seconds": embedSeconds,
            "slowest_segment_ms": slowest * 1000,
            "final_speakers": reclustered.map { Set($0.labels.values).count } ?? -1,
            "recluster_ms": Double(reclusterElapsed.components.attoseconds) / 1e15 + Double(reclusterElapsed.components.seconds) * 1000,
            "peak_rss_mb": peakRSSMegabytes(),
            "compute_units": computeUnits == .cpuOnly ? "cpu" : "ane",
        ]
        let json = try JSONSerialization.data(withJSONObject: stats, options: [.sortedKeys])
        try json.write(to: URL(fileURLWithPath: prefix + ".json"))
    }

    // MARK: 转写

    static func transcribe(wav: String, locale identifier: String, out: String) async throws {
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: identifier)) else {
            throw BenchError.message("SpeechTranscriber 不支持 \(identifier)")
        }
        let transcriber = SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [],
            attributeOptions: [.audioTimeRange]
        )
        // 命令行工具没有 App 的语言模型订阅，需先预留这个语言，否则报 “not subscribed to transcription.cmn”
        do {
            let reserved = try await AssetInventory.reserve(locale: locale)
            fputs("预留语言模型 \(locale.identifier)：\(reserved)\n", stderr)
        } catch {
            fputs("预留语言模型失败：\(error)\n", stderr)
        }
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            fputs("下载 SpeechTranscriber 语言模型…\n", stderr)
            try await request.downloadAndInstall()
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: wav))
        let audioSeconds = Double(file.length) / file.processingFormat.sampleRate

        let collector = Task { () throws -> String in
            var lines = ""
            for try await result in transcriber.results where result.isFinal {
                let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                let start = result.range.start.seconds, end = result.range.end.seconds
                guard start.isFinite, end.isFinite else { continue }
                lines += String(format: "%.3f\t%.3f\t%@\n", start, end, text.replacingOccurrences(of: "\t", with: " "))
            }
            return lines
        }
        let began = Date.now
        try await analyzer.start(inputAudioFile: file, finishAfterFile: true)
        let lines = try await collector.value
        let elapsed = Date.now.timeIntervalSince(began)
        try lines.write(toFile: out, atomically: true, encoding: .utf8)

        let stats: [String: Any] = [
            "audio_seconds": audioSeconds,
            "elapsed_seconds": elapsed,
            "peak_rss_mb": peakRSSMegabytes(),
        ]
        let json = try JSONSerialization.data(withJSONObject: stats, options: [.sortedKeys])
        FileHandle.standardError.write(json)
        FileHandle.standardError.write(Data("\n".utf8))
    }

    // MARK: 工具

    enum BenchError: Error { case message(String) }

    /// 读入 16 kHz 单声道 Float32（run_bench.py 预先转好格式）。
    static func readMono16k(_ path: String) throws -> [Float] {
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: path), commonFormat: .pcmFormatFloat32, interleaved: false)
        guard file.processingFormat.sampleRate == 16_000, file.processingFormat.channelCount == 1 else {
            throw BenchError.message("需要 16 kHz 单声道 wav：\(path)")
        }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw BenchError.message("无法分配音频缓冲")
        }
        try file.read(into: buffer)
        guard let channel = buffer.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
    }

    /// 进程峰值常驻内存（MB）。macOS 上 ru_maxrss 单位是字节。
    static func peakRSSMegabytes() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Double(usage.ru_maxrss) / 1_048_576
    }
}
