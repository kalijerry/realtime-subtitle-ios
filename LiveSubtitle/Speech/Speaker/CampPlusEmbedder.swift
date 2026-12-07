@preconcurrency import CoreML
import Foundation

/// CAM++ 声纹推理，只用一种固定输入形状。
///
/// 为什么固定形状：CAM++ 的 Core ML 模型接受任意长度，但 Core ML 每遇到一种新长度就会
/// 重新编译并缓存一份执行计划，长度越多内存越大（构建 10 录几分钟涨到约 1 GB 被杀）。
/// 这里每句话都切成若干个 1.5 秒的固定窗口，各算一次声纹再平均：整个录音期间只有一种形状，
/// 执行计划只编译一次，内存不再随录音时长增长。
///
/// 为了省电，每句话最多算 `maxWindows` 个窗口（均匀分布在整句上），长句子不会多花算力。
///
/// 预处理与 FluidAudio（Apache-2.0）的 CampPlusEmbedder 一致：
/// 波形按 int16 量级缩放 → Kaldi fbank [1, T, 80] → 每个频带减去均值 → CAM++ → 192 维 → L2 归一化。
///
/// 不是线程安全的：只在 SpeakerDiarizer 这个 actor 里使用，输入缓冲区反复复用。
final class CampPlusEmbedder: @unchecked Sendable {
    static let sampleRate = 16_000
    /// 固定窗口 1.5 秒
    static let windowSamples = 24_000
    /// 窗口之间至少错开 0.75 秒
    static let hopSamples = 12_000
    /// 每句最多算几个窗口（约覆盖 3 秒语音）
    static let maxWindows = 3
    /// 短于 0.5 秒的语音不算声纹
    static let minSamples = 8_000

    private let models: CampPlusModels
    /// 预分配的波形输入 [1, 24000]，每个窗口覆盖写入，不再每次新建
    private let waveform: MLMultiArray
    private let options = MLPredictionOptions()

    init(models: CampPlusModels) throws {
        self.models = models
        waveform = try MLMultiArray(shape: [1, NSNumber(value: Self.windowSamples)], dataType: .float32)
    }

    /// 这句话的声纹；太短时返回 nil。
    func embed(_ samples: [Float]) throws -> [Float]? {
        guard samples.count >= Self.minSamples else { return nil }
        var sum = [Float](repeating: 0, count: VoiceVector.dimension)
        var count = 0
        for start in Self.windowStarts(count: samples.count) {
            // Core ML 的输入输出是 ObjC 对象，每个窗口放进 autoreleasepool 及时释放
            let vector: [Float] = try autoreleasepool {
                fill(from: samples, start: start)
                return try run()
            }
            guard vector.count == sum.count else { continue }
            for i in sum.indices { sum[i] += vector[i] }
            count += 1
        }
        guard count > 0 else { return nil }
        return VoiceVector.normalized(sum)
    }

    /// 窗口起点：不足一个窗口时只有 0；否则在整句上均匀取，最多 maxWindows 个。
    static func windowStarts(count: Int) -> [Int] {
        let last = count - windowSamples
        guard last > 0 else { return [0] }
        let possible = last / hopSamples + 1
        let n = min(possible, maxWindows)
        guard n > 1 else { return [last / 2] }
        return (0..<n).map { last * $0 / (n - 1) }
    }

    /// 把一个窗口写进预分配的输入。不足 1.5 秒的短句循环重复填满（比补零更接近真实声音的统计特性）。
    private func fill(from samples: [Float], start: Int) {
        let pointer = waveform.dataPointer.assumingMemoryBound(to: Float32.self)
        let n = Self.windowSamples
        samples.withUnsafeBufferPointer { source in
            if source.count - start >= n {
                for i in 0..<n { pointer[i] = source[start + i] * 32_768 }
            } else {
                for i in 0..<n { pointer[i] = source[i % source.count] * 32_768 }
            }
        }
    }

    private func run() throws -> [Float] {
        let features = try models.preprocessor.prediction(
            from: MLDictionaryFeatureProvider(dictionary: ["waveform": MLFeatureValue(multiArray: waveform)]),
            options: options
        )
        guard let fbank = features.featureValue(for: "features")?.multiArrayValue,
              fbank.dataType == .float32, fbank.shape.count == 3, fbank.shape[1].intValue >= 32
        else { throw EmbeddingError.badFeatures }
        Self.subtractMean(fbank)

        let output = try models.embedder.prediction(
            from: MLDictionaryFeatureProvider(dictionary: ["feats": MLFeatureValue(multiArray: fbank)]),
            options: options
        )
        guard let embedding = output.featureValue(for: "embedding")?.multiArrayValue else {
            throw EmbeddingError.noEmbedding
        }
        var vector = [Float](repeating: 0, count: embedding.count)
        if embedding.dataType == .float32 {
            let p = embedding.dataPointer.assumingMemoryBound(to: Float32.self)
            for i in vector.indices { vector[i] = p[i] }
        } else {
            for i in vector.indices { vector[i] = embedding[i].floatValue }
        }
        return VoiceVector.normalized(vector)
    }

    private static func subtractMean(_ fbank: MLMultiArray) {
        let frames = fbank.shape[1].intValue
        let bands = fbank.shape[2].intValue
        fbank.withUnsafeMutableBytes { raw, strides in
            guard let base = raw.bindMemory(to: Float32.self).baseAddress else { return }
            for band in 0..<bands {
                let column = base + band * strides[2]
                var sum: Double = 0
                for frame in 0..<frames { sum += Double(column[frame * strides[1]]) }
                let mean = Float32(sum / Double(frames))
                for frame in 0..<frames { column[frame * strides[1]] -= mean }
            }
        }
    }

    enum EmbeddingError: Error {
        case badFeatures
        case noEmbedding
    }
}
