@preconcurrency import CoreML
import Foundation

/// 端侧说话人区分。
///
/// 思路：Apple 的 SpeechTranscriber 已经把语音切成一句一句（带时间区间），
/// 这里不再额外跑分割模型，只给每句话算一个 CAM++ 声纹向量，再做在线聚类：
/// 和已有说话人足够像就归进去，明显不像且这句够长就新开一个说话人。
/// 这样整条管线只多了一个 7.2M 参数的小模型，每句话只推理一次。
actor SpeakerDiarizer {
    struct Assignment: Sendable {
        /// 这句话的说话人编号（0 开始，按出现顺序）
        var speaker: Int
        /// 聚类合并后需要改号的旧编号：旧 → 新
        var merged: [Int: Int] = [:]
        /// 这句话的声纹（太短没算时为 nil）
        var embedding: [Float]?
        /// 当前所有说话人的快照（含自动认出的名字）
        var profiles: [SpeakerProfile] = []
    }

    /// 声纹余弦相似度阈值。CAM++ 中文模型同一人约 0.8，不同人约 0.25。
    private let sameSpeaker: Float = 0.5
    private let newSpeaker: Float = 0.32
    private let mergeSpeakers: Float = 0.62
    /// 太短的话（“嗯”“对”）声纹不可靠：不单独开新说话人
    private let minSecondsForNewSpeaker: Double = 1.2
    /// 积累到这么多语音后才去声纹库里认人
    private let minSecondsForRecognition: Double = 2.0
    private let minSeconds: Double = 0.5
    /// 声纹 10 秒已经足够稳定；更长的句子取中间 10 秒
    private let maxSeconds: Double = 10
    /// 送进模型的长度按 0.5 秒取整。CAM++ 是可变长度输入，Core ML 会为每种新长度
    /// 单独编译并缓存一份执行计划；如果每句话长度都不同，缓存会无限增长，
    /// 录几分钟就把内存撑到 1 GB 被系统杀掉（构建 10 的崩溃）。取整后最多 20 种长度。
    private let bucketSeconds: Double = 0.5
    private let maxSpeakers = 8

    private struct Cluster {
        var profile: SpeakerProfile
        /// 聚类用的权重（有上限，让声纹能慢慢跟上变化）
        var weight: Double
    }

    private var clusters: [Cluster] = []
    private var nextID = 0
    private var lastSpeaker: Int?
    private var library: [KnownVoice] = []

    /// 每次录音开始时调用；传入声纹库，用于自动认人。
    func reset(library: [KnownVoice]) {
        clusters = []
        nextID = 0
        lastSpeaker = nil
        self.library = library.filter { $0.vector.count == VoiceVector.dimension }
    }

    /// 给一句话分配说话人。音频是 16 kHz 单声道。
    func assign(samples: [Float], models: CampPlusModels) -> Assignment? {
        let seconds = Double(samples.count) / SpeakerAudioBuffer.sampleRate
        guard seconds >= minSeconds else {
            // 极短的一句跟随上一位说话人
            return lastSpeaker.map { Assignment(speaker: $0, profiles: profiles) }
        }
        let clipped = Self.bucketed(samples, bucket: bucketSeconds, max: maxSeconds)
        // Core ML 的输入输出是 ObjC 对象，放进 autoreleasepool 及时释放，长时间录音内存不涨
        let embedding: [Float]? = autoreleasepool { try? Self.embed(clipped, models: models) }
        guard let embedding else {
            return lastSpeaker.map { Assignment(speaker: $0, profiles: profiles) }
        }
        let weight = min(seconds, maxSeconds)

        let scored = clusters.indices.map { ($0, VoiceVector.cosine(embedding, clusters[$0].profile.vector)) }
        let best = scored.max { $0.1 < $1.1 }

        let index: Int
        if let best, best.1 >= sameSpeaker {
            index = best.0
            update(&clusters[index], with: embedding, seconds: weight, rate: 1)
        } else if best == nil
                    || (best!.1 < newSpeaker && seconds >= minSecondsForNewSpeaker && clusters.count < maxSpeakers) {
            clusters.append(Cluster(
                profile: SpeakerProfile(id: nextID, vector: embedding, seconds: weight),
                weight: weight
            ))
            nextID += 1
            index = clusters.count - 1
        } else {
            // 介于两者之间：归给最像的人，但只轻微更新声纹，避免把别人的声音“学”进去
            index = best!.0
            update(&clusters[index], with: embedding, seconds: weight, rate: 0.25)
        }

        recognize(at: index)
        var assignment = Assignment(speaker: clusters[index].profile.id, embedding: embedding)
        assignment.merged = mergeSimilarClusters()
        if let target = assignment.merged[assignment.speaker] { assignment.speaker = target }
        assignment.profiles = profiles
        lastSpeaker = assignment.speaker
        return assignment
    }

    private var profiles: [SpeakerProfile] { clusters.map(\.profile) }

    /// 把长度向下取整到 bucket 的整数倍（最长 max 秒），从中间截取。
    static func bucketed(_ samples: [Float], bucket: Double, max: Double) -> [Float] {
        let rate = SpeakerAudioBuffer.sampleRate
        let step = Int(bucket * rate)
        let length = Swift.min(samples.count / step * step, Int(max * rate))
        guard length > 0, length < samples.count else { return samples }
        let start = (samples.count - length) / 2
        return Array(samples[start..<(start + length)])
    }

    // MARK: 聚类

    private func update(_ cluster: inout Cluster, with embedding: [Float], seconds: Double, rate: Double) {
        let added = seconds * rate
        cluster.profile.vector = VoiceVector.blend(cluster.profile.vector, weight: cluster.weight, with: embedding, weight: added)
        cluster.profile.seconds += seconds
        cluster.weight = min(cluster.weight + added, 120)
    }

    /// 声纹积累够了以后去声纹库里找这个人；认出来就带上名字。
    private func recognize(at index: Int) {
        var cluster = clusters[index]
        defer { clusters[index] = cluster }
        guard !library.isEmpty, cluster.profile.seconds >= minSecondsForRecognition else { return }
        let taken = Set(clusters.compactMap { $0.profile.id == cluster.profile.id ? nil : $0.profile.voiceprintID })
        let match = library
            .filter { !taken.contains($0.id) }
            .map { ($0, VoiceVector.cosine(cluster.profile.vector, $0.vector)) }
            .max { $0.1 < $1.1 }
        if let match, match.1 >= VoiceVector.recognitionThreshold {
            cluster.profile.voiceprintID = match.0.id
            cluster.profile.name = match.0.name
        } else if let current = cluster.profile.voiceprintID,
                  let voice = library.first(where: { $0.id == current }),
                  VoiceVector.cosine(cluster.profile.vector, voice.vector) < VoiceVector.recognitionThreshold - 0.1 {
            // 声纹积累后发现其实不像，撤销认人
            cluster.profile.voiceprintID = nil
            cluster.profile.name = nil
        }
    }

    /// 同一个人在开头几句可能被拆成两个人；声纹积累后如果两个中心足够接近
    /// （或被认成声纹库里同一个人），就合并成先出现的那个。
    private func mergeSimilarClusters() -> [Int: Int] {
        var merged: [Int: Int] = [:]
        var i = 0
        while i < clusters.count {
            var j = i + 1
            while j < clusters.count {
                let a = clusters[i].profile, b = clusters[j].profile
                let sameVoiceprint = a.voiceprintID != nil && a.voiceprintID == b.voiceprintID
                if sameVoiceprint || VoiceVector.cosine(a.vector, b.vector) >= mergeSpeakers {
                    let absorbed = clusters.remove(at: j)
                    update(&clusters[i], with: absorbed.profile.vector, seconds: absorbed.profile.seconds, rate: absorbed.weight / max(absorbed.profile.seconds, 1e-9))
                    if clusters[i].profile.voiceprintID == nil {
                        clusters[i].profile.voiceprintID = absorbed.profile.voiceprintID
                        clusters[i].profile.name = absorbed.profile.name
                    }
                    merged[absorbed.profile.id] = clusters[i].profile.id
                    for (from, to) in merged where to == absorbed.profile.id { merged[from] = clusters[i].profile.id }
                } else {
                    j += 1
                }
            }
            i += 1
        }
        return merged
    }

    // MARK: CAM++ 推理
    //
    // 预处理与 FluidAudio（Apache-2.0）的 CampPlusEmbedder 一致：
    // 波形按 int16 量级缩放 → Kaldi fbank [1, T, 80] → 每个频带减去整句均值 → CAM++ → 192 维 → L2 归一化。

    private static func embed(_ audio: [Float], models: CampPlusModels) throws -> [Float] {
        let wav = try MLMultiArray(shape: [1, NSNumber(value: audio.count)], dataType: .float32)
        let pointer = wav.dataPointer.assumingMemoryBound(to: Float32.self)
        for i in audio.indices { pointer[i] = audio[i] * 32_768 }

        let features = try models.preprocessor.prediction(
            from: MLDictionaryFeatureProvider(dictionary: ["waveform": MLFeatureValue(multiArray: wav)])
        )
        guard let fbank = features.featureValue(for: "features")?.multiArrayValue,
              fbank.dataType == .float32, fbank.shape.count == 3, fbank.shape[1].intValue >= 32
        else { throw EmbeddingError.badFeatures }
        subtractMean(fbank)

        let output = try models.embedder.prediction(
            from: MLDictionaryFeatureProvider(dictionary: ["feats": MLFeatureValue(multiArray: fbank)])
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
