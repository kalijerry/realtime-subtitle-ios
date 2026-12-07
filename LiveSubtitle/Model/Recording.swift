import Foundation
import SwiftData

/// 一次录音 = 一条记录。录音过程中每确定一句就写一次，App 被杀掉也不会丢。
@Model
final class Recording {
    var id: UUID = UUID()
    /// 用户自定义标题；为空时显示第一句话
    var title: String = ""
    var createdAt: Date = Date.now
    var localeIdentifier: String = ""
    var duration: TimeInterval = 0
    var characterCount: Int = 0
    /// 全文，用于列表预览和搜索
    var fullText: String = ""
    /// [TranscriptSegment] 的 JSON
    var segmentsData: Data = Data()
    /// [SpeakerProfile] 的 JSON：这次录音里每位说话人的声纹、名字、对应的声纹库条目
    var speakersData: Data = Data()
    /// [SegmentEmbedding] 的 JSON：每句话的声纹（单独存储，不拖慢列表）
    @Attribute(.externalStorage) var embeddingsData: Data = Data()

    init(createdAt: Date, localeIdentifier: String) {
        self.createdAt = createdAt
        self.localeIdentifier = localeIdentifier
    }

    var segments: [TranscriptSegment] {
        (try? JSONDecoder().decode([TranscriptSegment].self, from: segmentsData)) ?? []
    }

    var speakerProfiles: [SpeakerProfile] {
        get { (try? JSONDecoder().decode([SpeakerProfile].self, from: speakersData)) ?? [] }
        set { speakersData = (try? JSONEncoder().encode(newValue)) ?? Data() }
    }

    var segmentEmbeddings: [SegmentEmbedding] {
        get { (try? JSONDecoder().decode([SegmentEmbedding].self, from: embeddingsData)) ?? [] }
        set { embeddingsData = (try? JSONEncoder().encode(newValue)) ?? Data() }
    }

    func update(with transcript: Transcript, embeddings: [SegmentEmbedding]? = nil) {
        segmentsData = (try? JSONEncoder().encode(transcript.segments)) ?? Data()
        speakerProfiles = transcript.speakerProfiles
        if let embeddings { segmentEmbeddings = embeddings }
        duration = transcript.duration
        characterCount = transcript.characterCount
        fullText = transcript.segments.map(\.text).joined(separator: transcript.joinsWithoutSpaces ? "" : " ")
    }

    var transcript: Transcript {
        Transcript(segments: segments, localeIdentifier: localeIdentifier, startedAt: createdAt, speakerProfiles: speakerProfiles)
    }

    var displayTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        let firstLine = segments.first?.text ?? ""
        return firstLine.isEmpty ? "未命名记录" : String(firstLine.prefix(30))
    }
}

// MARK: - 人工核对

extension Recording {
    /// 把某几句改成另一位说话人（`speaker == nil` 表示新建一位）。返回实际使用的编号。
    @discardableResult
    func reassign(segmentIDs: Set<UUID>, to speaker: Int?) -> Int {
        var segments = self.segments
        var profiles = speakerProfiles
        let target = speaker ?? ((profiles.map(\.id) + segments.compactMap(\.speaker)).max() ?? -1) + 1
        if !profiles.contains(where: { $0.id == target }) {
            profiles.append(SpeakerProfile(id: target, vector: [], seconds: 0, confirmed: true))
        }
        for i in segments.indices where segmentIDs.contains(segments[i].id) {
            segments[i].speaker = target
        }
        save(segments: segments, profiles: profiles)
        return target
    }

    /// 把一位说话人整体合并进另一位
    func merge(speaker source: Int, into target: Int) {
        guard source != target else { return }
        var segments = self.segments
        for i in segments.indices where segments[i].speaker == source { segments[i].speaker = target }
        var profiles = speakerProfiles
        if let s = profiles.firstIndex(where: { $0.id == source }), let t = profiles.firstIndex(where: { $0.id == target }),
           profiles[t].voiceprintID == nil {
            profiles[t].voiceprintID = profiles[s].voiceprintID
            if profiles[t].name == nil { profiles[t].name = profiles[s].name }
        }
        profiles.removeAll { $0.id == source }
        save(segments: segments, profiles: profiles)
    }

    /// 改名 / 关联声纹库，标记为已核对
    func updateSpeaker(_ id: Int, name: String?, voiceprintID: UUID?) {
        var profiles = speakerProfiles
        if let i = profiles.firstIndex(where: { $0.id == id }) {
            profiles[i].name = name
            profiles[i].voiceprintID = voiceprintID
            profiles[i].confirmed = true
        } else {
            profiles.append(SpeakerProfile(id: id, vector: [], seconds: 0, voiceprintID: voiceprintID, name: name, confirmed: true))
        }
        speakerProfiles = profiles
    }

    /// 人工改动后，用每句话的声纹重新计算每位说话人的平均声纹和时长
    private func save(segments: [TranscriptSegment], profiles: [SpeakerProfile]) {
        let embeddings = Dictionary(segmentEmbeddings.map { ($0.segmentID, $0.floats) }, uniquingKeysWith: { a, _ in a })
        var updated = profiles
        for i in updated.indices {
            let mine = segments.filter { $0.speaker == updated[i].id }
            var vector: [Float] = []
            var weight = 0.0
            for segment in mine {
                guard let v = embeddings[segment.id], v.count == VoiceVector.dimension else { continue }
                let w = max(segment.end - segment.start, 0.1)
                vector = vector.isEmpty ? v : VoiceVector.blend(vector, weight: weight, with: v, weight: w)
                weight += w
            }
            if !vector.isEmpty { updated[i].vector = vector }
            updated[i].seconds = mine.reduce(0) { $0 + max($1.end - $1.start, 0) }
        }
        // 没有任何句子的说话人删掉
        let used = Set(segments.compactMap(\.speaker))
        updated.removeAll { !used.contains($0.id) }
        segmentsData = (try? JSONEncoder().encode(segments)) ?? Data()
        speakerProfiles = updated
        fullText = segments.map(\.text).joined(separator: transcript.joinsWithoutSpaces ? "" : " ")
    }
}
