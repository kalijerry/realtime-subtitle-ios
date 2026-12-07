import Foundation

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
