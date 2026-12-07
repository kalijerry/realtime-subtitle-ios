import Foundation
import SwiftData

/// 数据库：
/// - default.store：历史记录（`Recording`），和构建 9 及之前完全相同的结构、相同的文件
/// - Voices.store：说话人数据（`RecordingVoice`）和声纹库（`Voiceprint`），新功能都放这里
///
/// 打开前会先把 default.store 备份一份（每个构建一次）；任何一步失败都不会删除或覆盖用户数据。
enum DataStore {
    static var supportDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    }

    static var recordingsURL: URL { supportDirectory.appendingPathComponent("default.store") }
    static var voicesURL: URL { supportDirectory.appendingPathComponent("Voices.store") }

    struct Opened {
        var container: ModelContainer
        /// 说话人数据库打不开时，历史记录照常可用，说话人数据只存在内存里
        var voicesUnavailable: Error?
    }

    static func open() throws -> Opened {
        try? FileManager.default.createDirectory(at: supportDirectory, withIntermediateDirectories: true)
        backupRecordings()

        let recordings = ModelConfiguration(
            "default",
            schema: Schema([Recording.self]),
            url: recordingsURL
        )
        let voices = ModelConfiguration(
            "Voices",
            schema: Schema([RecordingVoice.self, Voiceprint.self]),
            url: voicesURL
        )
        let schema = Schema([Recording.self, RecordingVoice.self, Voiceprint.self])
        do {
            return Opened(container: try ModelContainer(for: schema, configurations: [recordings, voices]))
        } catch {
            // 声纹这部分出问题不能连累历史记录：历史记录照常读写磁盘，说话人数据暂存内存
            let memoryVoices = ModelConfiguration(
                "Voices",
                schema: Schema([RecordingVoice.self, Voiceprint.self]),
                isStoredInMemoryOnly: true
            )
            let container = try ModelContainer(for: schema, configurations: [recordings, memoryVoices])
            return Opened(container: container, voicesUnavailable: error)
        }
    }

    /// 每个构建第一次启动时，把历史记录数据库（含 -wal / -shm）复制到 Backups/<构建号>/。只保留最近 3 份。
    private static func backupRecordings() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: recordingsURL.path) else { return }
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        let backups = supportDirectory.appendingPathComponent("Backups", isDirectory: true)
        let target = backups.appendingPathComponent("build-\(build)", isDirectory: true)
        guard !fm.fileExists(atPath: target.path) else { return }
        do {
            try fm.createDirectory(at: target, withIntermediateDirectories: true)
            for suffix in ["", "-wal", "-shm"] {
                let source = URL(fileURLWithPath: recordingsURL.path + suffix)
                guard fm.fileExists(atPath: source.path) else { continue }
                try fm.copyItem(at: source, to: target.appendingPathComponent(source.lastPathComponent))
            }
            // 清理太旧的备份
            let all = (try? fm.contentsOfDirectory(at: backups, includingPropertiesForKeys: [.creationDateKey])) ?? []
            let sorted = all.sorted {
                let a = (try? $0.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
                let b = (try? $1.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
                return a > b
            }
            for old in sorted.dropFirst(3) { try? fm.removeItem(at: old) }
        } catch {
            // 备份失败不影响启动
        }
    }
}
