import Foundation

/// 导出格式。都是纯文本，任何 App 都能打开：
/// - TXT：纯文字，适合粘贴进笔记、文档、聊天
/// - SRT / VTT：带时间轴的字幕文件，可直接导入剪映、Premiere、Final Cut、YouTube
/// - Markdown：带时间戳的会议记录，适合 Notion、Obsidian、备忘录
enum ExportFormat: String, CaseIterable, Identifiable, Sendable {
    case txt, srt, vtt, markdown, json

    var id: String { rawValue }

    var title: String {
        switch self {
        case .txt: "纯文本"
        case .srt: "SRT 字幕"
        case .vtt: "WebVTT 字幕"
        case .markdown: "Markdown 笔记"
        case .json: "JSON 数据"
        }
    }

    var subtitle: String {
        switch self {
        case .txt: "粘贴到备忘录、微信、文档"
        case .srt: "剪映、Premiere、Final Cut 通用"
        case .vtt: "网页播放器、YouTube"
        case .markdown: "带时间戳，适合 Notion / Obsidian"
        case .json: "含说话人和时间轴，便于后续分析"
        }
    }

    var symbol: String {
        switch self {
        case .txt: "doc.plaintext"
        case .srt: "captions.bubble"
        case .vtt: "play.rectangle"
        case .markdown: "text.badge.checkmark"
        case .json: "curlybraces"
        }
    }

    var fileExtension: String {
        switch self {
        case .txt: "txt"
        case .srt: "srt"
        case .vtt: "vtt"
        case .markdown: "md"
        case .json: "json"
        }
    }
}

enum TranscriptExporter {
    static func render(_ transcript: Transcript, as format: ExportFormat) -> String {
        switch format {
        case .txt: plainText(transcript)
        case .srt: srt(transcript)
        case .vtt: vtt(transcript)
        case .markdown: markdown(transcript)
        case .json: json(transcript)
        }
    }

