import Foundation

/// 一段已确定（finalized）的字幕。时间以录音开始为 0 点，单位秒。
struct TranscriptSegment: Identifiable, Hashable, Codable, Sendable {
    var id = UUID()
    var text: String
    var start: TimeInterval
    var end: TimeInterval
    /// 说话人编号（端侧声纹聚类得到）；没开说话人区分或还没算出来时为 nil
    var speaker: Int?
}

/// 一次完整的录音转写，用于导出。
struct Transcript: Sendable {
    var segments: [TranscriptSegment]
    var localeIdentifier: String
    var startedAt: Date
    /// 这次录音里的说话人（声纹、名字、对应的声纹库条目）
    var speakerProfiles: [SpeakerProfile] = []

    var isEmpty: Bool { segments.isEmpty }

    var speakers: SpeakerDirectory { SpeakerDirectory(segments: segments, profiles: speakerProfiles) }

    var duration: TimeInterval { segments.last?.end ?? 0 }

    /// 中日韩文字不按空格计词，这里统计“字数”：去掉空白后的字符数。
    var characterCount: Int {
        segments.reduce(0) { $0 + $1.text.filter { !$0.isWhitespace }.count }
    }

    /// 中文、日文的句子之间不需要空格，其余语言用空格拼接。
    var joinsWithoutSpaces: Bool {
        let language = Locale(identifier: localeIdentifier).language.languageCode?.identifier ?? ""
        return ["zh", "ja", "yue"].contains(language)
    }
}

/// 把内部的说话人编号按出现顺序映射成 A、B、C……
/// 编号可能因为聚类合并而不连续，显示时总是从 A 开始依次排。
struct SpeakerDirectory: Sendable {
    private var order: [Int: Int] = [:]
    private var names: [Int: String] = [:]
    private var recognized: Set<Int> = []

    init(segments: [TranscriptSegment], profiles: [SpeakerProfile] = []) {
        for segment in segments {
            if let id = segment.speaker, order[id] == nil { order[id] = order.count }
        }
        for profile in profiles {
            let name = profile.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !name.isEmpty { names[profile.id] = name }
            if profile.voiceprintID != nil { recognized.insert(profile.id) }
        }
    }

    /// 出现过的说话人编号，按出现顺序
    var ids: [Int] { order.sorted { $0.value < $1.value }.map(\.key) }

    /// 出现过的说话人数量
    var count: Int { order.count }

    /// 至少两个人说话、或者认出了声纹库里的人时才值得标注
    var isMultiSpeaker: Bool { order.count >= 2 || order.keys.contains { names[$0] != nil } }

    /// 是否对应声纹库里的某个人
    func isRecognized(_ id: Int?) -> Bool { id.map { recognized.contains($0) } ?? false }

    /// 0 开始的显示序号，用于取颜色
    func slot(for id: Int?) -> Int? {
        id.flatMap { order[$0] }
    }

    func letter(for id: Int?) -> String? {
        slot(for: id).map { Self.letter(at: $0) }
    }

    func name(for id: Int?) -> String? {
        guard let id, let letter = letter(for: id) else { return nil }
        return names[id] ?? "说话人 \(letter)"
    }

    static func letter(at slot: Int) -> String {
        let letters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ")
        return slot < letters.count ? String(letters[slot]) : "\(slot + 1)"
    }
}

/// 一次录音里的一位说话人。
struct SpeakerProfile: Codable, Hashable, Sendable, Identifiable {
    var id: Int
    /// 这次录音里这个人的平均声纹（192 维，L2 归一化）
    var vector: [Float]
    /// 这个人在这次录音里说话的总时长（秒）
    var seconds: Double
    /// 对应声纹库里的人（自动认出或人工指定）
    var voiceprintID: UUID?
    /// 显示的名字；为空时显示「说话人 A」
    var name: String?
    /// 已人工核对
    var confirmed: Bool = false
}

/// 每一句话的声纹，留给以后重新聚类、语义分析、人工核对用。
struct SegmentEmbedding: Codable, Hashable, Sendable {
    var segmentID: UUID
    var vector: Data

    init(segmentID: UUID, vector: [Float]) {
        self.segmentID = segmentID
        self.vector = VoiceVector.encode(vector)
    }

    var floats: [Float] { VoiceVector.decode(vector) }
}
