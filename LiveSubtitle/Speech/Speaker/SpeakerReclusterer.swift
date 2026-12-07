import Foundation

/// 录音结束后的整体重聚类。
///
/// 录音中的在线聚类只能看到“到目前为止”的句子，一旦早期分错就改不回来；
/// 停止时手上已有全部句子的声纹，用平均链接层次聚类（AHC）重新分一次，再把很短的小簇并进最像的人。
/// 在 AliMeeting 评测集上（bench/sweep.py），这一步把 DER 从约 30% 降到约 16%，说话人数也基本数对。
///
/// 只在停止时算一次，1 小时录音（约 600 句）在手机 CPU 上约几百毫秒，不影响录音中的功耗。
enum SpeakerReclusterer {
    struct Item: Sendable {
        var id: UUID
        var seconds: Double
        var embedding: [Float]?
        /// 在线聚类给的编号，用来让重聚类后的编号尽量不变（颜色、名字不跳）
        var speaker: Int?
    }

    struct Result: Sendable {
        var labels: [UUID: Int]
        var profiles: [SpeakerProfile]
    }

    /// 平均链接相似度低于这个值就停止合并。
    /// bench/sweep.py 在 AliMeeting Eval（8 场）和留出 Test（20 场）上一起选出；只看 Eval 选的 0.4 在 Test 上过拟合。
    static let threshold: Float = 0.5
    /// 总时长短于 min(minClusterSeconds, 全部语音 × minClusterRatio) 的簇不算独立说话人，并入最像的人。
    /// 门槛随录音长短缩放：固定 40 秒在 3 分钟的短录音里会把说话少的人吞掉。
    static let minClusterSeconds: Double = 40
    static let minClusterRatio: Double = 0.1
    /// 句子太多时不做，保留在线结果（相似度矩阵 n² 个 Float：1000 句约 4 MB；计算量约 n³/2，1000 句约 1 秒）
    static let maxItems = 1000

    static func run(_ items: [Item], previous: [SpeakerProfile], library: [KnownVoice]) -> Result? {
        let indexed = items.indices.filter { items[$0].embedding?.count == VoiceVector.dimension }
        guard indexed.count >= 2, indexed.count <= maxItems else { return nil }
        let vectors = indexed.map { items[$0].embedding! }
        let durations = indexed.map { max(items[$0].seconds, 0.1) }

        var groups = agglomerate(vectors, threshold: threshold)
        groups = absorbSmall(groups, vectors: vectors, durations: durations)

        // 簇 → 编号：优先沿用和它重叠时长最多的在线编号
        var overlap: [(group: Int, speaker: Int, seconds: Double)] = []
        for (g, members) in groups.enumerated() {
            var bySpeaker: [Int: Double] = [:]
            for m in members { if let s = items[indexed[m]].speaker { bySpeaker[s, default: 0] += durations[m] } }
            overlap += bySpeaker.map { (g, $0.key, $0.value) }
        }
        var groupID: [Int: Int] = [:]
        var used = Set<Int>()
        for o in overlap.sorted(by: { $0.seconds > $1.seconds }) where groupID[o.group] == nil && !used.contains(o.speaker) {
            groupID[o.group] = o.speaker
            used.insert(o.speaker)
        }
        var next = (Array(used) + previous.map(\.id)).max().map { $0 + 1 } ?? 0
        for g in groups.indices where groupID[g] == nil {
            groupID[g] = next
            next += 1
        }

        // 每句的新编号；没有声纹的短句跟随上一句
        var labelOf: [Int: Int] = [:]
        for (g, members) in groups.enumerated() { for m in members { labelOf[indexed[m]] = groupID[g]! } }
        var labels: [UUID: Int] = [:]
        var last: Int?
        for i in items.indices {
            if let l = labelOf[i] { last = l }
            if let l = labelOf[i] ?? last ?? items[i].speaker { labels[items[i].id] = l }
        }

        // 说话人档案：时长加权平均声纹 + 重新认人（每个声纹库里的人最多对应一位）
        var profiles: [SpeakerProfile] = groups.enumerated().map { g, members in
            let id = groupID[g]!
            let vector = centroid(members, vectors: vectors, durations: durations)
            let seconds = members.reduce(0) { $0 + durations[$1] }
            var profile = SpeakerProfile(id: id, vector: vector, seconds: seconds)
            if let old = previous.first(where: { $0.id == id }) {
                profile.voiceprintID = old.voiceprintID
                profile.name = old.name
            }
            return profile
        }
        recognize(&profiles, library: library)
        profiles.sort { $0.id < $1.id }
        return Result(labels: labels, profiles: profiles)
    }

