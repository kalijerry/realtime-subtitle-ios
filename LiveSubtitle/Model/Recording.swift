import Foundation
import SwiftData

/// 一次录音 = 一条记录。录音过程中每确定一句就写一次，App 被杀掉也不会丢。
///
/// ⚠️ 这个模型的存储字段必须和已发布版本保持一致：改动字段会触发数据库迁移，
/// 迁移失败时用户的全部历史记录都打不开（构建 10 就踩过）。新数据请放进独立的模型 / 独立的存储文件，
/// 例如说话人数据放在 `RecordingVoice`（Voices.store）。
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

    init(createdAt: Date, localeIdentifier: String) {
        self.createdAt = createdAt
        self.localeIdentifier = localeIdentifier
    }

    var segments: [TranscriptSegment] {
        (try? JSONDecoder().decode([TranscriptSegment].self, from: segmentsData)) ?? []
    }

    func update(with transcript: Transcript) {
        segmentsData = (try? JSONEncoder().encode(transcript.segments)) ?? Data()
        duration = transcript.duration
        characterCount = transcript.characterCount
        fullText = transcript.segments.map(\.text).joined(separator: transcript.joinsWithoutSpaces ? "" : " ")
    }

    var transcript: Transcript {
        Transcript(segments: segments, localeIdentifier: localeIdentifier, startedAt: createdAt)
    }

    func transcript(with voice: RecordingVoice?) -> Transcript {
        var t = transcript
        t.speakerProfiles = voice?.speakerProfiles ?? []
        return t
    }

    var displayTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        let firstLine = segments.first?.text ?? ""
        return firstLine.isEmpty ? "未命名记录" : String(firstLine.prefix(30))
    }
}

/// 一条记录的说话人数据：每位说话人的声纹 / 名字，以及每句话的声纹。
/// 和 `Voiceprint` 一起存在独立的 Voices.store 里，不碰历史记录所在的数据库。
/// 所有字段都是可选的，以后加字段也能平滑迁移。
@Model
final class RecordingVoice {
    var recordingID: UUID?
    /// [SpeakerProfile] 的 JSON
    var speakersData: Data?
    /// [SegmentEmbedding] 的 JSON
    @Attribute(.externalStorage) var embeddingsData: Data?

    init(recordingID: UUID) {
        self.recordingID = recordingID
    }

    var speakerProfiles: [SpeakerProfile] {
        get { speakersData.flatMap { try? JSONDecoder().decode([SpeakerProfile].self, from: $0) } ?? [] }
        set { speakersData = try? JSONEncoder().encode(newValue) }
    }

    var segmentEmbeddings: [SegmentEmbedding] {
        get { embeddingsData.flatMap { try? JSONDecoder().decode([SegmentEmbedding].self, from: $0) } ?? [] }
        set { embeddingsData = try? JSONEncoder().encode(newValue) }
    }
}

extension ModelContext {
    /// 找到（或新建）某条记录对应的说话人数据
    func voice(for recording: Recording, create: Bool) -> RecordingVoice? {
        let id: UUID? = recording.id
        var descriptor = FetchDescriptor<RecordingVoice>(predicate: #Predicate { $0.recordingID == id })
        descriptor.fetchLimit = 1
        if let existing = try? fetch(descriptor).first { return existing }
        guard create else { return nil }
        let voice = RecordingVoice(recordingID: recording.id)
        insert(voice)
        return voice
    }

    /// 删除记录时一并删掉它的说话人数据（声纹库里的人保留）
    func deleteRecording(_ recording: Recording) {
        if let voice = voice(for: recording, create: false) { delete(voice) }
        delete(recording)
    }
}

// MARK: - 人工核对

extension Recording {
    /// 把某几句改成另一位说话人（`speaker == nil` 表示新建一位）。返回实际使用的编号。
    @discardableResult
    func reassign(segmentIDs: Set<UUID>, to speaker: Int?, voice: RecordingVoice) -> Int {
        var segments = self.segments
        var profiles = voice.speakerProfiles
        let target = speaker ?? ((profiles.map(\.id) + segments.compactMap(\.speaker)).max() ?? -1) + 1
        if !profiles.contains(where: { $0.id == target }) {
            profiles.append(SpeakerProfile(id: target, vector: [], seconds: 0, confirmed: true))
        }
        for i in segments.indices where segmentIDs.contains(segments[i].id) {
            segments[i].speaker = target
        }
        save(segments: segments, profiles: profiles, voice: voice)
        return target
    }

    /// 把一位说话人整体合并进另一位
    func merge(speaker source: Int, into target: Int, voice: RecordingVoice) {
        guard source != target else { return }
        var segments = self.segments
        for i in segments.indices where segments[i].speaker == source { segments[i].speaker = target }
        var profiles = voice.speakerProfiles
        if let s = profiles.firstIndex(where: { $0.id == source }), let t = profiles.firstIndex(where: { $0.id == target }),
           profiles[t].voiceprintID == nil {
            profiles[t].voiceprintID = profiles[s].voiceprintID
            if profiles[t].name == nil { profiles[t].name = profiles[s].name }
        }
        profiles.removeAll { $0.id == source }
        save(segments: segments, profiles: profiles, voice: voice)
    }

    /// 人工改动后，用每句话的声纹重新计算每位说话人的平均声纹和时长
    private func save(segments: [TranscriptSegment], profiles: [SpeakerProfile], voice: RecordingVoice) {
        let embeddings = Dictionary(voice.segmentEmbeddings.map { ($0.segmentID, $0.floats) }, uniquingKeysWith: { a, _ in a })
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
        voice.speakerProfiles = updated
    }
}

extension RecordingVoice {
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
}
