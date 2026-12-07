import Foundation

/// 端侧说话人区分。
///
/// 思路：Apple 的 SpeechTranscriber 已经把语音切成一句一句（带时间区间），
/// 这里不再额外跑分割模型，只给每句话算一个 CAM++ 声纹向量，再做在线聚类：
/// 和已有说话人足够像就归进去，明显不像且这句够长就新开一个说话人。
/// 这样整条管线只多了一个 7.2M 参数的小模型；每句话最多推理 3 个固定 1.5 秒窗口（见 CampPlusEmbedder）。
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

    /// 声纹余弦相似度阈值，由 bench/sweep.py 在 AliMeeting 中文会议评测集上选出
    /// （旧值 0.5 / 0.32 / 0.62 / 1.2 秒在远场 4 人会议里常把几个人并成一个，DER 30.4% → 16.4%，人数平均误差 0.5）。
    /// 停止录音后还会整体重聚类一次（SpeakerReclusterer）。
    private let sameSpeaker: Float = 0.7
    private let newSpeaker: Float = 0.5
    private let mergeSpeakers: Float = 0.75
    /// 太短的话（“嗯”“对”）声纹不可靠：至少 3 秒才单独开新说话人
    private let minSecondsForNewSpeaker: Double = 3
    /// 积累到这么多语音后才去声纹库里认人
    private let minSecondsForRecognition: Double = 2.0
    /// 一句话在聚类里的权重上限（秒）：再长的句子也不压过其他句子太多
    private let maxWeightSeconds: Double = 10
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
    func assign(samples: [Float], embedder: CampPlusEmbedder) -> Assignment? {
        let seconds = Double(samples.count) / Double(CampPlusEmbedder.sampleRate)
        // 极短的一句（或推理失败）跟随上一位说话人
        guard let embedding = try? embedder.embed(samples) else {
            return lastSpeaker.map { Assignment(speaker: $0, profiles: profiles) }
        }
        let weight = min(seconds, maxWeightSeconds)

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
}
