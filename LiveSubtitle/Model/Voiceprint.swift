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

/// 传给识别管线的只读快照
struct KnownVoice: Sendable, Hashable {
    var id: UUID
    var name: String
    var vector: [Float]
}

/// 声纹向量的小工具。
enum VoiceVector {
    static let dimension = 192

    static func encode(_ v: [Float]) -> Data {
        v.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    static func decode(_ data: Data) -> [Float] {
        var out = [Float](repeating: 0, count: data.count / MemoryLayout<Float>.size)
        _ = out.withUnsafeMutableBytes { data.copyBytes(to: $0) }
        return out
    }

    static func normalized(_ v: [Float]) -> [Float] {
        let norm = max(v.reduce(0) { $0 + $1 * $1 }.squareRoot(), 1e-9)
        return v.map { $0 / norm }
    }

    /// 两个 L2 归一化向量的余弦相似度
    static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return -1 }
        return zip(a, b).reduce(0) { $0 + $1.0 * $1.1 }
    }

    static func blend(_ a: [Float], weight wa: Double, with b: [Float], weight wb: Double) -> [Float] {
        let total = max(wa + wb, 1e-9)
        let x = Float(wa / total), y = Float(wb / total)
        return normalized(zip(a, b).map { $0 * x + $1 * y })
    }

    /// 自动认人的阈值：比聚类时“同一人”更严格，宁可不认也不认错
    static let recognitionThreshold: Float = 0.58
}
