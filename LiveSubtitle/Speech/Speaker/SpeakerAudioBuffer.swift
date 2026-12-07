import AVFoundation
import Foundation

/// 给说话人识别用的 16 kHz 单声道音频缓存。
///
/// 和送给 SpeechAnalyzer 的音频来自同一个麦克风 tap，第一帧对齐录音的 0 秒，
/// 所以 SpeechTranscriber 给出的时间区间（秒）可以直接换算成这里的采样下标。
/// 只保留最近 90 秒：每句话一确定就会被取走，不需要更久。
final class SpeakerAudioBuffer: @unchecked Sendable {
    static let sampleRate: Double = 16_000
    static let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: sampleRate,
        channels: 1,
        interleaved: false
    )!

    private let lock = NSLock()
    private var samples: [Float] = []
    /// samples[0] 在整段录音里的采样下标
    private var baseIndex = 0
    private let capacity = Int(sampleRate * 90)
    private let converter = BufferConverter()

    func reset() {
        lock.withLock {
            samples.removeAll(keepingCapacity: true)
            baseIndex = 0
        }
    }

    /// 在音频线程调用：转换成 16 kHz 单声道 Float32 后追加。
    func append(_ buffer: AVAudioPCMBuffer) {
        guard let converted = try? converter.convert(buffer, to: Self.format),
              let channel = converted.floatChannelData?[0] else { return }
        let count = Int(converted.frameLength)
        guard count > 0 else { return }
        lock.withLock {
            samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: count))
            // 超出容量一段之后再整体裁掉，避免每次都搬动数组
            let overflow = samples.count - capacity
            if overflow > Int(Self.sampleRate * 20) {
                samples.removeFirst(overflow)
                baseIndex += overflow
            }
        }
    }

    /// 取出 [start, end) 秒之间的音频；已经被裁掉或还没录到的部分会被忽略。
    func samples(from start: TimeInterval, to end: TimeInterval) -> [Float] {
        lock.withLock {
            let lower = max(Int(start * Self.sampleRate) - baseIndex, 0)
            let upper = min(Int(end * Self.sampleRate) - baseIndex, samples.count)
            guard upper > lower else { return [] }
            return Array(samples[lower..<upper])
        }
    }
}