    /// 写入临时目录，返回可以交给分享面板的文件 URL。
    static func writeFile(_ transcript: Transcript, as format: ExportFormat) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Exports", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("\(baseFileName(for: transcript)).\(format.fileExtension)")
        try render(transcript, as: format).write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    static func baseFileName(for transcript: Transcript) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm"
        return "字幕 \(formatter.string(from: transcript.startedAt))"
    }

    // MARK: 各格式

    static func plainText(_ t: Transcript) -> String {
        // 每段一行，便于在其他 App 里继续编辑；多人时在换人处标出说话人
        let speakers = t.speakers
        guard speakers.isMultiSpeaker else { return t.segments.map(\.text).joined(separator: "\n") + "\n" }
        var lines: [String] = []
        var previous: Int?
        for segment in t.segments {
            let slot = speakers.slot(for: segment.speaker)
            if let name = speakers.name(for: segment.speaker), slot != previous {
                if !lines.isEmpty { lines.append("") }
                lines.append("\(name)：")
            }
            if slot != nil { previous = slot }
            lines.append(segment.text)
        }
        return lines.joined(separator: "\n") + "\n"
    }

    static func srt(_ t: Transcript) -> String {
        let speakers = t.speakers
        return cues(t).enumerated().map { index, cue in
            "\(index + 1)\n\(timestamp(cue.start, separator: ",")) --> \(timestamp(cue.end, separator: ","))\n\(prefixed(cue, speakers))\n"
        }.joined(separator: "\n")
    }

    static func vtt(_ t: Transcript) -> String {
        let speakers = t.speakers
        return "WEBVTT\n\n" + cues(t).map { cue in
            "\(timestamp(cue.start, separator: ".")) --> \(timestamp(cue.end, separator: "."))\n\(voiced(cue, speakers))\n"
        }.joined(separator: "\n")
    }

    static func markdown(_ t: Transcript) -> String {
        let date = t.startedAt.formatted(date: .long, time: .shortened)
        var lines = [
            "# 实时字幕记录",
            "",
            "- 时间：\(date)",
            "- 语言：\(Locale.current.localizedString(forIdentifier: t.localeIdentifier) ?? t.localeIdentifier)",
            "- 时长：\(clock(t.duration))",
        ]
        let speakers = t.speakers
        if speakers.isMultiSpeaker {
            lines.append("- 说话人：\(speakers.count) 位")
        }
        lines += [
            "",
            "---",
            "",
        ]
        for segment in t.segments {
            if speakers.isMultiSpeaker, let name = speakers.name(for: segment.speaker) {
                lines.append("**[\(clock(segment.start))] \(name)：** \(segment.text)")
            } else {
                lines.append("**[\(clock(segment.start))]** \(segment.text)")
            }
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    /// 结构化数据：说话人（名字、声纹库条目、是否人工核对）+ 每句的时间和说话人。
    /// 声纹向量本身留在本机，不放进导出文件。
    static func json(_ t: Transcript) -> String {
        struct Speaker: Encodable {
            var id: Int
            var label: String
            var name: String?
            var voiceprintID: UUID?
            var confirmed: Bool
            var seconds: Double
        }
        struct Line: Encodable {
            var start: Double
            var end: Double
            var speaker: Int?
            var speakerLabel: String?
            var text: String
        }
        struct Document: Encodable {
            var startedAt: Date
            var locale: String
            var duration: Double
            var speakers: [Speaker]
            var segments: [Line]
        }
        let directory = t.speakers
        let profiles = Dictionary(t.speakerProfiles.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let document = Document(
            startedAt: t.startedAt,
            locale: t.localeIdentifier,
            duration: t.duration,
            speakers: directory.ids.map { id in
                Speaker(
                    id: id,
                    label: "说话人 \(directory.letter(for: id) ?? "")",
                    name: profiles[id]?.name,
                    voiceprintID: profiles[id]?.voiceprintID,
                    confirmed: profiles[id]?.confirmed ?? false,
                    seconds: profiles[id]?.seconds ?? 0
                )
            },
            segments: t.segments.map {
                Line(start: $0.start, end: $0.end, speaker: $0.speaker, speakerLabel: directory.name(for: $0.speaker), text: $0.text)
            }
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let data = (try? encoder.encode(document)) ?? Data()
        return String(decoding: data, as: UTF8.self) + "\n"
    }

    // MARK: 工具

    /// SRT：多人时每条前面加「说话人 A：」（剪映、Premiere 都会原样显示）
    private static func prefixed(_ cue: TranscriptSegment, _ speakers: SpeakerDirectory) -> String {
        guard speakers.isMultiSpeaker, let name = speakers.name(for: cue.speaker) else { return cue.text }
        return "\(name)：\(cue.text)"
    }

    /// WebVTT 有标准的说话人标记 <v 名字>
    private static func voiced(_ cue: TranscriptSegment, _ speakers: SpeakerDirectory) -> String {
        guard speakers.isMultiSpeaker, let name = speakers.name(for: cue.speaker) else { return cue.text }
        return "<v \(name)>\(cue.text)"
    }

    /// 字幕文件里每条至少显示 1 秒，且不和下一条重叠。
    private static func cues(_ t: Transcript) -> [TranscriptSegment] {
        var result = t.segments
        for i in result.indices {
            var end = max(result[i].end, result[i].start + 1)
            if i + 1 < result.count { end = min(end, max(result[i + 1].start, result[i].start + 0.3)) }
            result[i].end = end
        }
        return result
    }

    /// 00:01:02,345
    static func timestamp(_ seconds: TimeInterval, separator: String) -> String {
        let totalMillis = Int((max(seconds, 0) * 1000).rounded())
        let h = totalMillis / 3_600_000
        let m = totalMillis / 60_000 % 60
        let s = totalMillis / 1000 % 60
        let ms = totalMillis % 1000
        return String(format: "%02d:%02d:%02d%@%03d", h, m, s, separator, ms)
    }

    /// 1:02 或 1:02:03
    static func clock(_ seconds: TimeInterval) -> String {
        let total = Int(max(seconds, 0))
        let h = total / 3600, m = total / 60 % 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}