    /// 平均链接 AHC（Lance–Williams 更新），返回每个簇的成员下标。
    static func agglomerate(_ vectors: [[Float]], threshold: Float) -> [[Int]] {
        let n = vectors.count
        var sim = [Float](repeating: 0, count: n * n)
        for i in 0..<n {
            for j in (i + 1)..<n {
                let s = VoiceVector.cosine(vectors[i], vectors[j])
                sim[i * n + j] = s
                sim[j * n + i] = s
            }
        }
        var members = (0..<n).map { [$0] }
        var alive = [Bool](repeating: true, count: n)
        while true {
            var best: Float = -.infinity
            var pair = (0, 0)
            for i in 0..<n where alive[i] {
                for j in (i + 1)..<n where alive[j] && sim[i * n + j] > best {
                    best = sim[i * n + j]
                    pair = (i, j)
                }
            }
            guard best >= threshold else { break }
            let (a, b) = pair
            let sa = Float(members[a].count), sb = Float(members[b].count)
            for k in 0..<n where alive[k] && k != a && k != b {
                let s = (sim[a * n + k] * sa + sim[b * n + k] * sb) / (sa + sb)
                sim[a * n + k] = s
                sim[k * n + a] = s
            }
            members[a] += members[b]
            members[b] = []
            alive[b] = false
        }
        return members.filter { !$0.isEmpty }
    }

    /// 短于门槛（见 minClusterSeconds）的簇逐句并入最像的大簇
    static func absorbSmall(_ groups: [[Int]], vectors: [[Float]], durations: [Double]) -> [[Int]] {
        guard groups.count > 1 else { return groups }
        let total = groups.map { $0.reduce(0) { $0 + durations[$1] } }
        let minSeconds = min(minClusterSeconds, durations.reduce(0, +) * minClusterRatio)
        var big = groups.indices.filter { total[$0] >= minSeconds }
        if big.isEmpty, let longest = total.indices.max(by: { total[$0] < total[$1] }) { big = [longest] }
        var result = big.map { groups[$0] }
        let centroids = result.map { centroid($0, vectors: vectors, durations: durations) }
        for g in groups.indices where !big.contains(g) {
            for m in groups[g] {
                let k = centroids.indices.max { VoiceVector.cosine(centroids[$0], vectors[m]) < VoiceVector.cosine(centroids[$1], vectors[m]) }!
                result[k].append(m)
            }
        }
        return result
    }

    static func centroid(_ members: [Int], vectors: [[Float]], durations: [Double]) -> [Float] {
        var sum = [Float](repeating: 0, count: VoiceVector.dimension)
        for m in members {
            let w = Float(durations[m])
            for d in sum.indices { sum[d] += vectors[m][d] * w }
        }
        return VoiceVector.normalized(sum)
    }

    /// 和在线认人同样的阈值；按相似度从高到低一一配对，同一个人不会认给两位说话人。
    private static func recognize(_ profiles: inout [SpeakerProfile], library: [KnownVoice]) {
        guard !library.isEmpty else { return }
        for i in profiles.indices {
            profiles[i].voiceprintID = nil
            profiles[i].name = nil
        }
        var pairs: [(profile: Int, voice: Int, score: Float)] = []
        for (p, profile) in profiles.enumerated() where profile.seconds >= 2 {
            for (v, voice) in library.enumerated() {
                let score = VoiceVector.cosine(profile.vector, voice.vector)
                if score >= VoiceVector.recognitionThreshold { pairs.append((p, v, score)) }
            }
        }
        var usedProfiles = Set<Int>(), usedVoices = Set<Int>()
        for pair in pairs.sorted(by: { $0.score > $1.score })
        where !usedProfiles.contains(pair.profile) && !usedVoices.contains(pair.voice) {
            profiles[pair.profile].voiceprintID = library[pair.voice].id
            profiles[pair.profile].name = library[pair.voice].name
            usedProfiles.insert(pair.profile)
            usedVoices.insert(pair.voice)
        }
    }
}
