import Foundation
import SwiftData

/// 声纹库里的一个人。跨录音保存：以后录音时自动认出来，直接显示名字。
///
/// 只有人工核对（在历史记录里给说话人命名 / 确认）才会写入或更新声纹，
/// 自动识别只读取，避免把认错的声音“学”进去。
@Model
final class Voiceprint {
    var id: UUID = UUID()
    var name: String = ""
    /// 192 维 CAM++ 声纹向量（Float32，L2 归一化）
    var vectorData: Data = Data()
    /// 累计用于学习这个声纹的语音时长（秒），用作加权
    var totalSeconds: Double = 0
    var createdAt: Date = Date.now
    var updatedAt: Date = Date.now

    init(name: String, vector: [Float], seconds: Double) {
        self.name = name
        self.vectorData = VoiceVector.encode(vector)
        self.totalSeconds = seconds
    }

    var vector: [Float] { VoiceVector.decode(vectorData) }

    /// 人工确认的一段新声音并入这个人的声纹（按时长加权平均）
    func absorb(_ newVector: [Float], seconds: Double) {
        let current = vector
        vectorData = VoiceVector.encode(
            current.isEmpty ? newVector : VoiceVector.blend(current, weight: totalSeconds, with: newVector, weight: seconds)
        )
        totalSeconds += seconds
        updatedAt = .now
    }

    var known: KnownVoice { KnownVoice(id: id, name: name, vector: vector) }
}
